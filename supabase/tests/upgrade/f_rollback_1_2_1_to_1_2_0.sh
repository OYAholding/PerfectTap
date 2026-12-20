#!/usr/bin/env bash
# 1.2.1 → 1.2.0 server rollback test (supabase/rollback/20261220_*.sql).
#
#   reset to the 1.2.0 head → seed → probe the 1.2.0 RPCs over REST (point 1:
#   before) → snapshot catalog + rows → five 1.2.1 migrations → catalog diff →
#   probe (point 2: after the migrations) → push + avatar activity →
#   containment ×2 → re-enable ×2 → containment → avatar rollback ×2 →
#   catalog and rows against the 1.2.0 snapshot → probe (point 3: after the
#   rollback) → 1.2.1 RPCs still callable → re-enable after the rollback →
#   back to the rolled-back state.
#
# Each probe uses two fresh accounts and the same calls; the answers, with ids,
# times and codes masked, must be EQUAL at the three points (stricter than shape).
#
# Usage: f_rollback_1_2_1_to_1_2_0.sh <workdir>   (ISOLATED, already started stack;
# refuses 556xx / 557xx and anything not local). The rollback files come from
# <workdir>/supabase/rollback. LOCAL ONLY.
set -euo pipefail
WD="$(cd "${1:?usage: $0 <workdir>}" && pwd)"
HERE="$(cd "$(dirname "$0")" && pwd)"
RB="$WD/supabase/rollback"
MIGS=(20261210100000_avatar_ownership.sql 20261211100000_economy_event_status.sql 20261212100000_push_notifications.sql 20261213100000_push_wake_pg_net.sql 20261220100000_push_first_enable.sql)
SB=(supabase --workdir "$WD")
HOLD="$WD/.held_migrations"
OUT="${ROLLBACK_OUT:-$(mktemp -d)}"
mkdir -p "$OUT"

STATUS=$("${SB[@]}" status -o json 2>/dev/null)
j() { echo "$STATUS" | python3 -c "import json,sys; print(json.load(sys.stdin)[\"$1\"])"; }
DB_URL=$(j DB_URL); API=$(j API_URL); KEY=$(j PUBLISHABLE_KEY)
for u in "$DB_URL" "$API"; do case "$u" in *127.0.0.1*|*localhost*) ;; *) echo "local stacks only" >&2; exit 2;; esac; done
case "$DB_URL$API" in *[!0-9]556[0-9][0-9]*|*[!0-9]557[0-9][0-9]*) echo "refusing a shared stack (556xx/557xx)" >&2; exit 2;; esac
for m in "${MIGS[@]}"; do [ -f "$WD/supabase/migrations/$m" ] || { echo "missing $m in $WD" >&2; exit 2; }; done
[ "$(ls "$WD/supabase/migrations" | sort | tail -1)" = "${MIGS[${#MIGS[@]}-1]}" ] || { echo "unexpected migration after ${MIGS[${#MIGS[@]}-1]}" >&2; exit 2; }
for f in push_containment push_reenable avatar_ownership_rollback pre_upgrade_snapshot player_data_check avatar_restore; do [ -f "$RB/20261220_$f.sql" ] || { echo "missing rollback file $f in $RB" >&2; exit 2; }; done

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "ok - $1"; }
bad() { FAIL=$((FAIL + 1)); echo "not ok - $1"; }
PSQL=(psql "$DB_URL" -X -q -v ON_ERROR_STOP=1)
q() { "${PSQL[@]}" -tA -c "$1"; }
is() { # label, SQL (one text value), expected
  local got; got=$(q "$2" 2>&1) || true
  if [ "$got" = "$3" ]; then ok "$1"; else bad "$1"; printf '#   got:      %s\n#   expected: %s\n' "$got" "$3"; fi
}
rollback_file() { # name → runs supabase/rollback/20261220_<name>.sql like an operator
  "${PSQL[@]}" -v operator=rollback-test -v ticket=RB-1 -v reason='local rollback test' -f "$RB/20261220_$1.sql" > "$OUT/$1.$2.txt" 2>&1
}
run_rb() { if rollback_file "$1" "$2"; then ok "$1 ($2) commits"; else bad "$1 ($2) fails"; sed 's/^/#   /' "$OUT/$1.$2.txt"; fi; }
as_user() { # uid, SQL; committed, authenticated role
  "${PSQL[@]}" -tA <<EOF
begin;
select set_config('request.jwt.claims', json_build_object('sub', '$1', 'role', 'authenticated')::text, true) \g /dev/null
set local role authenticated;
$2
commit;
EOF
}

signup() { # sets NEW_TOKEN, NEW_UID (a real Auth account)
  local s; s=$(curl -sf "$API/auth/v1/signup" -H "apikey: $KEY" -H 'Content-Type: application/json' -d '{}')
  NEW_TOKEN=$(echo "$s" | python3 -c 'import json,sys; print(json.load(sys.stdin)["access_token"])')
  NEW_UID=$(echo "$s" | python3 -c 'import json,sys; print(json.load(sys.stdin)["user"]["id"])')
}
rest() { # token, path, [json body] → "<body>\n<http status>"
  local a=(-s -w '\n%{http_code}' "$API/rest/v1/$2" -H "apikey: $KEY" -H "Authorization: Bearer $1")
  if [ $# -gt 2 ]; then a+=(-H 'Content-Type: application/json' -d "$3"); fi
  curl "${a[@]}"
}

# ---------------------------------------------------------------- 1.2.0 probe
probe() { # stage tag (lower case letters)
  local s=$1 d="$OUT/probe_$1" n=0 ta tb a b code id inv duel
  rm -rf "$d"; mkdir -p "$d"
  signup; ta=$NEW_TOKEN; a=$NEW_UID; signup; tb=$NEW_TOKEN; b=$NEW_UID
  step() { # name, token, path, [body] → BODY
    n=$((n + 1)); local f; f="$d/$(printf '%02d' $n)_$1.out"; shift
    rest "$@" > "$f"; BODY=$(sed '$d' "$f")
    case "$(tail -1 "$f")" in 2??) ;; *) STEP_BAD="$STEP_BAD $(basename "$f" .out)=$(tail -1 "$f")";; esac
  }
  str() { echo "$BODY" | python3 -c "import json,sys; v=json.load(sys.stdin); print(v$1)"; }
  STEP_BAD=""
  # The app creates its own friend code (6 characters) and sends it with the profile.
  code=$(python3 -c 'import secrets; print("".join(secrets.choice("ABCDEFGHJKLMNPQRSTUVWXYZ23456789") for _ in range(6)))')
  step save_profile_a "$ta" rpc/save_profile "{\"p\":{\"username\":\"pa_$s\",\"avatar\":\"avatar_default\",\"equipped_avatar\":\"avatar_default\",\"stats\":{\"gamesPlayed\":3}}}"
  step save_profile_b "$tb" rpc/save_profile "{\"p\":{\"username\":\"pb_$s\",\"friend_code\":\"$code\",\"avatar\":\"avatar_default\",\"equipped_avatar\":\"avatar_default\"}}"
  step get_my_profile_a "$ta" rpc/get_my_profile '{}'
  step get_my_profile_b "$tb" rpc/get_my_profile '{}'; code=$(str '["friend_code"]')
  step is_username_available "$ta" rpc/is_username_available "{\"p_username\":\"pb_$s\"}"
  step get_player_profiles "$ta" rpc/get_player_profiles "{\"p_ids\":[\"$b\"]}"
  step search_players "$ta" rpc/search_players "{\"p_query\":\"pb_$s\"}"
  # friends: by code → cancel; by search → accept
  step friend_request_by_code "$ta" rpc/send_friend_request "{\"p_friend_code\":\"$code\"}"; id=$(str '')
  step cancel_friend_request "$ta" rpc/cancel_friend_request "{\"p_request_id\":\"$id\"}"
  step friend_request_to "$ta" rpc/send_friend_request_to "{\"p_uid\":\"$b\"}"; id=$(str '')
  step friend_requests_inbox "$tb" "friend_requests?select=*&status=eq.pending"
  step respond_friend_request "$tb" rpc/respond_friend_request "{\"p_request_id\":\"$id\",\"p_accept\":true}"
  step friendships "$ta" "friendships?select=user_a,user_b"
  # duel: invite → accept → in progress
  step send_duel_invitation "$ta" rpc/send_duel_invitation "{\"p_to_uid\":\"$b\",\"p_mode\":\"duel\"}"; inv=$(str '["id"]')
  step duel_invitations_inbox "$tb" "duel_invitations?select=*&id=eq.$inv"
  step accept_duel_invitation "$tb" rpc/accept_duel_invitation "{\"p_invitation_id\":\"$inv\"}"; duel=$(str '')
  step mark_invitation_in_progress "$ta" rpc/mark_duel_invitation_in_progress "{\"p_invitation_id\":\"$inv\"}"
  step duel_in_progress "$ta" "duels?select=*&id=eq.$duel"
  # The played result is written directly (score plausibility is not under test).
  q "update public.duels set status = 'completed', host_score = 120, host_combo = 3, host_verified = true, host_submitted_at = now(),
       guest_score = 90, guest_combo = 2, guest_verified = true, guest_submitted_at = now(), completed_at = now() where id = '$duel'"
  step get_match_history "$ta" rpc/get_match_history '{"p_limit":10}'
  step get_recent_players "$ta" rpc/get_recent_players '{"p_limit":10}'
  step get_duel_record "$ta" rpc/get_duel_record '{}'
  step get_head_to_head "$ta" rpc/get_head_to_head "{\"p_other\":\"$b\"}"
  step send_rematch "$tb" rpc/send_rematch "{\"p_duel_id\":\"$duel\"}"; inv=$(str '["id"]')
  step reject_duel_invitation "$ta" rpc/reject_duel_invitation "{\"p_invitation_id\":\"$inv\"}"
  step send_rematch_again "$ta" rpc/send_rematch "{\"p_duel_id\":\"$duel\"}"; inv=$(str '["id"]')
  step cancel_duel_invitation "$ta" rpc/cancel_duel_invitation "{\"p_invitation_id\":\"$inv\"}"
  step block_player "$ta" rpc/block_player "{\"p_uid\":\"$b\"}"
  step get_blocked_players "$ta" rpc/get_blocked_players '{}'
  step unblock_player "$ta" rpc/unblock_player "{\"p_uid\":\"$b\"}"
  # boards v1 and the other start-up calls
  step get_leaderboard "$ta" rpc/get_leaderboard '{"p_mode":"classic","p_limit":20}'
  step get_period_leaderboard "$ta" rpc/get_period_leaderboard '{"p_period":"week","p_mode":"classic","p_limit":20}'
  step server_day "$ta" rpc/server_day '{}'
  step start_game_session "$ta" rpc/start_game_session '{"p_mode":"classic"}'
  step get_client_policy "$ta" rpc/get_client_policy '{}'
  step get_iap_sales_status "$ta" rpc/get_iap_sales_status '{}'
  step get_my_economy_state "$ta" rpc/get_my_economy_state '{}'
  if [ -z "$STEP_BAD" ]; then ok "probe $s: all $n calls of the 1.2.0 client answer 2xx"; else bad "probe $s: not 2xx:$STEP_BAD"; fi
  python3 "$HERE/f_rollback_normalize.py" "$d" "$s" > "$OUT/probe_$s.norm"
  # Account deletion (the two steps of the delete-account function).
  if q "select public.purge_account_data('$b'); delete from auth.users where id = '$b'" > /dev/null 2> "$d/delete.err" \
     && [ "$(q "select (select count(*) from public.profiles where id = '$b') || ' ' || (select host_name || '/' || guest_name from public.duels where id = '$duel')")" = "0 pa_$s/Deleted player" ]; then
    ok "probe $s: account deletion works and anonymises the opponent's history"
  else bad "probe $s: account deletion"; fi
}
same_probe() { # a b
  if diff "$OUT/probe_$1.norm" "$OUT/probe_$2.norm" > "$OUT/probe_$1_$2.diff"; then ok "1.2.0 answers at '$2' equal '$1' (same keys, types and values, masked ids/times)"
  else bad "1.2.0 answers differ between '$1' and '$2'"; cut -c1-600 "$OUT/probe_$1_$2.diff" | sed 's/^/#   /'; fi
}
direct_avatar() { rest "$1" "profiles?select=username,avatar&limit=1" | tail -1; }

mkdir -p "$HOLD"
restore() { for m in "${MIGS[@]}"; do [ -f "$HOLD/$m" ] && mv "$HOLD/$m" "$WD/supabase/migrations/$m"; done; rmdir "$HOLD" 2>/dev/null || true; }
trap restore EXIT
for m in "${MIGS[@]}"; do mv "$WD/supabase/migrations/$m" "$HOLD/$m"; done
echo "== reset to the 1.2.0 head ($(ls "$WD/supabase/migrations" | sort | tail -1)) and seed"
"${SB[@]}" db reset --local >/dev/null 2>&1
is "no 1.2.1 object exists at the start" "select to_regclass('private.avatar_catalog') is null and to_regclass('private.push_bindings') is null" t
signup; VIEWER=$NEW_UID; VTOKEN=$NEW_TOKEN
rest "$VTOKEN" rpc/save_profile '{"p":{"username":"viewer_up"}}' > /dev/null
"${PSQL[@]}" -v viewer="$VIEWER" -f "$HERE/seed_1_2_0.psql" > /dev/null
FORGER=b4b40000-0000-0000-0000-000000000002; GROUPB=b4b40000-0000-0000-0000-000000000003
shown() { as_user "$VIEWER" "select string_agg(p->>'avatar' || '/' || (p->>'equipped_avatar'), ' ' order by p->>'username') from public.get_player_profiles(array['$FORGER', '$GROUPB']::uuid[]) p;"; }

echo "== point 1: 1.2.0"
probe before
[ "$(direct_avatar "$VTOKEN")" = 200 ] && ok "1.2.0: profiles.avatar is readable by a signed-in player" || bad "1.2.0: profiles.avatar direct read"
SHOWN_120=$(shown)
[ "$SHOWN_120" = "avatar_ghost/avatar_ghost avatar_dragon/avatar_dragon" ] && ok "1.2.0: unowned avatars are shown as stored" || bad "1.2.0 shown avatars: $SHOWN_120"
FORGER_SAVE="select public.save_profile('{\"username\":\"legacy_forger\",\"avatar\":\"avatar_dragon\",\"equipped_avatar\":\"avatar_dragon\",\"owned_items\":[\"avatar_cool\"]}'::jsonb) is not null;"
FORGER_ROW="select jsonb_build_object('data', d.data, 'profile', to_jsonb(p) - 'updated_at') from private.profile_data d join public.profiles p on p.id = d.id where d.id = '$FORGER'"
# Control: what this save stores on 1.2.0 (rolled back, so nothing is kept).
as_user "$FORGER" "$FORGER_SAVE reset role; $FORGER_ROW; rollback; begin;" | tail -1 > "$OUT/forger_save_1_2_0.json"
# Player data to compare and to restore from (the operator runs this before the migrations).
CHECK_SQL_FILE="$RB/20261220_player_data_check.sql"
check_data() { "${PSQL[@]}" -tA "$@" | awk -F'|' 'NF == 2 { n++; if ($2 != 0) d = d $1 "=" $2 "; " } END { print n " checks: " (d == "" ? "no difference" : d) }'; }
same_data() { local got; got=$(check_data -f "$CHECK_SQL_FILE" 2>&1); [ "$got" = "7 checks: no difference" ] && ok "player data $1: items, purchases, balances, bests and duels as in the snapshot" || bad "player data $1: $got"; }
run_rb pre_upgrade_snapshot first
run_rb pre_upgrade_snapshot second
is "the snapshot holds every profile" "select (select count(*) from private.pre_upgrade_1_2_1) = (select count(*) from public.profiles)" t
is "no API role can read the snapshot" "select bool_or(has_table_privilege(r, 'private.pre_upgrade_1_2_1', 'SELECT')) from unnest(array['anon', 'authenticated', 'service_role']) r" f
"${PSQL[@]}" -f "$HERE/f_rollback_catalog.psql"
N_OBJ=$(q "select rollback_check.capture('v120')"); N_ROWS=$(q "select rollback_check.snap_rows()")
echo "# snapshot of 1.2.0: $N_OBJ catalog entries, $N_ROWS rows"

echo "== the five 1.2.1 migrations"
restore
"${SB[@]}" migration up --local > "$OUT/migration_up.txt" 2>&1 || { bad "migration up"; tail -20 "$OUT/migration_up.txt"; exit 1; }
q "select rollback_check.capture('v121')" > /dev/null
CHANGED_121='column_acl public.profiles.avatar
function private.get_blocked_players()
function private.get_match_history(integer,timestamp with time zone)
function private.get_my_profile()
function private.get_player_profiles(uuid[])
function private.get_recent_players(integer)
function private.profile_identity(uuid)
function private.search_players(text)
function private.send_rematch(uuid)'
is "the migrations change exactly these 9 objects of 1.2.0" "select string_agg(obj, E'\n' order by obj collate \"C\") from rollback_check.changed('v120', 'v121')" "$CHANGED_121"
triggers() { # enabled letter → the nine 1.2.1 triggers on 1.2.0 tables
  for t in private.legacy_claims.avatar_restore_on_legacy_claim private.profile_data.profile_data_avatar_guard private.profile_data.profile_data_avatar_legacy_capture \
           public.duel_invitations.avatar_snapshot_guard public.duel_invitations.duel_invitations_push public.duels.avatar_snapshot_guard \
           public.friend_requests.avatar_snapshot_guard public.friend_requests.friend_requests_push public.profiles.profiles_avatar_guard; do echo "trigger $t enabled=$1"; done
}
added_sql() { echo "select string_agg(obj, E'\\n' order by obj collate \"C\") from rollback_check.added_on_existing('v120', '$1')"; }
is "and add exactly nine triggers to 1.2.0 tables" "$(added_sql v121)" "$(triggers O)"
is "the migrations change no existing row" "select count(*) from rollback_check.lost_rows()" 0

same_data "after the migrations"
OWNER=b4b40000-0000-0000-0000-000000000001; BUYER=b4b40000-0000-0000-0000-000000000005
# Control: each kind of loss is detected (rolled back, nothing is kept).
LOSS=$(check_data -c "begin; set local session_replication_role = replica;
  update private.profile_data set data = jsonb_set(data, '{owned_items}', '[]') where id = '$OWNER';
  update private.economy set confirmed_balance = 0 where user_id = '$BUYER';
  delete from private.economy_events where user_id = '$BUYER';
  update public.leaderboard_scores set score = 1 where user_id = '$OWNER';
  update private.pre_upgrade_1_2_1 set purchases = '{gone}', premium_items = '{gone}', best_scores = '{\"classic\": 9999999}' where user_id = '$BUYER';
  delete from public.duels where id = 'b4b4d000-0000-0000-0000-000000000002'" -c "$(sed -e '/^begin transaction read only;$/d' -e '/^commit;$/d' -e '/^--/d' "$CHECK_SQL_FILE")" -c rollback)
echo "# control: $LOSS"
for w in 'owned item missing=1' 'purchase missing=1' 'ad removal or premium item missing=1' 'personal best lower or missing=1' 'balance lower without an economy event=1' 'leaderboard score lower or missing=1' 'completed duel missing=2'; do
  case "$LOSS" in *"$w"*) ok "the data check detects: $w";; *) bad "the data check misses: $w";; esac
done
if rollback_file pre_upgrade_snapshot late; then bad "a snapshot after the migrations must be refused"; else ok "a snapshot after the migrations is refused"; fi
if rollback_file avatar_restore early; then bad "an avatar restore with the guards on must be refused"; else ok "an avatar restore with the guards on is refused"; fi

echo "== point 2: after the migrations"
probe migrated
same_probe before migrated
[ "$(direct_avatar "$VTOKEN")" = 403 ] && ok "1.2.1: profiles.avatar direct read refused (the 1.2.0 app never reads it)" || bad "1.2.1: profiles.avatar direct read"
[ "$(shown)" = "avatar_default/avatar_default avatar_default/avatar_default" ] && ok "1.2.1: unowned avatars are shown as default" || bad "1.2.1 shown avatars: $(shown)"

echo "== push and avatar activity on 1.2.1"
# The forger saves while the guards are on; groupb never saves again.
as_user "$FORGER" "$FORGER_SAVE" > /dev/null
q "$FORGER_ROW" > "$OUT/forger_save_1_2_1.json"
DIFF=$(python3 - "$OUT/forger_save_1_2_0.json" "$OUT/forger_save_1_2_1.json" <<'PY2'
import json, sys
def walk(a, b, path=""):
    if isinstance(a, dict) and isinstance(b, dict):
        return [x for k in sorted(a.keys() | b.keys()) for x in walk(a.get(k), b.get(k), f"{path}.{k}" if path else k)]
    return [] if a == b else [f"{path}:{a}->{b}"]
print(" ".join(walk(*(json.load(open(p)) for p in sys.argv[1:3]))))
PY2
)
[ "$DIFF" = "data.avatar:avatar_dragon->avatar_default data.equipped_avatar:avatar_dragon->avatar_default profile.avatar:avatar_dragon->avatar_default profile.public_data.equipped_avatar:avatar_dragon->avatar_default" ] \
  && ok "the same save on 1.2.0 and on 1.2.1 stores the same data except the unowned avatar" || bad "save differs from 1.2.0: $DIFF"
is "a save with the guards on stores avatar_default" "select avatar from public.profiles where id = '$FORGER'" avatar_default
signup; PT=$NEW_TOKEN; P=$NEW_UID; signup; QT=$NEW_TOKEN; Q=$NEW_UID
rest "$PT" rpc/save_profile '{"p":{"username":"push_p"}}' > /dev/null; rest "$QT" rpc/save_profile '{"p":{"username":"push_q"}}' > /dev/null
# Vault: an address that can never resolve and a throw-away value (never printed).
q "select vault.create_secret('https://push-dispatch.invalid/functions/v1/push-dispatch', 'perfecttap_push_dispatch_url'),
          vault.create_secret(encode(extensions.gen_random_bytes(32), 'hex'), 'perfecttap_push_dispatch_secret')" > /dev/null
TOK=$(printf 'c3%.0s' $(seq 32)); TOK2=$(printf 'd4%.0s' $(seq 32))
register() { rest "$1" rpc/register_push_device "{\"p_token\":\"$2\",\"p_apns_env\":\"production\"}"; }
REG=$(register "$QT" "$TOK" | sed '$d')
read -r CID NONCE <<< "$(q "select challenge_id || ' ' || nonce_plain from private.push_challenges where token = '$TOK'")"
CONF=$(echo "$REG" | python3 -c 'import json,sys; r=json.load(sys.stdin); print(json.dumps({"p_challenge_id":sys.argv[1],"p_nonce":sys.argv[2],"p_installation_id":r["installation_id"],"p_secret":r["installation_secret"],"p_token":sys.argv[3]}))' "$CID" "$NONCE" "$TOK")
rest "$QT" rpc/confirm_push_challenge "$CONF" > /dev/null
rest "$QT" rpc/init_push_preferences '{}' > /dev/null
register "$PT" "$TOK2" > /dev/null   # stays pending: an unsent challenge in the queue
is "the recipient's device is active with the four categories on" "select (select state from private.push_bindings where user_id = '$Q') || ' ' || (select friend_requests and duel_invites and invite_accepted and rematch from private.push_preferences where user_id = '$Q')" "active true"
FR=$(rest "$PT" rpc/send_friend_request_to "{\"p_uid\":\"$Q\"}" | sed '$d')
rest "$QT" rpc/respond_friend_request "{\"p_request_id\":$FR,\"p_accept\":true}" > /dev/null
INV=$(rest "$PT" rpc/send_duel_invitation "{\"p_to_uid\":\"$Q\",\"p_mode\":\"duel\"}" | sed '$d' | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')
is "two alerts wait in the queue (friend request, invite)" "select string_agg(o.kind, ',' order by o.id) from private.push_deliveries d join private.push_outbox o on o.id = d.outbox_id where o.recipient = '$Q' and d.status = 'queued'" friend_request,invite
is "configured: the dispatcher would be called" "select private.push_dispatch_request('dispatch') is not null" t
# A worker holds one row when the containment arrives.
CLAIM=$(q "select id || ' ' || lease_gen from public.push_claim_deliveries('rollback-test', 1)")
[ -n "$CLAIM" ] && ok "a dispatcher worker claimed a row before the containment" || bad "claim before containment"

echo "== push containment"
KEPT_SQL="select md5(string_agg(x, '|' order by x)) || ' ' || count(*) from (
  select to_jsonb(b)::text from private.push_bindings b union all select to_jsonb(p)::text from private.push_preferences p
  union all select to_jsonb(i)::text from private.push_installations i union all select to_jsonb(t)::text from private.push_token_proofs t
  union all select to_jsonb(o)::text from private.push_outbox o union all select to_jsonb(d) - array['status','last_reason','claimed_by','lease_until','updated_at'] #>> '{}' from private.push_deliveries d) k(x)"
KEPT=$(q "$KEPT_SQL")
STATE_SQL="select concat_ws(' ', 'triggers=' || (select count(*) from pg_trigger where tgname in ('duel_invitations_push', 'friend_requests_push') and tgenabled = 'O'),
  'jobs=' || (select count(*) from cron.job where jobname like 'perfecttap-push-%'), 'other_jobs=' || (select count(*) from cron.job where jobname not like 'perfecttap-push-%'),
  'url=' || coalesce((select string_agg(name, ',') from vault.secrets where name like 'perfecttap_push_dispatch_url%'), '-'),
  'undelivered=' || (select count(*) from private.push_deliveries where status in ('queued', 'claimed', 'failed_retry')),
  'nonces=' || (select count(*) from private.push_challenges where nonce_plain is not null), 'breaker=' || (private.push_breaker_state()->>'open'),
  'calls=' || (private.push_dispatch_request('dispatch') is not null))"
CONTAINED='triggers=0 jobs=1 other_jobs=1 url=perfecttap_push_dispatch_url__contained undelivered=0 nonces=0 breaker=true calls=false'
run_rb push_containment first
is "everything push is stopped" "$STATE_SQL" "$CONTAINED"
run_rb push_containment second
is "running it again changes nothing" "$STATE_SQL" "$CONTAINED"
is "no device, preference, history or queue row is deleted" "$KEPT_SQL" "$KEPT"
is "a worker that was mid-flight cannot write its result back" "select public.push_complete_delivery(${CLAIM% *}, ${CLAIM#* }, 200, '', 'late', null)->>'applied'" false
OUTBOX=$(q "select count(*) from private.push_outbox")
rest "$QT" rpc/accept_duel_invitation "{\"p_invitation_id\":\"$INV\"}" > "$OUT/accept_contained.txt"
case "$(tail -1 "$OUT/accept_contained.txt")" in 2??) ok "while contained an invitation is accepted normally";; *) bad "accept while contained";; esac
is "and announces nothing (no outbox row for it, none at all)" "select (select count(*) from private.push_outbox where source_id = '$INV' and kind = 'invite_accepted') || ' ' || (select count(*) from private.push_outbox)" "0 $OUTBOX"
[ "$(register "$PT" "$TOK2" | tail -1)" = 200 ] && ok "while contained a 1.2.1 app can still register a device" || bad "register while contained"
is "but a direct dispatcher call claims nothing (breaker)" "select (select count(*) from private.push_deliveries where status = 'queued') || ' ' || (select count(*) from public.push_claim_deliveries('rollback-test', 100))" "1 0"

echo "== push re-enable"
# A worker that was already sending reports its own provider error after the stop.
q "select private.push_breaker_trip('InternalServerError', 300)" > /dev/null
is "the late error keeps push stopped but replaces the reason" "select breaker_reason || ' ' || (breaker_open_until = 'infinity') from private.push_dispatch_state" 'InternalServerError true'
ENABLED='triggers=2 jobs=2 other_jobs=1 url=perfecttap_push_dispatch_url breaker=false calls=true'
LIVE_SQL="select regexp_replace(s, ' undelivered=.*nonces=[0-9]+', '') from ($STATE_SQL) x(s)"
run_rb push_reenable first
is "push is on again, with the same Vault entry" "$LIVE_SQL" "$ENABLED"
is "the address is the original one" "select decrypted_secret from vault.decrypted_secrets where name = 'perfecttap_push_dispatch_url'" 'https://push-dispatch.invalid/functions/v1/push-dispatch'
is "no old alert can be sent" "select count(*) from private.push_deliveries where purpose = 'alert' and status in ('queued', 'claimed', 'failed_retry')" 0
# A new event after re-enabling is announced, once and with the right kind.
DUEL=$(q "update public.duels set status = 'completed', host_score = 10, guest_score = 20, host_verified = true, guest_verified = true, completed_at = now() where id = (select duel_id from public.duel_invitations where id = '$INV') returning id")
RINV=$(rest "$PT" rpc/send_rematch "{\"p_duel_id\":\"$DUEL\"}" | sed '$d' | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')
NEW_ALERTS="select string_agg(o.kind, ',') from private.push_deliveries d join private.push_outbox o on o.id = d.outbox_id where d.status = 'queued'"
is "a new rematch is announced, as a rematch" "$NEW_ALERTS" rematch
run_rb push_reenable second
is "running it again changes nothing and keeps the fresh alert" "select ($LIVE_SQL) || ' ' || ($NEW_ALERTS)" "$ENABLED rematch"
q "select rollback_check.capture('reenabled')" > /dev/null
is "after the re-enable the catalog equals 1.2.1" "select count(*) from rollback_check.changed('v121', 'reenabled')" 0

echo "== full rollback: containment, then avatar rollback"
run_rb push_containment third
BASE_SQL="select (select count(*) from private.avatar_ownership_baseline) || ' ' || (select count(*) from private.avatar_ownership_legacy_baseline) || ' ' || (select count(*) from private.avatar_catalog)"
BASE=$(q "$BASE_SQL")
for i in first second; do
  run_rb avatar_ownership_rollback $i
  q "select rollback_check.capture('rolled_back')" > /dev/null
  is "($i) every function, trigger, table and column privilege, policy, constraint, index and job of 1.2.0 is as before" "select coalesce(string_agg(obj, E'\n'), 'none') from rollback_check.changed('v120', 'rolled_back')" none
  is "($i) left on 1.2.0 tables: the nine listed triggers, all disabled" "$(added_sql rolled_back)" "$(triggers D)"
done
is "avatar baselines and catalog are kept" "$BASE_SQL" "$BASE"
is "only the account that saved under 1.2.1 has changed rows" "select string_agg(x, ', ' order by x) from rollback_check.lost_rows() x" "private.economy $FORGER, private.profile_data $FORGER, public.profiles $FORGER"
# Its save also touches private.economy.updated_at (1.2.0 code, which the migrations do not change); no balance or item may move.
is "in those rows: the avatar fields and the save time only" "select concat_ws(' | ', rollback_check.changed_fields('private.economy', 'user_id', '$FORGER'), rollback_check.changed_fields('private.profile_data', 'id', '$FORGER'), rollback_check.changed_fields('public.profiles', 'id', '$FORGER'))" "updated_at | data,updated_at | avatar,public_data,updated_at"

echo "== point 3: after the rollback"
probe rolledback
same_probe before rolledback
[ "$(direct_avatar "$VTOKEN")" = 200 ] && ok "profiles.avatar is readable again" || bad "profiles.avatar after the rollback"
[ "$(shown)" = "avatar_ghost/avatar_ghost avatar_default/avatar_default" ] && ok "a filtered avatar is shown again; one saved under 1.2.1 stays default until the restore" || bad "shown after rollback: $(shown)"
same_data "after the rollback"
# An owner who picked the default themself keeps it.
as_user "$OWNER" "select public.save_profile('{\"username\":\"legacy_owner\",\"avatar\":\"avatar_default\",\"equipped_avatar\":\"avatar_default\"}'::jsonb) is not null;" > /dev/null
OTHERS_SQL="select md5(string_agg(to_jsonb(p)::text || coalesce(to_jsonb(d)::text, ''), '|' order by p.id)) from public.profiles p left join private.profile_data d on d.id = p.id where p.id <> '$FORGER'"
OTHERS=$(q "$OTHERS_SQL"); MONEY_SQL="select md5(string_agg(to_jsonb(e)::text, '|' order by user_id)) from private.economy e"; MONEY=$(q "$MONEY_SQL")
for i in first second; do
  run_rb avatar_restore $i
  [ "$(shown)" = "$SHOWN_120" ] && ok "($i) the avatar replaced under 1.2.1 is back from the snapshot" || bad "($i) shown after the restore: $(shown)"
  is "($i) all four avatar fields equal the snapshot" "select p.avatar = s.avatar and p.public_data->'equipped_avatar' = s.public_equipped and d.data->'avatar' = s.data_avatar and d.data->'equipped_avatar' = s.data_equipped from private.pre_upgrade_1_2_1 s join public.profiles p on p.id = s.user_id join private.profile_data d on d.id = s.user_id where s.user_id = '$FORGER'" t
  is "($i) no other profile changes, also not an owner's own choice of the default" "$OTHERS_SQL" "$OTHERS"
  is "($i) no balance or purchase state changes" "$MONEY_SQL" "$MONEY"
done
grep -qE '^ +0 \| +0$' "$OUT/avatar_restore.second.txt" && ok "the second restore finds nothing to do" || bad "second restore output"
same_data "after the restore"
JUNK=b4b40000-0000-0000-0000-000000000004
q "select public.purge_account_data('$JUNK'); delete from auth.users where id = '$JUNK'" > /dev/null
is "deleting an account also deletes its snapshot row" "select count(*) from private.pre_upgrade_1_2_1 where user_id = '$JUNK'" 0
as_user "$FORGER" "$FORGER_SAVE" > /dev/null
[ "$(shown)" = "$SHOWN_120" ] && ok "re-opened as documented: an unowned avatar can be saved and is shown" || bad "save after rollback: $(shown)"
is "1.2.0 rematches and invites queue nothing" "select count(*) from private.push_deliveries where purpose = 'alert' and status in ('queued', 'claimed', 'failed_retry')" 0

echo "== a 1.2.1 app against the rolled-back server"
v121() { # label path body
  local c; c=$(rest "$QT" "$2" "$3" | tail -1); case "$c" in 2??) ok "1.2.1 call $1 answers $c";; *) bad "1.2.1 call $1 answers $c";; esac
}
v121 get_leaderboard_v2 rpc/get_leaderboard_v2 '{"p_mode":"classic","p_limit":20}'
v121 get_period_leaderboard_v2 rpc/get_period_leaderboard_v2 '{"p_period":"week","p_mode":"classic","p_limit":20}'
v121 get_economy_event_status rpc/get_economy_event_status '{"p_event_key":"b4b4eeee-0000-0000-0000-0000000000ff"}'
v121 init_push_preferences rpc/init_push_preferences '{}'
v121 get_push_preferences rpc/get_push_preferences '{}'
v121 set_push_preferences rpc/set_push_preferences '{"p_friend_requests":true,"p_duel_invites":true,"p_invite_accepted":true,"p_rematch":true}'
v121 register_push_device rpc/register_push_device "{\"p_token\":\"$(printf 'e5%.0s' $(seq 32))\",\"p_apns_env\":\"production\"}"
# The one-line switches documented for 20261211 and 20261220 (and their undo).
for f in 'get_economy_event_status(uuid)|rpc/get_economy_event_status|{"p_event_key":"b4b4eeee-0000-0000-0000-0000000000ff"}' 'init_push_preferences()|rpc/init_push_preferences|{}'; do
  IFS='|' read -r sig path body <<< "$f"
  q "revoke execute on function public.$sig from authenticated"; off=$(rest "$QT" "$path" "$body" | tail -1)
  q "grant execute on function public.$sig to authenticated"; on=$(rest "$QT" "$path" "$body" | tail -1)
  [ "$off $on" = "403 200" ] && ok "one-line switch: $sig off (403) and on (200)" || bad "one-line switch $sig: $off $on"
done

echo "== push can be re-enabled on its own after the avatar rollback"
run_rb push_reenable after_rollback
is "push is on" "$LIVE_SQL" "$ENABLED"
rest "$QT" rpc/reject_duel_invitation "{\"p_invitation_id\":\"$RINV\"}" > /dev/null
rest "$PT" rpc/send_rematch "{\"p_duel_id\":\"$DUEL\"}" > /dev/null
is "a rematch is again announced as a rematch" "$NEW_ALERTS" rematch
run_rb push_containment final
run_rb avatar_ownership_rollback final
q "select rollback_check.capture('final')" > /dev/null
is "and the full rollback gives 1.2.0 again" "select coalesce(string_agg(obj, E'\n'), 'none') from rollback_check.changed('v120', 'final')" none
if "${PSQL[@]}" -v operator=x -v ticket=RB-1 -v reason=short -f "$RB/20261220_push_reenable.sql" > /dev/null 2>&1; then bad "a run without a real operator/reason must be refused"
else is "a run without a real operator/reason is refused and changes nothing" "select breaker_reason from private.push_dispatch_state" contained; fi
if grep -nE 'eyJ|sb_secret_|[0-9a-f]{64}' "$OUT"/push_*.txt "$OUT"/avatar_*.txt > /dev/null; then bad "a rollback output contains a key-like value"; else ok "no rollback output contains a key-like value"; fi

echo "SUMMARY rollback passed=$PASS failed=$FAIL (details: $OUT)"
[ "$FAIL" = 0 ]
