#!/usr/bin/env bash
# Point existing unas-nfs-csi PVs at the StorageClass's current share path.
#
# Each provisioned PV keeps its own copy of the share path (spec.csi.volumeAttributes.share and
# spec.csi.volumeHandle), and both are immutable. So when the UNAS export path changes (NFSv4.1
# serves /Tiny_K8S, not /var/nfs/shared/Tiny_K8S), the only way to move a PV is to recreate it.
# For each PV whose share differs from the class's, this:
#
#   1. checks it's Retain and that no pod uses its PVC (scale the workload to 0 first),
#   2. saves the PV as JSON in the backup directory,
#   3. deletes the PV (clearing its pv-protection finalizer). Retain means the data isn't touched.
#      The PVC goes Lost,
#   4. recreates the PV under the same name with the new share, still bound to the same PVC
#      (same claimRef UID), and waits for the PVC to be Bound again.
#
# The PVC, its name and the data folder (<share>/<namespace>/<pvc>) don't change, so the workload
# just needs scaling back up afterwards.
#
#   rehome-unas-pvs.sh <context> [--apply] [pv ...]
#
# Dry run without --apply. Name PVs to limit it to them: do one low-risk app first and check it
# mounts and sees its data. Run it after Flux has applied the new share on the class.
#
# To undo one: kubectl --context <ctx> delete pv <pv>, clear its finalizers, then
# kubectl --context <ctx> create -f <backup>/<pv>.json (the original path).
#
# Needs: kubectl, jq. Env: BACKUP_DIR (default ./pv-backups/<context>-<timestamp>),
# BIND_TIMEOUT seconds (default 60).
set -euo pipefail

STORAGE_CLASS="unas-nfs-csi"

usage() {
  echo "usage: $0 <context> [--apply] [pv ...]" >&2
  exit 2
}

[[ $# -ge 1 ]] || usage
CONTEXT="$1"
shift
APPLY=false
ONLY=()
for arg in "$@"; do
  case "$arg" in
    --apply) APPLY=true ;;
    -*) usage ;;
    *) ONLY+=("$arg") ;;
  esac
done
BACKUP_DIR="${BACKUP_DIR:-./pv-backups/${CONTEXT}-$(date +%Y%m%d-%H%M%S)}"
BIND_TIMEOUT="${BIND_TIMEOUT:-60}"

kc() { kubectl --context "$CONTEXT" "$@"; }

new_share="$(kc get storageclass "$STORAGE_CLASS" -o jsonpath='{.parameters.share}')"
[[ -n "$new_share" ]] || { echo "StorageClass $STORAGE_CLASS on $CONTEXT has no share parameter." >&2; exit 1; }

# Each assigned first so set -e stops on a failed query.
pvs_json="$(kc get pv -o json)"
pods_json="$(kc get pods -A -o json)"
only_json="$(printf '%s\n' "${ONLY[@]+"${ONLY[@]}"}" | jq -R . | jq -sc 'map(select(. != ""))')"

# PVs of the class on another share (optionally just the named ones).
targets_json="$(jq -c --arg sc "$STORAGE_CLASS" --arg share "$new_share" --argjson only "$only_json" '
  [.items[]
   | select(.spec.storageClassName == $sc)
   | select(.spec.csi.volumeAttributes.share != $share)
   | select(($only | length) == 0 or (.metadata.name as $n | $only | index($n)))]' <<<"$pvs_json")"

if [[ ${#ONLY[@]} -gt 0 ]]; then
  for pv in "${ONLY[@]}"; do
    jq -e --arg n "$pv" 'any(.[]; .metadata.name == $n)' <<<"$targets_json" >/dev/null \
      || echo "skip $pv: not a $STORAGE_CLASS PV on another share (already moved, or wrong name)."
  done
fi

count="$(jq length <<<"$targets_json")"
if [[ "$count" -eq 0 ]]; then
  echo "No $STORAGE_CLASS PVs on $CONTEXT to move to share $new_share."
  exit 0
fi

echo "Moving $count PV(s) on $CONTEXT to share $new_share$($APPLY || echo ' (dry run)'):"
$APPLY && mkdir -p "$BACKUP_DIR"

moved=0
blocked=0
for i in $(seq 0 $((count - 1))); do
  pv_json="$(jq -c ".[$i]" <<<"$targets_json")"
  pv="$(jq -r '.metadata.name' <<<"$pv_json")"
  old_share="$(jq -r '.spec.csi.volumeAttributes.share // ""' <<<"$pv_json")"
  ns="$(jq -r '.spec.claimRef.namespace // ""' <<<"$pv_json")"
  pvc="$(jq -r '.spec.claimRef.name // ""' <<<"$pv_json")"
  policy="$(jq -r '.spec.persistentVolumeReclaimPolicy' <<<"$pv_json")"

  echo
  echo "$pv  ($ns/$pvc)  $old_share -> $new_share"

  # Recreating a PV that would be deleted with its data, or isn't bound to a claim, is not this
  # script's job.
  if [[ -z "$old_share" ]]; then
    echo "  skip: no volumeAttributes.share to rewrite."; blocked=$((blocked + 1)); continue
  fi
  if [[ "$policy" != "Retain" ]]; then
    echo "  skip: reclaim policy is $policy, not Retain. Deleting it could delete the data."
    blocked=$((blocked + 1)); continue
  fi
  if [[ -z "$ns" || -z "$pvc" ]]; then
    echo "  skip: not bound to a PVC."; blocked=$((blocked + 1)); continue
  fi

  users="$(jq -r --arg ns "$ns" --arg pvc "$pvc" '
    .items[]
    | select(.metadata.namespace == $ns)
    | select(.status.phase != "Succeeded" and .status.phase != "Failed")
    | select(any(.spec.volumes[]?; .persistentVolumeClaim.claimName == $pvc))
    | "    \(.metadata.name) (\(.status.phase); \(.metadata.ownerReferences[0].kind // "no owner") \(.metadata.ownerReferences[0].name // ""))"' \
    <<<"$pods_json")"
  if [[ -n "$users" ]]; then
    echo "  skip: still used by these pods. Scale the workload to 0 and re-run:"
    echo "$users"
    blocked=$((blocked + 1)); continue
  fi

  # Same PV, new share. Keep claimRef's UID so it binds back to the same PVC; drop what the API
  # server sets. csi-driver-nfs builds volumeHandle as server#share#subdir#... with the slashes
  # trimmed off each part, so match the share element with and without them.
  new_pv="$(jq -c --arg old "$old_share" --arg new "$new_share" '
    def trim: ltrimstr("/") | rtrimstr("/");
    del(.status, .metadata.uid, .metadata.resourceVersion, .metadata.creationTimestamp,
        .metadata.managedFields, .metadata.generation, .metadata.deletionTimestamp,
        .metadata.deletionGracePeriodSeconds, .spec.claimRef.resourceVersion)
    | .metadata.finalizers = []
    | .spec.csi.volumeAttributes.share = $new
    | .spec.csi.volumeHandle |= (split("#")
        | map(if . == $old then $new elif . == ($old | trim) then ($new | trim) else . end)
        | join("#"))' \
    <<<"$pv_json")"
  if [[ "$(jq -r '.spec.csi.volumeHandle' <<<"$new_pv")" == "$(jq -r '.spec.csi.volumeHandle' <<<"$pv_json")" ]]; then
    echo "  skip: the old share isn't in volumeHandle, so it can't be rewritten safely."
    blocked=$((blocked + 1)); continue
  fi
  echo "  volumeHandle: $(jq -r '.spec.csi.volumeHandle' <<<"$pv_json")"
  echo "             -> $(jq -r '.spec.csi.volumeHandle' <<<"$new_pv")"

  if ! $APPLY; then
    moved=$((moved + 1)); continue
  fi

  backup="$BACKUP_DIR/$pv.json"
  printf '%s\n' "$pv_json" >"$backup"
  echo "  saved $backup"

  kc delete pv "$pv" --wait=false >/dev/null
  kc patch pv "$pv" --type merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
  kc wait --for=delete "pv/$pv" --timeout=60s >/dev/null
  kc create -f - <<<"$new_pv" >/dev/null
  echo "  recreated $pv"

  # Check the PV too: right after the delete, the PVC can still show its old Bound status.
  phase=""
  for _ in $(seq 1 "$BIND_TIMEOUT"); do
    phase="$(kc get pvc -n "$ns" "$pvc" -o jsonpath='{.status.phase}')/$(kc get pv "$pv" -o jsonpath='{.status.phase}')"
    [[ "$phase" == "Bound/Bound" ]] && break
    sleep 1
  done
  if [[ "$phase" != "Bound/Bound" ]]; then
    echo "  PVC/PV $ns/$pvc is $phase after ${BIND_TIMEOUT}s, not Bound/Bound. Stopping. Check it before going on:" >&2
    echo "    kubectl --context $CONTEXT describe pvc -n $ns $pvc" >&2
    exit 1
  fi
  echo "  $ns/$pvc Bound"
  moved=$((moved + 1))
done

echo
if $APPLY; then
  echo "Moved $moved PV(s), skipped $blocked. Backups in $BACKUP_DIR."
  [[ $moved -gt 0 ]] && echo "Scale the workloads back up and check each one mounts and sees its data."
else
  echo "Dry run: would move $moved PV(s), $blocked skipped. Re-run with --apply."
fi
[[ $blocked -eq 0 ]]
