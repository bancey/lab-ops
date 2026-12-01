# Wanda storage

Wanda's k3s cluster keeps no state on its VMs. Everything is on NFS, in two places:

| What | Where | How it's attached |
|---|---|---|
| App config (Sonarr, Radarr, Prowlarr, SABnzbd, Plex, Jellyfin config + cache, Seerr) | UNAS Pro 8 (`storage.heimelska.co.uk`), share `/var/nfs/shared/Wanda_K8S`, one folder per PVC (`<namespace>/<pvc>`) | `unas-nfs-csi` storage class, PVCs in `kubernetes/apps/wanda/unas-config-pvcs.yaml` |
| Media (Plex/Jellyfin libraries, Sonarr/Radarr data, SABnzbd downloads) | The 4 × 8TB ZFS pool on the wanda host, kept separate from the UNAS on purpose | Static `*-pv.yaml` / `*-pvc.yaml` in `kubernetes/apps/wanda` |

Both exports squash every client to a single owner (TrueNAS: config 3001, media 3002; UNAS: 977:988),
so apps can write whatever uid they run as.

## Moving app config from TrueNAS to the UNAS (phase 1)

Done once, December 2026. Kept here for the record and in case it needs re-running.

### Before you start

1. On the UNAS, create the **`Wanda_K8S`** share with NFS access for the k3s nodes (`10.151.15.0/24`),
   using the same NFS settings as `Tiny_K8S`. If its export path isn't `/var/nfs/shared/Wanda_K8S`,
   update both the patch in `kubernetes/flux/clusters/wanda/app-dependencies.yaml` and `UNAS_SHARE`
   in `scripts/migrate-wanda-config-to-unas.sh`.
2. Have kubectl access to wanda as `lab-admins` (`docs/kubectl-access.md`), plus `jq`.
3. Expect downtime for each app from the moment its copy starts until `finish`. Plex's config is the
   largest and takes longest.

### Steps

1. **Prepare.** Run this with the PR still unmerged:

   ```bash
   ./scripts/migrate-wanda-config-to-unas.sh prepare
   ```

   - Creates the `unas-nfs-csi` storage class and the new PVCs, and waits for all of them to bind.
     If the UNAS share is wrong, it stops here, before anything goes down.
   - Then, app by app: suspends the HelmRelease, scales the app to 0, and rsyncs the old config into
     the new PVC with a Job (the old PVC is mounted read-only).
   - To do one app at a time, list them: `prepare sonarr radarr`.

2. **Merge the PR** and wait for Flux to apply it (`flux get kustomizations cluster-apps`, or watch
   the Discord channel). The apps stay down, because their HelmReleases are still suspended.

3. **Finish.** This resumes each HelmRelease, scales the app back up and checks that it's running on
   the new claim:

   ```bash
   ./scripts/migrate-wanda-config-to-unas.sh finish
   ```

4. Check each app's UI: history, indexers, libraries and watched state should all be there.

**Backing out before the merge:** `./scripts/migrate-wanda-config-to-unas.sh abort` resumes the apps
on their TrueNAS config, which the script only ever reads.

**After the merge:** Flux prunes the old static config PVs and PVCs. Their reclaim policy is `Retain`,
so this deletes only the Kubernetes objects. The data stays in `/mnt/wanda-data/config` on the pool as
a backup until you remove it.

The Jellyfin cache isn't copied, since it's regenerable, and the qBittorrent config PV was dropped
(the app is disabled). Its data is still in `/mnt/wanda-data/config/qbittorrent`.

## Media pool on the wanda host (phase 2)

Not done yet. The plan: import the TrueNAS pool directly on the wanda host and serve it over NFS
from there. Then retire the TrueNAS VM, which frees its 40G of RAM.
