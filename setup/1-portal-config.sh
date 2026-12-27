#!/usr/bin/env bash
# Step 6 of the build book. Run on your own computer, from anywhere.
# Puts your Supabase project address and public (anon) key into js/config.js.
# The anon key is meant to be public. Never paste the service role key here.
set -euo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
cfg="$here/js/config.js"

read -r -p "Supabase project URL (https://xxxx.supabase.co): " url
read -r -p "Supabase anon / publishable key: " key
url="${url%/}"

if [[ ! "$url" =~ ^https://[a-z0-9-]+\.supabase\.co$ ]]; then
  echo "That doesn't look like a Supabase project URL." >&2; exit 1
fi
if [[ "$key" == *service_role* || "$key" == sb_secret_* ]]; then
  echo "That's a secret key. Use the anon / publishable key." >&2; exit 1
fi
if [[ ! "$key" =~ ^[A-Za-z0-9._-]+$ ]]; then
  echo "The key has characters a key shouldn't have. Copy it again." >&2; exit 1
fi

python3 - "$cfg" "$url" "$key" <<'PY'
import re, sys
path, url, key = sys.argv[1:]
s = open(path, encoding="utf-8").read()
s = re.sub(r"SUPABASE_URL: '[^']*'", f"SUPABASE_URL: '{url}'", s, count=1)
s = re.sub(r"SUPABASE_ANON_KEY: '[^']*'", f"SUPABASE_ANON_KEY: '{key}'", s, count=1)
open(path, "w", encoding="utf-8").write(s)
PY
echo "Updated $cfg"
grep -E "SUPABASE_(URL|ANON_KEY)" "$cfg"
