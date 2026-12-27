#!/usr/bin/env bash
# gomapping-portal one-run installer for Proxmox VE.
#
# Run it on the Proxmox host, as root, from the gomapping-portal folder:
#   bash setup/install-proxmox.sh              # asks what it needs, then sets everything up
#   bash setup/install-proxmox.sh --dry-run    # asks the same questions, prints what it would do, changes nothing
#
# What it does:
#   1. Makes a processing VM (Ubuntu Server 24.04 LTS cloud image) with cloud-init,
#      a fixed address on your network and an SSH key only this host has.
#   2. Inside the VM: installs Docker, NodeODM, GDAL and the watcher, mounts your
#      NAS share at /mnt/nas/drone, writes the watcher's config, checks every
#      connection and starts the watcher.
#   3. Optional: stores the server-function secrets in Supabase and deploys the
#      three functions (r2-sign, payments, stripe-webhook) from the VM.
#
# Answers are kept in /root/gomapping-install.conf (root only) so a second run asks
# nothing that's already answered. Run it again any time: it reuses the VM it made,
# rewrites the config and restarts the watcher.
#
# Options:
#   --config FILE      use this answers file instead of /root/gomapping-install.conf
#   --dry-run          walk the questions and print every command, change nothing
#   --reconfigure      ask every question again (current answers are the defaults)
#   --functions-only   only (re)deploy the Supabase functions, e.g. to add the
#                      Stripe webhook secret or switch to live keys
#   --yes              don't ask anything; use the answers file and defaults, fail if
#                      something required is missing
#   -h, --help         show this help
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
CONF="/root/gomapping-install.conf"
STATE_DIR="/root/.gomapping"
CACHE_DIR="/var/lib/vz/gomapping-portal-cache"
IMG_BASE="https://cloud-images.ubuntu.com/noble/current"
IMG_NAME="noble-server-cloudimg-amd64.img"
VM_USER="gmadmin"
MARKER="gomapping-portal-installer"
DRY_RUN=0 REASK=0 FUNCTIONS_ONLY=0 ASSUME_YES=0

# ---------------------------------------------------------------- output helpers
if [[ -t 1 ]]; then B=$'\e[1m' G=$'\e[32m' Y=$'\e[33m' R=$'\e[31m' N=$'\e[0m'; else B='' G='' Y='' R='' N=''; fi
say()  { printf '%s\n' "$*"; }
head1(){ printf '\n%s== %s%s\n' "$B" "$*" "$N"; }
ok()   { printf '  %sok%s  %s\n' "$G" "$N" "$*"; }
warn() { printf '  %s!!%s  %s\n' "$Y" "$N" "$*" >&2; }
die()  { printf '\n%sStopped:%s %s\n' "$R" "$N" "$*" >&2; exit 1; }

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --config) CONF="${2:?--config needs a file}"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --reconfigure) REASK=1; shift ;;
    --functions-only) FUNCTIONS_ONLY=1; shift ;;
    --yes|-y) ASSUME_YES=1; shift ;;
    -h|--help) usage ;;
    *) die "Unknown option $1 (try --help)" ;;
  esac
done

INTERACTIVE=1
if [[ $ASSUME_YES -eq 1 ]] || ! { : </dev/tty; } 2>/dev/null; then INTERACTIVE=0; fi

# run CMD...: runs it, or in a dry run prints it.
run() {
  if [[ $DRY_RUN -eq 1 ]]; then printf '  [dry-run] %s\n' "$(printf '%q ' "$@")"; return 0; fi
  "$@"
}
dry_note() { [[ $DRY_RUN -eq 1 ]] && printf '  [dry-run] %s\n' "$*"; return 0; }

# ---------------------------------------------------------------- answers file
KEYS=(
  VM_MODE VMID VM_NAME VM_CORES VM_MEMORY_MB VM_DISK_GB VM_STORAGE VM_BRIDGE VM_IP VM_GATEWAY VM_DNS VM_SSH_TARGET
  NAS_KIND NAS_HOST NAS_PATH NAS_USER NAS_PASSWORD NAS_SMB_VERS
  SUPABASE_URL SUPABASE_SERVICE_ROLE_KEY
  R2_ACCOUNT_ID R2_ACCESS_KEY_ID R2_SECRET_ACCESS_KEY R2_BUCKET
  PORTAL_URL NTFY_TOPIC
  EMAIL_NOTICES ADMIN_EMAIL SMTP_HOST SMTP_PORT SMTP_USER SMTP_PASSWORD SMTP_FROM CUSTOMER_EMAILS
  DEPLOY_FUNCTIONS SUPABASE_ACCESS_TOKEN STRIPE_SECRET_KEY STRIPE_WEBHOOK_SECRET
  SAVE_SECRETS
)
SECRET_KEYS=" NAS_PASSWORD SUPABASE_SERVICE_ROLE_KEY R2_SECRET_ACCESS_KEY SMTP_PASSWORD SUPABASE_ACCESS_TOKEN STRIPE_SECRET_KEY STRIPE_WEBHOOK_SECRET "
is_secret() { [[ "$SECRET_KEYS" == *" $1 "* ]]; }
for k in "${KEYS[@]}"; do unset "$k"; done      # nothing leaks in from the environment

load_conf() {
  [[ -f "$CONF" ]] || return 0
  local line key val n=0
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    if [[ "$line" =~ ^([A-Z0-9_]+)=(.*)$ ]]; then
      key="${BASH_REMATCH[1]}" val="${BASH_REMATCH[2]}"
      if [[ "$val" =~ ^\"(.*)\"$ || "$val" =~ ^\'(.*)\'$ ]]; then val="${BASH_REMATCH[1]}"; fi
      if [[ " ${KEYS[*]} " == *" $key "* ]]; then printf -v "$key" '%s' "$val"; n=$((n+1)); else warn "Ignoring unknown setting $key in $CONF"; fi
    else
      warn "Ignoring a line in $CONF that isn't NAME=value"
    fi
  done < "$CONF"
  ok "Read $n answers from $CONF"
}

save_conf() {
  local tmp k v
  if [[ $DRY_RUN -eq 1 ]]; then dry_note "would save answers to $CONF (mode 600)"; return; fi
  tmp="$(mktemp "${CONF}.XXXX")"
  {
    echo "# gomapping-portal installer answers. Read by setup/install-proxmox.sh. Root only."
    echo "# Edit a line and run the installer again, or delete a line to be asked again."
    echo "# Written $(date '+%Y-%m-%d %H:%M')"
    for k in "${KEYS[@]}"; do
      v="${!k-}"
      if is_secret "$k" && [[ "${SAVE_SECRETS:-yes}" != yes ]]; then continue; fi
      [[ "$k" == SUPABASE_ACCESS_TOKEN ]] && continue      # never kept: make a new token when you need one
      printf '%s=%s\n' "$k" "$v"
    done
  } > "$tmp"
  chmod 600 "$tmp"; mv "$tmp" "$CONF"
  ok "Saved answers to $CONF (readable by root only)"
}

# ---------------------------------------------------------------- validators
# Each returns 0 if the value is fine, or prints why not and returns 1.
v_any()     { [[ -n "$1" ]] || { echo "This can't be blank."; return 1; }; }
v_opt()     { return 0; }
v_int()     { [[ "$1" =~ ^[0-9]+$ ]] && (( $1 >= $2 && $1 <= $3 )) || { echo "Give a whole number from $2 to $3."; return 1; }; }
v_cores()   { v_int "$1" 1 128; }
v_mem()     { v_int "$1" 4096 1048576; }
v_disk()    { v_int "$1" 40 16384; }
v_vmid()    { v_int "$1" 100 999999999; }
v_port()    { v_int "$1" 1 65535; }
v_name()    { [[ "$1" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] || { echo "Letters, numbers and dashes only."; return 1; }; }
v_mode()    { [[ "$1" == create || "$1" == existing ]] || { echo "Answer create or existing."; return 1; }; }
v_ip()      {
  local IFS=. o; local -a p
  [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "That isn't an IPv4 address like 192.168.1.60."; return 1; }
  read -r -a p <<< "$1"; for o in "${p[@]}"; do (( o <= 255 )) || { echo "Each part must be 0 to 255."; return 1; }; done
}
v_cidr()    { [[ "$1" == */* ]] || { echo "Add the network size, like 192.168.1.60/24."; return 1; }; v_ip "${1%/*}" || return 1; v_int "${1#*/}" 8 30 >/dev/null || { echo "The /size must be 8 to 30 (usually /24)."; return 1; }; }
v_host()    { [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$ ]] || { echo "Give a name like nas.local or an address like 192.168.1.20."; return 1; }; }
v_nfskind() { [[ "$1" == nfs || "$1" == smb ]] || { echo "Answer nfs or smb."; return 1; }; }
v_nfspath() { [[ "$1" == /* && "$1" != *" "* ]] || { echo "An NFS export path starts with / (like /volume1/drone) and has no spaces."; return 1; }; }
v_share()   { [[ -n "$1" && "$1" != */* && "$1" != *\\* ]] || { echo "Give just the share name, like drone (no slashes)."; return 1; }; }
v_smbvers() { [[ "$1" =~ ^(3\.1\.1|3\.0|2\.1|default)$ ]] || { echo "Use 3.1.1, 3.0, 2.1 or default."; return 1; }; }
v_storage() {
  [[ "$1" =~ ^[A-Za-z0-9_.-]+$ ]] || { echo "That isn't a Proxmox storage name."; return 1; }
  if [[ $DRY_RUN -eq 0 ]] && command -v pvesm >/dev/null; then
    grep -qx -- "$1" < <(pvesm status --content images 2>/dev/null | awk 'NR>1{print $1}') || { echo "Proxmox has no active storage called $1 that holds VM disks."; return 1; }
  fi
}
v_bridge()  {
  [[ "$1" =~ ^[A-Za-z0-9_.-]+$ ]] || { echo "That isn't a bridge name like vmbr0."; return 1; }
  if [[ $DRY_RUN -eq 0 ]]; then ip link show "$1" >/dev/null 2>&1 || { echo "This host has no network bridge called $1."; return 1; }; fi
}
v_ssh()     { [[ "$1" =~ ^[A-Za-z0-9._-]+@[A-Za-z0-9.-]+$ ]] || { echo "Give it as user@address, like root@192.168.1.60."; return 1; }; }
v_sburl()   { [[ "$1" =~ ^https://[a-z0-9]{20}\.supabase\.co$ ]] || { echo "It looks like https://abcdefghijklmnopqrst.supabase.co (no slash at the end)."; return 1; }; }
v_https()   { [[ "$1" =~ ^https://[A-Za-z0-9.-]+(/[A-Za-z0-9._~/-]*)?$ ]] || { echo "Give a full https:// address."; return 1; }; }
v_r2acct()  { [[ "$1" =~ ^[0-9a-f]{32}$ ]] || { echo "The R2 account ID is 32 letters a-f and numbers."; return 1; }; }
v_r2key()   { [[ "$1" =~ ^[A-Za-z0-9]{16,128}$ ]] || { echo "That doesn't look like an R2 key. Copy it again from the R2 API token page."; return 1; }; }
v_bucket()  { [[ "$1" =~ ^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$ ]] || { echo "Bucket names are 3-63 lowercase letters, numbers and dashes."; return 1; }; }
v_topic()   { [[ -z "$1" || "$1" =~ ^[A-Za-z0-9_-]{16,64}$ ]] || { echo "Use 16-64 letters, numbers, dashes or underscores (leave blank to get one made for you)."; return 1; }; }
v_email()   { [[ "$1" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || { echo "That isn't an email address."; return 1; }; }
v_optemail(){ [[ -z "$1" ]] || v_email "$1"; }
v_sbtoken() { [[ "$1" =~ ^sbp_[A-Za-z0-9]{20,}$ ]] || { echo "A Supabase access token starts with sbp_ (make one at supabase.com/dashboard/account/tokens)."; return 1; }; }
v_stripe()  { [[ "$1" =~ ^(sk|rk)_(test|live)_[A-Za-z0-9]{10,}$ ]] || { echo "A Stripe secret key starts with sk_test_ or sk_live_."; return 1; }; }
v_whsec()   { [[ -z "$1" || "$1" =~ ^whsec_[A-Za-z0-9]{10,}$ ]] || { echo "The webhook signing secret starts with whsec_ (blank on the first run)."; return 1; }; }
v_service_key() {
  local payload role
  case "$1" in
    sb_secret_*) [[ "$1" =~ ^sb_secret_[A-Za-z0-9_-]{10,}$ ]] || { echo "That secret key has characters it shouldn't."; return 1; }; return 0 ;;
    sb_publishable_*) echo "That's the publishable (public) key. The watcher needs the secret / service_role key."; return 1 ;;
    eyJ*.*.*)
      payload="$(cut -d. -f2 <<< "$1" | tr '_-' '/+')"
      while (( ${#payload} % 4 )); do payload+="="; done
      role="$(base64 -d 2>/dev/null <<< "$payload" | grep -o '"role":"[a-z_]*"' || true)"
      [[ "$role" == '"role":"service_role"' ]] || { echo "That key is the anon (public) key. The watcher needs the service_role key."; return 1; }
      return 0 ;;
    *) echo "It starts with sb_secret_ or eyJ. Copy it from Supabase > Project Settings > API keys."; return 1 ;;
  esac
}

# ask VAR "question" default validator [secret]
ask() {
  local var="$1" q="$2" def="$3" check="$4" secret="${5:-}" cur="${!1-}" ans why shown
  [[ -z "${cur}" ]] || def="$cur"
  # Already answered (answers file) and still valid: use it without asking.
  if [[ -n "${!1+x}" && $REASK -eq 0 ]] && why="$($check "$cur")"; then
    if [[ -n "$secret" ]]; then shown="$( [[ -n "$cur" ]] && echo '(saved, hidden)' || echo '(blank)')"; else shown="${cur:-(blank)}"; fi
    printf '  %s: %s\n' "$q" "$shown"; return 0
  fi
  [[ -n "${!1+x}" && $REASK -eq 0 ]] && warn "$q: the saved answer isn't usable. $why"
  if [[ $INTERACTIVE -eq 0 ]]; then
    if why="$($check "$def")"; then printf -v "$var" '%s' "$def"; printf '  %s: %s\n' "$q" "$([[ -n "$secret" ]] && echo '(hidden)' || echo "${def:-(blank)}")"; return 0; fi
    die "$q is needed. Put $var=... in $CONF or run without --yes. ($why)"
  fi
  while :; do
    if [[ -n "$secret" ]]; then
      if [[ -n "$def" ]]; then printf '  %s [Enter keeps the saved one]: ' "$q" >/dev/tty; else printf '  %s: ' "$q" >/dev/tty; fi
      IFS= read -r -s ans </dev/tty; printf '\n' >/dev/tty
    else
      if [[ -n "$def" ]]; then printf '  %s [%s]: ' "$q" "$def" >/dev/tty; else printf '  %s: ' "$q" >/dev/tty; fi
      IFS= read -r ans </dev/tty
    fi
    ans="${ans#"${ans%%[![:space:]]*}"}"; ans="${ans%"${ans##*[![:space:]]}"}"   # trim
    [[ -z "$ans" ]] && ans="$def"
    if [[ "$ans" =~ [[:cntrl:]] ]]; then warn "That has hidden control characters. Type or paste it again."; continue; fi
    if why="$($check "$ans")"; then printf -v "$var" '%s' "$ans"; return 0; fi
    warn "$why"
  done
}
# yesno VAR "question" default: takes y/yes/n/no and stores yes or no
v_yesno() { case "${1,,}" in y|yes|n|no) return 0;; *) echo "Answer yes or no."; return 1;; esac; }
yesno() { ask "$@" v_yesno; local v="${!1}"; v="${v,,}"; case "$v" in y) v=yes;; n) v=no;; esac; printf -v "$1" '%s' "$v"; }

# ---------------------------------------------------------------- host facts
host_bridge_cidr() { ip -4 -o addr show dev "$1" 2>/dev/null | awk '{print $4; exit}'; }
host_gateway()     { ip -4 route show default 2>/dev/null | awk '{print $3; exit}'; }
host_dns()         { awk '/^nameserver/{print $2; exit}' /etc/resolv.conf 2>/dev/null; }
default_storage()  {
  local list; list="$(pvesm status --content images 2>/dev/null | awk 'NR>1 && $3=="active"{print $1}')" || true
  if grep -qx local-lvm <<< "$list"; then echo local-lvm; elif grep -qx local-zfs <<< "$list"; then echo local-zfs; else head -n1 <<< "$list"; fi
}
suggest_ip() {           # a free-looking address high in the host's /24, if it is a /24
  local cidr="$1" pre i
  [[ "$cidr" == */24 ]] || return 0
  pre="${cidr%.*}"
  for i in $(seq 200 250); do
    ping -c1 -W1 "$pre.$i" >/dev/null 2>&1 || { echo "$pre.$i/24"; return 0; }
  done
}
vm_exists() { qm status "$1" >/dev/null 2>&1; }
vm_is_ours() { grep -q -- "$MARKER" < <(qm config "$1" 2>/dev/null); }

# ---------------------------------------------------------------- 1. checks
head1 "gomapping-portal installer for Proxmox$([[ $DRY_RUN -eq 1 ]] && echo ' (dry run: nothing will be changed)')"
say "  Folder: $SRC_DIR"
[[ -f "$SRC_DIR/watcher/requirements.txt" && -f "$SCRIPT_DIR/vm-setup.sh" ]] || die "Run this from inside the gomapping-portal folder (setup/ and watcher/ must be next to each other)."

head1 "Checking this machine"
need_host() {   # fatal on a real run, a warning in a dry run
  if [[ $DRY_RUN -eq 1 ]]; then warn "$1 (ignored in a dry run)"; else die "$1"; fi
}
[[ $EUID -eq 0 ]] && ok "running as root" || need_host "Run as root on the Proxmox host (log in as root, or use sudo -i first)."
if command -v pveversion >/dev/null; then
  pv="$(pveversion | sed -n 's#^pve-manager/\([0-9]*\)\.\([0-9]*\).*#\1.\2#p')"
  ok "Proxmox VE $pv"
  [[ "${pv%%.*}" -ge 8 ]] || warn "This was written for Proxmox VE 8 or newer. It may still work on $pv."
else
  need_host "This isn't a Proxmox VE host (pveversion not found)."
fi
missing=0
for c in qm pvesm pvesh curl ssh ssh-keygen sha256sum tar ip ping base64 timeout; do
  command -v "$c" >/dev/null && continue
  missing=1; need_host "The command $c is missing."
done
[[ $missing -eq 0 ]] && ok "tools present"

load_conf

# ---------------------------------------------------------------- 2. questions
head1 "The processing VM"
say "  The watcher runs in its own VM, not an LXC container: Docker and NFS/SMB mounts"
say "  work there with no special container settings, and it stays apart from the host."
ask VM_MODE "Make a new VM, or use one you already have? (create/existing)" create v_mode
if [[ "$VM_MODE" == create ]]; then
  nextid="$( [[ $DRY_RUN -eq 0 ]] && pvesh get /cluster/nextid 2>/dev/null || echo 9100)"
  ask VMID "VM ID" "$nextid" v_vmid
  ask VM_NAME "VM name" gomapping-odm v_name
  hostcores="$(nproc 2>/dev/null || echo 8)"; defcores=$(( hostcores / 2 )); (( defcores < 4 )) && defcores=4; (( defcores > 16 )) && defcores=16
  hostmem_mb=$(( $(awk '/MemTotal/{print $2}' /proc/meminfo 2>/dev/null || echo 33554432) / 1024 ))
  defmem=16384; (( hostmem_mb >= 49152 )) && defmem=32768
  say "  This host has $hostcores cores and $((hostmem_mb/1024)) GB of memory. OpenDroneMap wants 4+ cores and 16 GB+ (32 GB for 500+ photos)."
  ask VM_CORES "CPU cores" "$defcores" v_cores
  ask VM_MEMORY_MB "Memory in MB" "$defmem" v_mem
  (( VM_MEMORY_MB + 2048 > hostmem_mb )) && warn "That's more memory than this host can spare ($hostmem_mb MB in total)."
  ask VM_DISK_GB "Disk size in GB (photos are worked on here, then moved to the NAS)" 100 v_disk
  ask VM_STORAGE "Proxmox storage for the disk" "$(default_storage || true)" v_storage
  ask VM_BRIDGE "Network bridge" vmbr0 v_bridge
  hcidr="$(host_bridge_cidr "$VM_BRIDGE" || true)"
  [[ -n "$hcidr" ]] && say "  This host is $hcidr on $VM_BRIDGE. Pick an address outside your router's DHCP range."
  sug=""; [[ -z "${VM_IP-}" && $DRY_RUN -eq 0 && -n "$hcidr" ]] && sug="$(suggest_ip "$hcidr" || true)"
  ask VM_IP "Fixed address for the VM, with /size" "$sug" v_cidr
  ask VM_GATEWAY "Gateway (your router)" "$(host_gateway || true)" v_ip
  ask VM_DNS "DNS server" "$(host_dns || echo "$VM_GATEWAY")" v_ip
  VM_TARGET="$VM_USER@${VM_IP%/*}"
else
  say "  The VM must run Ubuntu 24.04 or Debian 12/13, and you must be able to SSH in as root"
  say "  or as a user with sudo that needs no password."
  ask VM_SSH_TARGET "SSH login for that VM (user@address)" "" v_ssh
  VM_TARGET="$VM_SSH_TARGET"
fi

if [[ $FUNCTIONS_ONLY -eq 0 ]]; then
  head1 "Your NAS (where every job's photos and results are kept)"
  ask NAS_KIND "Share type (nfs/smb)" nfs v_nfskind
  ask NAS_HOST "NAS address (name or IP)" "" v_host
  if [[ "$NAS_KIND" == nfs ]]; then
    ask NAS_PATH "NFS export path on the NAS" /volume1/drone v_nfspath
    NAS_USER="" NAS_PASSWORD="" NAS_SMB_VERS="${NAS_SMB_VERS:-default}"
  else
    ask NAS_PATH "SMB share name" drone v_share
    ask NAS_USER "NAS user name" "" v_any
    ask NAS_PASSWORD "NAS password" "" v_any secret
    ask NAS_SMB_VERS "SMB version (3.1.1, 3.0, 2.1 or default)" 3.0 v_smbvers
  fi

  head1 "Supabase (Project Settings > API keys)"
  ask SUPABASE_URL "Project URL" "" v_sburl
  ask SUPABASE_SERVICE_ROLE_KEY "Secret / service_role key (the watcher's key, never the website's)" "" v_service_key secret

  head1 "Cloudflare R2 (R2 overview and Manage API tokens)"
  ask R2_ACCOUNT_ID "R2 account ID" "" v_r2acct
  ask R2_ACCESS_KEY_ID "R2 access key ID" "" v_r2key
  ask R2_SECRET_ACCESS_KEY "R2 secret access key" "" v_r2key secret
  ask R2_BUCKET "R2 bucket name" gomapping-portal v_bucket

  head1 "Notifications"
  ask PORTAL_URL "Portal address" https://drone.gomapping.ca/ v_https
  [[ "$PORTAL_URL" == */ ]] || PORTAL_URL="$PORTAL_URL/"
  ask NTFY_TOPIC "ntfy topic for phone pings (blank makes a random one)" "" v_topic
  if [[ -z "$NTFY_TOPIC" ]]; then NTFY_TOPIC="gomapping-$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')"; ok "Made an ntfy topic: $NTFY_TOPIC"; fi
  yesno EMAIL_NOTICES "Also send approval notices by email? (yes/no)" no
  if [[ "$EMAIL_NOTICES" == yes ]]; then
    ask ADMIN_EMAIL "Your email for approval notices" "" v_email
    ask SMTP_HOST "SMTP host (from your email sender)" "" v_host
    ask SMTP_PORT "SMTP port" 587 v_port
    ask SMTP_USER "SMTP user name" "" v_any
    ask SMTP_PASSWORD "SMTP password" "" v_any secret
    ask SMTP_FROM "From address" "" v_email
    yesno CUSTOMER_EMAILS "Email customers when a bill is ready and when results go up? (yes/no)" no
  else
    ADMIN_EMAIL="" SMTP_HOST="" SMTP_PORT="${SMTP_PORT:-587}" SMTP_USER="" SMTP_PASSWORD="" SMTP_FROM="" CUSTOMER_EMAILS=no
  fi
fi

head1 "Supabase server functions (optional)"
if [[ $FUNCTIONS_ONLY -eq 1 ]]; then
  DEPLOY_FUNCTIONS=yes
  ask SUPABASE_URL "Supabase project URL" "" v_sburl
  ask R2_ACCOUNT_ID "R2 account ID" "" v_r2acct
  ask R2_ACCESS_KEY_ID "R2 access key ID" "" v_r2key
  ask R2_SECRET_ACCESS_KEY "R2 secret access key" "" v_r2key secret
  ask R2_BUCKET "R2 bucket name" gomapping-portal v_bucket
  ask PORTAL_URL "Portal address" https://drone.gomapping.ca/ v_https
else
  say "  The VM can store the functions' secrets in Supabase and deploy r2-sign, payments"
  say "  and stripe-webhook, so you don't need the Supabase CLI on your own computer."
  yesno DEPLOY_FUNCTIONS "Deploy the Supabase functions from the VM? (yes/no)" yes
fi
if [[ "$DEPLOY_FUNCTIONS" == yes ]]; then
  say "  Needs a Supabase access token: supabase.com/dashboard/account/tokens > Generate new token."
  say "  It's used once and not saved anywhere."
  # With --functions-only the Stripe keys are always asked again (Enter keeps them),
  # because that's usually why you're running it: a webhook secret or live keys.
  REASK_SAVED=$REASK; [[ $FUNCTIONS_ONLY -eq 1 && $INTERACTIVE -eq 1 ]] && REASK=1
  ask SUPABASE_ACCESS_TOKEN "Supabase access token (sbp_...)" "" v_sbtoken secret
  ask STRIPE_SECRET_KEY "Stripe secret key (sk_test_... until you go live)" "" v_stripe secret
  ask STRIPE_WEBHOOK_SECRET "Stripe webhook signing secret (whsec_..., blank on the first run)" "" v_whsec secret
  REASK=$REASK_SAVED
fi

if [[ $FUNCTIONS_ONLY -eq 0 ]]; then
  head1 "Saving answers"
  yesno SAVE_SECRETS "Keep keys and passwords in $CONF so a rerun doesn't ask again? (yes/no)" yes
fi

# ---------------------------------------------------------------- 3. live checks
head1 "Checking your answers"
if [[ $DRY_RUN -eq 1 ]]; then
  dry_note "would check: the VM address is free, the NAS answers, Supabase accepts the key"
else
  if [[ "$VM_MODE" == create ]] && ! vm_exists "$VMID"; then
    if ping -c1 -W1 "${VM_IP%/*}" >/dev/null 2>&1; then
      warn "Something on your network already answers at ${VM_IP%/*}."
      unset IP_IN_USE_OK; yesno IP_IN_USE_OK "Use it anyway? (yes/no)" no; [[ "$IP_IN_USE_OK" == yes ]] || die "Pick another address (run again with --reconfigure, or edit VM_IP in $CONF)."
    else ok "${VM_IP%/*} looks free"; fi
  fi
  if [[ $FUNCTIONS_ONLY -eq 0 ]]; then
    port=2049; [[ "$NAS_KIND" == smb ]] && port=445
    if timeout 4 bash -c "exec 3<>/dev/tcp/$NAS_HOST/$port" 2>/dev/null; then ok "NAS answers on port $port"
    else warn "Couldn't reach $NAS_HOST on port $port from this host. The VM will try too; check the NAS if it fails."; fi
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 -K - "$SUPABASE_URL/rest/v1/settings?select=id&limit=1" <<EOF || true
header = "apikey: $SUPABASE_SERVICE_ROLE_KEY"
header = "Authorization: Bearer $SUPABASE_SERVICE_ROLE_KEY"
EOF
)"
    case "$code" in
      200) ok "Supabase accepts the key and the database is set up" ;;
      401|403) die "Supabase refused the service_role key (HTTP $code). Copy it again." ;;
      404) warn "Supabase answered, but the settings table isn't there. Run supabase/schema.sql in the SQL Editor first (build book step 2)." ;;
      000) warn "Couldn't reach $SUPABASE_URL from this host. Check its internet connection." ;;
      *) warn "Supabase answered HTTP $code. Carrying on; the watcher check will say more." ;;
    esac
  fi
fi

# ---------------------------------------------------------------- 4. confirm
head1 "Plan"
if [[ "$VM_MODE" == create ]]; then
  if [[ $DRY_RUN -eq 0 ]] && vm_exists "$VMID"; then say "  VM $VMID ($VM_NAME) already exists and will be reused."
  else say "  Make VM $VMID \"$VM_NAME\": $VM_CORES cores, $VM_MEMORY_MB MB, ${VM_DISK_GB} GB on $VM_STORAGE, $VM_IP on $VM_BRIDGE"; fi
else say "  Use the VM at $VM_TARGET"; fi
if [[ $FUNCTIONS_ONLY -eq 0 ]]; then
  if [[ "$NAS_KIND" == nfs ]]; then say "  Mount nfs $NAS_HOST:$NAS_PATH at /mnt/nas/drone"; else say "  Mount smb //$NAS_HOST/$NAS_PATH at /mnt/nas/drone as $NAS_USER"; fi
  say "  Install Docker, NodeODM, GDAL and the watcher; check connections; start the watcher"
fi
[[ "$DEPLOY_FUNCTIONS" == yes ]] && say "  Store secrets in Supabase and deploy r2-sign, payments, stripe-webhook"
if [[ $INTERACTIVE -eq 1 && $DRY_RUN -eq 0 ]]; then
  unset GO; yesno GO "Go ahead? (yes/no)" yes; [[ "$GO" == yes ]] || die "Nothing was changed. Your answers weren't saved."
fi
save_conf

# ---------------------------------------------------------------- ssh helpers
mkdir -p "$STATE_DIR" 2>/dev/null || true; chmod 700 "$STATE_DIR" 2>/dev/null || true
KEY="$STATE_DIR/id_ed25519"
SSH_HINT="ssh $VM_TARGET"; [[ "$VM_MODE" == create ]] && SSH_HINT="ssh -i $KEY $VM_TARGET"
SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$STATE_DIR/known_hosts"
          -o ConnectTimeout=8 -o ServerAliveInterval=30 -o ControlMaster=auto
          -o ControlPath="$STATE_DIR/cm-%C" -o ControlPersist=10m)
if [[ "$VM_MODE" == create ]]; then SSH_OPTS+=(-i "$KEY" -o IdentitiesOnly=yes -o BatchMode=yes); fi
# Remote commands are written with "sudo -n"; logged in as root that's dropped,
# because a bare Debian install may have no sudo yet.
rcmd()   { local c="$*"; if [[ "$VM_TARGET" == root@* ]]; then c="${c//sudo -n /}"; c="${c//sudo /}"; fi; printf '%s' "$c"; }
vm()     { if [[ $DRY_RUN -eq 1 ]]; then printf '  [dry-run] ssh %s %s\n' "$VM_TARGET" "$(rcmd "$*")"; return 0; fi; ssh "${SSH_OPTS[@]}" "$VM_TARGET" "$(rcmd "$*")"; }
vm_put() { # vm_put REMOTE_PATH MODE  (content on stdin, written as root, never echoed)
  if [[ $DRY_RUN -eq 1 ]]; then printf '  [dry-run] write %s on the VM (mode %s, %s lines, values hidden)\n' "$1" "$2" "$(wc -l)"; return 0; fi
  ssh "${SSH_OPTS[@]}" "$VM_TARGET" "$(rcmd "sudo -n sh -c 'umask 077; mkdir -p \"\$(dirname \"$1\")\"; cat > \"$1.new\" && chmod $2 \"$1.new\" && mv \"$1.new\" \"$1\"'")"
}
cleanup() { [[ $DRY_RUN -eq 1 ]] || ssh "${SSH_OPTS[@]}" -O exit "$VM_TARGET" >/dev/null 2>&1 || true; }
trap cleanup EXIT

# ---------------------------------------------------------------- 5. the VM
if [[ "$VM_MODE" == create && $FUNCTIONS_ONLY -eq 1 ]]; then
  if [[ $DRY_RUN -eq 0 ]] && ! vm_is_ours "$VMID"; then die "VM $VMID isn't there yet. Run the full installer once first."; fi
  [[ $DRY_RUN -eq 0 && "$(qm status "$VMID")" != *running* ]] && run qm start "$VMID"
elif [[ "$VM_MODE" == create ]]; then
  head1 "VM $VMID"
  if [[ ! -f "$KEY" ]]; then run ssh-keygen -q -t ed25519 -N '' -C "gomapping-portal-installer@$(hostname)" -f "$KEY"; fi
  if [[ $DRY_RUN -eq 0 ]] && vm_exists "$VMID"; then
    vm_is_ours "$VMID" || die "VM $VMID already exists and wasn't made by this installer. Pick another VM ID (--reconfigure)."
    ok "VM $VMID exists and was made by this installer; reusing it (resources unchanged)"
    [[ "$(qm status "$VMID")" == *running* ]] || run qm start "$VMID"
  else
    say "  Getting the Ubuntu 24.04 cloud image"
    run mkdir -p "$CACHE_DIR"
    if [[ $DRY_RUN -eq 1 ]]; then
      dry_note "download $IMG_BASE/$IMG_NAME and SHA256SUMS to $CACHE_DIR, check the checksum"
    else
      curl -fsSL --retry 3 -o "$CACHE_DIR/SHA256SUMS" "$IMG_BASE/SHA256SUMS" || die "Couldn't download the image checksums. Check this host's internet connection."
      want="$(awk -v f="*$IMG_NAME" '$2==f || $2==substr(f,2){print $1}' "$CACHE_DIR/SHA256SUMS")"
      [[ -n "$want" ]] || die "The checksum list has no entry for $IMG_NAME."
      if [[ -f "$CACHE_DIR/$IMG_NAME" ]] && [[ "$(sha256sum "$CACHE_DIR/$IMG_NAME" | awk '{print $1}')" == "$want" ]]; then
        ok "cached image is current"
      else
        curl -fL --retry 3 -o "$CACHE_DIR/$IMG_NAME.part" "$IMG_BASE/$IMG_NAME" || die "Image download failed."
        [[ "$(sha256sum "$CACHE_DIR/$IMG_NAME.part" | awk '{print $1}')" == "$want" ]] || { rm -f "$CACHE_DIR/$IMG_NAME.part"; die "The downloaded image doesn't match its checksum. Run again to retry."; }
        mv "$CACHE_DIR/$IMG_NAME.part" "$CACHE_DIR/$IMG_NAME"; ok "image downloaded and checked"
      fi
    fi
    say "  Making the VM"
    run qm create "$VMID" --name "$VM_NAME" --description "gomapping-portal processing VM. Made by $MARKER on $(date +%F)." \
      --tags gomapping-portal --ostype l26 --machine q35 --cpu host --cores "$VM_CORES" --memory "$VM_MEMORY_MB" --balloon 0 \
      --scsihw virtio-scsi-single --net0 "virtio,bridge=$VM_BRIDGE" --serial0 socket --vga serial0 \
      --agent enabled=1 --onboot 1
    run qm set "$VMID" --scsi0 "$VM_STORAGE:0,import-from=$CACHE_DIR/$IMG_NAME,discard=on,ssd=1,iothread=1"
    run qm set "$VMID" --ide2 "$VM_STORAGE:cloudinit" --boot order=scsi0
    run qm set "$VMID" --ciuser "$VM_USER" --sshkeys "$KEY.pub" --ipconfig0 "ip=$VM_IP,gw=$VM_GATEWAY" --nameserver "$VM_DNS"
    run qm resize "$VMID" scsi0 "${VM_DISK_GB}G"
    run qm start "$VMID"
    [[ -f "$STATE_DIR/known_hosts" ]] && ssh-keygen -R "${VM_IP%/*}" -f "$STATE_DIR/known_hosts" >/dev/null 2>&1 || true   # a new VM has a new host key
    ok "VM $VMID made and started"
  fi
fi

head1 "Connecting to the VM"
if [[ $DRY_RUN -eq 1 ]]; then dry_note "wait for SSH at $VM_TARGET, then for cloud-init to finish"
else
  if [[ "$VM_MODE" == create ]]; then
    for i in $(seq 1 60); do ssh "${SSH_OPTS[@]}" "$VM_TARGET" true 2>/dev/null && break; sleep 5
      (( i == 60 )) && die "The VM didn't answer SSH at ${VM_IP%/*} after 5 minutes. Look at its console in Proxmox (VM $VMID > Console)."; done
  else
    ssh "${SSH_OPTS[@]}" "$VM_TARGET" true || die "Couldn't SSH to $VM_TARGET."
  fi
  ok "SSH works"
  [[ "$VM_TARGET" == root@* ]] || vm 'sudo -n true' 2>/dev/null || die "$VM_TARGET can't use sudo without a password. Log in as root instead, or allow sudo with no password."
  vm 'command -v apt-get >/dev/null' || die "The VM has no apt-get. It needs Ubuntu 24.04 or Debian 12/13."
  vm 'command -v cloud-init >/dev/null && { sudo cloud-init status --wait >/dev/null; s=$?; [ $s -eq 0 ] || [ $s -eq 2 ]; } || true'
  ok "first boot finished"
fi

# ---------------------------------------------------------------- 6. copy the code, write settings
head1 "Copying the watcher code to the VM"
if [[ $DRY_RUN -eq 1 ]]; then dry_note "tar watcher/ setup/ supabase/ | ssh $VM_TARGET 'sudo tar -x -C /opt/gomapping-portal/src'"
else
  tar -C "$SRC_DIR" --exclude .venv --exclude __pycache__ --exclude '*.pyc' -czf - watcher setup supabase \
    | vm 'sudo -n sh -c "rm -rf /opt/gomapping-portal/src.new && mkdir -p /opt/gomapping-portal/src.new && tar -xzf - -C /opt/gomapping-portal/src.new && rm -rf /opt/gomapping-portal/src && mv /opt/gomapping-portal/src.new /opt/gomapping-portal/src"'
  ok "copied to /opt/gomapping-portal/src"
fi

yq() { local s="$1"; s="${s//\\/\\\\}"; s="${s//\"/\\\"}"; printf '"%s"' "$s"; }   # YAML double-quoted string
yb() { [[ "$1" == yes ]] && echo true || echo false; }

render_watcher_config() {
  cat <<EOF
# Written by setup/install-proxmox.sh on $(date '+%Y-%m-%d %H:%M'). Run the installer
# again to change it; edits here are kept only until the next run (a .bak is left).
# Readable by root and the watcher only: it holds keys that can read and change every job.

supabase:
  url: $(yq "$SUPABASE_URL")
  service_role_key: $(yq "$SUPABASE_SERVICE_ROLE_KEY")

r2:
  account_id: $(yq "$R2_ACCOUNT_ID")
  access_key_id: $(yq "$R2_ACCESS_KEY_ID")
  secret_access_key: $(yq "$R2_SECRET_ACCESS_KEY")
  bucket: $(yq "$R2_BUCKET")

paths:
  nas_root: /mnt/nas/drone
  work_dir: /var/lib/gomapping/work

nodeodm:
  host: localhost
  port: 3000
  token: ""

poll_seconds: 60
sweep_minutes: 30
delete_raw_from_r2: true
publish_only_requested: true
contour_interval_m: 1.0

preview:
  enabled: true
  size: 2048

odm_options:
  orthophoto-resolution: 2
  cog: true
  pc-quality: medium
  feature-quality: high

notify:
  portal_url: $(yq "$PORTAL_URL")
  ntfy_server: https://ntfy.sh
  ntfy_topic: $(yq "$NTFY_TOPIC")
  admin_email: $(yq "$ADMIN_EMAIL")
  customer_on_delivery: $(yb "$CUSTOMER_EMAILS")
  smtp:
    host: $(yq "$SMTP_HOST")
    port: ${SMTP_PORT:-587}
    user: $(yq "$SMTP_USER")
    password: $(yq "$SMTP_PASSWORD")
    from: $(yq "$SMTP_FROM")
EOF
}

if [[ $FUNCTIONS_ONLY -eq 0 ]]; then
  head1 "Writing the watcher's settings on the VM"
  vm 'sudo -n sh -c "mkdir -p /etc/gomapping && chmod 750 /etc/gomapping && if [ -f /etc/gomapping/config.yaml ]; then cp -p /etc/gomapping/config.yaml /etc/gomapping/config.yaml.bak && chmod 600 /etc/gomapping/config.yaml.bak; fi"'
  render_watcher_config | vm_put /etc/gomapping/config.yaml 600
  printf 'NAS_KIND=%s\nNAS_HOST=%s\nNAS_PATH=%s\nNAS_SMB_VERS=%s\n' "$NAS_KIND" "$NAS_HOST" "$NAS_PATH" "${NAS_SMB_VERS:-default}" | vm_put /etc/gomapping/install.env 600
  if [[ "$NAS_KIND" == smb ]]; then
    printf 'username=%s\npassword=%s\n' "$NAS_USER" "$NAS_PASSWORD" | vm_put /etc/gomapping/nas-credentials 600
  else
    vm 'sudo -n rm -f /etc/gomapping/nas-credentials'
  fi
  ok "settings written (keys are never shown on screen)"
  if [[ $DRY_RUN -eq 1 ]]; then
    say "  The watcher config would be (secrets masked):"
    render_watcher_config | sed -E 's/^(\s*(service_role_key|secret_access_key|password): ).*/\1"********"/' | sed 's/^/    | /'
  fi

  head1 "Setting up the VM (packages, NodeODM, watcher, NAS)"
  say "  This takes a few minutes the first time; the output below comes from the VM."
  set +e
  vm 'sudo -n bash /opt/gomapping-portal/src/setup/vm-setup.sh'
  rc=$?
  set -e
  case $rc in
    0) WATCHER_STATE="running" ;;
    3) WATCHER_STATE="installed but NOT started: a connection check failed (see FAILED above)" ;;
    4) WATCHER_STATE="installed but NOT started: the NAS didn't mount or isn't writable" ;;
    *) die "Setting up the VM failed (code $rc). Read the messages above, fix the cause, and run this again." ;;
  esac
  [[ $DRY_RUN -eq 1 ]] && WATCHER_STATE="not set up (dry run)"
fi

# ---------------------------------------------------------------- 7. Supabase functions
FN_STATE="not deployed (you chose not to)"
if [[ "$DEPLOY_FUNCTIONS" == yes ]]; then
  head1 "Supabase server functions"
  ref="${SUPABASE_URL#https://}"; ref="${ref%%.*}"
  origin="$(sed -E 's#^(https://[^/]+).*#\1#' <<< "$PORTAL_URL")"
  {
    printf 'SUPABASE_ACCESS_TOKEN=%s\nSUPABASE_REF=%s\n' "$SUPABASE_ACCESS_TOKEN" "$ref"
    printf 'PORTAL_URL=%s\nALLOWED_ORIGIN=%s\n' "$PORTAL_URL" "$origin"
    printf 'R2_ACCOUNT_ID=%s\nR2_ACCESS_KEY_ID=%s\nR2_SECRET_ACCESS_KEY=%s\nR2_BUCKET=%s\n' "$R2_ACCOUNT_ID" "$R2_ACCESS_KEY_ID" "$R2_SECRET_ACCESS_KEY" "$R2_BUCKET"
    printf 'STRIPE_SECRET_KEY=%s\n' "$STRIPE_SECRET_KEY"
    if [[ -n "${STRIPE_WEBHOOK_SECRET-}" ]]; then printf 'STRIPE_WEBHOOK_SECRET=%s\n' "$STRIPE_WEBHOOK_SECRET"; fi
  } | vm_put /etc/gomapping/functions.env 600
  unset SUPABASE_ACCESS_TOKEN
  set +e
  vm 'sudo -n bash /opt/gomapping-portal/src/setup/deploy-functions.sh'
  rc=$?
  set -e
  if [[ $DRY_RUN -eq 1 ]]; then FN_STATE="not deployed (dry run)"
  elif [[ $rc -eq 0 ]]; then FN_STATE="deployed to project $ref"
  else FN_STATE="FAILED (see the messages above); run again with --functions-only"; warn "Deploying the functions failed."; fi
fi

# ---------------------------------------------------------------- 8. summary
head1 "Summary$([[ $DRY_RUN -eq 1 ]] && echo ' of the dry run (nothing was changed)')"
if [[ "$VM_MODE" == create ]]; then
  say "  VM:          $VMID \"$VM_NAME\" at ${VM_IP%/*}"
  say "  Log in:      $SSH_HINT"
else say "  VM:          $VM_TARGET"; fi
if [[ $FUNCTIONS_ONLY -eq 0 ]]; then
  say "  NAS:         $([[ "$NAS_KIND" == nfs ]] && echo "$NAS_HOST:$NAS_PATH" || echo "//$NAS_HOST/$NAS_PATH") at /mnt/nas/drone"
  say "  Watcher:     ${WATCHER_STATE:-would be started after its connection check}"
  say "  ntfy topic:  $NTFY_TOPIC  (subscribe to it in the ntfy app, server ntfy.sh)"
fi
say "  Functions:   $FN_STATE"
[[ "$DEPLOY_FUNCTIONS" == yes ]] && say "  Webhook URL: https://${SUPABASE_URL#https://}/functions/v1/stripe-webhook"
say "  Answers:     $CONF$([[ "${SAVE_SECRETS:-yes}" == yes ]] && echo ' (includes keys; root only)' || echo ' (keys not saved)')"
say
say "  Next:"
[[ "$DEPLOY_FUNCTIONS" == yes && -z "${STRIPE_WEBHOOK_SECRET-}" ]] && \
  say "   - Add the webhook URL in Stripe (build book step 9), then: bash setup/install-proxmox.sh --functions-only"
say "   - Watch it work:   $SSH_HINT sudo journalctl -u gomapping-watcher -f"
say "   - Test every link: $SSH_HINT sudo gomapping check"
say "   - Change answers:  bash setup/install-proxmox.sh --reconfigure"
[[ $DRY_RUN -eq 1 || "${WATCHER_STATE:-running}" == running ]] || exit 2
exit 0
