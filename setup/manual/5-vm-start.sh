#!/usr/bin/env bash
# Replaced by setup/install-proxmox.sh (run on the Proxmox host). Kept for a VM you set up by hand.
# Was step 14 of the Dec 18 build book. Run on the VM as root once
# /etc/nbdrone/config.yaml is filled in:
#   sudo bash setup/manual/5-vm-start.sh
# Checks every connection, then starts the watcher and turns it on at boot.
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "Run with sudo." >&2; exit 1; }

echo "== Checking connections (Supabase, R2, NodeODM, NAS)"
if ! nbdrone check; then
  echo "Fix whatever says FAILED above, then run this again." >&2; exit 1
fi
systemctl enable --now nbdrone-watcher
sleep 3
systemctl --no-pager status nbdrone-watcher | head -n 12
echo
echo "Running. Follow along with: journalctl -u nbdrone-watcher -f"
