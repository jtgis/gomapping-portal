#!/usr/bin/env bash
# Replaced by setup/install-proxmox.sh (run on the Proxmox host). Kept for a VM you set up by hand.
# After you change or update the code: copy the new gomapping-portal folder to the
# VM, then run this as root from inside it:
#   sudo bash setup/manual/update-watcher.sh
# Keeps your config, swaps in the new watcher code, and restarts it.
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "Run with sudo." >&2; exit 1; }
src="$(cd "$(dirname "$0")/../.." && pwd)"
app=/opt/gomapping-portal

rsync -a --delete --exclude .venv --exclude __pycache__ "$src/watcher/" "$app/watcher/"
"$app/watcher/.venv/bin/pip" install -r "$app/watcher/requirements.txt"
chown -R gomapping:gomapping "$app/watcher"
cp "$app/watcher/deploy/gomapping-watcher.service" /etc/systemd/system/gomapping-watcher.service
systemctl daemon-reload
systemctl restart gomapping-watcher
docker compose -f "$app/nodeodm-compose.yml" pull -q && docker compose -f "$app/nodeodm-compose.yml" up -d
echo "Updated and restarted."
