#!/usr/bin/env bash
# Upgrade rehearsal: local DB at the production head (20261114120000) with
# legacy-shaped player data, then apply the 10 pending migrations and compare.
set -euo pipefail
cd "$(dirname "$0")/../.."
# Local Supabase only (supabase start). DB URL: override with PT_LOCAL_DB_URL.
DB="${PT_LOCAL_DB_URL:-$(supabase status -o env 2>/dev/null | sed -n 's/^DB_URL="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p')}"
case "$DB" in *127.0.0.1*|*localhost*) ;; *) echo "refusing: not a local database" >&2; exit 1;; esac
q() { psql "$DB" -X -qtA -v ON_ERROR_STOP=1 "$@"; }
supabase db reset --local --version 20261114120000 2>&1 | grep -E "Applying|Finished" | tail -3
echo "head before: $(q -c "select max(version) from supabase_migrations.schema_migrations")"
q -f supabase/tests/integration/fixtures/legacy.psql >/dev/null
q >/dev/null <<'SQL'
insert into auth.users (id, email, aud, role, created_at) values
  ('9a000000-0000-0000-0000-000000000001', 'up1@test.local', 'authenticated', 'authenticated', now() - interval '200 days'),
  ('9a000000-0000-0000-0000-000000000002', 'up2@test.local', 'authenticated', 'authenticated', now() - interval '30 days'),
  ('9a000000-0000-0000-0000-000000000003', 'up3@test.local', 'authenticated', 'authenticated', now() - interval '3 days'),
  ('9a000000-0000-0000-0000-000000000004', 'up4@test.local', 'authenticated', 'authenticated', now() - interval '1 day');
select public.claim_legacy_profile('9a000000-0000-0000-0000-000000000001', 'fb_legacy_anon');
select public.claim_legacy_profile('9a000000-0000-0000-0000-000000000002', 'fb_legacy_email');
select set_config('request.jwt.claims', '{"sub":"9a000000-0000-0000-0000-000000000003","role":"authenticated"}', false);
set role authenticated;
select public.save_profile('{"username":"up_three","coins":2500,"owned_items":["theme_fire","avatar_cool"],"best_classic":1200,"no_ads":false,"equipped_cosmetics":{"tapButton":"quack_attack.tapButton","haptics":"default.haptics","bogus":"x.bogus"}}'::jsonb);
reset role;
select set_config('request.jwt.claims', '{"sub":"9a000000-0000-0000-0000-000000000004","role":"authenticated"}', false);
set role authenticated;
-- a tampered 1.1.x save: forged Studio id + inflated coins (the 1.1 server has no guard)
select public.save_profile('{"username":"up_four","coins":75000000,"owned_items":["theme_neon","quack_attack.tapButton"]}'::jsonb);
reset role;
insert into public.leaderboard_scores (mode, user_id, username, score) values
  ('classic', '9a000000-0000-0000-0000-000000000003', 'up_three', 1200);
SQL
snap() {
  q -c "select json_build_object(
    'users', (select count(*) from auth.users),
    'profiles', (select count(*) from public.profiles),
    'profile_data', (select count(*) from private.profile_data),
    'leaderboard', (select count(*) from public.leaderboard_scores),
    'friendships', (select count(*) from public.friendships),
    'legacy_claims', (select count(*) from private.legacy_claims),
    'legacy_players', (select count(*) from legacy.players),
    'coins_sum', (select sum((data->>'coins')::bigint) from private.profile_data),
    'profile_data_md5', (select md5(string_agg(id::text || (data - 'owned_items' - 'equipped_cosmetics')::text || coalesce(friend_code,''), '|' order by id)) from private.profile_data),
    'owned_non_studio_md5', (select md5(string_agg(id::text || coalesce((select jsonb_agg(x) from jsonb_array_elements_text(data->'owned_items') x where x !~ '\\.'), '[]')::text, '|' order by id)) from private.profile_data),
    'profiles_md5', (select md5(string_agg(id::text || username || level || best_scores::text || public_data::text, '|' order by id)) from public.profiles),
    'leaderboard_md5', (select md5(string_agg(user_id::text || mode || score, '|' order by user_id, mode)) from public.leaderboard_scores))"
}
BEFORE=$(snap); echo "before: $BEFORE"
supabase migration up --local 2>&1 | grep -E "Applying|Finished|rror" | tail -12
echo "head after: $(q -c "select max(version) from supabase_migrations.schema_migrations")"
AFTER=$(snap); echo "after:  $AFTER"
[[ "$BEFORE" == "$AFTER" ]] && echo "PRESERVED: player data identical after the 10 migrations" || echo "DIFFERENT"
echo "runtime: $(q -c "select string_agg(environment || ': ' || mode || ' / sv ' || state_version || ' / cfg ' || coalesce(active_config_version,'-'), '; ' order by environment) from private.economy_runtime")"
echo "economy rows: $(q -c "select count(*) || ' rows, statuses ' || string_agg(distinct legacy_status, ',') || ', confirmed=profile coins: ' || bool_and(e.confirmed_balance = (pd.data->>'coins')::bigint) from private.economy e join private.profile_data pd on pd.id = e.user_id")"
echo "no_ads preserved: $(q -c "select bool_and(e.no_ads = coalesce((pd.data->>'no_ads')::boolean,false)) from private.economy e join private.profile_data pd on pd.id = e.user_id")"
echo "active configs: $(q -c "select count(*) from private.economy_configs where active") ; enabled products: $(q -c "select count(*) from private.iap_products where enabled") ; sales: $(q -c "select string_agg(environment||'='||sales_enabled, ',') from private.iap_sales_control")"
echo "forged Studio id stripped at deploy: $(q -c "select data->'owned_items' from private.profile_data where id = '9a000000-0000-0000-0000-000000000004'")"
echo "stored loadout re-validated at deploy: $(q -c "select data->'equipped_cosmetics' from private.profile_data where id = '9a000000-0000-0000-0000-000000000003'") / logged: $(q -c "select count(*) from private.economy_events where kind = 'loadout_sanitized' and detail->>'reason' = 'deploy_cleanup'")"
echo "deploy strip audit: $(q -c "select string_agg(user_id::text || ' ' || (detail->>'reason') || ' ' || (detail->'removed')::text, '; ') from private.economy_events where kind = 'protected_items_stripped'")"
echo "dry-run reconcile:"; q -c "select user_id, classification, reason_code, legacy_candidate, verified_floor, allowance from private.reconcile_legacy_economy(true) order by user_id"
q >/dev/null <<'SQL'
select set_config('request.jwt.claims', '{"sub":"9a000000-0000-0000-0000-000000000004","role":"authenticated"}', false);
set role authenticated;
select public.save_profile('{"coins":75000000,"owned_items":["theme_neon","quack_attack.tapButton"]}'::jsonb);
SQL
echo "after first 1.1.x save post-migration: $(q -c "select data->'owned_items' || jsonb_build_object('coins', data->'coins') from private.profile_data where id = '9a000000-0000-0000-0000-000000000004'")"
echo "1.1.x client still works (claim + save) in legacy: $(q -c "select count(*) from private.economy_events where kind = 'protected_items_stripped'") strip event(s)"
