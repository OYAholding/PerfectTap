#!/usr/bin/env bash
# Function drift check (local Supabase only). Snapshots every public/private/legacy
# function at the production head, applies the newer migrations, snapshots again
# and runs function_drift_check.py.
#   SUPABASE_WORKDIR=<dir with supabase/> PROD_HEAD=20261129120000 scripts/qa/function_drift_check.sh
set -euo pipefail
WORKDIR="${SUPABASE_WORKDIR:-.}"
HEAD="${PROD_HEAD:-20261129120000}"
DB="$(supabase status --workdir "$WORKDIR" -o env 2>/dev/null | sed -n 's/^DB_URL="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p')"
[[ "$DB" == *127.0.0.1* || "$DB" == *localhost* ]] || { echo "REFUSING: not a local database ($DB)" >&2; exit 2; }
OUT="$(mktemp -d)"
snap() {
  psql "$DB" -X -qtA -v ON_ERROR_STOP=1 -c "select string_agg('-- FN '||n.nspname||'.'||p.proname||'('||pg_get_function_identity_arguments(p.oid)||E')\n'||pg_get_functiondef(p.oid), E'\n' order by n.nspname, p.proname, pg_get_function_identity_arguments(p.oid)) from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname in ('public','private','legacy') and p.prokind = 'f'" > "$1"
}
supabase db reset --workdir "$WORKDIR" --version "$HEAD" >/dev/null
snap "$OUT/before.sql"
supabase migration up --workdir "$WORKDIR" --local >/dev/null
snap "$OUT/after.sql"
python3 -I "$(dirname "$0")/function_drift_check.py" "$OUT/before.sql" "$OUT/after.sql" "$(dirname "$0")/function_drift_allowlist.txt"
