#!/usr/bin/env bash
# Copy the unas-nfs-csi StorageClass's mountOptions onto the PVs it already provisioned.
#
# Kubernetes copies a StorageClass's mountOptions into a PV only when it provisions it, so changing
# the class (e.g. nfsvers=3 -> 4.1) leaves every existing PV on the old options. This patches each
# PV of the class whose mountOptions differ, then lists the pods using them. A pod only picks the
# new options up when its volume is mounted again, i.e. when the pod is recreated.
#
#   set-unas-pv-mount-options.sh <context>           Dry run: show what would change.
#   set-unas-pv-mount-options.sh <context> --apply   Patch the PVs.
#
# Run it after Flux has applied the StorageClass change on that cluster. It refuses to run while
# the class still has the old options. Needs: kubectl, jq.
set -euo pipefail

STORAGE_CLASS="unas-nfs-csi"

usage() {
  echo "usage: $0 <context> [--apply]" >&2
  exit 2
}

[[ $# -ge 1 && $# -le 2 ]] || usage
CONTEXT="$1"
APPLY=false
if [[ $# -eq 2 ]]; then
  [[ "$2" == "--apply" ]] || usage
  APPLY=true
fi

kc() { kubectl --context "$CONTEXT" "$@"; }

want="$(kc get storageclass "$STORAGE_CLASS" -o json | jq -c '.mountOptions // []')"
if ! jq -e 'any(.[]; . == "nfsvers=4.1")' <<<"$want" >/dev/null; then
  echo "StorageClass $STORAGE_CLASS on $CONTEXT has mountOptions $want, not nfsvers=4.1." >&2
  echo "Wait for Flux to apply the change (flux reconcile kustomization cluster-app-dependencies-configs)." >&2
  exit 1
fi

# name|namespace/claim|current mountOptions, for each PV of the class that differs.
# Assigned first so set -e stops on a failed query: mapfile reading a process substitution would
# swallow it and report that every PV already matches.
stale_rows="$(
  kc get pv -o json | jq -r --arg sc "$STORAGE_CLASS" --argjson want "$want" '
    .items[]
    | select(.spec.storageClassName == $sc)
    | select((.spec.mountOptions // []) != $want)
    | "\(.metadata.name)|\(.spec.claimRef.namespace // "-")/\(.spec.claimRef.name // "-")|\(.spec.mountOptions // [] | tojson)"'
)"
stale=()
[[ -n "$stale_rows" ]] && mapfile -t stale <<<"$stale_rows"

if [[ ${#stale[@]} -eq 0 ]]; then
  echo "Every $STORAGE_CLASS PV on $CONTEXT already has $want."
else
  echo "PVs on $CONTEXT to set to $want:"
  for row in "${stale[@]}"; do
    IFS='|' read -r pv claim current <<<"$row"
    printf '  %-45s %-45s %s\n' "$pv" "$claim" "$current"
    if $APPLY; then
      kc patch pv "$pv" --type merge -p "{\"spec\":{\"mountOptions\":$want}}" >/dev/null
    fi
  done
  if $APPLY; then
    echo "Patched ${#stale[@]} PV(s)."
  else
    echo "Dry run: nothing changed. Re-run with --apply."
  fi
fi

# Pods still mounted with the options they started with: everything on a PVC of the class.
claims="$(kc get pvc -A -o json | jq -c --arg sc "$STORAGE_CLASS" \
  '[.items[] | select(.spec.storageClassName == $sc) | "\(.metadata.namespace)/\(.metadata.name)"]')"
echo
echo "Pods using $STORAGE_CLASS volumes (recreate them to remount, e.g. kubectl rollout restart):"
kc get pods -A -o json | jq -r --argjson claims "$claims" '
  .items[]
  | . as $pod
  | select(any(.spec.volumes[]?; .persistentVolumeClaim.claimName as $c
      | $c != null and ($claims | index("\($pod.metadata.namespace)/\($c)"))))
  | "  \(.metadata.namespace)/\(.metadata.name)  (\(.metadata.ownerReferences[0].kind // "none") \(.metadata.ownerReferences[0].name // ""))"' \
  | sort
