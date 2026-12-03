#!/usr/bin/env bash
# Two-session concurrency checks for the 1.2.0 economy runtime (pgTAP cannot
# open a second session). State is COMMITTED: LOCAL stack only, and run
# `supabase db reset --local` afterwards.
#
#   supabase/tests/concurrency/economy_concurrency.sh [db_url]
#
# T1  two concurrent transitions with the same expected state_version: the
#     second waits for the row lock, then fails `stale state_version`.
# T2  a save_profile in flight while legacy -> activating starts: the
#     transition waits for it (runtime FOR SHARE); the next save is refused
#     with economy_transition.
# B1  same bundle, two sessions, two event keys, overlapping: one debit,
#     the second answers already_owned.
# B2  single item + bundle of the same collection, overlapping: no deadlock,
#     bundle pro-rated against the item, balance == sum of debits.
set -u
DB=${1:-postgresql://postgres:postgres@127.0.0.1:55622/postgres}
case "$DB" in *127.0.0.1*|*localhost*) ;; *) echo "refusing: local database only"; exit 2;; esac
U=c0c0c0c0-0000-0000-0000-000000000001
q()  { psql "$DB" -X -qtA -v ON_ERROR_STOP=0 "$@"; }
asu() { printf "select set_config('request.jwt.claims', '{\"sub\":\"%s\",\"role\":\"authenticated\"}', false);\nset role authenticated;\n" "$U"; }
fail=0; check() { if [[ "$2" == "$3" ]]; then echo "ok - $1 ($2)"; else echo "not ok - $1 (got '$2', want '$3')"; fail=1; fi; }
T=$(mktemp -d)

[[ "$(q -c "select mode from private.economy_runtime where environment = 'Production'")" == "legacy" ]] || { echo "needs a freshly reset (legacy) database"; exit 2; }
q >/dev/null <<SQL
insert into auth.users (id, email, aud, role) values ('$U', 'conc@test.local', 'authenticated', 'authenticated');
update private.economy_configs set approved_by = 'qa', approved_at = now() where version = 'cosmetic-studio-rc1';
SQL
{ asu; echo "select save_profile('{\"username\":\"conc_one\",\"coins\":0}'::jsonb);"; } | q >/dev/null

# T2 ---------------------------------------------------------------------------
{ asu; echo "begin; select save_profile('{\"coins\":10}'::jsonb); select pg_sleep(2); commit;"; } | q > "$T/t2a" 2>&1 &
A=$!; sleep 0.5
start=$(date +%s)
q -c "select private.economy_transition('activating', (select state_version from private.economy_runtime where environment = 'Production'), 'concurrency drill activation', 'cosmetic-studio-rc1')->>'mode'" > "$T/t2b" 2>&1
waited=$(( $(date +%s) - start ))
wait $A
check "T2 in-flight save committed" "$(grep -c ERROR "$T/t2a")" "0"
check "T2 transition waited for the in-flight save" "$([[ $waited -ge 1 ]] && echo yes || echo no)" "yes"
check "T2 transition applied" "$(grep -E '^activating$' "$T/t2b")" "activating"
check "T2 next save refused" "$({ asu; echo "select save_profile('{\"coins\":20}'::jsonb);"; } | q 2>&1 | grep -oE 'economy_transition' | head -1)" "economy_transition"
check "T2 the in-flight save landed before the freeze (coins 10)" "$(q -c "select data->>'coins' from private.profile_data where id = '$U'")" "10"

q >/dev/null -c "select count(*) from private.economy_reconcile_batch((select reconcile_run_id from private.economy_runtime where environment = 'Production'), 10000)"

# T1 ---------------------------------------------------------------------------
SV=$(q -c "select state_version from private.economy_runtime where environment = 'Production'")
q -c "begin; select private.economy_transition('authoritative', $SV, 'concurrency drill cutover A')->>'mode'; select pg_sleep(2); commit;" > "$T/t1a" 2>&1 &
A=$!; sleep 0.5
q -c "select private.economy_transition('authoritative', $SV, 'concurrency drill cutover B')->>'mode'" > "$T/t1b" 2>&1
wait $A
check "T1 first transition applied" "$(grep -E '^authoritative$' "$T/t1a")" "authoritative"
check "T1 concurrent transition with the same state_version fails" "$(grep -oE 'stale state_version' "$T/t1b" | head -1)" "stale state_version"

q >/dev/null <<SQL
update private.economy_shop_items set enabled = true where config_version = 'cosmetic-studio-rc1';
update private.economy_bundles set enabled = true where config_version = 'cosmetic-studio-rc1';
select private.set_economy_control('cosmetic_purchases_enabled', 'true', (select state_version from private.economy_runtime where environment = 'Production'), 'concurrency drill open cosmetics');
select private.support_adjust_balance('$U', 20000, 'qa', 'CONC-1', 'concurrency drill funding');
SQL
BAL0=$(q -c "select confirmed_balance from private.economy where user_id = '$U'")

# B1 ---------------------------------------------------------------------------
{ asu; echo "begin; select purchase_economy_bundle('41000000-0000-0000-0000-000000000001', 'bundle.quack_attack')->>'status'; select pg_sleep(2); commit;"; } | q > "$T/b1a" 2>&1 &
A=$!; sleep 0.5
{ asu; echo "select purchase_economy_bundle('41000000-0000-0000-0000-000000000002', 'bundle.quack_attack')->>'status';"; } | q > "$T/b1b" 2>&1
wait $A
check "B1 first session applied" "$(grep -E '^(applied|duplicate|already_owned)$|ERROR' "$T/b1a" | head -1)" "applied"
check "B1 second session waits, then already_owned" "$(grep -E '^(applied|duplicate|already_owned)$|ERROR' "$T/b1b" | head -1)" "already_owned"
check "B1 balance debited once" "$(q -c "select confirmed_balance from private.economy where user_id = '$U'")" "$((BAL0 - 3750))"

# B2 ---------------------------------------------------------------------------
{ asu; echo "begin; select purchase_economy_item('42000000-0000-0000-0000-000000000001', 'purrfect_tap.tapButton')->>'status'; select pg_sleep(2); commit;"; } | q > "$T/b2a" 2>&1 &
A=$!; sleep 0.5
{ asu; echo "select purchase_economy_bundle('42000000-0000-0000-0000-000000000002', 'bundle.purrfect_tap')->>'charged';"; } | q > "$T/b2b" 2>&1
wait $A
check "B2 item applied" "$(grep -E '^applied$|ERROR' "$T/b2a" | head -1)" "applied"
check "B2 bundle pro-rated after the item (3068)" "$(grep -E '^[0-9]+$|ERROR' "$T/b2b" | head -1)" "3068"
check "B2 no deadlock" "$(cat "$T/b2a" "$T/b2b" | grep -ci deadlock)" "0"
check "B2 balance == sum of debits" "$(q -c "select confirmed_balance from private.economy where user_id = '$U'")" "$((BAL0 - 3750 - 1000 - 3068))"
check "B2 nine purrfect items owned once each" "$(q -c "select count(*) || '/' || count(distinct x) from private.profile_data, jsonb_array_elements_text(data->'owned_items') x where id = '$U' and x like 'purrfect_tap.%'")" "9/9"

rm -rf "$T"
[[ $fail -eq 0 ]] && echo "CONCURRENCY: ALL OK" || { echo "CONCURRENCY: FAILURES"; exit 1; }
