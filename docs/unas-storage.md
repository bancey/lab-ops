# UNAS app storage (tiny and wanda)

Both clusters keep app config on the UNAS Pro 8 (`storage.heimelska.co.uk`) through the
`unas-nfs-csi` storage class (`kubernetes/app-dependencies/config/nfs-storage-class.yaml`):

| Cluster | Share | Set by |
|---|---|---|
| tiny | `/Tiny_K8S` | the class itself |
| wanda | `/Wanda_K8S` | patch in `kubernetes/flux/clusters/wanda/app-dependencies.yaml` |

Each PVC gets its own folder, `<share>/<namespace>/<pvc>`. The class mounts over NFSv4.1, which
needs UniFi Drive 4.6.4 or later with NFSv4.1 enabled as the maximum version. The share paths
above are the v4.1 export paths. Under NFSv3 the same folders were `/var/nfs/shared/<Cluster>_K8S`.

## Things a PV keeps from the class

Kubernetes copies the class's mount options and share into each PV when it's provisioned. Changing
the class later only affects new PVs.

- **Mount options** (e.g. the NFS version) are mutable on a PV.
  `scripts/set-unas-pv-mount-options.sh <ctx> [--apply]` copies the class's options onto existing
  PVs. Pods pick them up when they're recreated.
- **Share path** (`spec.csi.volumeAttributes.share`, `spec.csi.volumeHandle`) is immutable.
  Moving existing volumes means recreating their PVCs, as below.
- The class's own `parameters` are immutable too. The class carries
  `kustomize.toolkit.fluxcd.io/force: enabled`, so Flux deletes and recreates it when they change.
  Deleting a class doesn't affect existing PVs or PVCs.

## Moving PVCs to a new share path

A PVC recreated with the same namespace and name is provisioned into the same
`<namespace>/<pvc>` folder, and csi-driver-nfs reuses a folder that already exists. The class's
reclaim policy is `Retain`, so deleting a PVC leaves its PV `Released` and the data untouched.

1. Change the share in Git, let Flux apply it, and check the class has the new path. Otherwise the
   recreated PVCs land on the old path again:

   ```bash
   kubectl --context <ctx> get storageclass unas-nfs-csi -o jsonpath='{.parameters.share}'
   ```

2. For each app, scale its workload to 0. A PVC still used by a pod stays `Terminating`.
3. Delete its PVCs: `kubectl --context <ctx> -n <ns> delete pvc <pvc>`.
4. Get them recreated. What does this depends on what created the PVC:
   - Plain manifests in a Flux Kustomization (e.g. wanda's
     `kubernetes/apps/wanda/unas-config-pvcs.yaml`):
     `flux --context <ctx> reconcile kustomization <name> --with-source`.
   - A Helm chart (most of tiny's apps): helm-controller doesn't put back a deleted object on a
     normal reconcile, so force an upgrade:
     `flux --context <ctx> reconcile helmrelease <name> -n <ns> --force`.
   - StatefulSet `volumeClaimTemplates`: the StatefulSet recreates them when its pod starts, so
     scaling up is enough.
5. Scale the workload back up and check it sees its existing data. That confirms the new path is
   the same folder. Do one low-risk app first.
6. Delete the old `Released` PVs. With `Retain` this only removes the Kubernetes object, not the
   data:

   ```bash
   kubectl --context <ctx> get pv | grep unas-nfs-csi | grep Released
   kubectl --context <ctx> delete pv <pv>
   ```
