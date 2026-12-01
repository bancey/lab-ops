#!/usr/bin/env bash
# One-off: copy wanda's app config from TrueNAS (static PVs) to the UNAS (unas-nfs-csi PVCs).
# Full runbook: docs/wanda-storage.md. This script creates no Kubernetes objects of its own besides
# the copy Jobs: the storage class and PVCs come from Flux (first PR), the switch to them from Flux
# too (second PR).
#
#   prepare [app ...]  Run after the first PR (storage class + PVCs) is applied. Checks each new PVC
#                      is Flux-managed and Bound, then for each app: suspends its HelmRelease,
#                      scales it to 0, and copies the old config into the new PVC with a Job
#                      (old PVC mounted read-only), verifying every file afterwards. Safe to
#                      re-run: the Job empties the new PVC first, so it always ends up an exact copy.
#   finish [app ...]   Run after the second PR (switch the apps' claims) is applied: resumes each
#                      HelmRelease, scales the app back up and checks it uses the new claim.
#   status             Shows each app's copy, whether it's held (suspended and down), and whether
#                      it's ready to switch. Every app must be ready before the second PR is merged:
#                      it switches all of them at once.
#   hold [app ...]     Re-suspend apps whose copy has already succeeded and make sure they're down,
#                      without copying again.
#   abort [app ...]    Back out before the second PR: resumes each HelmRelease, so the app comes
#                      back on its TrueNAS config, which this script never modifies.
#
# Apps: sonarr radarr prowlarr sabnzbd plex jellyfin seerr (default: all).
# Needs: kubectl, jq.
# Env:  KUBE_CONTEXT (default wanda), COPY_TIMEOUT (default 2h).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PVC_FILE="$REPO_ROOT/kubernetes/apps/wanda/unas-config-pvcs.yaml"
# kubectl's own field managers get stripped by kustomize-controller when it re-applies the
# Kustomization (that silently un-suspended every app once). The Flux CLI's manager is the one it
# deliberately leaves alone, which is how `flux suspend` survives; use it for our patches too.
FIELD_MANAGER="flux-client-side-apply"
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

timeout_seconds() { # e.g. 90s, 30m, 2h -> seconds
  case "$1" in
    *h) echo $((${1%h} * 3600)) ;;
    *m) echo $((${1%m} * 60)) ;;
    *s) echo "${1%s}" ;;
    *) echo "$1" ;;
  esac
}

set_suspend() { # namespace helmrelease true|false
  k -n "$1" patch helmrelease "$2" --field-manager="$FIELD_MANAGER" --type merge \
    -p "{\"spec\":{\"suspend\":$3}}" >/dev/null
}

request_reconcile() { # namespace helmrelease
  k -n "$1" annotate helmrelease "$2" --field-manager="$FIELD_MANAGER" --overwrite \
    "reconcile.fluxcd.io/requestedAt=$(date +%s)" >/dev/null
}

# Succeeds only when the workload is confirmed to have no pods. A failed query is an error, not
# "zero replicas": copying while the app still writes its database would corrupt the copy.
is_scaled_down() { # namespace workload
  local json selector pods
  if ! json="$(k -n "$1" get "$2" -o json)"; then
    echo "error: couldn't read $1/$2" >&2
    exit 1
  fi
  [[ "$(jq -r '.spec.replicas' <<<"$json")" == "0" ]] || return 1
  # Count the workload's pods directly. status.replicas leaves out Terminating pods, and an app
  # still shutting down keeps writing (Prowlarr's final log lines broke a copy's verification).
  selector="$(jq -r '.spec.selector.matchLabels | to_entries | map("\(.key)=\(.value)") | join(",")' <<<"$json")"
  if [[ -z "$selector" ]]; then
    echo "error: $1/$2 has no matchLabels selector" >&2
    exit 1
  fi
  if ! pods="$(k -n "$1" get pods -l "$selector" -o name)"; then
    echo "error: couldn't list pods for $1/$2" >&2
    exit 1
  fi
  [[ -z "$pods" ]]
}

wait_scaled_down() { # namespace workload
  local i
  for i in $(seq 1 60); do
    is_scaled_down "$1" "$2" && return 0
    sleep 5
  done
  echo "error: $1/$2 did not scale down within 5 minutes" >&2
  exit 1
}

# Suspending a HelmRelease doesn't stop a reconciliation that's already running, which could
# scale the app back up mid-copy. Wait for any in-flight one to finish first.
wait_not_reconciling() { # namespace helmrelease
  local i state
  for i in $(seq 1 60); do
    if ! state="$(k -n "$1" get helmrelease "$2" -o jsonpath='{.spec.suspend}/{.status.conditions[?(@.type=="Reconciling")].status}')"; then
      echo "error: couldn't read HelmRelease $1/$2" >&2
      exit 1
    fi
    [[ "$state" == "true/" || "$state" == "true/False" ]] && return 0
    sleep 5
  done
  echo "error: HelmRelease $1/$2 is still reconciling after 5 minutes; not touching it" >&2
  exit 1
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
  # No TTL: the succeeded Job is the record that this app was copied (status reads it), so it's
  # kept until finish. Jobs aren't Flux-managed, and their pod spec can't be changed afterwards.
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: copy
          image: $COPY_IMAGE
          command: ["/bin/sh", "-c"]
          args:
            - |
              set -euo pipefail
              echo "source: \$(du -sh /old | cut -f1), \$(find /old | wc -l) entries"
              # busybox tar, not rsync: the rsync in alpine:3.24 (3.5.2) hangs forever, even on a
              # local single-file copy. -o skips restoring owners, which both exports squash anyway
              # (to 3001 on TrueNAS, 977:988 on the UNAS); modes and mtimes are kept.
              # Empty the destination first so a re-run gives an exact copy (/old is read-only).
              find /new -mindepth 1 -delete
              tar -C /old -cf - . | tar -C /new -xof -
              # Verify: same paths, and same size for every regular file.
              (cd /old && find . | sort) >/tmp/old.paths
              (cd /new && find . | sort) >/tmp/new.paths
              (cd /old && find . -type f -exec stat -c '%s %n' {} + | sort -k2) >/tmp/old.sizes
              (cd /new && find . -type f -exec stat -c '%s %n' {} + | sort -k2) >/tmp/new.sizes
              if ! diff /tmp/old.paths /tmp/new.paths >/dev/null || ! diff /tmp/old.sizes /tmp/new.sizes >/dev/null; then
                echo "verification FAILED; first differences:"
                diff /tmp/old.paths /tmp/new.paths | head -10 || true
                diff /tmp/old.sizes /tmp/new.sizes | head -10 || true
                exit 1
              fi
              echo "copied and verified: \$(du -sh /new | cut -f1), \$(wc -l </tmp/new.paths) entries, \$(wc -l </tmp/new.sizes) files"
          volumeMounts:
            - { name: old, mountPath: /old, readOnly: true }
            - { name: new, mountPath: /new }
      volumes:
        - name: old
          persistentVolumeClaim: { claimName: $3, readOnly: true }
        - name: new
          persistentVolumeClaim: { claimName: $4 }
EOF
  # Wait for the Job to succeed *or* fail (waiting on "complete" alone sits out the whole timeout
  # when the copy or its verification fails).
  local deadline result
  deadline=$(($(date +%s) + $(timeout_seconds "$COPY_TIMEOUT")))
  while :; do
    result="$(k -n "$2" get "job/$job" -o jsonpath='{.status.succeeded}/{.status.failed}')"
    [[ "$result" == 1/* ]] && break
    if [[ "$result" == */[1-9]* ]] || (($(date +%s) > deadline)); then
      k -n "$2" logs "job/$job" --tail=50 || true
      echo "error: copy for $1 failed or timed out; its HelmRelease stays suspended at 0 replicas. Re-run: $0 prepare $1" >&2
      exit 1
    fi
    sleep 5
  done
  k -n "$2" logs "job/$job" | sed 's/^/    /'
  # Delete the finished pod but keep the Job: a completed Job keeps its succeeded status without
  # its pod, so status still has its record. A leftover pod would keep referencing the old PVC,
  # and pvc-protection would then block Flux from deleting that PVC when the switch PR merges.
  k -n "$2" delete pods -l "job-name=$job" --wait=true >/dev/null
}

prepare() {
  local rows app ns hr workload old new
  rows="$(selected "$@")"

  # The new PVCs come from Flux (first PR). Check every one in the file (including the Jellyfin
  # cache, which isn't copied) before any app goes down, so a missing PR or a bad UNAS share fails
  # here with no downtime.
  log "Checking the new PVCs"
  local pvc pvcs
  pvcs="$(k create --dry-run=client -f "$PVC_FILE" -o jsonpath='{.metadata.namespace}/{.metadata.name}{"\n"}')"
  for pvc in $pvcs; do
    if [[ -z "$(k -n "${pvc%/*}" get pvc "${pvc#*/}" --ignore-not-found -o jsonpath='{.metadata.labels.kustomize\.toolkit\.fluxcd\.io/name}')" ]]; then
      echo "error: $pvc doesn't exist or isn't managed by Flux. Merge the first PR (storage class + PVCs) and let Flux apply it." >&2
      exit 1
    fi
    if [[ "$(k -n "${pvc%/*}" get pvc "${pvc#*/}" -o jsonpath='{.status.phase}')" != "Bound" ]]; then
      k -n "${pvc%/*}" describe pvc "${pvc#*/}" | sed -n '/^Events:/,$p'
      echo "error: $pvc isn't Bound. Check the Wanda_K8S share exists on the UNAS and allows the k3s nodes (10.151.15.0/24)." >&2
      exit 1
    fi
    echo "    $pvc: Flux-managed, Bound"
  done

  while IFS="|" read -r app ns hr workload old new <&3; do
    log "$app: suspend HelmRelease, scale $workload to 0"
    set_suspend "$ns" "$hr" true
    wait_not_reconciling "$ns" "$hr"
    k -n "$ns" scale "$workload" --replicas=0 >/dev/null
    wait_scaled_down "$ns" "$workload"

    log "$app: copying $old -> $new"
    copy_config "$app" "$ns" "$old" "$new"

    # If anything scaled the app back up during the copy, the copy may be inconsistent.
    if ! is_scaled_down "$ns" "$workload"; then
      echo "error: $ns/$workload came back up during the copy. Its HelmRelease is still suspended; scale it to 0 and re-run: $0 prepare $app" >&2
      exit 1
    fi
  done 3<<<"$rows"

  status
  log "The copied apps stay down (HelmReleases suspended). Once every app shows 'ready', merge the second PR (switch claims), let Flux apply it, and run: $0 finish"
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
    request_reconcile "$ns" "$hr"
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
    k -n "$ns" delete job "migrate-config-$app" --ignore-not-found >/dev/null
  done 3<<<"$rows"
}

# Succeeds when this app's copy Job exists, succeeded, and copied old -> new.
copy_succeeded() { # app namespace old_pvc new_pvc
  local job
  job="$(k -n "$2" get job "migrate-config-$1" --ignore-not-found -o json)"
  [[ -n "$job" ]] && jq -e --arg old "$3" --arg new "$4" '
    .status.succeeded == 1 and
    ([.spec.template.spec.volumes[] | select(.name == "old") | .persistentVolumeClaim.claimName][0] == $old) and
    ([.spec.template.spec.volumes[] | select(.name == "new") | .persistentVolumeClaim.claimName][0] == $new)
  ' <<<"$job" >/dev/null
}

# Every app must be ready before the second PR: it switches all of them at once.
status() {
  local app ns hr workload old new copied held when pending=()
  log "Migration status"
  while IFS="|" read -r app ns hr workload old new <&3; do
    if copy_succeeded "$app" "$ns" "$old" "$new"; then
      when="$(k -n "$ns" get job "migrate-config-$app" -o jsonpath='{.status.completionTime}')"
      copied="copied $when"
    else
      copied="NOT copied"
    fi
    if [[ "$(k -n "$ns" get helmrelease "$hr" -o jsonpath='{.spec.suspend}')" == "true" ]] && is_scaled_down "$ns" "$workload"; then
      held="held"
    else
      held="NOT held"
    fi
    if [[ "$copied" == copied* && "$held" == "held" ]]; then
      printf '    %-9s ready     (%s, suspended, no pods)\n' "$app" "$copied"
    else
      printf '    %-9s NOT ready (%s, %s)\n' "$app" "$copied" "$held"
      pending+=("$app|$copied|$held")
    fi
  done 3< <(selected)

  echo
  if ((${#pending[@]} == 0)); then
    echo "All apps ready. Merge the second PR, let Flux apply it, then run: $0 finish"
    return
  fi
  local p to_copy=() to_hold=()
  for p in "${pending[@]}"; do
    IFS="|" read -r app copied held <<<"$p"
    if [[ "$copied" == "NOT copied" ]]; then to_copy+=("$app"); else to_hold+=("$app"); fi
  done
  echo "Don't merge the second PR yet: it switches every app at once."
  ((${#to_copy[@]})) && echo "  Copy:  $0 prepare ${to_copy[*]}"
  if ((${#to_hold[@]})); then
    echo "  Hold:  $0 hold ${to_hold[*]}"
    echo "         (copied but no longer suspended/down. Only hold if the app hasn't run since its copy;"
    echo "          if it has, its old config may have changed, so copy it again with prepare.)"
  fi
  return 0
}

hold() {
  local rows app ns hr workload old new
  rows="$(selected "$@")"
  while IFS="|" read -r app ns hr workload old new <&3; do
    if ! copy_succeeded "$app" "$ns" "$old" "$new"; then
      echo "error: $app has no successful copy; use: $0 prepare $app" >&2
      exit 1
    fi
    log "$app: suspend HelmRelease, make sure $workload is down"
    # Jobs from earlier versions of this script expire after 24h; keep this one as the record.
    if [[ -n "$(k -n "$ns" get job "migrate-config-$app" -o jsonpath='{.spec.ttlSecondsAfterFinished}')" ]]; then
      k -n "$ns" patch job "migrate-config-$app" --type json \
        -p '[{"op":"remove","path":"/spec/ttlSecondsAfterFinished"}]' >/dev/null
    fi
    set_suspend "$ns" "$hr" true
    wait_not_reconciling "$ns" "$hr"
    k -n "$ns" scale "$workload" --replicas=0 >/dev/null
    wait_scaled_down "$ns" "$workload"
  done 3<<<"$rows"
  status
}

abort() {
  local rows app ns hr workload old new
  rows="$(selected "$@")"
  while IFS="|" read -r app ns hr workload old new <&3; do
    log "$app: resume HelmRelease (back on $old)"
    set_suspend "$ns" "$hr" false
    request_reconcile "$ns" "$hr"
    if [[ "$(k -n "$ns" get "$workload" -o jsonpath='{.spec.replicas}')" == "0" ]]; then
      k -n "$ns" scale "$workload" --replicas=1 >/dev/null
    fi
  done 3<<<"$rows"
  echo "The new UNAS PVCs are Flux-managed and stay; re-running prepare later overwrites their contents."
}

cmd="${1:-}"
shift || true
case "$cmd" in
  prepare | finish | abort | status | hold) "$cmd" "$@" ;;
  *)
    sed -n '2,/^# Env/p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
    ;;
esac
