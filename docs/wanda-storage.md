# Wanda storage

Wanda's k3s cluster keeps no state on its VMs. Everything is on NFS, in two places:

| What | Where | How it's attached |
|---|---|---|
| App config (Sonarr, Radarr, Prowlarr, SABnzbd, Plex, Jellyfin config + cache, Seerr) | UNAS Pro 8 (`storage.heimelska.co.uk`), share `/Wanda_K8S`, one folder per PVC (`<namespace>/<pvc>`); see [unas-storage.md](unas-storage.md) | `unas-nfs-csi` storage class, PVCs in `kubernetes/apps/wanda/unas-config-pvcs.yaml` |
| Media (Plex/Jellyfin libraries, Sonarr/Radarr data, SABnzbd downloads) | The 4 × 8TB ZFS pool `wanda-data`, kept separate from the UNAS on purpose. Served over NFS as `10.151.14.15:/mnt/wanda-data/media/{public,private}` | Static `*-pv.yaml` / `*-pvc.yaml` in `kubernetes/apps/wanda` |

Every export squashes all clients to a single owner, so apps can write whatever uid they run as:
`media/public` → 3002, `media/private` → 3000, UNAS → 977:988.

## Moving app config from TrueNAS to the UNAS (phase 1)

Done once, December 2026. Kept here for the record and in case it needs re-running.

It takes two PRs, so everything the cluster ends up with comes from Flux. The script only
copies data between PVCs that Flux created.

| Step | What | Downtime |
|---|---|---|
| 1. First PR: storage | Adds the `unas-nfs-csi` storage class (share `Wanda_K8S`) and the new config PVCs. Apps untouched. | None |
| 2. `prepare` | For each app: suspend HelmRelease, scale to 0, rsync old config → new PVC | Starts |
| 3. Second PR: switch | Points each app at its new PVC and removes the old static TrueNAS config PVs/PVCs | Ongoing |
| 4. `finish` | Resumes each HelmRelease and checks the app is on its new claim | Ends |

### Before you start

1. On the UNAS, create the **`Wanda_K8S`** share with NFS access for the k3s nodes (`10.151.15.0/24`),
   using the same NFS settings as `Tiny_K8S`. If its export path isn't `/var/nfs/shared/Wanda_K8S`,
   update the patch in `kubernetes/flux/clusters/wanda/app-dependencies.yaml`.
2. Have kubectl access to wanda as `lab-admins` (`docs/kubectl-access.md`), plus `jq`.

### Steps

1. **Merge the first PR** (storage class + PVCs). Once Flux has applied it, every new PVC should be
   `Bound`. If one isn't, the UNAS share is missing or doesn't allow the nodes, and nothing else has changed:

   ```bash
   kubectl --context wanda get pvc -A | grep unas-nfs-csi
   ```

2. **Prepare.** It checks that every new PVC is Flux-managed and `Bound` before taking anything down. Then,
   app by app:
   - suspends the HelmRelease and waits for any reconciliation already in flight to finish;
   - scales the app to 0 and confirms its pods are gone;
   - rsyncs the old config into the new PVC with a Job (the old PVC is mounted read-only);
   - confirms the app stayed down during the copy, then marks the new PVC as copied.

   ```bash
   ./scripts/migrate-wanda-config-to-unas.sh prepare
   ```

   You can do it in batches (`prepare sonarr radarr`, later `prepare plex`), but **every app must be copied
   before step 3**. The second PR switches all of them at once, and any app not copied yet would start on an
   empty config. Check with:

   ```bash
   ./scripts/migrate-wanda-config-to-unas.sh status
   ```

3. **Merge the second PR** (switch claims) only when `status` reports every app copied, then let Flux
   apply it. The apps stay down, because their HelmRelease is still suspended.

4. **Finish.** It checks each HelmRelease now references the new claim, then resumes it, scales the app
   back up and confirms the pod is on the new PVC:

   ```bash
   ./scripts/migrate-wanda-config-to-unas.sh finish
   ```

5. Check each app's UI: history, indexers, libraries and watched state should all be there.

**Backing out before the second PR:** `./scripts/migrate-wanda-config-to-unas.sh abort` resumes the apps
on their TrueNAS config, which the script only ever reads. The new PVCs stay, and a later `prepare`
overwrites their contents.

**After the second PR:** Flux prunes the old static config PVs and PVCs. Their reclaim policy is `Retain`,
so this deletes only the Kubernetes objects. The data stays in the `wanda-data/config` dataset as a
backup until you remove it.

The Jellyfin cache isn't copied, since it's regenerable, and the second PR drops the qBittorrent config PV
(the app is disabled). Its data is still in `/mnt/wanda-data/config/qbittorrent`.

## Media pool on the wanda host (phase 2)

The pool used to live inside the TrueNAS VM (VM 100), with its four disks passed through. That VM
needed 24–40G of RAM just to serve two NFS shares, and when the host ran short the kernel killed it.
Now the Proxmox host imports the pool itself and serves NFS. `ansible/wanda-storage.yaml` sets that
up, run by the pipeline's `housekeeping_ansible` stage.

What it does:

- **Keeps the old address and paths.** The host holds `10.151.14.15` (TrueNAS's IP) and mounts
  the pool at `/mnt/wanda-data`, so the Kubernetes PVs don't change. The address sits on a dummy
  interface, `nfs0`, owned by `wanda-nfs-address.service`, not on `vmbr0` in
  `/etc/network/interfaces`. Applying network changes in the Proxmox UI would otherwise remove it.
- **Exports only the media datasets**, to the k3s nodes (`10.151.15.0/24`), squashed like
  TrueNAS's `mapall` did. It checks each export path is a mounted ZFS dataset first, so a failed
  mount can't leave the apps writing to the host's root disk.
- **Caps the ZFS memory cache (ARC) at 8G.** Linux would otherwise let it grow to half the host's RAM.
- **Never imports the pool.** Until the pool is imported (the manual step below), the play only
  applies the ARC cap and skips the rest. So a pipeline run can't clash with TrueNAS for the
  address or the disks.

`ansible/housekeeping.yaml` alerts to Discord when a ZFS pool is degraded, reports errors or goes
over 80% full. Proxmox's `zfsutils-linux` package already scrubs every pool monthly (the second
Sunday), and `smartd` watches the disks. There are no snapshot tasks: TrueNAS didn't have any.

### Cutover

Downtime: the media apps (Sonarr, Radarr, SABnzbd, Plex, Jellyfin), for about 15 minutes.
Prowlarr and Seerr don't mount media.

**Before you start:**

1. Merge the PR that adds `ansible/wanda-storage.yaml`. Its pipeline run applies the ARC cap and
   reports that the pool isn't imported yet. That's expected.
2. In TrueNAS, destroy `wanda-data/example` if it's unused, since it's the only dataset with
   TrueNAS's `nfsv4` ACL type. If you want to keep it, set its ACL type to POSIX instead.
3. On the Proxmox host, keep a copy of the TrueNAS VM's config for rolling back:

   ```bash
   cp /etc/pve/qemu-server/100.conf /root/truenas-100.conf.bak
   ```

**1. Stop the media apps.** Suspend each HelmRelease so Flux doesn't scale it back up. Suspending
doesn't cancel a Helm upgrade that's already running, and one could put the replicas back after
you scale down. So wait for any in progress to finish, then scale each app to 0:

```bash
for app in acquisition/sonarr acquisition/radarr acquisition/sabnzbd plex/plex jellyfin/jellyfin; do
  flux --context wanda suspend helmrelease -n "${app%/*}" "${app#*/}"
  until [ "$(kubectl --context wanda -n "${app%/*}" get helmrelease "${app#*/}" \
      -o jsonpath='{.status.conditions[?(@.type=="Reconciling")].status}')" != True ]; do
    echo "waiting for $app to finish reconciling"; sleep 5
  done
done
kubectl --context wanda -n acquisition scale deployment sonarr-xarr radarr-xarr sabnzbd --replicas=0
kubectl --context wanda -n plex scale statefulset plex-plex-media-server --replicas=0
kubectl --context wanda -n jellyfin scale statefulset jellyfin --replicas=0
```

Wait until none of their pods are left:

```bash
kubectl --context wanda get pods -n acquisition; kubectl --context wanda get pods -n plex; kubectl --context wanda get pods -n jellyfin
```

**2. Shut TrueNAS down and take its disks away.** This stops it ever starting with the pool again
while the host has it, which would corrupt the pool. Detaching passed-through disks only edits the
VM config; nothing on the disks changes.

```bash
qm shutdown 100 --timeout 300 && qm set 100 --onboot 0 --delete scsi1,scsi2,scsi3,scsi4
```

**3. Import the pool on the host.** First list it. It should show `wanda-data` as `ONLINE`, noting
it was last used by another system. If it reports unsupported features, stop here and roll back.

```bash
zpool import
```

`-f` is needed because TrueNAS was the last system to import the pool. That's safe only because
step 2 detached the disks from VM 100. `-N` leaves the datasets unmounted until the mountpoint is
fixed: TrueNAS imported the pool under `/mnt`, so the pool's own mountpoint is `/wanda-data`.

```bash
zpool import -f -N wanda-data
```
```bash
zfs set mountpoint=/mnt/wanda-data wanda-data && zfs mount -a && zfs list -o name,mounted,mountpoint -r wanda-data
```

Don't run `zpool upgrade`. That would stop TrueNAS from importing the pool again if you need to roll back.

**4. Set up NFS.** Re-run the `housekeeping_ansible` stage of the latest `main` pipeline run. Then
check on the host:

```bash
ip -br address show nfs0; exportfs -v; systemctl is-active nfs-server
```

**5. Start the apps again:**

```bash
for app in acquisition/sonarr acquisition/radarr acquisition/sabnzbd plex/plex jellyfin/jellyfin; do
  flux --context wanda resume helmrelease -n "${app%/*}" "${app#*/}"
done
kubectl --context wanda -n acquisition scale deployment sonarr-xarr radarr-xarr sabnzbd --replicas=1
kubectl --context wanda -n plex scale statefulset plex-plex-media-server --replicas=1
kubectl --context wanda -n jellyfin scale statefulset jellyfin --replicas=1
```

If pods stay in `ContainerCreating` with mount errors, check a k3s node can reach the address
(`ping 10.151.14.15`). The router may still have TrueNAS's MAC address cached. The unit announces
the move, but clearing the router's ARP entry for `10.151.14.15` fixes it immediately.

**6. Check** that Plex and Jellyfin play something from each library, including private, and that
Sonarr/Radarr can see their root folders. Then send a small download through SABnzbd, which
checks writes work.

### Rolling back

While VM 100 still exists, going back to TrueNAS takes a few minutes. Stop the media apps (step 1)
first, then on the host:

```bash
systemctl disable --now nfs-server wanda-nfs-address
```
```bash
zfs inherit mountpoint wanda-data && zpool export wanda-data
```
```bash
cp /root/truenas-100.conf.bak /etc/pve/qemu-server/100.conf && qm start 100
```

Then start the apps (step 5). With the pool exported, later pipeline runs skip the NFS setup again.

### Retiring TrueNAS

Once the apps have run happily for a week or two:

1. Delete VM 100. Its data disks were detached in step 2, so this only removes its 20G boot disk
   from `local-lvm`:

   ```bash
   cfg="$(qm config 100)" && { grep -qE '^(scsi|sata|ide|virtio)[0-9]+: /dev/' <<<"$cfg"; [ $? -eq 1 ]; } && qm destroy 100
   ```

   It only deletes the VM if it could read the config and found no disk passed through from a
   `/dev/` path. The data disks were `scsi1`–`scsi4` on `/dev/disk/by-id/ata-ST8000NM0045-…`.
   `grep` exits 1 only when nothing matches. An error exits 2, which also stops the delete. If
   nothing happens, run `qm config 100` and detach the disks first (step 2).
2. Give its RAM back to the k3s VMs if they need it, and remove VM 100 from any OOM protection list.
3. Optionally free space on the pool: `wanda-data/.system` (TrueNAS's own data), and
   `wanda-data/config` / `wanda-data/nfs-nobody` (the pre-UNAS app config, kept as a backup).
   Destroy them with `zfs destroy -r`.
4. Optionally run `zpool upgrade wanda-data` to turn on newer ZFS features. After that TrueNAS
   can't import the pool.
