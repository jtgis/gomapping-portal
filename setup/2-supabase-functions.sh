#!/usr/bin/env bash
# Steps 7 and 8 of the build book. Run on your own computer, from anywhere.
# Needs the Supabase CLI (https://supabase.com/docs/guides/cli) and that you
# have run `supabase login` once.
#
# Stores the secrets the three server functions need, then deploys them:
#   r2-sign         upload and download links for Cloudflare R2
#   payments        makes the Stripe payment page for a bill
#   stripe-webhook  hears from Stripe when a bill is paid
# Secrets are typed in (not echoed) and go straight to Supabase. Nothing is
# written to disk. Run it again any time to change a secret or redeploy.
set -euo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
cd "$here"
command -v supabase >/dev/null || { echo "Install the Supabase CLI first." >&2; exit 1; }

read -r -p "Supabase project ref (the xxxx in https://xxxx.supabase.co): " ref
read -r -p "Portal address [https://drone.gomapping.ca/]: " portal
portal="${portal:-https://drone.gomapping.ca/}"
[[ "$portal" == */ ]] || portal="$portal/"
origin="${portal%/}"

supabase link --project-ref "$ref"

ask_secret() {            # ask_secret NAME "prompt"  (blank keeps what Supabase already has)
  local v
  read -r -s -p "$2: " v; echo
  if [[ -n "$v" ]]; then args+=("$1=$v"); fi
}

args=("PORTAL_URL=$portal" "ALLOWED_ORIGIN=$origin")
echo "Leave any of these blank to keep the value already stored."
read -r -p "R2 account ID: " r2acct
[[ -n "$r2acct" ]] && args+=("R2_ACCOUNT_ID=$r2acct")
read -r -p "R2 bucket name [gomapping-portal]: " bucket
args+=("R2_BUCKET=${bucket:-gomapping-portal}")
ask_secret R2_ACCESS_KEY_ID "R2 access key ID"
ask_secret R2_SECRET_ACCESS_KEY "R2 secret access key"
ask_secret STRIPE_SECRET_KEY "Stripe secret key (sk_test_... first, sk_live_... later)"
ask_secret STRIPE_WEBHOOK_SECRET "Stripe webhook signing secret (whsec_..., blank on the first run)"

supabase secrets set "${args[@]}"
unset args

supabase functions deploy r2-sign
supabase functions deploy payments
# Stripe can't sign in to Supabase, so this one takes calls without a login and
# checks Stripe's signature itself instead.
supabase functions deploy stripe-webhook --no-verify-jwt

echo
echo "Done. Your Stripe webhook address is:"
echo "  https://$ref.supabase.co/functions/v1/stripe-webhook"
echo "Add it in Stripe (build book step 9), then run this script again with the whsec_ secret."
