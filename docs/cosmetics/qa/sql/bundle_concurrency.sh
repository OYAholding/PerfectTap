#!/usr/bin/env bash
# SUPERSEDED (2026-11-29): this script activates the economy by updating
# economy_configs.active directly, which migration 20261129110000 refuses.
# Use supabase/tests/concurrency/economy_concurrency.sh (same C1/C2 bundle
# cases + transition concurrency, through private.economy_transition).
echo "superseded: run supabase/tests/concurrency/economy_concurrency.sh" >&2; exit 2
# Agent E final regression: two-session concurrency checks for the Cosmetic Studio
# PROPOSAL (supabase/proposals/2026112800_cosmetic_studio_catalog.sql).
#
# Run ONLY inside a throwaway container that has every release/1.2.0 migration +
# the proposal applied (state is COMMITTED here, so never point it at a shared DB):
#
#   docs/cosmetics/qa/sql/bundle_concurrency.sh <container> <password>
#
# C1  same bundle, two sessions, two different event keys, overlapping:
#     exactly one debit, second answers already_owned.
# C2  single item (purchase_economy_item) and the bundle of the same collection,
#     overlapping: no deadlock (both lock economy -> profile_data), the bundle is
#     pro-rated against the item bought first, balance == sum of debits.
# C3  bundle whose components are not all enabled -> item_unavailable, no debit.
set -u
C=${1:?container}; PW=${2:?password}
U=dddddddd-0000-0000-0000-000000000001
q()  { docker exec -i -e PGPASSWORD="$PW" "$C" psql -U postgres -h localhost -d postgres -X -qtA "$@"; }
asu() { printf "select set_config('request.jwt.claims', '{\"sub\":\"%s\",\"role\":\"authenticated\"}', false);\nset role authenticated;\n" "$U"; }
fail=0; check() { if [[ "$2" == "$3" ]]; then echo "ok - $1 ($2)"; else echo "not ok - $1 (got '$2', want '$3')"; fail=1; fi; }

q >/dev/null <<SQL
insert into auth.users (id, email, aud, role) values ('$U', 'qa-conc@test.local', 'authenticated', 'authenticated');
update private.economy_configs set active = false;
update private.economy_configs set active = true, approved_by = 'qa', approved_at = now() where version = 'cosmetic-studio-rc1';
update private.economy_shop_items set enabled = true where config_version = 'cosmetic-studio-rc1';
update private.economy_bundles set enabled = true where config_version = 'cosmetic-studio-rc1';
SQL
{ asu; echo "select save_profile('{\"username\":\"qa_conc\",\"coins\":0}'::jsonb);"; } | q >/dev/null
q >/dev/null <<SQL
update private.economy set confirmed_balance = 20000, legacy_status = 'accepted' where user_id = '$U';
update private.profile_data set data = jsonb_set(data, '{coins}', '20000'::jsonb) where id = '$U';
SQL

# C1 ---------------------------------------------------------------------------
{ asu; echo "begin; select purchase_economy_bundle('41000000-0000-0000-0000-000000000001', 'bundle.quack_attack')->>'status'; select pg_sleep(2); commit;"; } | q > /tmp/pt-qa-c1a.out 2>&1 &
A=$!; sleep 0.5
{ asu; echo "select purchase_economy_bundle('41000000-0000-0000-0000-000000000002', 'bundle.quack_attack')->>'status';"; } | q > /tmp/pt-qa-c1b.out 2>&1
wait $A
check "C1 first session applied" "$(grep -E '^(applied|duplicate|already_owned)$|ERROR' /tmp/pt-qa-c1a.out | head -1)" "applied"
check "C1 second session waits, then already_owned" "$(grep -E '^(applied|duplicate|already_owned)$|ERROR' /tmp/pt-qa-c1b.out | head -1)" "already_owned"
check "C1 balance debited once (20000-3750)" "$(q -c "select confirmed_balance from private.economy where user_id = '$U'")" "16250"
check "C1 exactly one shop_purchase event" "$(q -c "select count(*) from private.economy_events where user_id = '$U' and source = 'shop_purchase'")" "1"

# C2 ---------------------------------------------------------------------------
{ asu; echo "begin; select purchase_economy_item('42000000-0000-0000-0000-000000000001', 'purrfect_tap.tapButton')->>'status'; select pg_sleep(2); commit;"; } | q > /tmp/pt-qa-c2a.out 2>&1 &
A=$!; sleep 0.5
{ asu; echo "select purchase_economy_bundle('42000000-0000-0000-0000-000000000002', 'bundle.purrfect_tap')->>'charged';"; } | q > /tmp/pt-qa-c2b.out 2>&1
wait $A
check "C2 item applied" "$(grep -E '^applied$|ERROR' /tmp/pt-qa-c2a.out | head -1)" "applied"
check "C2 bundle pro-rated after the item (3750*4500/5500 = 3068)" "$(grep -E '^[0-9]+$|ERROR' /tmp/pt-qa-c2b.out | head -1)" "3068"
check "C2 no deadlock reported" "$(grep -ci deadlock /tmp/pt-qa-c2a.out /tmp/pt-qa-c2b.out | awk -F: '{s+=$2} END {print s+0}')" "0"
check "C2 balance == 16250-1000-3068" "$(q -c "select confirmed_balance from private.economy where user_id = '$U'")" "12182"
check "C2 9 purrfect items owned once each" "$(q -c "select count(*) || '/' || count(distinct x) from private.profile_data, jsonb_array_elements_text(data->'owned_items') x where id = '$U' and x like 'purrfect_tap.%'")" "9/9"

# C3 ---------------------------------------------------------------------------
q >/dev/null -c "update private.economy_shop_items set enabled = false where config_version = 'cosmetic-studio-rc1' and item_id = 'boom_mode.haptics'"
out=$({ asu; echo "select purchase_economy_bundle('43000000-0000-0000-0000-000000000001', 'bundle.boom_mode');"; } | q 2>&1 | grep -oE 'item_unavailable|applied' | head -1)
check "C3 bundle with a disabled component is unavailable" "$out" "item_unavailable"
check "C3 nothing debited" "$(q -c "select confirmed_balance from private.economy where user_id = '$U'")" "12182"

rm -f /tmp/pt-qa-c1a.out /tmp/pt-qa-c1b.out /tmp/pt-qa-c2a.out /tmp/pt-qa-c2b.out
[[ $fail -eq 0 ]] && echo "CONCURRENCY: ALL OK" || { echo "CONCURRENCY: FAILURES"; exit 1; }
