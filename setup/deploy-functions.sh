#!/usr/bin/env bash
# Runs inside the processing VM, as root, when the installer is asked to deploy the
# Supabase server functions. Reads /etc/gomapping/functions.env (written by
# setup/install-proxmox.sh, root only) and deletes it when done, so the access token
# and Stripe keys don't stay on the VM.
#
# Installs the Supabase CLI (checksum checked) if it's missing, stores the
# functions' secrets in Supabase, and deploys r2-sign, payments and stripe-webhook.
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "Run as root (sudo)." >&2; exit 1; }
src="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
envf=/etc/gomapping/functions.env
work="$(mktemp -d /root/gomapping-fn.XXXX)"
cleanup() { rm -f "$envf"; rm -rf "$work"; }
trap cleanup EXIT
[[ -f "$envf" ]] || { echo "$envf is missing. Run the installer on the Proxmox host." >&2; exit 1; }

declare -A V=()
while IFS= read -r line || [[ -n "$line" ]]; do
  [[ "$line" =~ ^([A-Z0-9_]+)=(.*)$ ]] && V["${BASH_REMATCH[1]}"]="${BASH_REMATCH[2]}"
done < "$envf"
for k in SUPABASE_ACCESS_TOKEN SUPABASE_REF PORTAL_URL ALLOWED_ORIGIN R2_ACCOUNT_ID R2_ACCESS_KEY_ID R2_SECRET_ACCESS_KEY R2_BUCKET STRIPE_SECRET_KEY; do
  [[ -n "${V[$k]:-}" ]] || { echo "$k is missing from $envf." >&2; exit 1; }
done

echo "== [vm] Supabase CLI"
if ! command -v supabase >/dev/null; then
  base=https://github.com/supabase/cli/releases
  url="$(curl -fsS -o /dev/null -w '%{redirect_url}' "$base/latest/download/supabase_linux_amd64.tar.gz")"
  ver="$(sed -n 's#.*/download/v\([0-9][0-9.]*\)/.*#\1#p' <<< "$url")"
  [[ -n "$ver" ]] || { echo "Couldn't find the latest Supabase CLI release." >&2; exit 1; }
  curl -fsSL -o "$work/cli.tgz" "$base/download/v$ver/supabase_linux_amd64.tar.gz"
  curl -fsSL -o "$work/checksums.txt" "$base/download/v$ver/checksums.txt"
  want="$(awk -v f="supabase_${ver}_linux_amd64.tar.gz" '$2==f{print $1}' "$work/checksums.txt")"
  [[ -n "$want" && "$(sha256sum "$work/cli.tgz" | awk '{print $1}')" == "$want" ]] || { echo "The Supabase CLI download doesn't match its checksum." >&2; exit 1; }
  tar -xzf "$work/cli.tgz" -C "$work" supabase
  install -m 755 "$work/supabase" /usr/local/bin/supabase
fi
echo "  supabase $(supabase --version)"

export SUPABASE_ACCESS_TOKEN="${V[SUPABASE_ACCESS_TOKEN]}"
ref="${V[SUPABASE_REF]}"
# Newer CLIs pick the project with --remote=REF and need --yes when nobody can answer;
# older ones take --project-ref.
help="$(supabase functions deploy --help 2>&1 || true)"
if grep -q -- '--remote' <<< "$help"; then target=(--remote="$ref"); else target=(--project-ref "$ref"); fi
yes=(); grep -q -- '--yes' <<< "$help" && yes=(--yes)
api=(); grep -q -- '--use-api' <<< "$help" && api=(--use-api)

echo "== [vm] Storing the functions' secrets in Supabase"
mkdir -p "$work/proj/supabase"
cp -R "$src/supabase/functions" "$work/proj/supabase/functions"
{
  for k in PORTAL_URL ALLOWED_ORIGIN R2_ACCOUNT_ID R2_ACCESS_KEY_ID R2_SECRET_ACCESS_KEY R2_BUCKET STRIPE_SECRET_KEY STRIPE_WEBHOOK_SECRET; do
    [[ -n "${V[$k]:-}" ]] && printf '%s=%s\n' "$k" "${V[$k]}"
  done
} > "$work/secrets.env"
chmod 600 "$work/secrets.env"
supabase secrets set "${target[@]}" "${yes[@]}" --workdir "$work/proj" --env-file "$work/secrets.env"
[[ -z "${V[STRIPE_WEBHOOK_SECRET]:-}" ]] && echo "  (no webhook secret yet: add it with --functions-only after build book step 9)"

echo "== [vm] Deploying the functions"
supabase functions deploy r2-sign  "${target[@]}" "${yes[@]}" "${api[@]}" --workdir "$work/proj"
supabase functions deploy payments "${target[@]}" "${yes[@]}" "${api[@]}" --workdir "$work/proj"
# Stripe can't sign in to Supabase, so this one takes calls without a login and
# checks Stripe's signature itself instead.
supabase functions deploy stripe-webhook --no-verify-jwt "${target[@]}" "${yes[@]}" "${api[@]}" --workdir "$work/proj"
echo "  ok: r2-sign, payments and stripe-webhook deployed"
echo "  Webhook address for Stripe: https://$ref.supabase.co/functions/v1/stripe-webhook"
