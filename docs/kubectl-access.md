# kubectl access to the lab clusters

One shared kubeconfig, [`kubernetes/kubeconfig.yaml`](../kubernetes/kubeconfig.yaml), covers every
cluster (`tiny`, `wanda`). It contains **no credentials**. kubectl signs in through Microsoft
Entra ID with [kubelogin](https://github.com/int128/kubelogin) (`kubectl oidc-login`), which opens
a browser and caches the token on that device. So the file can live in this public repo and every
device can use the same copy.

- **Who gets what:** `lab-admins` → `cluster-admin`, `lab-users` → read-only `view`
  (`ansible/templates/cluster-admins.yaml`). Change access by editing group membership in
  `terraform/environments/prod/entra.yaml`, not the kubeconfig.
- **What lives on a device:** the kubeconfig itself has no secrets, and no shared client secret is handed
  out. Once someone signs in, kubelogin does cache *their own* ID and refresh tokens on that device
  (`~/.kube/cache/oidc-login`). Treat that cache like any other login session.
- **Revoking access:** remove the person from the group. The API server reads groups from each ID token,
  so the cached one keeps working until it expires (about an hour). After that, a refresh issues a token
  without the group. To cut them off immediately, also revoke their Entra sessions (Entra admin center →
  user → *Revoke sessions*), which invalidates refresh tokens.
- **Retiring a device:** run `kubectl oidc-login clean` on it to delete its cached tokens. Group
  changes don't remove them.
- **Network:** the API servers are only reachable inside the lab, so connect Twingate/OpenZiti first.
- **App registration:** `lab-kubernetes`. kubelogin is a *public client* using auth code + PKCE on
  `http://localhost:8000` (or `:18000` if that port is busy), so no client secret is involved.

## Set up a laptop or desktop

1. Install kubelogin. Every option below installs it as `kubectl-oidc_login`, the name kubectl expects:

   | Platform | Command |
   |---|---|
   | macOS / Linux (Homebrew) | `brew install kubelogin` |
   | Any, with krew | `kubectl krew install oidc-login` |
   | Windows (Chocolatey) | `choco install kubelogin` |

2. Get the file, either from a checkout of this repo (`git pull` keeps it current) or straight from GitHub:

   ```bash
   curl -fsSL --create-dirs -o ~/.kube/lab.yaml https://raw.githubusercontent.com/bancey/lab-ops/main/kubernetes/kubeconfig.yaml
   ```

3. Remove any old `tiny` / `wanda` entries from `~/.kube/config`, e.g. a copy of the k3s admin kubeconfig.
   When the same name appears in two files, the first file in `KUBECONFIG` wins, so an old entry
   would silently keep using the old credential.

4. Point `KUBECONFIG` at your own config **first**, then the shared file. kubectl writes context switches
   to the first file in the list *that exists*. If `~/.kube/config` doesn't exist yet, kubectl would write
   them into the shared file instead, so create a minimal one first (this leaves an existing file alone).

   macOS / Linux:

   ```bash
   [ -f ~/.kube/config ] || printf 'apiVersion: v1\nkind: Config\n' > ~/.kube/config
   ```

   Then add to `~/.bashrc` / `~/.zshrc`, and run it in your current shell too:

   ```bash
   export KUBECONFIG="$HOME/.kube/config:$HOME/.kube/lab.yaml"
   ```

   Windows (PowerShell; note the `;` separator):

   ```powershell
   if (-not (Test-Path "$HOME\.kube\config")) { Set-Content -Path "$HOME\.kube\config" -Value "apiVersion: v1`nkind: Config" }
   ```

   Persist `KUBECONFIG` for your user. That only affects new sessions, so set it for this one too:

   ```powershell
   [Environment]::SetEnvironmentVariable("KUBECONFIG", "$HOME\.kube\config;$HOME\.kube\lab.yaml", "User")
   $env:KUBECONFIG = "$HOME\.kube\config;$HOME\.kube\lab.yaml"
   ```

   If you use the repo checkout instead of `~/.kube/lab.yaml`, point at `<checkout>/kubernetes/kubeconfig.yaml`.

5. Use it. The first command opens a browser for Entra sign-in:

   ```bash
   kubectl config use-context wanda
   ```
   ```bash
   kubectl auth whoami
   ```

   `auth whoami` should show your email and the `entra:<group object id>` groups.

Tokens are cached in `~/.kube/cache/oidc-login`. To keep them in the OS keyring instead, add
`--token-cache-storage=keyring` to the `oidc-login` args in your own copy of the file. The shared
file leaves it out because some Linux systems have no keyring.

## Phone

kubelogin needs a local browser callback, which phones can't provide. Use Headlamp instead. It's
deployed on both clusters with the same Entra sign-in and the same group-based permissions:

- https://headlamp.tiny.heimelska.co.uk
- https://headlamp.wanda.heimelska.co.uk

## After a cluster rebuild

A rebuild creates a new cluster CA, so the CA certificate in the shared file no longer matches and kubectl
fails with `x509: certificate signed by unknown authority`. Regenerate the file and commit it:

```bash
./scripts/update-kubeconfig.sh
```

The script fetches each CA from k3s's unauthenticated `/cacerts` endpoint and prints its SHA-256
fingerprint. If in doubt, compare that against the control plane before committing:

```bash
sudo openssl x509 -noout -fingerprint -sha256 -in /var/lib/rancher/k3s/server/tls/server-ca.crt
```

To add a cluster, add it to `CLUSTERS` in the script.

## Troubleshooting

| Symptom | Fix |
|---|---|
| `AADSTS50011` redirect URI mismatch | kubelogin is using a port other than 8000/18000, e.g. because of a `--listen-address` override. Use the defaults. |
| `AADSTS700025` client is public, no secret allowed | An old kubeconfig that passes `--oidc-client-secret`. Switch to the shared file. |
| `Forbidden` after signing in | Check `kubectl auth whoami`: you need `lab-admins` (admin) or `lab-users` (read-only). Group changes reach your token at your next sign-in: run `kubectl oidc-login clean` and retry. |
| Stuck with a bad or old token | `kubectl oidc-login clean` |
| `x509: certificate signed by unknown authority` | The cluster was rebuilt. Pull the latest file, or regenerate it (see above). |
| Locked out of Entra entirely | Break-glass: the k3s admin kubeconfig at `/etc/rancher/k3s/k3s.yaml` on the control plane bypasses OIDC. Use it there, and don't copy it to other devices. |
