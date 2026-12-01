#!/usr/bin/env bash
# One-off: copy wanda's app config from TrueNAS (static PVs) to the UNAS (unas-nfs-csi PVCs).
# Full runbook: docs/wanda-storage.md. This script creates no Kubernetes objects of its own besides
# the copy Jobs: the storage class and PVCs come from Flux (first PR), the switch to them from Flux
# too (second PR).
#
#   prepare [app ...]  Run after the first PR (storage class + PVCs) is applied. Checks each new PVC
#                      is Flux-managed and Bound, then for each app: suspends its HelmRelease,
#                      scales it to 0, and rsyncs the old config into the new PVC with a Job
#                      (old PVC mounted read-only). Safe to re-run; it's an rsync --delete.
#   finish [app ...]   Run after the second PR (switch the apps' claims) is applied: resumes each
#                      HelmRelease, scales the app back up and checks it uses the new claim.
#   abort [app ...]    Back out before the second PR: resumes each HelmRelease, so the app comes
#                      back on its TrueNAS config, which this script never modifies.
#
# Apps: sonarr radarr prowlarr sabnzbd plex jellyfin seerr (default: all).
# Needs: kubectl, jq.
# Env:  KUBE_CONTEXT (default wanda), COPY_TIMEOUT (default 2h).
set -euo pipefail

CONTEXT="${KUBE_CONTEXT:-wanda}"
COPY_TIMEOUT="${COPY_TIMEOUT:-2h}"
COPY_IMAGE="alpine:3.24"

# app|namespace|helmrelease|workload|old pvc|new pvc
APPS=(
  "sonarr|acquisition|sonarr|deployment/sonarr-xarr|sonarr-config-pvc-nfs-static|sonarr-config"
  "radarr|acquisition|radarr|deployment/radarr-xarr|radarr-config-pvc-nfs-static|radarr-config"
  "prowlarr|acquisition|prowlarr|deployment/prowlarr-xarr|prowlarr-config-pvc-nfs-static|prowlarr-config"
  "sabnzbd|acquisition|sabnzbd|deployment/sabnzbd|sabnzbd-config-pvc-nfs-static|sabnzbd-config"
  "plex|plex|plex|statefulset/plex-plex-media-server|plex-config-pvc-nfs-static|plex-config"
  "jellyfin|jellyfin|jellyfin|statefulset/jellyfin|jellyfin-config-pvc-nfs-static|jellyfin-config"
  "seerr|seerr|seerr|statefulset/seerr|seerr-config-pvc|seerr-config"
)

k() { kubectl --context "$CONTEXT" "$@"; }
log() { printf '\n==> %s\n' "$*"; }

# Print the APPS rows selected by the arguments (all when none given).
selected() {
  local row wanted
  if (($# == 0)); then
    printf '%s\n' "${APPS[@]}"
    return
  fi
  for wanted in "$@"; do
    for row in "${APPS[@]}"; do
      [[ "${row%%|*}" == "$wanted" ]] && { echo "$row"; continue 2; }
    done
    echo "error: unknown app '$wanted'" >&2
    exit 2
  done
}

set_suspend() { # namespace helmrelease true|false
  k -n "$1" patch helmrelease "$2" --type merge -p "{\"spec\":{\"suspend\":$3}}" >/dev/null
}

wait_scaled_down() { # namespace workload
  local i
  for i in $(seq 1 60); do
    if [[ -z "$(k -n "$1" get "$2" -o jsonpath='{.status.replicas}' | tr -d 0)" ]]; then
      return 0
    fi
    sleep 5
  done
  echo "error: $1/$2 did not scale down within 5 minutes" >&2
  return 1
}

copy_config() { # app namespace old_pvc new_pvc
  local job="migrate-config-$1"
  k -n "$2" delete job "$job" --ignore-not-found --wait=true >/dev/null
  k -n "$2" apply -f - >/dev/null <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: $job
  namespace: $2
  labels:
    app.kubernetes.io/part-of: migrate-wanda-config-to-unas
spec:
  backoffLimit: 0
  ttlSecondsAfterFinished: 86400
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: rsync
          image: $COPY_IMAGE
          command: ["/bin/sh", "-c"]
          args:
            - |
              set -e
              apk add --no-cache rsync >/dev/null
              echo "source: \$(du -sh /old | cut -f1), \$(find /old | wc -l) entries"
              # -rltp, not -a: both exports squash every client to a single owner, so owners
              # and groups can't be (and needn't be) preserved.
              rsync -rltp --delete --info=stats1 /old/ /new/
              echo "copied: \$(du -sh /new | cut -f1), \$(find /new | wc -l) entries"
          volumeMounts:
            - { name: old, mountPath: /old, readOnly: true }
            - { name: new, mountPath: /new }
      volumes:
        - name: old
          persistentVolumeClaim: { claimName: $3, readOnly: true }
        - name: new
          persistentVolumeClaim: { claimName: $4 }
EOF
  if ! k -n "$2" wait --for=condition=complete "job/$job" --timeout="$COPY_TIMEOUT" >/dev/null; then
    k -n "$2" logs "job/$job" --tail=50 || true
    echo "error: copy for $1 failed or timed out; its HelmRelease stays suspended at 0 replicas" >&2
    return 1
  fi
  k -n "$2" logs "job/$job" | sed 's/^/    /'
}

prepare() {
  local rows app ns hr workload old new
  rows="$(selected "$@")"

  # The new PVCs come from Flux (first PR). Check them all before any app goes down, so a missing
  # PR or a bad UNAS share fails here with no downtime.
  log "Checking the new PVCs"
  while IFS="|" read -r app ns hr workload old new <&3; do
    if [[ -z "$(k -n "$ns" get pvc "$new" --ignore-not-found -o jsonpath='{.metadata.labels.kustomize\.toolkit\.fluxcd\.io/name}')" ]]; then
      echo "error: $ns/$new doesn't exist or isn't managed by Flux. Merge the first PR (storage class + PVCs) and let Flux apply it." >&2
      exit 1
    fi
    if [[ "$(k -n "$ns" get pvc "$new" -o jsonpath='{.status.phase}')" != "Bound" ]]; then
      k -n "$ns" describe pvc "$new" | sed -n '/^Events:/,$p'
      echo "error: $ns/$new isn't Bound. Check the Wanda_K8S share exists on the UNAS and allows the k3s nodes (10.151.15.0/24)." >&2
      exit 1
    fi
    echo "    $ns/$new: Flux-managed, Bound"
  done 3<<<"$rows"

  while IFS="|" read -r app ns hr workload old new <&3; do
    log "$app: suspend HelmRelease, scale $workload to 0"
    set_suspend "$ns" "$hr" true
    k -n "$ns" scale "$workload" --replicas=0 >/dev/null
    wait_scaled_down "$ns" "$workload"

    log "$app: copying $old -> $new"
    copy_config "$app" "$ns" "$old" "$new"
  done 3<<<"$rows"

  log "Copied. The apps stay down (HelmReleases suspended) until you merge the second PR (switch claims), let Flux apply it, and run: $0 finish $*"
}

finish() {
  local rows app ns hr workload old new claims
  rows="$(selected "$@")"
  while IFS="|" read -r app ns hr workload old new <&3; do
    # The second PR changes the HelmRelease values to the new claim. Exact match, as the old claim
    # names start with the new ones.
    if ! k -n "$ns" get helmrelease "$hr" -o json |
      jq -e --arg claim "$new" '[.spec.values | .. | strings] | any(. == $claim)' >/dev/null; then
      echo "error: HelmRelease $ns/$hr doesn't reference $new yet. Merge the second PR (switch claims) and let Flux apply it." >&2
      exit 1
    fi

    log "$app: resume HelmRelease and reconcile"
    set_suspend "$ns" "$hr" false
    k -n "$ns" annotate helmrelease "$hr" --overwrite "reconcile.fluxcd.io/requestedAt=$(date +%s)" >/dev/null
    k -n "$ns" wait --for=condition=Ready "helmrelease/$hr" --timeout=10m >/dev/null

    # Helm normally restores the replica count; make sure, as it was scaled to 0 by hand.
    if [[ "$(k -n "$ns" get "$workload" -o jsonpath='{.spec.replicas}')" == "0" ]]; then
      k -n "$ns" scale "$workload" --replicas=1 >/dev/null
    fi
    k -n "$ns" rollout status "$workload" --timeout=10m

    claims="$(k -n "$ns" get "$workload" -o jsonpath='{.spec.template.spec.volumes[*].persistentVolumeClaim.claimName}')"
    if [[ " $claims " != *" $new "* ]]; then
      echo "error: $ns/$workload doesn't use $new (claims: $claims)" >&2
      exit 1
    fi
    echo "    $app is running on $new"
  done 3<<<"$rows"
}

abort() {
  local rows app ns hr workload old new
  rows="$(selected "$@")"
  while IFS="|" read -r app ns hr workload old new <&3; do
    log "$app: resume HelmRelease (back on $old)"
    set_suspend "$ns" "$hr" false
    k -n "$ns" annotate helmrelease "$hr" --overwrite "reconcile.fluxcd.io/requestedAt=$(date +%s)" >/dev/null
    if [[ "$(k -n "$ns" get "$workload" -o jsonpath='{.spec.replicas}')" == "0" ]]; then
      k -n "$ns" scale "$workload" --replicas=1 >/dev/null
    fi
  done 3<<<"$rows"
  echo "The new UNAS PVCs are Flux-managed and stay; re-running prepare later overwrites their contents."
}

cmd="${1:-}"
shift || true
case "$cmd" in
  prepare | finish | abort) "$cmd" "$@" ;;
  *)
    sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
    ;;
esac
