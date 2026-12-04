#!/usr/bin/env bash
# Two-connection concurrency checks (local Supabase only):
#   1. Two first verified submissions of one mode at the same time keep the higher score.
#      (Per-user calls are already serialised by the check_rate row lock; the
#      ON CONFLICT ... WHERE guard added in 20261204110000 is defense in depth.)
#   2. Concurrent profile saves (stale 455 / fresh 4070, both orders) keep the higher best.
#   3. A purchase waits for a runtime transition lock (lock order runtime -> ledger).
#   SUPABASE_WORKDIR=<dir with supabase/> scripts/qa/concurrency_scores.sh
set -euo pipefail
WORKDIR="${SUPABASE_WORKDIR:-.}"
DB="$(supabase status --workdir "$WORKDIR" -o env 2>/dev/null | sed -n 's/^DB_URL="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p')"
[[ "$DB" == *127.0.0.1* || "$DB" == *localhost* ]] || { echo "REFUSING: not a local database ($DB)" >&2; exit 2; }
q() { psql "$DB" -X -qtA -v ON_ERROR_STOP=1 "$@"; }
U=c0c0c0c0-0000-0000-0000-00000000000$((RANDOM % 9 + 1))
as_user="set local role authenticated; select set_config('request.jwt.claims', '{\"sub\":\"$U\",\"role\":\"authenticated\"}', true);"
fail=0; check() { if [[ "$2" == "$3" ]]; then echo "PASS  $1 ($2)"; else echo "FAIL  $1: got '$2', want '$3'"; fail=1; fi; }

q <<SQL >/dev/null
delete from auth.users where id = '$U';
insert into auth.users (id, email, aud, role) values ('$U', null, 'authenticated', 'authenticated');
begin; $as_user select public.save_profile('{"username":"conc_${U:35:1}x"}'::jsonb); commit;
SQL
session() {  # mode -> session id, back-dated
  q -c "begin; $as_user select public.start_game_session('$1'); commit;" | grep -E '^[0-9a-f-]{36}$'
}
backdate() { q -c "update private.game_sessions set started_at = now() - interval '300 seconds' where id = '$1'" >/dev/null; }

# 1. S7
A=$(session classic); B=$(session classic); backdate "$A"; backdate "$B"
q -c "begin; $as_user select public.submit_score('$A', 'classic', 5000, 20, 400, 300); select pg_sleep(3); commit;" >/dev/null &
sleep 1
q -c "begin; $as_user select public.submit_score('$B', 'classic', 3000, 20, 400, 300); commit;" >/dev/null
wait
check "concurrent first submissions keep the higher score" \
  "$(q -c "select score from public.leaderboard_scores where user_id = '$U' and mode = 'classic'")" "5000"

# 2. concurrent saves, both orders
for order in "4070 455" "455 4070"; do
  set -- $order
  q -c "update public.profiles set best_scores = '{}'::jsonb where id = '$U'" >/dev/null
  q -c "begin; $as_user select public.save_profile('{\"username\":\"conc_${U:35:1}x\",\"best_timed\":$1}'::jsonb); select pg_sleep(2); commit;" >/dev/null &
  sleep 0.7
  q -c "begin; $as_user select public.save_profile('{\"username\":\"conc_${U:35:1}x\",\"best_timed\":$2}'::jsonb); commit;" >/dev/null
  wait
  check "concurrent saves ($1 then $2) keep the higher best" \
    "$(q -c "select best_scores->>'best_timed' from public.profiles where id = '$U'")" "4070"
done

# 3. purchase vs a held runtime lock
q -c "update private.iap_products set enabled = true where product_id = 'com.perfecttap.removeads'" >/dev/null
q -c "begin; select 1 from private.economy_runtime where environment = 'Production' for update; select pg_sleep(3); commit;" >/dev/null &
sleep 0.7
start=$(date +%s)
out=$(q -c "select public.record_verified_purchase('$U', 'conc-tx-$RANDOM', null, 'com.perfecttap.removeads', 'Production', now())")
waited=$(( $(date +%s) - start ))
wait
check "purchase waits for a runtime transition, then completes" "$out:$([[ $waited -ge 2 ]] && echo waited)" "granted:waited"
q -c "update private.iap_products set enabled = false" >/dev/null
q -c "delete from auth.users where id = '$U'" >/dev/null
exit $fail
