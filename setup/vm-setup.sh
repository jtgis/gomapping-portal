#!/usr/bin/env bash
# Runs inside the processing VM, as root. setup/install-proxmox.sh copies the code to
# /opt/gomapping-portal/src, writes /etc/gomapping/config.yaml, /etc/gomapping/install.env
# (and /etc/gomapping/nas-credentials for SMB), then runs this. Safe to run again.
#
# It replaces the old 3-vm-install.sh, 4-nas-mount.sh and 5-vm-start.sh.
#
#   sudo bash /opt/gomapping-portal/src/setup/vm-setup.sh            # do it
#   sudo bash /opt/gomapping-portal/src/setup/vm-setup.sh --dry-run  # print the steps only
#
# Exit codes: 0 watcher running, 3 a connection check failed (watcher not started),
# 4 the NAS didn't mount or isn't writable, anything else: setup failed.
set -euo pipefail
DRY_RUN=0; [[ "${1:-}" == --dry-run ]] && DRY_RUN=1
run() { if [[ $DRY_RUN -eq 1 ]]; then printf '  [dry-run] %s\n' "$(printf '%q ' "$@")"; else "$@"; fi; }
step() { printf '\n== [vm] %s\n' "$*"; }
[[ $EUID -eq 0 || $DRY_RUN -eq 1 ]] || { echo "Run as root (sudo)." >&2; exit 1; }

src="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
app=/opt/gomapping-portal
mnt=/mnt/nas/drone
envf=/etc/gomapping/install.env
export DEBIAN_FRONTEND=noninteractive
APT=(apt-get -o DPkg::Lock::Timeout=600 -y)

# ---- settings from the installer (NAME=value lines, never sourced)
NAS_KIND="" NAS_HOST="" NAS_PATH="" NAS_SMB_VERS="default"
if [[ -f "$envf" ]]; then
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^(NAS_KIND|NAS_HOST|NAS_PATH|NAS_SMB_VERS)=(.*)$ ]] && printf -v "${BASH_REMATCH[1]}" '%s' "${BASH_REMATCH[2]}"
  done < "$envf"
elif [[ $DRY_RUN -eq 0 ]]; then
  echo "$envf is missing. Run setup/install-proxmox.sh on the Proxmox host instead." >&2; exit 1
fi
[[ $DRY_RUN -eq 1 && -z "$NAS_KIND" ]] && NAS_KIND=nfs NAS_HOST=nas.example NAS_PATH=/volume1/drone
[[ -f /etc/gomapping/config.yaml || $DRY_RUN -eq 1 ]] || { echo "/etc/gomapping/config.yaml is missing. Run the installer on the Proxmox host." >&2; exit 1; }

# Stop the watcher while things change underneath it (a rerun).
if [[ $DRY_RUN -eq 0 ]] && systemctl is-active --quiet gomapping-watcher 2>/dev/null; then
  step "Stopping the running watcher for the update"; systemctl stop gomapping-watcher
fi

step "Packages"
run "${APT[@]}" update
pkgs=(docker.io gdal-bin python3-venv python3-pip nfs-common cifs-utils rsync curl ca-certificates sudo qemu-guest-agent)
if [[ $DRY_RUN -eq 1 ]] || apt-cache show docker-compose-v2 >/dev/null 2>&1; then pkgs+=(docker-compose-v2); else pkgs+=(docker-compose); fi
run "${APT[@]}" install "${pkgs[@]}"
run systemctl enable --now qemu-guest-agent || true
run systemctl enable --now docker
if [[ $DRY_RUN -eq 0 ]]; then docker compose version >/dev/null || { echo "docker compose isn't working after the install." >&2; exit 1; }; fi

step "NodeODM (OpenDroneMap's processing server, reachable only from this VM)"
run install -d -m 755 "$app"
run cp "$src/watcher/deploy/nodeodm-compose.yml" "$app/nodeodm-compose.yml"
run docker compose -f "$app/nodeodm-compose.yml" pull -q
run docker compose -f "$app/nodeodm-compose.yml" up -d

step "Watcher user and folders"
if [[ $DRY_RUN -eq 1 ]] || ! id gomapping >/dev/null 2>&1; then run useradd --system --create-home --shell /usr/sbin/nologin gomapping; fi
run install -d -m 750 -o gomapping -g gomapping /var/lib/gomapping /var/lib/gomapping/work
run install -d -m 750 -o root -g gomapping /etc/gomapping
run chown root:gomapping /etc/gomapping/config.yaml
run chmod 640 /etc/gomapping/config.yaml

step "Watcher code"
run rsync -a --delete --exclude .venv --exclude __pycache__ "$src/watcher/" "$app/watcher/"
[[ -x "$app/watcher/.venv/bin/python" ]] || run python3 -m venv "$app/watcher/.venv"
run "$app/watcher/.venv/bin/pip" install -q --upgrade pip
run "$app/watcher/.venv/bin/pip" install -q -r "$app/watcher/requirements.txt"
run chown -R gomapping:gomapping "$app/watcher"
if [[ $DRY_RUN -eq 1 ]]; then echo "  [dry-run] write /usr/local/bin/gomapping"; else
cat > /usr/local/bin/gomapping <<'EOF'
#!/bin/sh
# Shortcut for the watcher's command line, run as the watcher user.
cd /opt/gomapping-portal/watcher && exec sudo -u gomapping /opt/gomapping-portal/watcher/.venv/bin/python -m gomapping_watcher --config /etc/gomapping/config.yaml "$@"
EOF
chmod 755 /usr/local/bin/gomapping; fi
run cp "$app/watcher/deploy/gomapping-watcher.service" /etc/systemd/system/gomapping-watcher.service
run systemctl daemon-reload

step "NAS share at $mnt ($NAS_KIND)"
uid="$(id -u gomapping 2>/dev/null || echo 999)"; gid="$(id -g gomapping 2>/dev/null || echo 999)"
if [[ "$NAS_KIND" == nfs ]]; then
  line="$NAS_HOST:$NAS_PATH  $mnt  nfs  defaults,_netdev,nofail  0 0"
elif [[ "$NAS_KIND" == smb ]]; then
  [[ -f /etc/gomapping/nas-credentials || $DRY_RUN -eq 1 ]] || { echo "SMB needs /etc/gomapping/nas-credentials. Run the installer again." >&2; exit 1; }
  run chmod 600 /etc/gomapping/nas-credentials
  vers=""; [[ "$NAS_SMB_VERS" != default ]] && vers=",vers=$NAS_SMB_VERS"
  line="//$NAS_HOST/$NAS_PATH  $mnt  cifs  credentials=/etc/gomapping/nas-credentials,uid=$uid,gid=$gid,file_mode=0660,dir_mode=0770$vers,_netdev,nofail  0 0"
else
  echo "NAS_KIND must be nfs or smb (got '$NAS_KIND')." >&2; exit 1
fi
run mkdir -p "$mnt"
if [[ $DRY_RUN -eq 1 ]]; then
  echo "  [dry-run] /etc/fstab: drop the old gomapping-portal lines and any other line for $mnt, add:"
  echo "            $line"
  echo "  [dry-run] umount $mnt (if mounted), mount $mnt, test a write as gomapping"
else
  cp -p /etc/fstab /etc/fstab.gomapping-bak
  awk -v m="$mnt" '!/^# gomapping-portal/ && !($2==m)' /etc/fstab > /etc/fstab.new
  printf '# gomapping-portal: NAS share for the watcher (rewritten by setup/vm-setup.sh)\n%s\n' "$line" >> /etc/fstab.new
  cat /etc/fstab.new > /etc/fstab; rm -f /etc/fstab.new
  systemctl daemon-reload
  mountpoint -q "$mnt" && umount "$mnt" 2>/dev/null || true
  if ! mount "$mnt"; then
    echo "FAILED: couldn't mount the NAS share. Check the NAS address, the share or export path," >&2
    echo "        and that the NAS allows this VM's address. Then run the installer again." >&2
    exit 4
  fi
  if sudo -u gomapping sh -c "touch '$mnt/.gomapping-test' && rm '$mnt/.gomapping-test'"; then
    echo "  ok: the watcher user can write to $mnt"
  else
    echo "FAILED: mounted, but the watcher user (id $uid) can't write to $mnt." >&2
    [[ "$NAS_KIND" == nfs ]] && echo "        On the NAS, give id $uid write access to that folder, or map all users to one that can write." >&2
    [[ "$NAS_KIND" == smb ]] && echo "        Give the NAS user write access to the share." >&2
    exit 4
  fi
fi

step "Waiting for NodeODM to start"
if [[ $DRY_RUN -eq 0 ]]; then
  for _ in $(seq 1 60); do curl -fs http://127.0.0.1:3000/info >/dev/null && break; sleep 3; done
  curl -fs http://127.0.0.1:3000/info >/dev/null && echo "  ok: NodeODM answers" || echo "  NodeODM isn't answering yet; the check below will say."
fi

step "Checking every connection (Supabase, R2, NAS, NodeODM)"
if [[ $DRY_RUN -eq 1 ]]; then echo "  [dry-run] gomapping check, then systemctl enable --now gomapping-watcher"; exit 0; fi
if ! gomapping check; then
  echo
  echo "Something above says FAILED, so the watcher wasn't started. Fix it, then run the installer again." >&2
  systemctl disable gomapping-watcher >/dev/null 2>&1 || true
  exit 3
fi

step "Starting the watcher"
systemctl enable --now gomapping-watcher
sleep 3
systemctl is-active --quiet gomapping-watcher || { systemctl --no-pager status gomapping-watcher | head -n 15; exit 3; }
systemctl --no-pager status gomapping-watcher | head -n 6
echo "  ok: running, and it starts by itself after a reboot"
