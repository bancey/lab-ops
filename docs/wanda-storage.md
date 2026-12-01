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

It takes two PRs, so everything the cluster ends up with comes from Flux. The script only
copies data between PVCs that Flux created.

| Step | What | Downtime |
|---|---|---|
| 1. First PR: storage | Adds the `unas-nfs-csi` storage class (share `Wanda_K8S`) and the new config PVCs. Apps untouched. | None |
| 2. `prepare` | For each app: suspend HelmRelease, scale to 0, copy old config → new PVC and verify it | Starts |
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
   - copies the old config into the new PVC with a Job (the old PVC is mounted read-only), then checks
     every path and file size matches;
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
so this deletes only the Kubernetes objects. The data stays in `/mnt/wanda-data/config` on the pool as a
backup until you remove it.

The Jellyfin cache isn't copied, since it's regenerable, and the second PR drops the qBittorrent config PV
(the app is disabled). Its data is still in `/mnt/wanda-data/config/qbittorrent`.

## Media pool on the wanda host (phase 2)

Not done yet. The plan: import the TrueNAS pool directly on the wanda host and serve it over NFS
from there. Then retire the TrueNAS VM, which frees its 40G of RAM.
