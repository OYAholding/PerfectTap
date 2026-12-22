#!/usr/bin/env bash
# SUPERSEDED by f_upgrade_1_2_0_to_1_2_1.sh (same seed and assertions, all 1.2.1
# migrations). This one holds back a single migration, so it only fits a checkout
# where avatar_ownership is the newest; it is not run in CI.
# Upgrade test for 20261210100000_avatar_ownership.sql (plan V3 §5, addendum §1.3):
# proves historical ownership is preserved on a database that ALREADY holds
# 1.2.0-era data, and that the migration repairs nothing destructively.
#
# Usage: avatar_ownership_upgrade.sh <workdir>
#   <workdir> contains supabase/ (config.toml + migrations) of an ISOLATED local
#   stack that is already started (`supabase --workdir <workdir> start`). Ports and
#   keys are read from `supabase status`; nothing assumes 556xx. LOCAL ONLY.
#
# Steps: hold the migration aside → db reset (migrations up to 20261204120000) →
# seed 1.2.0-era data → hash every pre-existing row + capture v1 boards (SQL and
# REST bytes) → restore → `supabase migration up --local` → assertions (TAP).
# The SQL steps are *.psql (psql scripts with :variables), so `supabase test db`
# — which runs every *.sql under supabase/tests — does not pick them up.
set -euo pipefail
WD="$(cd "${1:?usage: $0 <workdir>}" && pwd)"
HERE="$(cd "$(dirname "$0")" && pwd)"
MIG=20261210100000_avatar_ownership.sql
SB=(supabase --workdir "$WD")
HOLD="$WD/.held_migrations"
OUT="${UPGRADE_OUT:-$(mktemp -d)}"

STATUS=$("${SB[@]}" status -o json 2>/dev/null)
DB_URL=$(echo "$STATUS" | python3 -c 'import json,sys; print(json.load(sys.stdin)["DB_URL"])')
API=$(echo "$STATUS" | python3 -c 'import json,sys; print(json.load(sys.stdin)["API_URL"])')
KEY=$(echo "$STATUS" | python3 -c 'import json,sys; print(json.load(sys.stdin)["PUBLISHABLE_KEY"])')
case "$DB_URL$API" in *127.0.0.1*|*localhost*) ;; *) echo "local stacks only" >&2; exit 2;; esac
case "$DB_URL$API" in *[!0-9]5562[0-9]*) echo "refusing the shared 556xx stack; use an isolated one" >&2; exit 2;; esac
[ -f "$WD/supabase/migrations/$MIG" ] || { echo "missing $MIG in $WD" >&2; exit 2; }

mkdir -p "$HOLD"
restore() { [ -f "$HOLD/$MIG" ] && mv "$HOLD/$MIG" "$WD/supabase/migrations/$MIG"; rmdir "$HOLD" 2>/dev/null || true; }
trap restore EXIT
mv "$WD/supabase/migrations/$MIG" "$HOLD/$MIG"

echo "== reset to the 1.2.0 head (without $MIG)"
"${SB[@]}" db reset --local >/dev/null 2>&1
PSQL=(psql "$DB_URL" -X -q -v ON_ERROR_STOP=1)
[ "$("${PSQL[@]}" -tAc "select to_regclass('private.avatar_catalog') is null")" = t ] || { echo "migration already present" >&2; exit 1; }

echo "== viewer account through the real Auth API"
SIGNUP=$(curl -sf "$API/auth/v1/signup" -H "apikey: $KEY" -H 'Content-Type: application/json' -d '{}')
TOKEN=$(echo "$SIGNUP" | python3 -c 'import json,sys; print(json.load(sys.stdin)["access_token"])')
VIEWER=$(echo "$SIGNUP" | python3 -c 'import json,sys; print(json.load(sys.stdin)["user"]["id"])')
rpc() { curl -sf "$API/rest/v1/rpc/$1" -H "apikey: $KEY" -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' -d "$2"; }
rpc save_profile '{"p":{"username":"viewer_up"}}' >/dev/null

echo "== seed 1.2.0-era data"
"${PSQL[@]}" -v viewer="$VIEWER" -f "$HERE/seed_1_2_0.psql"
echo "== hash pre-existing rows + v1 boards"
"${PSQL[@]}" -v viewer="$VIEWER" -f "$HERE/snapshot_pre.psql"
rpc get_leaderboard '{"p_mode":"classic","p_limit":20}' > "$OUT/v1_board_pre.json"
rpc get_period_leaderboard '{"p_period":"week","p_mode":"classic","p_limit":20}' > "$OUT/v1_period_pre.json"

echo "== apply $MIG (migration up)"
restore
"${SB[@]}" migration up --local
[ "$("${PSQL[@]}" -tAc "select to_regclass('private.avatar_catalog') is not null")" = t ]

rpc get_leaderboard '{"p_mode":"classic","p_limit":20}' > "$OUT/v1_board_post.json"
rpc get_period_leaderboard '{"p_period":"week","p_mode":"classic","p_limit":20}' > "$OUT/v1_period_post.json"

echo "== assertions"
REST_OK=ok
for f in v1_board v1_period; do
  if cmp -s "$OUT/${f}_pre.json" "$OUT/${f}_post.json" && [ "$(cat "$OUT/${f}_pre.json")" != "[]" ]; then
    echo "ok - REST $f bytes identical and non-empty: $(cat "$OUT/${f}_post.json")"
  else
    echo "not ok - REST $f changed or empty: pre=$(cat "$OUT/${f}_pre.json") post=$(cat "$OUT/${f}_post.json")"; REST_OK=fail
  fi
done
"${PSQL[@]}" -tA -v viewer="$VIEWER" -f "$HERE/assert_post.psql" | grep -v '^$' | tee "$OUT/tap.txt"
NOT_OK=$(grep -c '^not ok' "$OUT/tap.txt" || true)
PLANNED=$(sed -n 's/^1\.\.\([0-9]*\)$/\1/p' "$OUT/tap.txt")
RAN=$(grep -cE '^(ok|not ok) ' "$OUT/tap.txt" || true)
echo "SQL assertions: planned=$PLANNED ran=$RAN failed=$NOT_OK; REST byte checks: $REST_OK"
[ "$NOT_OK" = 0 ] && [ "$PLANNED" = "$RAN" ] && [ "$REST_OK" = ok ]
