#!/usr/bin/env bash
# Agent F (1.2.1 Wave 3 QA): full 1.2.0 → 1.2.1 upgrade test.
#
# Same method as avatar_ownership_upgrade.sh (B4), but ALL 1.2.1 migrations are
# held aside, so the reset stops exactly at the 1.2.0 head (20261204120000):
#   reset to 1.2.0 → seed 1.2.0-era data → hash rows + v1 boards (SQL + REST
#   bytes) → restore the five 1.2.1 migrations → `migration up` →
#   assert_post.psql (B4, 52 tests: no row changed, avatar ownership, v1 boards)
#   → f_integrity_post.psql (17 tests: push path and status RPC write nothing
#   outside their own tables; default ACLs, sequences, definer search_path)
#   → REST exposure probes of the push objects → the 1.2.0 leaderboard decoder
#   (decoder_compat_1_2_0.swift) on the post-upgrade v1 REST bytes.
#
# Usage: f_upgrade_1_2_0_to_1_2_1.sh <workdir>   (ISOLATED, already started stack;
# refuses the shared 556xx stack and anything not on localhost). LOCAL ONLY.
set -euo pipefail
WD="$(cd "${1:?usage: $0 <workdir>}" && pwd)"
HERE="$(cd "$(dirname "$0")" && pwd)"
MIGS=(20261210100000_avatar_ownership.sql 20261211100000_economy_event_status.sql 20261212100000_push_notifications.sql 20261213100000_push_wake_pg_net.sql 20261220100000_push_first_enable.sql)
SB=(supabase --workdir "$WD")
HOLD="$WD/.held_migrations"
OUT="${UPGRADE_OUT:-$(mktemp -d)}"
mkdir -p "$OUT"

STATUS=$("${SB[@]}" status -o json 2>/dev/null)
j() { echo "$STATUS" | python3 -c "import json,sys; print(json.load(sys.stdin)[\"$1\"])"; }
DB_URL=$(j DB_URL); API=$(j API_URL); KEY=$(j PUBLISHABLE_KEY)
case "$DB_URL$API" in *127.0.0.1*|*localhost*) ;; *) echo "local stacks only" >&2; exit 2;; esac
case "$DB_URL$API" in *[!0-9]556[0-9][0-9]*|*[!0-9]557[0-9][0-9]*) echo "refusing a shared stack (556xx/557xx)" >&2; exit 2;; esac
for m in "${MIGS[@]}"; do [ -f "$WD/supabase/migrations/$m" ] || { echo "missing $m in $WD" >&2; exit 2; }; done
[ "$(ls "$WD/supabase/migrations" | sort | tail -1)" = "${MIGS[${#MIGS[@]}-1]}" ] || { echo "unexpected migration after ${MIGS[${#MIGS[@]}-1]}" >&2; exit 2; }

mkdir -p "$HOLD"
restore() { for m in "${MIGS[@]}"; do [ -f "$HOLD/$m" ] && mv "$HOLD/$m" "$WD/supabase/migrations/$m"; done; rmdir "$HOLD" 2>/dev/null || true; }
trap restore EXIT
for m in "${MIGS[@]}"; do mv "$WD/supabase/migrations/$m" "$HOLD/$m"; done

echo "== reset to the 1.2.0 head ($(ls "$WD/supabase/migrations" | sort | tail -1))"
"${SB[@]}" db reset --local >/dev/null 2>&1
PSQL=(psql "$DB_URL" -X -q -v ON_ERROR_STOP=1)
[ "$("${PSQL[@]}" -tAc "select to_regclass('private.avatar_catalog') is null and to_regclass('private.push_bindings') is null and to_regprocedure('public.get_economy_event_status(uuid)') is null and to_regprocedure('public.init_push_preferences()') is null")" = t ] \
  || { echo "1.2.1 objects already present after reset" >&2; exit 1; }

echo "== viewer account through the real Auth API"
SIGNUP=$(curl -sf "$API/auth/v1/signup" -H "apikey: $KEY" -H 'Content-Type: application/json' -d '{}')
TOKEN=$(echo "$SIGNUP" | python3 -c 'import json,sys; print(json.load(sys.stdin)["access_token"])')
VIEWER=$(echo "$SIGNUP" | python3 -c 'import json,sys; print(json.load(sys.stdin)["user"]["id"])')
rpc() { curl -sf "$API/rest/v1/rpc/$1" -H "apikey: $KEY" -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' -d "$2"; }
rpc save_profile '{"p":{"username":"viewer_up"}}' >/dev/null

echo "== seed 1.2.0-era data"
"${PSQL[@]}" -v viewer="$VIEWER" -f "$HERE/seed_1_2_0.psql"
echo "== hash pre-existing rows + v1 boards"
"${PSQL[@]}" -v viewer="$VIEWER" -f "$HERE/snapshot_pre.psql" > "$OUT/pre_hash.txt"
rpc get_leaderboard '{"p_mode":"classic","p_limit":20}' > "$OUT/v1_board_pre.json"
rpc get_period_leaderboard '{"p_period":"week","p_mode":"classic","p_limit":20}' > "$OUT/v1_period_pre.json"

echo "== apply the five 1.2.1 migrations (migration up)"
restore
"${SB[@]}" migration up --local
[ "$("${PSQL[@]}" -tAc "select to_regclass('private.avatar_catalog') is not null and to_regclass('private.push_bindings') is not null and to_regprocedure('public.get_economy_event_status(uuid)') is not null and to_regprocedure('public.init_push_preferences()') is not null")" = t ]

rpc get_leaderboard '{"p_mode":"classic","p_limit":20}' > "$OUT/v1_board_post.json"
rpc get_period_leaderboard '{"p_period":"week","p_mode":"classic","p_limit":20}' > "$OUT/v1_period_post.json"

echo "== assertions"
REST_OK=ok
for f in v1_board v1_period; do
  if cmp -s "$OUT/${f}_pre.json" "$OUT/${f}_post.json" && [ "$(cat "$OUT/${f}_pre.json")" != "[]" ]; then
    echo "ok - REST $f bytes identical and non-empty (sha256 $(shasum -a 256 < "$OUT/${f}_post.json" | cut -c1-16))"
  else
    echo "not ok - REST $f changed or empty"; REST_OK=fail
  fi
done
tap() { # file label
  "${PSQL[@]}" -tA -v viewer="$VIEWER" -f "$1" | grep -v '^$' | tee "$OUT/$2.txt" | grep -E '^(not )?ok|^1\.\.|^#' || true
  local planned ran bad
  planned=$(sed -n 's/^1\.\.\([0-9]*\)$/\1/p' "$OUT/$2.txt"); ran=$(grep -cE '^(ok|not ok) ' "$OUT/$2.txt" || true)
  bad=$(grep -c '^not ok' "$OUT/$2.txt" || true)
  echo "$2: planned=$planned ran=$ran failed=$bad"
  [ "$bad" = 0 ] && [ "$planned" = "$ran" ]
}
B4_OK=ok; tap "$HERE/assert_post.psql" b4_assert_post || B4_OK=fail
F_OK=ok; tap "$HERE/f_integrity_post.psql" f_integrity_post || F_OK=fail

echo "== REST exposure of push objects (anon key and an authenticated user)"
EXP_OK=ok
code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
for t in push_bindings push_installations push_challenges apns_provider_token push_deliveries; do
  c=$(code "$API/rest/v1/$t?select=*" -H "apikey: $KEY" -H "Authorization: Bearer $TOKEN")
  case "$c" in 200|206) echo "not ok - table $t readable over REST ($c)"; EXP_OK=fail;; *) echo "ok - table $t not exposed ($c)";; esac
done
for f in push_claim_deliveries apns_token_acquire push_sweep push_pop_stats push_complete_delivery; do
  c=$(code -X POST "$API/rest/v1/rpc/$f" -H "apikey: $KEY" -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' -d '{}')
  case "$c" in 200|204) echo "not ok - dispatcher RPC $f callable by authenticated ($c)"; EXP_OK=fail;; *) echo "ok - dispatcher RPC $f refused for authenticated ($c)";; esac
done
c=$(code -X POST "$API/rest/v1/rpc/register_push_device" -H "apikey: $KEY" -H 'Content-Type: application/json' \
      -d "{\"p_token\":\"$(printf 'ab%.0s' $(seq 32))\",\"p_apns_env\":\"production\"}")
case "$c" in 200) echo "not ok - anon can register a push device"; EXP_OK=fail;; *) echo "ok - anon cannot register ($c)";; esac
# pg_net leaves its tables (they hold the dispatch secret until sent) readable by PUBLIC in SQL;
# the API must not offer schema net to anon or authenticated (PGRST106, HTTP 406).
for who in anon authenticated; do
  AUTH=(-H "apikey: $KEY"); [ "$who" = authenticated ] && AUTH+=(-H "Authorization: Bearer $TOKEN")
  for t in http_request_queue _http_response; do
    r=$(curl -s -w ' %{http_code}' "$API/rest/v1/$t?select=*" "${AUTH[@]}" -H 'Accept-Profile: net')
    case "$r" in *PGRST106*" 406") echo "ok - net.$t not reachable over REST as $who (406 PGRST106)";; *) echo "not ok - net.$t as $who: HTTP ${r##* }"; EXP_OK=fail;; esac
  done
  r=$(curl -s -w ' %{http_code}' -X POST "$API/rest/v1/rpc/http_post" "${AUTH[@]}" -H 'Content-Profile: net' -H 'Content-Type: application/json' -d '{"url":"http://127.0.0.1:9/"}')
  case "$r" in *PGRST106*" 406") echo "ok - net.http_post not callable over REST as $who (406 PGRST106)";; *) echo "not ok - net.http_post as $who: HTTP ${r##* }"; EXP_OK=fail;; esac
done
g=$(curl -s "$API/graphql/v1" -H "apikey: $KEY" -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
      -d '{"query":"{ __schema { types { name } queryType { fields { name } } } }"}' || true)
if echo "$g" | grep -qi 'push\|apns'; then echo "not ok - GraphQL schema mentions push/apns"; EXP_OK=fail
else echo "ok - GraphQL introspection shows no push/apns object (bytes=${#g})"; fi

echo "== 1.2.0 leaderboard decoder on the post-upgrade v1 REST bytes"
DEC_OK=ok
swift "$HERE/../integration/decoder_compat_1_2_0.swift" "$OUT/v1_board_post.json" | tail -1 || DEC_OK=fail
# Informational: the period board shares the {username, score} shape in 1.2.0 (not a gate).
swift "$HERE/../integration/decoder_compat_1_2_0.swift" "$OUT/v1_period_post.json" | tail -1 || echo "info - period board not decodable by the v1 Row decoder"

echo "SUMMARY rest_bytes=$REST_OK b4_assert=$B4_OK f_integrity=$F_OK exposure=$EXP_OK decoder_1_2_0=$DEC_OK"
[ "$REST_OK" = ok ] && [ "$B4_OK" = ok ] && [ "$F_OK" = ok ] && [ "$EXP_OK" = ok ] && [ "$DEC_OK" = ok ]
