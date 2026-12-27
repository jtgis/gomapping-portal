#!/usr/bin/env bash
# Replaced by setup/install-proxmox.sh (run on the Proxmox host). Kept for a VM you set up by hand.
# Was step 11 of the Dec 18 build book. Run on the Proxmox VM (Ubuntu 24.04; on Debian use docker-compose in place of docker-compose-v2)
# as root, from the nbdronemap folder you copied to the VM:
#   sudo bash setup/manual/3-vm-install.sh
# Safe to run again. It installs Docker, NodeODM, GDAL and the watcher, and
# leaves the watcher stopped until you've filled in its config (step 13).
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "Run with sudo." >&2; exit 1; }

src="$(cd "$(dirname "$0")/../.." && pwd)"
app=/opt/nbdronemap

echo "== Packages"
apt-get update
apt-get install -y docker.io docker-compose-v2 gdal-bin python3-venv python3-pip nfs-common cifs-utils rsync curl

echo "== NodeODM (OpenDroneMap's processing server, only reachable from this VM)"
install -d -m 755 "$app"
cp "$src/watcher/deploy/nodeodm-compose.yml" "$app/nodeodm-compose.yml"
systemctl enable --now docker
docker compose -f "$app/nodeodm-compose.yml" up -d

echo "== Watcher user and folders"
id nbdrone >/dev/null 2>&1 || useradd --system --create-home --shell /usr/sbin/nologin nbdrone
install -d -m 750 -o nbdrone -g nbdrone /var/lib/nbdrone /var/lib/nbdrone/work
install -d -m 750 -o root -g nbdrone /etc/nbdrone

echo "== Watcher code"
rsync -a --delete --exclude .venv --exclude __pycache__ "$src/watcher/" "$app/watcher/"
python3 -m venv "$app/watcher/.venv"
"$app/watcher/.venv/bin/pip" install --upgrade pip >/dev/null
"$app/watcher/.venv/bin/pip" install -r "$app/watcher/requirements.txt"
chown -R nbdrone:nbdrone "$app/watcher"

if [[ ! -f /etc/nbdrone/config.yaml ]]; then
  cp "$app/watcher/config.example.yaml" /etc/nbdrone/config.yaml
  echo "Created /etc/nbdrone/config.yaml from the example. Fill it in next."
fi
chown root:nbdrone /etc/nbdrone/config.yaml
chmod 640 /etc/nbdrone/config.yaml

echo "== nbdrone command"
cat > /usr/local/bin/nbdrone <<'EOF'
#!/bin/sh
# Shortcut for the watcher's command line, run as the watcher user.
cd /opt/nbdronemap/watcher && exec sudo -u nbdrone /opt/nbdronemap/watcher/.venv/bin/python -m nbdrone_watcher --config /etc/nbdrone/config.yaml "$@"
EOF
chmod 755 /usr/local/bin/nbdrone

echo "== Service (installed, not started yet)"
cp "$app/watcher/deploy/nbdrone-watcher.service" /etc/systemd/system/nbdrone-watcher.service
systemctl daemon-reload

echo
echo "Next: mount the NAS (setup/manual/4-nas-mount.sh), fill in /etc/nbdrone/config.yaml,"
echo "then start it with setup/manual/5-vm-start.sh."
