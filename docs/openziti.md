# OpenZiti

OpenZiti is replacing Twingate for remote access. The long-term aim is to have no inbound
ports open on the home network at all, with the OVH VPS as the only internet-facing entry
point. Tracked in [#1534](https://github.com/bancey/lab-ops/issues/1534). The comparison with
Twingate and the go/no-go decision are in [openziti-vs-twingate.md](openziti-vs-twingate.md).

## Topology

```
 Ziti client (laptop/phone)
        │  tls :443 (join)  tls :1280 (API)  tls :3022 (edge)
        ▼
 ┌─────────────────────────────── vps01 (OVH) ─┐
 │ ziti-controller   join.ziti.heimelska.co.uk  │  :443, Let's Encrypt, client API only
 │                   ziti.heimelska.co.uk:1280  │  controller PKI
 │ ziti-router       ziti.heimelska.co.uk:3022  │  public router, mode host
 │ ziti-controller   127.0.0.1:8441 (console)   │  ZAC, bound by this router only
 └──────────────────────────────▲───────────────┘
                                │ router links, dialled *outbound* from home
             ┌──────────────────┴──────────────────┐
   openziti VM (loki, 10.151.14.230)       nebula (RPi, 10.151.14.7)
   private router, mode host               private router, mode host
             └────────── host.v1 ──────────────────┘
                        home services (e.g. wanda:8006)
```

- **Controller** runs on the VPS so it's reachable from anywhere without inbound access
  to home. It's a single-node cluster (`ZITI_BOOTSTRAP_CLUSTER=true`) with its own PKI
  under `/var/lib/ziti-controller/pki`. The leaf certs are renewed monthly by
  `ziti-controller-cert-renewal.timer`, and a drop-in restarts the controller afterwards
  (see [Troubleshooting](#troubleshooting)).
- **Public client API** (`join.ziti.heimelska.co.uk`, port 443) is a second controller
  listener for "join by URL". See [Public join URL](#public-join-url).
- **Public router** (`vps01`) carries traffic: clients connect to it, and the home
  routers dial their links into it on the same port. It is tunneler-enabled in `host`
  mode for one reason, to host the [admin console](#admin-console) from the
  controller's loopback. Its identity is tagged `#console-hosts`, which only the console's
  Bind policy selects.
- **Private routers** (`openziti`, `nebula`) are generated with `--private`, so they
  have no link listener. They are tunneler-enabled in `host` mode and host the
  services. Having two of them gives each service two terminators, so losing either
  host (or all of loki/the RPi swarm) doesn't take it down.
- **Nothing at home accepts inbound traffic.** Clients on the LAN can still use the
  private routers' edge listeners (`<host>.heimelska.co.uk:3022`) directly.

## Code map

| What | Where |
| --- | --- |
| Playbook | `ansible/openziti.yaml` |
| Role (install/controller/enroll/router/objects) | `ansible/roles/openziti/` |
| Hosts & groups | `terraform/components/inventory/hosts.yaml.tpl`: `openziti_controller`, `openziti_public_routers`, `openziti_private_routers`, `openziti_routers` |
| Policies, services, RBAC (the network model) | `terraform/environments/prod/openziti.yaml`, applied by `terraform/components/openziti` |
| JWT client identities, Entra signer & auth policy | `ansible/group_vars/openziti_controller.yaml` |
| Entra app registration (`lab-openziti`, tunnelers and ZAC) | `terraform/environments/prod/entra.yaml` |
| Admin console listener and certificate, administrators | `ansible/roles/openziti/tasks/console.yaml`, `objects.yaml`; settings (`openziti_admins`) in `group_vars/openziti_controller.yaml`. See [Admin console](#admin-console) |
| VPS UFW ports | `ansible/group_vars/cloud.yaml` (applied by `vps-hardening.yaml`) |
| Private router VM | `virtual_machines.openziti` in `terraform/environments/prod/prod.tfvars` |
| Public DNS `ziti.heimelska.co.uk`, `join.ziti.heimelska.co.uk` → VPS | `cloudflare_records` in `prod.tfvars` (must stay unproxied) |
| Public join URL (Let's Encrypt, 443 listener) | `ansible/roles/openziti/tasks/public_api.yaml` |
| Private DNS/Twingate for the VM | `openziti.heimelska.co.uk` in `terraform/environments/prod/dns.yaml` |
| Pipeline | `openziti_ansible` then `prod_openziti` stages in `infra-pipeline.yaml` |
| Entra group → identity attribute sync | `scripts/sync-ziti-identity-attributes.sh`, run by `terraform/components/openziti/sync.tf` and `ziti-sync-pipeline.yaml`. See [Group attribute sync](#group-attribute-sync) |

## Deployment flow

The `vps_ansible` stage (`vps-hardening.yaml` then `openziti.yaml`) runs after
`generate_ansible_inventory` and `prod_entra` only. It reaches the VPS through the temporary OVH
rule #18 and the home routers through the pipeline's tunnel ([Pipeline access](#pipeline-access)).
It isn't gated on the home hosts being reachable, so the pipeline can still repair the controller
when the overlay is down: a router that can't be reached fails its own tasks, and the controller
plays skip it rather than re-enrolling it. The playbook has four plays:

1. **Install** the packages (`openziti-controller` and/or `openziti-router`) from the
   OpenZiti apt repo. Each router records whether it already has an identity
   (`/var/lib/ziti-router/router.cert`).
2. **Controller**: on first run, `/opt/openziti/etc/controller/bootstrap.bash` runs
   non-interactively (PKI, config, database, default admin). On every run, the play
   ensures the public join listener, the loopback-only [admin console](#admin-console)
   listener and their Let's Encrypt certificates are in `config.yml`. It then logs the CLI in over loopback and creates edge routers in the
   controller for any router without an identity. If the router already exists in the controller, it's
   re-enrolled instead. The one-time JWTs are passed to the next play in memory.
3. **Routers**: `/opt/openziti/etc/router/bootstrap.bash` generates the config and
   enrolls using that JWT. Already-enrolled routers are left alone.
4. **Objects**: tags the router tunneler identities with their role attributes,
   reconciles the Entra ext-jwt-signer and auth policy, sets `isAdmin` for `openziti_admins`,
   deletes removed signers and auth policies, and creates JWT client identities from group
   vars.

Then the `prod_openziti` stage runs `terraform/components/openziti`, which owns the
network model: edge-router, service-edge-router and service policies, plus every
service with its `intercept.v1` and `host.v1` configs. It talks to the management API
on `ziti.heimelska.co.uk:1280`, so it needs neither Twingate nor the OVH SSH rule.
`terraform plan` on a PR shows the real diff, and removing an entry from
`openziti.yaml` removes the object from the controller.

Re-runs are idempotent. Bootstrap happens once; after that, `config.yml` on each host is
the source of truth. Ansible only creates JWT identities if missing; ext-jwt-signers
and auth policies are patched to match group vars on every run, so changing e.g. the
token type is just a PR.

Terraform doesn't own the signer because the provider (`netfoundry/ziti` 2.1.3) has no
enrollment fields on `ziti_external_jwt_signer` (`enroll_to_token`,
`enroll_attr_claims_selector`, `enroll_auth_policy`, ...). The auth policy stays with
it because it references the signer. Moving both is worth revisiting once the
provider gains those fields. Router tunneler identities are created by router
enrollment, so their tagging also stays in Ansible.

The pipeline runs Ansible in check mode on PRs. Everything that talks to the
controller API is skipped in check mode, so a PR run only previews package and file
changes. Terraform plans normally.

### Role-attribute model

Access follows the Entra groups from `terraform/environments/prod/entra.yaml`. The
[group attribute sync](#group-attribute-sync) gives each Entra user's identity their **group
object IDs** as role attributes. The signer's `enroll_attr_claims_selector: /groups` would do the
same at auto-enrollment, which is off. The Terraform component resolves group names to IDs with the `azuread`
provider, so `openziti.yaml` says `entra_groups: [lab-admins]` and the policy ends up
selecting `#<object-id>`. There is no ID map to maintain.

A group that doesn't exist yet (added to `entra.yaml` in the same PR) doesn't fail the plan.
It's listed in a warning, skipped, and a Dial policy left with no groups isn't created
until the next apply after the `entra` component has created the group. Group names
must start with `lab-`.

| Attribute | On | Used by |
| --- | --- | --- |
| `#public-routers` | vps01 router | (informational) |
| `#home-routers` | home routers + their tunneler identities | Bind policy `home-routers-bind-home-services` |
| `#home-services` | every service | Bind policy |
| `#home-admin` | Proxmox UIs, `chain-admins` web UIs, Headlamp, AdGuard, Wanda BMC, UniFi, NAS, SSH, k3s nodes and API servers, Matter/OTBR, MQTT | Dial policy `admins-dial-home-admin` (`lab-admins`) |
| `#home-users` | Glance, Vikunja, Paperless, Stirling-PDF, Monica, Home Assistant, Jellyfin, Pelican + Wings | Dial policy `users-dial-home-users` (`lab-users`) |
| `#home-media` | Sonarr, Radarr, Prowlarr, SABnzbd, qBittorrent | Dial policy `media-dial-home-media` (`lab-media`) |
| `#home-infra` | Smokeping, Grafana, VictoriaMetrics/Logs, Gatus | Dial policy `infra-dial-home-infra` (`lab-infra`) |
| `#home-data` | PostgreSQL, MariaDB | Dial policy `developers-dial-home-data` (`lab-admins`, `lab-developers`) |
| `#console-hosts` | vps01 router + its tunneler identity | Bind policy `console-hosts-bind-ziti-console` |
| `#ziti-console` | the `ziti-console` service | Bind policy |
| `#ziti-admin` | the `ziti-console` service | Dial policy `admins-dial-ziti-admin` (`#ziti-admins`) |
| `#ziti-admins` | `openziti_admins` identities (set by Ansible, not from a group) | Dial policy `admins-dial-ziti-admin` |
| `#<group object ID>` | Entra users' identities (group attribute sync) | the Dial policies above |

The web tiers follow the forwardAuth chains in `docs/sso-operations.md`, which allow one
group each, so `lab-admins` doesn't get the other tiers. The Kubernetes apps are grouped
into one service per cluster and tier: each service intercepts several hostnames, all sent to
that cluster's Traefik LoadBalancer. `auth.tiny` and `auth.wanda` carry every web tier,
because forwardAuth redirects the browser there to sign in. Add a tier by tagging services
and adding a Dial policy with the group in `entra_groups`. Binding is not per role,
since RBAC is a Dial concern.

Every identity may use every router, and every service may traverse every router
(`#all` edge-router and service-edge-router policies).

## One-time manual setup

### Key Vault secrets (`bancey-vault`)

- `OpenZiti-Controller-CA`: PEM of the controller's root CA, used by the Terraform
  provider to verify `ziti.heimelska.co.uk:1280` (whose certificate comes from the
  controller PKI, not a public CA). It is public material:

  ```bash
  ssh ubuntu@vps01.heimelska.co.uk 'sudo cat /var/lib/ziti-controller/pki/*-root-ca/certs/*-root-ca.cert' > ziti-ca.pem
  az keyvault secret set --vault-name bancey-vault --name OpenZiti-Controller-CA --file ziti-ca.pem
  ```

- `OpenZiti-Admin-Username`, e.g. `admin`
- `OpenZiti-Admin-Password`: at least 16 characters from `A-Z a-z 0-9 ! @ # % ^ _ + ~ . = -`.
  `bootstrap.bash` mangles other characters, so the playbook asserts this.

The password is only used to create the default admin at bootstrap and to log the CLI
in. Rotating it in Key Vault alone does **not** change it in the controller. Run
`ziti edge update authenticator updb -s` first, then update Key Vault.

### Pipeline access

`infra-pipeline.yaml` reaches home through OpenZiti: every stage with `localEnvironments`, and
`check_hosts_online`, starts with `steps/ziti-connect.yaml` from `azuredevops-lib`. That step
installs `ziti-edge-tunnel` (version `zitiTunnelVersion` in the pipeline's variables, bumped by
Renovate), loads the identity from the Key Vault secret `OpenZiti-Pipeline-Identity`, and waits
until `thanos.heimelska.co.uk` resolves through the tunnel.

The identity is `azure-devops-pipeline` (`openziti_identities` in
`ansible/group_vars/openziti_controller.yaml`), a JWT identity with role attribute `pipeline`. The
`pipeline-dial-pipeline` policy grants it every service tagged `pipeline` in `openziti.yaml`:

| Service | What the pipeline uses it for |
|---|---|
| `ssh`, `pipeline-ssh` | SSH to every inventory host. Ansible uses addresses, so `pipeline-ssh` intercepts `10.151.14.0/24` |
| `k8s-nodes` | SSH and 6443 on the k3s VLANs |
| `pve-*`, `pipeline-apis` | The Proxmox API (`virtual-machines`), by name or address |
| `pipeline-tiny-pve` | The tiny cluster's Proxmox API: `Tiny-Proxmox-URL` is the BunkerWeb name `tiny-pve`, balanced across the nodes |
| `rpi-hosts`, `pipeline-apis` | The AdGuard API on thanos and gamora (`prod_dns`) |

It's a long-lived credential, like the Twingate service key it replaces: anyone holding the
identity file can dial those services. Re-enroll it to rotate it (below).

#### Enrolling it

The identity only exists after `vps_ansible` has run, and the pipeline needs it to reach home, so
the first run uses Twingate:

1. Run the pipeline on `main` with **Tunnel to the home network** set to `twingate`. `vps_ansible`
   creates the identity and writes its JWT to the VPS, and `prod_openziti` creates the services
   and the Dial policy.
2. Within 3 hours (the JWT's lifetime), enroll it and store the identity file:

   ```bash
   ssh ubuntu@vps01.heimelska.co.uk sudo cat /opt/openziti/artifacts/azure-devops-pipeline.jwt > pipeline.jwt
   ssh ubuntu@vps01.heimelska.co.uk sudo rm /opt/openziti/artifacts/azure-devops-pipeline.jwt
   ziti edge enroll --jwt pipeline.jwt --out pipeline.json
   az keyvault secret set --vault-name bancey-vault --name OpenZiti-Pipeline-Identity --file pipeline.json
   shred -u pipeline.jwt pipeline.json
   ```

3. Run the pipeline again with the default, `ziti`, and check every stage reaches home.

To rotate it: `sudo ziti edge delete identity azure-devops-pipeline` on the VPS, then repeat the
steps above. Until Twingate is removed, `twingate` stays available as a fallback: the Twingate
resources the pipeline's service account needs are still active.

#### Adding a service the pipeline needs

`prod_openziti` only creates a service when it applies on `main`, so a stage that needs a new one
fails over `ziti` until then, including in the PR that adds it. Run those with `tunnel` set to
`twingate`, or add the service in a PR of its own first. On `main`, re-run the failed stage once
`prod_openziti` has finished.

### OVH edge firewall

UFW on the VPS is opened for 443/tcp, 1280/tcp and 3022/tcp by `vps-hardening.yaml`, but the
OVH Edge Network Firewall in front of it also needs permanent permit rules. Add them
(OVH console, or `ovhcloud ip firewall rule create`) **before** any deny-all rule and
not at sequence 18, which the pipeline reserves:

| Action | Protocol | Source | Dest. port | Option |
| --- | --- | --- | --- | --- |
| permit | tcp | any | | established |
| permit | tcp | any | 443 | |
| permit | tcp | any | 1280 | |
| permit | tcp | any | 3022 | |

Without the port rules, home routers can't enroll and clients can't connect, and
without 443 the public join URL doesn't work. The pipeline's own SSH rule doesn't
cover them.

The edge firewall is stateless. Without the `established` rule, replies to
connections the VPS opens itself are dropped, so HTTPS to anything outside OVH times
out. Examples are the OpenZiti apt repo and key, or `curl https://get.openziti.io` on
the VPS. The Ubuntu mirror still works because it's inside OVH's network, which hides
the problem until something else needs the internet. OVH recommends putting this rule
first (sequence 0).

## Signing in with Entra ID

Clients sign in with Microsoft against the personal tenant instead of importing a JWT.
The pieces:

- **Entra**: the `lab-openziti` app registration (`terraform/environments/prod/entra.yaml`).
  It's a public client (auth code + PKCE) with the redirect URI
  `http://localhost:20314/auth/callback`, which is what the OpenZiti tunnelers listen on, and an
  SPA redirect URI for the [admin console](#admin-console). There is no client secret. The `entra` component writes the client ID to Key Vault as
  `Entra-OpenZiti-Client-ID`, and the playbook reads it from there.
- **ext-jwt-signer `entra`**: trusts ID tokens from
  `https://login.microsoftonline.com/<tenant>/v2.0` with `aud` = the client ID, and
  matches identities on the `oid` claim (`claimsProperty: oid`, external IDs).
- **auth-policy `entra`**: allows primary ext-JWT from that signer only. Certificate
  and password auth are off.
- **No auto-enrollment**: `enrollToTokenEnabled` and `enrollToCertEnabled` are both off, so an
  administrator creates each identity ([Adding a user](#adding-a-user)), with external ID = the
  user's `oid` and auth policy `entra`. Nothing per user is kept in the repo. Token enrollment was
  on until December 2026. It was turned off because Ziti Mobile Edge 0.27.1 and later always tries
  to create an identity when the signer allows it, and fails with `already has a matching identity`
  on a user's second device.

### Token sign-in, not certificates

Every connection is a user session: the client signs in with Entra, and nothing
long-lived is left on the device. This was chosen over certificate enrollment because:

- **Revocation goes through Entra.** Disabling a user, removing their sign-in or
  changing sign-in policy takes effect at their next connection. A cert-enrolled device
  keeps its client cert whatever happens in Entra, so it had to be deleted in Ziti too.
- **Lost or stolen devices** hold no Ziti credential. They hold whatever Entra
  sign-in state the browser or app keeps, so a stolen *unlocked* device may still
  re-authenticate silently. Entra session lifetimes and the device lock limit that.
- **One identity per user.** The controller rejects a second identity with the same
  external ID. With token auth, every
  device just signs in as that one identity.
- **Mobile.** Ziti Mobile Edge never sent an enrollment request while the signer only
  allowed cert enrollment. The client API advertises the allowed modes, so it appears
  to support token enrollment only.

The cost is a sign-in on connect, and sessions that may end when the Entra ID token
expires (about an hour). Check how the clients handle that.

### Token type

Clients present the **ID token** (`targetToken: ID`, `audience: <client-id>`). An Entra
access token requested with only `openid profile email offline_access` is issued for
Microsoft Graph. Its audience is Graph and it's signed for Graph, so the controller
can't verify it. Using `ACCESS` would need an exposed API scope (`api://<client-id>/ziti`)
on the app registration, which the `entra` component doesn't support yet. Change the
signer only if a client turns out to need an access token.

### Adding a user

1. Add the user to the tenant, and to the right groups in `entra.yaml`. App assignment isn't
   required.
2. Get their object ID, then create their identity on the VPS (after `ziti edge login`, as in
   [Restore](#restore) step 6). Once per person, not per device:

   ```bash
   az ad user show --id <user@domain> --query id -o tsv
   ```

   ```bash
   sudo ziti edge create identity <user@domain> --external-id <object-id> --auth-policy entra
   ```

   It has no access until the [group attribute sync](#group-attribute-sync) next runs, within 15
   minutes.
3. On each device, in Ziti Desktop Edge or Ziti Mobile Edge, add an identity by URL with
   `https://join.ziti.heimelska.co.uk`,
   choose the **entra** provider and sign in with Microsoft. No JWT file is involved.
   Don't use `ziti.heimelska.co.uk:1280` for this. Its certificate comes from the
   controller's own PKI, which the OS doesn't trust, so the client rejects it.

The controller only applies the groups claim at auto-enrollment (verified). Signing in
doesn't refresh the attributes, and there is no controller setting to make it do so. Without
the sync, a user added to or removed from a group would keep their old attributes, and a
removal would leave stale access. The playbook never touches these attributes.

### Client support and open questions

- Ziti Desktop Edge for Windows needs **2.5.2 or later** for external providers. Record
  the tested client, OS and OpenZiti versions here once verified.
- Tested so far:
  - Joining by URL from macOS and Ziti Mobile Edge for Android. A tenant member signs in
    as their existing identity.
  - Ziti Mobile Edge 0.27.1 and later fails to join as an existing identity while the signer
    allows token enrollment.
  - After joining at `join.ziti.heimelska.co.uk`, clients talk to the controller at
    `ziti.heimelska.co.uk:1280`, so they don't depend on the Let's Encrypt cert after that.
  - Guest (B2B) users' tokens are accepted. Their `oid` is the guest object in this
    tenant.
- Still to test:
  - Joining as an existing identity from Ziti Mobile Edge 0.27.1 or later with token enrollment off.
  - Session length: what each client does when the Entra ID token expires.
  - The `tls: bad record MAC` handshake errors that Ziti Mobile Edge produces on `:443`
    before each sign-in. They aren't blocking.
- `enrollAttributeClaimsSelector` attributes are only set at enrollment, not on later
  sign-ins. The [group attribute sync](#group-attribute-sync) corrects them afterwards,
  including for identities enrolled before `/groups` was set.

### Group attribute sync

`scripts/sync-ziti-identity-attributes.sh` makes the Entra group attributes of every
Entra user's identity match the user's current membership:

1. Reads the `lab-*` security groups and their **transitive** user members from Microsoft
   Graph (nested groups expanded, guest users included).
2. Logs the CLI in to `ziti.heimelska.co.uk:1280` with the admin credentials and the
   controller CA, and lists every identity.
3. Matches identities on `externalId`, which is the user's `oid` (the signer's
   `claimsProperty`). Identities without one, such as router tunnelers and JWT identities, are
   skipped.
4. For each identity, sets the `lab-*` group object IDs to the groups the user is in now. It
   only adds or removes attributes that are IDs of current `lab-*` groups, and keeps every
   other attribute (`home-routers`, anything granted by hand). An identity is only updated
   when its group set differs, so a run with nothing to change does nothing. A user in no
   groups ends up with no group attributes, but the identity isn't deleted.
5. Logs one line per changed identity: its name and the groups added and removed.

A new identity has no group attributes until the sync runs, so it can't dial anything before then.

**Safety.** The script exits non-zero before changing anything if a Graph call fails,
Graph returns no `lab-*` security groups, the Ziti login fails, or the identity list is
incomplete (`totalCount` doesn't match). A bad read never strips everyone's access. The
admin username, password and CA come only from environment variables, never arguments.
The script discards the CLI's login output (it contains the session token) and keeps its
own session in a temporary `ZITI_CONFIG_DIR`, deleted on exit. The `ziti` CLI can only take
the password as `-p`, so it's briefly in the process list on the agent, as in the Ansible
role.

An attribute that is the ID of a **deleted** `lab-*` group isn't recognised as a group any
more, so it's left in place. That's harmless: Terraform only resolves existing groups, so
no policy selects it.

Entra's groups claim overage (over 200 groups in a token) doesn't matter here. The sync
reads Graph, not tokens.

#### Run modes

- **On every apply** of `terraform/components/openziti`: `terraform_data.sync_identity_attributes`
  (`sync.tf`) has `triggers_replace = timestamp()` and runs the script with `local-exec`
  after the policies, services and configs. A provisioner only runs on apply, so PR plans
  never run the sync, but **every plan, including PR plans, shows this resource being
  replaced**. That's expected and not drift. The Key Vault values are passed through the
  provisioner's `environment` wrapped in `nonsensitive()`. Otherwise Terraform would hide
  all of the provisioner's output, including the change log and any error. The environment
  doesn't appear in the plan or the state.
- **Every 15 minutes** from `ziti-sync-pipeline.yaml` (`trigger: none`, `pr: none`, a
  `main` schedule with `always: true`), so a removal takes effect without a repo change.
  It reads the three `OpenZiti-*` secrets from Key Vault inside one `AzureCLI@2` task and runs
  the script there. It has a `dryRun` parameter for manual runs.

So after a user is **removed** from a group, they keep access for up to 15 minutes, until
the next scheduled run. Delete their identity, or run the script by hand, if that's too
long.

Both modes install the `ziti` CLI at the same version as the controller and routers
(`openziti_version` in `ansible/roles/openziti/defaults/main.yaml`). Renovate bumps that pin and
the CLI pins in `infra-pipeline.yaml` (`prod_openziti` `preSteps`) and `ziti-sync-pipeline.yaml`
in one PR. The role holds the packages (`apt-mark hold`), so the VPS's dist-upgrade and manual
`apt upgrade`s leave them at the pin; only a change to `openziti_version` moves them. Don't
`apt-mark unhold` and upgrade one by hand: the next run fails as a downgrade until the pin
matches. The packages don't restart their services on upgrade, so the role does: after an
upgrade it restarts the controller, waits for its API, then restarts each router and waits until
the controller reports it online. Expect a short outage of every service while that runs. The
flags used were checked against the v2.0.6 source: `edge login --ca <file>`,
`edge list identities -j`
(the raw API response: `.data[].externalId`, `.data[].roleAttributes`,
`.meta.pagination.totalCount`) and `edge update identity <id> --role-attributes a,b`. That
flag replaces the whole list, and an empty value clears it.

#### Azure authentication

The script uses the current `az` session if there is one. Otherwise it runs
`az login --service-principal` from `ARM_CLIENT_ID`, `ARM_TENANT_ID` and `ARM_CLIENT_SECRET`
(or `ARM_OIDC_TOKEN`), into a temporary `AZURE_CONFIG_DIR`, so the caller's `az` state is
left alone.

The reason: what `steps/terraform.yaml@azuredevops-lib` leaves behind can't be seen from
this repo. What the repo does rely on is the `ARM_*` variables, since the `azuread`
provider in `entra` and `openziti` authenticates from them (see
`terraform/components/entra/init.tf`). If the template also leaves `az` logged in, the
script uses that session. The scheduled pipeline runs inside `AzureCLI@2`, so `az` is logged
in there.

Reading membership with the `azuread` provider and passing JSON to the script was
rejected. The scheduled pipeline would still need its own Graph read, which means two
implementations of the same logic.

#### Prerequisites

- **Graph permissions.** The `BTCS-PRODUCTION` service principal already has
  `Group.ReadWrite.All` and `User.Read.All` (see `docs/sso-operations.md`). That covers
  listing groups and their transitive members. The `openziti` component already lists the
  `lab-*` groups with the same principal. Reading members has only been checked against the
  documentation, so the first run confirms it.
- **Key Vault.** No new secrets. It reuses `OpenZiti-Admin-Username`,
  `OpenZiti-Admin-Password` and `OpenZiti-Controller-CA`.
- **Azure DevOps.** Register `ziti-sync-pipeline.yaml` as a new pipeline by hand (Pipelines →
  New pipeline → existing YAML file). Give it access to the `BTCS-PRODUCTION` service
  connection and the `bancey` GitHub connection on its first run. Schedules only apply once
  the YAML is on `main`.
- **Agent minutes.** 96 runs a day on Microsoft-hosted agents add up, at roughly one to two
  minutes each, mostly the CLI download. If the project is on the free private-project
  allowance, check usage after the first few days. Widening the cron interval is the
  simple fix, at the cost of a longer revocation delay.

#### Running it by hand

From a machine logged in to `az` against the lab tenant, with the CLI installed:

```bash
export ZITI_ADMIN_USERNAME="$(az keyvault secret show --vault-name bancey-vault --name OpenZiti-Admin-Username --query value -o tsv)"
export ZITI_ADMIN_PASSWORD="$(az keyvault secret show --vault-name bancey-vault --name OpenZiti-Admin-Password --query value -o tsv)"
export ZITI_CONTROLLER_CA="$(az keyvault secret show --vault-name bancey-vault --name OpenZiti-Controller-CA --query value -o tsv)"
./scripts/sync-ziti-identity-attributes.sh --dry-run
```

Drop `--dry-run` to apply. Or run `ziti-sync-pipeline.yaml` manually, with or without the
`dryRun` parameter.

### Public join URL

Joining by URL has no JWT to carry the controller's CA, so the OS has to trust the
certificate the controller presents. The controller's own PKI isn't trusted, so a
second web listener serves the client API (`edge-client`, `edge-oidc`, no management
APIs) on `join.ziti.heimelska.co.uk:443` with a Let's Encrypt certificate.

- The certificate is bound with `alt_server_certs`, which the controller selects by
  SNI. The name must not overlap the PKI cert's SANs (`ziti.heimelska.co.uk`), so
  don't replace it with a `*.heimelska.co.uk` wildcard. Routers and enrolled clients
  keep using `ziti.heimelska.co.uk:1280` and the PKI.
- certbot on the VPS issues it with a Cloudflare DNS-01 challenge, using
  `Cloudflare-Lab-API-Token`. Nothing listens on port 80. `certbot.timer` renews it, and
  the deploy hook (`/usr/local/bin/openziti-public-cert-deploy.sh`) copies it to
  `/var/lib/ziti-controller/public-tls` and restarts the controller.
- The controller is allowed to bind 443 by a systemd drop-in
  (`ziti-controller.service.d/bind-privileged-ports.conf`, `CAP_NET_BIND_SERVICE`).
- `bootstrap.bash` only writes `config.yml` once, so the playbook edits it: it rebuilds
  the `client-public` listener from `client-management` on every run. The first edit
  rewrites the file without its comments. The previous version is kept next to it as
  `config.yml.<timestamp>~`.

Check it from anywhere:

```bash
curl -sf https://join.ziti.heimelska.co.uk/edge/client/v1/version | jq .data.version
```

A network JWT (`/edge/client/v1/network-jwts`) is the fallback for clients that can't
join by URL. It's one file for the whole network, not per user, and it isn't secret.

### JWT identities

`openziti_identities` still creates identities with a one-time JWT, for devices that
can't do OIDC (e.g. headless `ziti-edge-tunnel`). The JWT is written to
`/opt/openziti/artifacts/<name>.jwt` on the VPS. Fetch it and delete it:

```bash
ssh ubuntu@vps01.heimelska.co.uk sudo cat /opt/openziti/artifacts/<name>.jwt > <name>.jwt
ssh ubuntu@vps01.heimelska.co.uk sudo rm /opt/openziti/artifacts/<name>.jwt
```

JWTs expire after 3 hours by default (the controller's `enrollment` duration). To
reissue one, run `sudo ziti edge delete identity <name>` on the VPS and re-run the
pipeline.

Removing an entry from `openziti_identities` doesn't delete the identity. The Phase 1
`phase1-test-user` was removed from group vars, so delete it on the VPS by hand:

```bash
sudo ziti edge delete identity phase1-test-user
sudo rm -f /opt/openziti/artifacts/phase1-test-user.jwt
```

## Admin console

The Ziti Admin Console (ZAC) is at `https://console.ziti.heimelska.co.uk:1280/zac/`. It is
only reachable over OpenZiti, and only by the users in `openziti_admins`
(`ansible/group_vars/openziti_controller.yaml`). They sign in with the same **entra**
provider as the tunnelers. That one list drives both checks:

1. **Network.** The controller serves ZAC on its own web listener, `console`, which is
   bound to `127.0.0.1:8441` only. The `ziti-console` service intercepts
   `console.ziti.heimelska.co.uk:1280`, and the vps01 router's tunneler hosts it by dialling
   that loopback port. Only identities tagged `#ziti-admins` can dial it
   (`admins-dial-ziti-admin`), and Ansible gives that attribute to exactly the `openziti_admins`
   identities. Everyone else can't resolve the name or open a connection to it. There's no
   public DNS record and no open port. ZAC's `spa` binding is removed from every other listener on
   every run, so it can't end up on the public `:1280` or `:443` listeners.
2. **Entra sign-in.** ZAC is a browser app doing auth code + PKCE against `lab-openziti`, the
   tunnelers' app registration, which has an SPA redirect URI for it. The ID token goes to the
   `entra` ext-jwt-signer and signs the user in as their normal identity (matched on `oid`).
3. **Admin rights.** The management API only accepts identities with `isAdmin`. Ansible sets it
   on the same `openziti_admins` identities and clears it, and `#ziti-admins`, from every other
   Entra-enrolled identity on every run.

The two checks can't drift apart, because they come from the same list in the same task.
Membership of `lab-admins` alone doesn't give access to the console.

### Why port 1280

The controller publishes the address of every web listener for each API it serves, in
`/version` (`apiBaseUrls`) and `/controllers`. Clients choose their client API endpoint from
that list. The console listener serves the client API too, because ZAC signs in through it, so its
address ends up on the list. When it was `console.ziti.heimelska.co.uk:443`, a newly joining
device could be pointed at a name only `openziti_admins` can resolve, and enrollment failed.

So the console's bind point advertises the public controller address,
`ziti.heimelska.co.uk:1280`, where the same APIs really are served. The browser has to use the same
port: the controller accepts as OIDC issuers each certificate SAN combined with each bind point
port. `console.ziti.heimelska.co.uk:1280` is valid, but `:443` isn't any more. The Entra
redirect URI includes the port for the same reason.

An overlay bind point, where the controller binds the service itself with an OpenZiti identity,
isn't advertised at all. It was ruled out because the controller only tries it once at startup.
If that first attempt fails, for example because the controller's own API isn't up yet, the
console stays down until the next restart, with nothing reporting it.

### Trade-off

Admin rights sit on the user's normal identity, so **every session that identity holds is an
admin session**, including the ones Ziti Desktop/Mobile Edge keep. Restricting the service
doesn't change this: the management API is also on the public `:1280` listener, so a stolen
tunneler session token from an admin's device could be used against it directly. That's
accepted here to keep a single sign-in provider:

- The controller sends every client the full list of enabled signers, and the tunnelers and
  ZAC show all of them. A separate admin signer appears as a second provider everywhere, and
  there's no setting to hide it.
- A single signer can only map a user to one identity, because `externalId` is unique.

Keep the list short, and remove people as soon as they no longer need it. To keep admin
apart from daily use without a second provider, give admins a separate cloud-only Entra
account and list that account's `oid` instead. It needs its own identity too
([Adding a user](#adding-a-user)). Taking the management API off the public listener (see
[Next phases](#next-phases)) would also limit a stolen token to the console service.

### Setting it up

1. Create the user's identity if they don't have one ([Adding a user](#adding-a-user)).
2. Add them to `openziti_admins`:

   ```yaml
   openziti_admins:
     - name: someone@bancey.xyz          # label only
       oid: <az ad user show --id <upn> --query id -o tsv>
   ```

3. After the next pipeline run (Ansible, then Terraform for the policy), the console resolves
   in their tunneler. They choose **entra** on the ZAC login page.

A listed user without an identity gets a warning in the run, not a failure. To revoke
access, remove the entry. The identity stays, but loses `isAdmin` and `#ziti-admins` on the
next run. An existing ZAC session keeps working until the controller's API session expires.

Ansible changes `isAdmin` through the management API, because the CLI can't. It logs in the
way the SDKs do, with an OIDC auth code + PKCE flow against the controller's built-in
`openziti` client. It doesn't use a legacy API session (`zt-session`), which is deprecated
and will be removed in OpenZiti 3.0.

The default `admin` (password) account still exists, because Ansible, Terraform and the
group sync use it over the API. It can sign in to ZAC too, but only from inside the console
service, which only `openziti_admins` can dial.

### Checking it

```bash
# On the VPS: listening on loopback only, with the console and its APIs
sudo ss -ltnp | grep 8441                                   # 127.0.0.1:8441 only
sudo grep -c -E 'binding: (spa|zac)' /var/lib/ziti-controller/config.yml   # 1, the console listener
# Nothing public serves ZAC (expect 404 on both)
curl -sk -o /dev/null -w '%{http_code}\n' https://ziti.heimelska.co.uk:1280/zac/
curl -s -o /dev/null -w '%{http_code}\n' https://join.ziti.heimelska.co.uk/zac/
# The name doesn't resolve publicly (expect no answer)
dig +short console.ziti.heimelska.co.uk @1.1.1.1
sudo ziti edge list terminators 'service.name="ziti-console"'   # one terminator, from vps01
sudo ziti edge list identities 'isAdmin=true'                   # default admin + openziti_admins
sudo ziti edge list identities 'anyOf(roleAttributes)="ziti-admins"'   # openziti_admins only
# Clients are never pointed at the console name (expect no output from either)
curl -s https://join.ziti.heimelska.co.uk/edge/client/v1/version | jq -r '.data.apiVersions[][].apiBaseUrls[]?' | grep console
sudo ziti edge list controllers -j | jq -r '.data[].apiAddresses[][].url' | grep console
```

As someone in `openziti_admins`, the console loads and **entra** signs in. As anyone else,
including other `lab-admins` members, the name doesn't resolve.

## Adding a service

Append to `services` in `terraform/environments/prod/openziti.yaml`:

```yaml
  - name: grafana
    role_attributes: [home-services, home-admin]   # home-services + one access tier
    intercept_addresses: [grafana.tiny.heimelska.co.uk]   # what clients dial
    port: 443
    host_address: 10.151.24.10            # where the home routers send it
    # host_port: 8443                     # if it differs from port
```

An app on a cluster that already has a service for its tier (`tiny-users`, `wanda-media`...)
only needs its hostname added to that service's `intercept_addresses`.

Two variants, used by `ssh`, `k8s-nodes`, `network-appliances` and `matter`:

- **No `host_address`**: the routers forward to whatever the client dialled, but only if it's one of
  the `intercept_addresses` (hostnames, resolved by the routers, or CIDRs). One service covers many hosts.
- **`ports: [...]`** instead of `port`: each port is intercepted and the dialled one is forwarded.
  `host_port` doesn't apply.

The target sees connections from the hosting router (10.151.14.230 or 10.151.14.7), not
the client, so allow-lists such as `pg_hba.conf` or NAS export rules have to admit those.

If the pipeline needs the service too, add the `pipeline` role attribute alongside the tier
([Pipeline access](#pipeline-access)).

Services live in `openziti.yaml` rather than being generated from `dns.yaml` (as the `twingate:`
blocks are): a record is one name, while a service is a set of names and ports with an access tier.

Intercept the real hostname rather than `*.ziti`, so TLS certificates and OIDC redirect
URIs keep working. The BunkerWeb front names (`sonarr.heimelska.co.uk`, `tiny-pve`, ...) are
deliberately not services: use the `<app>.<cluster>` names, which reach Traefik directly. The
exception for the pipeline is `tiny-pve`, which only the pipeline can dial (`pipeline-tiny-pve`). The front
names stop working remotely when Twingate is removed. While Twingate runs, a device with both clients conflicts on the same
name: disconnect Twingate to test, or set `twingate.is_active: false` on the resource in
`dns.yaml` to move it fully to Ziti.

Both private routers (`openziti` on 10.151.14.0/24, `nebula`) must reach the target.
Test with `nc -vz <host> <port>` from each before publishing.

### First apply after the Ansible role stopped owning the model

The policies, `wanda-pve` service and its configs predate the Terraform component. The
three policies are in `openziti.yaml` under the same names, so import them rather than
recreate them (IDs from `sudo ziti edge list edge-router-policies` etc.):

```bash
cd terraform/components/openziti
terraform import -var-file=../../environments/prod/prod.tfvars 'ziti_edge_router_policy.this["all-identities-all-routers"]' <id>
terraform import -var-file=../../environments/prod/prod.tfvars 'ziti_service_edge_router_policy.this["all-services-all-routers"]' <id>
terraform import -var-file=../../environments/prod/prod.tfvars 'ziti_service_policy.this["home-routers-bind-home-services"]' <id>
```

Delete the Phase 1 leftovers, which Terraform doesn't know about:

```bash
sudo ziti edge delete service wanda-pve
sudo ziti edge delete config wanda-pve-intercept wanda-pve-host
sudo ziti edge delete service-policy users-dial-home-services
```

## Validation

1. `ssh ubuntu@vps01.heimelska.co.uk sudo ziti edge list edge-routers`: all three
   routers online (`ONLINE: true`).
2. `sudo ziti edge list terminators` shows each service with a terminator from
   both `openziti` and `nebula`.
3. Sign in as an identity in `lab-admins`: the Proxmox UIs
   (`https://hela.heimelska.co.uk:8006` etc.), `traefik.tiny.heimelska.co.uk` (sign-in goes
   through `auth.tiny`), `ssh hela.heimelska.co.uk`, `kubectl` against both clusters and both
   databases work. Each of `lab-users`, `lab-media` and `lab-infra` reaches its own
   services and no others.
4. Sign in as a `lab-developers`-only identity: the databases work and the Proxmox UIs and
   Traefik dashboard don't. `sudo ziti edge policy-advisor identities <name> <service>` shows
   why.
5. Remove a service from `openziti.yaml`: the next apply deletes it from the controller.
6. Stop `ziti-router` on one home router; the services keep working through the
   other.
7. From outside the LAN with the tunneller off, nothing new at home is reachable. The
   only new public surface is 443/1280/3022 on the VPS.
8. The admin console works as described in [Checking it](#checking-it).

## Troubleshooting

```bash
sudo journalctl -u ziti-controller -f        # VPS
sudo journalctl -u ziti-router -f            # any router
sudo ziti edge policy-advisor services wanda-pve -q   # why can't X dial/bind Y?
```

**Clients sign in and resolve names, but every connection is refused**, and the routers log
`public key not found`: the controller is signing service tokens with a certificate the routers
don't know. This happens when its leaf certs are renewed without a restart
([openziti/ziti#4116](https://github.com/openziti/ziti/issues/4116)). The role's
`ziti-controller-cert-renewal.service.d/restart-controller.conf` drop-in restarts it after each
renewal. To recover by hand, on the VPS:

```bash
sudo systemctl restart ziti-controller
```

If bootstrap fails, the scripts print the location of an output log and a temporary
answers file. These are under `/tmp` and can hold the admin password or enrollment
token, so delete them after debugging. To re-enroll a router, delete
`/var/lib/ziti-router/router.cert` on it and re-run the pipeline.

## Backup and restore

A nightly root cron job on the VPS (`/usr/local/bin/openziti-backup.sh`, 02:30,
logs to `/var/log/openziti-backup.log`) does the following:
- takes a consistent snapshot of the controller database through the running
  controller (`ziti agent controller snapshot-db`)
- tars the snapshot with `config.yml`, `pki/`, the listeners' Let's Encrypt certificates
  (`public-tls/`, `console-tls/`) and the controller's systemd units that aren't in the package
  (the certificate renewal timer and its restart drop-in, the port 443 drop-in)
- encrypts the tarball with age, to the repo's SOPS recipient
- uploads it with azcopy to `banceyprodstor/openziti-backups`

Local copies are kept for 14 days in `/var/backups/openziti`. Retention in the storage
account is up to its lifecycle policy.

`pki/` holds the root and intermediate CA private keys. That's why the archive is
encrypted, and why a restore needs the `Flux-Age-Key` secret from Key Vault.

**One-time setup:**
- Create the `openziti-backups` container in `banceyprodstor`.
- Create a container-scoped SAS token with create and write permissions, and store it
  in Key Vault as `OpenZiti-Backup-SAS-Token`, as for the database backups. Store only
  the token query string (`sv=...&sig=...`), not the container URL. The script adds the
  URL itself.
- The pipeline fails if the secret is missing. To run without backups, set
  `openziti_backup_enabled: false` in `group_vars/openziti_controller.yaml` and remove
  the secret from the `openziti_ansible` stage in `infra-pipeline.yaml`.

Test the job by hand:

```bash
sudo /usr/local/bin/openziti-backup.sh && sudo ls -l /var/backups/openziti
```

### Restore

The commands were rehearsed against 2.0.9 with a scratch controller and router: identities and
admin login came back, the router reconnected without re-enrolling, and later changes survived a
restart. A real backup was restored in a [drill](#restore-drill-on-a-throwaway-vm) on a Proxmox VM
on 28 December 2026. It took about 10 minutes, and the counts matched the live controller.

Restoring the existing PKI means routers and enrolled clients keep trusting the controller, so
nothing needs re-enrolling. The controller address (`ziti.heimelska.co.uk`) must stay the same.
Changes made after the backup are lost: anyone who joined since then has to join again.

> Don't run the pipeline against a replacement VPS until step 5 below is done. With no `config.yml`
> it bootstraps a **new** PKI, which no router or client trusts.

These steps are the same for a drill and a real recovery. "The new machine" is the throwaway VM or
the replacement VPS.

1. **On your machine**, download and decrypt a backup. The name needs the date of the backup;
   `list` shows them. `--auth-mode login` needs a Storage Blob Data role on the account (use
   `--auth-mode key` otherwise).

   ```bash
   umask 077
   az storage blob list --account-name banceyprodstor -c openziti-backups --auth-mode login --query '[].name' -o tsv | tail -3
   az storage blob download --account-name banceyprodstor -c openziti-backups --auth-mode login -n openziti-controller_<stamp>.tar.gz.age -f backup.age
   az keyvault secret download --vault-name bancey-vault --name Flux-Age-Key --file key.txt
   age -d -i key.txt backup.age > restore.tar.gz; shred -u key.txt
   tar tzf restore.tar.gz | grep -v '^pki/.'
   ```

   The list must include `ctrl.db`, `public-tls/`, `console-tls/` and four files under
   `etc/systemd/system/`. Backups from before those were added don't have them, so run
   `openziti-backup.sh` on the VPS for a fresh one. (With only an old backup, delete the
   `client-public` and `console` listeners from `config.yml` to start the controller; the
   pipeline adds them back. The renewal timer then has to be recreated by hand.) Three files
   are fine too: the pipeline adds the missing `restart-controller.conf`.

   Copy it over with the script that step 4 needs, from the root of this repo:

   ```bash
   scp restore.tar.gz scripts/openziti-reset-raft-index.py ubuntu@<new machine>: && shred -u restore.tar.gz
   ```

2. **On the new machine**, install the version the backup came from (`openziti_version` in
   `ansible/roles/openziti/defaults/main.yaml`). A newer one makes the pipeline fail later as a
   downgrade. Don't run `bootstrap.bash`.

   ```bash
   V=2.0.9
   sudo curl -fsSL https://get.openziti.io/tun/package-repos.gpg -o /etc/apt/keyrings/openziti.asc
   echo "deb [signed-by=/etc/apt/keyrings/openziti.asc] https://packages.openziti.org/zitipax-openziti-deb-stable debian main" | sudo tee /etc/apt/sources.list.d/openziti-restore.list
   sudo apt update && sudo apt install -y jq openziti=$V openziti-controller=$V openziti-console
   ```

3. Unpack the archive. The systemd files go to `/etc`, the rest to the controller's directory, which
   the package doesn't create (systemd does, at first start):

   ```bash
   sudo install -d -m 0700 -o ziti-controller -g ziti-controller /var/lib/ziti-controller
   sudo tar xzf restore.tar.gz -C /var/lib/ziti-controller --exclude 'etc/*'
   sudo tar xzf restore.tar.gz -C / etc
   sudo chown -R ziti-controller:ziti-controller /var/lib/ziti-controller
   shred -u restore.tar.gz
   ```

4. Reset the raft index in the snapshot. **Don't skip this.** The snapshot remembers how far the old
   cluster's log had got, and the new cluster's log starts again from 1. Until it catches up, the
   controller reports every change as successful and silently drops it.

   ```bash
   sudo python3 openziti-reset-raft-index.py /var/lib/ziti-controller/ctrl.db
   ```

5. Start the controller and load the snapshot. The controller exits about five seconds after the
   restore, and systemd starts it again:

   ```bash
   sudo systemctl daemon-reload
   sudo systemctl enable --now ziti-controller && sleep 5
   sudo ziti agent cluster restore-from-db --timeout 60s --pid "$(systemctl show -p MainPID --value ziti-controller)" /var/lib/ziti-controller/ctrl.db
   sleep 20; systemctl is-active ziti-controller
   sudo systemctl enable --now ziti-controller-cert-renewal.timer
   ```

6. Check it. Log in as the default admin (`OpenZiti-Admin-Username` and `OpenZiti-Admin-Password`
   in Key Vault), then check that a change survives a restart, which is what step 4 is for:

   ```bash
   sudo ziti edge login localhost:1280 --ca /var/lib/ziti-controller/pki/root/certs/root.cert -u <admin-username>
   for t in identities edge-routers services service-policies; do echo "$t $(sudo ziti edge list $t 'limit none' -j | jq '.data | length')"; done
   sudo ziti edge create identity restore-check --jwt-output-file /root/restore-check.jwt
   sudo systemctl restart ziti-controller && sleep 10
   sudo ziti edge list identities 'name="restore-check"'
   sudo ziti edge enroll --jwt /root/restore-check.jwt --out /root/restore-check.json
   sudo ziti edge delete identity restore-check
   sudo rm -f /root/restore-check.* /var/lib/ziti-controller/ctrl.db /var/lib/ziti-controller/ctrl.db.orig
   ```

   The counts should match the live controller (in a drill, run the same loop on vps01).
   `restore-check` must still be listed after the restart, and enrolling it shows the restored CA
   can still issue certificates.

#### Restore drill on a throwaway VM

This doesn't need another VPS, or any downtime. The live controller keeps running, and nothing
connects to the copy, because routers and clients look up `ziti.heimelska.co.uk` in DNS and that
still points at vps01. Two rules keep it that way: **don't change DNS**, and **don't add the VM to
the inventory or run the pipeline against it**.

Use a VM rather than an LXC container: it behaves like the VPS (systemd, its own kernel).

1. Run `sudo /usr/local/bin/openziti-backup.sh` on vps01 for a fresh backup, and note the time. The
   pipeline must have deployed the version of that script that includes `etc/systemd/system/`.
2. In Proxmox, create a VM on one of the tiny nodes from the same Ubuntu release as vps01
   (`lsb_release -r`): 2 cores, 2 GB RAM, 10 GB disk, on the 10.151.14.0/24 network. Create it by
   hand, so it never enters Terraform or the inventory.
3. On the VM, make the controller's names point at the VM itself, before anything else:

   ```bash
   echo "127.0.0.1 ziti.heimelska.co.uk join.ziti.heimelska.co.uk console.ziti.heimelska.co.uk" | sudo tee -a /etc/hosts
   getent hosts ziti.heimelska.co.uk   # must print 127.0.0.1
   ```

4. Follow steps 1 to 6 above. All routers show as offline in `sudo ziti edge list edge-routers`.
   That's expected, and shows the copy is isolated.
5. Check that a home router would trust the restored controller. This only opens a TLS connection
   from `nebula` to the VM, and doesn't touch the running router:

   ```bash
   CA=$(sudo awk '/^ *ca:/{gsub(/"/,"",$2); print $2}' /var/lib/ziti-router/config.yml)
   sudo openssl s_client -connect <vm-ip>:1280 -servername ziti.heimelska.co.uk -verify_hostname ziti.heimelska.co.uk -verify_return_error -CAfile "$CA" </dev/null 2>&1 | grep Verif
   ```

   It should print `Verification: OK`.
6. Note how long it took, then **destroy the VM and its disk**. It holds the live network's CA
   private keys and a working admin login.

The drill doesn't cover the DNS change, the OVH firewall or the VPS router's re-enrollment, which
only happen in a real recovery.

#### Replacing a lost VPS

Until this is finished, nothing at home is reachable over Ziti, for you or for the pipeline.

1. Order the VPS with the same Ubuntu release. Give the pipeline's SSH key access as `ubuntu`, and
   add the [OVH edge firewall](#ovh-edge-firewall) rules.
2. Make the controller's name point at the new VPS itself for now. DNS still has the lost one, and
   step 6's enrollment connects to that name:

   ```bash
   echo "127.0.0.1 ziti.heimelska.co.uk # restore" | sudo tee -a /etc/hosts
   ```

   Then follow steps 1 to 6 above, and remove the line again:

   ```bash
   sudo sed -i '/# restore$/d' /etc/hosts
   ```
3. Point `ziti`, `join.ziti` and `vps01` (`.heimelska.co.uk`) at the new VPS **by hand in
   Cloudflare**. The pipeline can't do it: `prod_dns` needs the overlay to reach AdGuard. `nebula`
   and `openziti` reconnect on their own once DNS has updated.
4. In a PR, replace the old OVH hostname in `prod.tfvars` (three records) and `infra-pipeline.yaml`
   (`ovh-firewall-rule.sh`, twice).
5. Remove `/etc/apt/sources.list.d/openziti-restore.list` and run the pipeline. It hardens the VPS,
   skips the controller bootstrap because `config.yml` exists, re-enrolls the VPS's router, and
   sets up the certificates' renewal and the nightly backup again. Terraform reapplies the services
   and policies.

## Teardown

Evaluation only. Everything can be rebuilt from scratch:

```bash
# VPS
sudo systemctl disable --now ziti-router ziti-controller ziti-controller-cert-renewal.timer
sudo crontab -l | grep -v openziti-backup | sudo crontab -   # nightly backup job
sudo rm -f /usr/local/bin/openziti-backup.sh
sudo certbot delete --cert-name join.ziti.heimelska.co.uk   # public join URL cert
sudo certbot delete --cert-name console.ziti.heimelska.co.uk   # admin console cert
sudo rm -f /usr/local/bin/openziti-public-cert-deploy.sh /usr/local/bin/openziti-console-cert-deploy.sh /etc/letsencrypt/cloudflare-openziti.ini
sudo rm -rf /etc/systemd/system/ziti-controller.service.d /etc/systemd/system/ziti-controller-cert-renewal.service.d
sudo apt-mark unhold openziti-controller openziti-router openziti-console openziti   # held by the role; purge refuses held packages
sudo apt purge -y openziti-controller openziti-router openziti-console openziti
sudo rm -rf /var/lib/ziti-controller /var/lib/ziti-router /opt/openziti /root/.config/ziti

# nebula
sudo systemctl disable --now ziti-router
sudo apt-mark unhold openziti-router openziti
sudo apt purge -y openziti-router openziti && sudo rm -rf /var/lib/ziti-router
```

For the VM, remove `virtual_machines.openziti` from `prod.tfvars`. Then drop the hosts
from the `openziti_*` inventory groups, the DNS entries (`ziti.heimelska.co.uk` and
`join.ziti.heimelska.co.uk` in `cloudflare_records`, `openziti.heimelska.co.uk` in `dns.yaml`), the Ziti ports in
`ansible/group_vars/cloud.yaml`, and the OVH firewall rules.

## Next phases

- **Cutover** ([#1611](https://github.com/bancey/lab-ops/issues/1611)). Done: the services, the
  pipeline's [access](#pipeline-access), `hass.heimelska.co.uk` as a Ziti service, and a restore
  [drill](#restore-drill-on-a-throwaway-vm). Left, in order:
  1. Check the Android Home Assistant app's background location updates through Ziti Mobile Edge.
     The app itself and its notifications work.
  2. Remove the `twingate` component and stage, the `twingate:` blocks in `dns.yaml`, the
     connectors (network stack, `rpi-ha.yaml`), the k8s release, the pipeline's `tunnel`
     parameter and the `Twingate-*` secrets. Remove the public `hass.heimelska.co.uk` record and
     close the home router's 443 port-forward, so Home Assistant is only reachable over Ziti.
- The group attribute sync is a workaround for attributes only being set at enrollment.
  Drop it, along with `ziti-sync-pipeline.yaml`, if OpenZiti gains a way to refresh claims
  on authentication. Until then, consider shortening the 15-minute revocation delay if it
  matters, for example by also triggering the pipeline from an Entra audit event.
- Drop the `edge-management` and `fabric` API bindings from the public `client-management`
  listener, so administration is only reachable through the console service. Port `:1280`
  itself stays public: clients need `edge-client` and `edge-oidc` on it, and routers use it for
  the control plane. That needs the pipeline (Terraform provider, group sync) to reach the
  management API over Ziti first, for example with a `ziti-edge-tunnel` step on the agent, which
  is the same work as the cutover above.
- Move the signer and auth policy into Terraform once the provider supports enrollment
  fields. Consider a dedicated mTLS admin identity for the provider instead of the admin
  password. Identity enrollment tokens would be stored in Terraform state, so keep
  Terraform off identities.
