#!/bin/bash
# Managed by Ansible (ansible/housekeeping.yaml). Proxmox hookscript.
#
# Makes the host's OOM killer pick this VM last. When a host runs out of RAM the kernel kills the
# process with the highest badness score, which is roughly the largest - on wanda that was TrueNAS,
# the NFS server for every wanda PV, while the k3s VMs that caused the pressure are disposable.
# -900 rather than -1000 so the kernel can still kill it as a last resort instead of hanging.
#
# Proxmox calls this with: <vmid> <phase>
set -eu
vmid="$1"
phase="$2"

if [ "$phase" = "post-start" ]; then
  pid="$(cat "/var/run/qemu-server/${vmid}.pid")"
  echo -900 >"/proc/${pid}/oom_score_adj"
  logger -t pve-oom-protect "VM ${vmid}: set oom_score_adj=-900 on pid ${pid}"
fi
exit 0
