# Rebuilding a k3s cluster and storage housekeeping

## Rebuilding a cluster's VMs

Every VM in a k3s cluster can be destroyed and recreated from scratch by changing
that cluster's `rebuild_trigger` in `terraform/environments/prod/prod.tfvars`:

```hcl
kubernetes_virtual_machines = {
  wanda = {
    ...
    rebuild_trigger = "30_11_2026_disk_full" # any new value rebuilds every wanda VM
  }
}
```

Merging that to `main` runs the `<cluster>_virtual_machines` pipeline stage, which:

1. Destroys and recreates every master and worker VM for the cluster (fresh cloud image, fresh disk).
2. Re-runs `ansible/k3s.yaml` against the new VMs, since `terraform_data.k8s_ansible` is replaced
   whenever the VMs are: OS prep, k3s install, Cilium, then Flux bootstrap (`gotk-components`,
   SOPS Age key, deploy key, `flux-cluster.yaml`).
3. Flux then reconciles everything under `kubernetes/flux/clusters/<cluster>`.
4. Afterwards, run `./scripts/update-kubeconfig.sh` and commit the result. The rebuild created a new
   cluster CA, and the shared kubeconfig needs it (see `docs/kubectl-access.md`).

The PR run shows the plan, so check it lists only the intended cluster's VMs as replaced.

Rules:

- **The first apply that adds the trigger to existing VMs does not rebuild them.** Terraform only
  creates the trigger resource then, and creating it doesn't count as a change, even with a value set.
  Only later changes do. For VMs created before this mechanism existed, either merge once to record the
  trigger and then change it, or destroy the VMs on the host first (`qm destroy <vmid> --purge`) so
  Terraform recreates them. Wanda's November 2026 rebuild used the second option, because the change
  also shrank the disks from 40G to 20G, and the provider can't shrink a disk in place.
- **Any change counts, including removing the value.** Going from a value back to unset also rebuilds,
  so once it's set, leave it until you want the next rebuild.
- Rebuilding is destructive for anything stored on the VM disks. Before using it, check the
  cluster keeps no state locally (all PVs on NFS, databases on the Ansible-managed clusters).
  Wanda qualifies: app config is on the UNAS and media on its ZFS pool, both over NFS (`docs/wanda-storage.md`), and it has no local storage class.
- The trigger lives in the `proxmox-vm` module (`terraform_data.rebuild` + `replace_triggered_by`),
  so non-k8s VMs can use it too by passing `rebuild_trigger`.
- If a VM is hung (e.g. paused on an I/O error because storage filled), stop it on the Proxmox host
  first (`qm stop <vmid> --skiplock`) so Terraform's destroy doesn't wait on a graceful shutdown.

### Static IPs on Ubuntu 26.04+ images (`cloud_init_network_config`)

On a first boot from Ubuntu 26.04 cloud images, the VM can come up on a DHCP address instead of its static IP.
The image's initramfs (dracut) brings the NIC up with DHCP as `ens18`. The network config Proxmox generates from
`ip_config` names the NIC `eth0`, and cloud-init's rename then fails (`[busy] Error renaming … from ens18 to eth0`).
The static config only matches `eth0`, so it never applies until a reboot, and Ansible can't reach the VM.

Set `cloud_init_network_config = true` on the cluster in `kubernetes_virtual_machines` (wanda has it). The
`proxmox-vm` module then supplies its own cloud-init network config: a static IP on the virtio NIC, matched by
driver and never renamed. It applies on the first boot whatever the NIC is called. DNS servers and search domains
come from the module's `dns_servers` / `dns_search_domains` defaults.

It only takes effect when a VM is created. The provider would replace the whole VM to change its network config,
so the module ignores later changes to it. Turning it on or off leaves existing VMs as they are until they're
rebuilt (`rebuild_trigger`). The module writes every VM's network snippet whether or not it's used, because
Proxmox needs a referenced snippet each time the VM starts: deleting it would leave the VM unable to boot.

## Storage housekeeping (`ansible/housekeeping.yaml`)

Runs on every pipeline run as the `housekeeping_ansible` stage.

**Proxmox hosts** (`proxmox_tiny`, `proxmox_wanda`) get two systemd timers running
`/usr/local/sbin/pve-housekeeping.sh`:

| Timer | When | What |
|---|---|---|
| `pve-housekeeping-trim.timer` | daily ~03:30 | `qm guest cmd <id> fstrim` for every running VM with the guest agent, `pct fstrim` for running CTs. Returns blocks the guests have freed to the LVM thin pool (VM disks use `discard=on`). |
| `pve-housekeeping-check.timer` | hourly | Posts to Discord (the Gatus webhook) when a thin pool's data or metadata use is ≥ 80%, when a thin pool has more space provisioned to guests than it actually has, or when a local filesystem is ≥ 85%. The same alert repeats at most every 12h. |

Run by hand: `pve-housekeeping.sh check` / `pve-housekeeping.sh trim`; logs with `journalctl -t pve-housekeeping`.

**k3s VMs** (`tiny_k3s_cluster`, `wanda_k3s_cluster`, one node at a time):

- Kubelet image garbage collection starts at 70% disk use and cleans down to 50%
  (`/etc/rancher/k3s/config.yaml.d/90-housekeeping.yaml`), instead of the 85%/80% defaults.
- journald capped at 1G.

### Sizing wanda

Wanda's `local-lvm` thin pool is ~130G and also holds the TrueNAS VM's (VMID 100, manually
managed, serves NFS on `10.151.14.15`) 20G boot disk. In November 2026 the pool was promised
220G (TrueNAS 20G + 5 × 40G k3s disks). It filled, the k3s VMs stopped, and TrueNAS was at risk.
The k3s disks are now 20G each (5 × 20G + 20G = 120G), so the pool can't be overcommitted.
Check the total against the pool size before adding nodes or growing `disk_size`.
The hourly check alerts if the pool becomes overcommitted again.

Why both: a thin-provisioned VM disk only grows on the host. Without a trim, blocks a guest
has deleted (old images, logs) stay allocated in the pool, so several 40G disks can fill a
pool smaller than their total long before any guest looks full.
