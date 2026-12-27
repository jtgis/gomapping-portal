#!/usr/bin/env bash
# Replaced by setup/install-proxmox.sh (run on the Proxmox host). Kept for a VM you set up by hand.
# Was step 12 of the Dec 18 build book. Run on the VM as root:
#   sudo bash setup/manual/4-nas-mount.sh
# Mounts your NAS share at /mnt/nas/drone (NFS or SMB), adds it to /etc/fstab
# so it comes back after a reboot, and checks the watcher user can write to it.
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "Run with sudo." >&2; exit 1; }

mnt=/mnt/nas/drone
read -r -p "NFS or SMB? [nfs/smb]: " kind
read -r -p "NAS address (name or IP): " host
mkdir -p "$mnt"
uid="$(id -u gomapping)"; gid="$(id -g gomapping)"

if grep -qs " $mnt " /etc/fstab; then
  echo "/etc/fstab already has a line for $mnt; leaving it as it is."
elif [[ "$kind" == nfs ]]; then
  read -r -p "Export path on the NAS (e.g. /volume1/drone): " export
  echo "$host:$export  $mnt  nfs  defaults,_netdev,nofail  0 0" >> /etc/fstab
  echo "With NFS, give user id $uid write access to that folder on the NAS (or map all users to one that can write)."
else
  read -r -p "Share name (e.g. drone): " share
  read -r -p "NAS user name: " user
  read -r -s -p "NAS password: " pass; echo
  install -m 600 /dev/null /etc/gomapping/nas-credentials
  printf 'username=%s\npassword=%s\n' "$user" "$pass" > /etc/gomapping/nas-credentials
  unset pass
  echo "//$host/$share  $mnt  cifs  credentials=/etc/gomapping/nas-credentials,uid=$uid,gid=$gid,file_mode=0660,dir_mode=0770,_netdev,nofail  0 0" >> /etc/fstab
fi

systemctl daemon-reload
mount -a
mountpoint -q "$mnt" || { echo "$mnt isn't mounted. Check the address and share, then run this again." >&2; exit 1; }

if sudo -u gomapping sh -c "touch '$mnt/.gomapping-test' && rm '$mnt/.gomapping-test'"; then
  echo "OK: the watcher user can write to $mnt"
else
  echo "Mounted, but the watcher user can't write to $mnt. Fix the share's permissions." >&2; exit 1
fi
