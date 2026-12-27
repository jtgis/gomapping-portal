#!/usr/bin/env bash
# Replaced by setup/install-proxmox.sh (run on the Proxmox host). Kept for a VM you set up by hand.
# Was step 11 of the Dec 18 build book. Run on the Proxmox VM (Ubuntu 24.04; on Debian use docker-compose in place of docker-compose-v2)
# as root, from the gomapping-portal folder you copied to the VM:
#   sudo bash setup/manual/3-vm-install.sh
# Safe to run again. It installs Docker, NodeODM, GDAL and the watcher, and
# leaves the watcher stopped until you've filled in its config (step 13).
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "Run with sudo." >&2; exit 1; }

src="$(cd "$(dirname "$0")/../.." && pwd)"
app=/opt/gomapping-portal

echo "== Packages"
apt-get update
apt-get install -y docker.io docker-compose-v2 gdal-bin python3-venv python3-pip nfs-common cifs-utils rsync curl

echo "== NodeODM (OpenDroneMap's processing server, only reachable from this VM)"
install -d -m 755 "$app"
cp "$src/watcher/deploy/nodeodm-compose.yml" "$app/nodeodm-compose.yml"
systemctl enable --now docker
docker compose -f "$app/nodeodm-compose.yml" up -d

echo "== Watcher user and folders"
id gomapping >/dev/null 2>&1 || useradd --system --create-home --shell /usr/sbin/nologin gomapping
install -d -m 750 -o gomapping -g gomapping /var/lib/gomapping /var/lib/gomapping/work
install -d -m 750 -o root -g gomapping /etc/gomapping

echo "== Watcher code"
rsync -a --delete --exclude .venv --exclude __pycache__ "$src/watcher/" "$app/watcher/"
python3 -m venv "$app/watcher/.venv"
"$app/watcher/.venv/bin/pip" install --upgrade pip >/dev/null
"$app/watcher/.venv/bin/pip" install -r "$app/watcher/requirements.txt"
chown -R gomapping:gomapping "$app/watcher"

if [[ ! -f /etc/gomapping/config.yaml ]]; then
  cp "$app/watcher/config.example.yaml" /etc/gomapping/config.yaml
  echo "Created /etc/gomapping/config.yaml from the example. Fill it in next."
fi
chown root:gomapping /etc/gomapping/config.yaml
chmod 640 /etc/gomapping/config.yaml

echo "== gomapping command"
cat > /usr/local/bin/gomapping <<'EOF'
#!/bin/sh
# Shortcut for the watcher's command line, run as the watcher user.
cd /opt/gomapping-portal/watcher && exec sudo -u gomapping /opt/gomapping-portal/watcher/.venv/bin/python -m gomapping_watcher --config /etc/gomapping/config.yaml "$@"
EOF
chmod 755 /usr/local/bin/gomapping

echo "== Service (installed, not started yet)"
cp "$app/watcher/deploy/gomapping-watcher.service" /etc/systemd/system/gomapping-watcher.service
systemctl daemon-reload

echo
echo "Next: mount the NAS (setup/manual/4-nas-mount.sh), fill in /etc/gomapping/config.yaml,"
echo "then start it with setup/manual/5-vm-start.sh."
