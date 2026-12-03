-- pgTAP: canonical economy runtime (20261129110000): invariants, transitions,
-- activation (snapshots, classification, pending IAP conversion, abort, cutover),
-- containment C1 / fulfilment hold C2, environment isolation, client policy.
-- Run: supabase test db --local
begin;
create extension if not exists pgtap with schema extensions;
do $$
declare s text;
begin
  select n.nspname into s from pg_extension e join pg_namespace n on n.oid = e.extnamespace where e.extname = 'pgtap';
  perform set_config('search_path', 'public, ' || quote_ident(coalesce(s, 'extensions')), false);
end $$;
select plan(136);

insert into auth.users (id, email, aud, role) values
  ('b0b0b0b0-0000-0000-0000-000000000001', 'rt1@test.local', 'authenticated', 'authenticated'),
  ('b0b0b0b0-0000-0000-0000-000000000002', 'rt2@test.local', 'authenticated', 'authenticated'),
  ('b0b0b0b0-0000-0000-0000-000000000003', 'rt3@test.local', 'authenticated', 'authenticated'),
  ('b0b0b0b0-0000-0000-0000-000000000004', 'rt4@test.local', 'authenticated', 'authenticated'),
  ('b0b0b0b0-0000-0000-0000-000000000005', 'rt5@test.local', 'authenticated', 'authenticated'),
  ('b0b0b0b0-0000-0000-0000-000000000006', 'rt6@test.local', 'authenticated', 'authenticated'),
  ('b0b0b0b0-0000-0000-0000-000000000007', 'rt7@test.local', 'authenticated', 'authenticated'),
  ('b0b0b0b0-0000-0000-0000-000000000008', 'rt8@test.local', 'authenticated', 'authenticated'),
  ('b0b0b0b0-0000-0000-0000-000000000009', 'rt9@test.local', 'authenticated', 'authenticated'),
  ('b0b0b0b0-0000-0000-0000-000000000010', 'rt10@test.local', 'authenticated', 'authenticated'),
  ('b0b0b0b0-0000-0000-0000-000000000011', 'rt11@test.local', 'authenticated', 'authenticated'),
  ('b0b0b0b0-0000-0000-0000-000000000012', 'rt12@test.local', 'authenticated', 'authenticated'),
  ('b0b0b0b0-0000-0000-0000-000000000013', 'rt13@test.local', 'authenticated', 'authenticated');
-- rt14 is a pre-provisioned Sandbox identity (allowlisted before the account exists).
insert into private.sandbox_identity_allowlist (email, ticket, reason, created_by)
values ('sbx14@test.local', 'T-SBX', 'test sandbox identity', 'pgtap');
insert into auth.users (id, email, aud, role) values
  ('b0b0b0b0-0000-0000-0000-000000000014', 'sbx14@test.local', 'authenticated', 'authenticated');

create function pg_temp.as_user(uid uuid) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', uid, 'role', 'authenticated')::text, true);
  select set_config('role', 'authenticated', true);
$$;
create function pg_temp.as_anon() returns void language sql as $$
  select set_config('request.jwt.claims', '{"role":"anon"}', true);
  select set_config('role', 'anon', true);
$$;
create function pg_temp.as_admin() returns void language sql as $$
  select set_config('role', 'postgres', true);
  select set_config('request.jwt.claims', '', true);
$$;
create function pg_temp.sv() returns bigint language sql security definer as $$
  select state_version from private.economy_runtime where environment = 'Production'
$$;
create function pg_temp.mode() returns text language sql security definer as $$
  select mode from private.economy_runtime where environment = 'Production'
$$;
create function pg_temp.coins(uid uuid) returns bigint language sql security definer as $$
  select (data->>'coins')::bigint from private.profile_data where id = uid
$$;
create function pg_temp.bal(uid uuid) returns bigint language sql security definer as $$
  select confirmed_balance from private.economy where user_id = uid
$$;
create function pg_temp.status(uid uuid) returns text language sql security definer as $$
  select legacy_status from private.economy where user_id = uid
$$;
create function pg_temp.batch_all() returns int language plpgsql as $$
declare run uuid; n int; total int := 0;
begin
  select reconcile_run_id into run from private.economy_runtime where environment = 'Production';
  loop
    select count(*) into n from private.economy_reconcile_batch(run, 2);
    exit when n = 0;
    total := total + n;
  end loop;
  return total;
end $$;
create function pg_temp.rec(uid uuid, tx text, product text, env text default 'Production') returns text language sql as $$
  select public.record_verified_purchase(uid, tx, tx, product, env, now())
$$;

-- =========================== structure & privileges ===========================
select pg_temp.as_admin();
select is((select count(*)::int from private.economy_runtime), 2, 'one runtime row per environment (Production, Sandbox)');
select is(pg_temp.mode(), 'legacy', 'seeded legacy (no active config)');
select ok((select activated_at is null and active_config_version is null and not cosmetic_purchases_enabled
           from private.economy_runtime where environment = 'Production'), 'legacy shape: no activation, no config, cosmetics closed');
select throws_ok($$ insert into private.economy_runtime (id, mode) values (true, 'legacy') $$, null, null,
  'a second runtime row is impossible');
select throws_like($$ update private.economy_runtime set mode = 'authoritative' $$,
  '%only through private.economy_transition%', 'direct UPDATE of the runtime row is refused');
select throws_like($$ delete from private.economy_runtime $$, '%cannot be deleted%', 'the runtime row cannot be deleted');
select throws_like($$ update private.economy_configs set active = true, approved_by = 'x', approved_at = now()
                      where version = 'balanced-premium-rc1' $$,
  '%derived from private.economy_runtime%', 'economy_configs.active cannot be set outside the transition');
select ok(not has_function_privilege('authenticated', 'private.economy_transition(text,bigint,text,text,jsonb,text,text,text)', 'EXECUTE')
  and not has_function_privilege('service_role', 'private.economy_transition(text,bigint,text,text,jsonb,text,text,text)', 'EXECUTE')
  and not has_function_privilege('anon', 'private.economy_transition(text,bigint,text,text,jsonb,text,text,text)', 'EXECUTE'),
  'transition is owner-only');
select ok(not has_function_privilege('authenticated', 'private.set_economy_control(text,jsonb,bigint,text,text,text,text)', 'EXECUTE')
  and not has_function_privilege('service_role', 'private.set_economy_control(text,jsonb,bigint,text,text,text,text)', 'EXECUTE'),
  'controls are owner-only');
select ok(not has_function_privilege('service_role', 'private.economy_reconcile_batch(uuid,integer)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'private.economy_reconcile_batch(uuid,integer)', 'EXECUTE'),
  'reconcile batches are owner-only');
select ok(not has_function_privilege('service_role', 'private.reconcile_legacy_economy(boolean,bigint,bigint,bigint,numeric,text,text,text,text)', 'EXECUTE')
  and not has_function_privilege('service_role', 'private.fulfill_held_purchases(integer,text,text,text)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'private.fulfill_held_purchases(integer,text,text,text)', 'EXECUTE'),
  'post-activation reconcile and held-purchase crediting are owner-only');
select throws_like($$ truncate private.economy_runtime $$, '%cannot be truncated%', 'the runtime row cannot be truncated');
select throws_like($$ truncate private.legacy_economy_snapshots $$, '%cannot be truncated%', 'snapshots cannot be truncated');
select throws_like($$ truncate private.economy_reconcile_runs cascade $$, '%cannot be truncated%', 'reconcile runs cannot be truncated');
select ok(has_function_privilege('authenticated', 'public.get_client_policy()', 'EXECUTE')
  and not has_function_privilege('anon', 'public.get_client_policy()', 'EXECUTE')
  and not has_function_privilege('anon', 'private.get_client_policy()', 'EXECUTE'),
  'policy: authenticated only');
select ok((select bool_and(rowsecurity) from pg_tables where schemaname = 'private'
  and tablename in ('economy_runtime', 'economy_reconcile_runs', 'legacy_economy_snapshots')), 'RLS on new tables');
select ok(not has_table_privilege('authenticated', 'private.economy_runtime', 'SELECT')
  and not has_table_privilege('service_role', 'private.economy_runtime', 'UPDATE'), 'no table grants on the runtime row');
select is((select count(*)::int from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'public' and p.prosecdef and has_function_privilege('authenticated', p.oid, 'EXECUTE')), 0,
  'no client-callable SECURITY DEFINER function in public');
select pg_temp.as_anon();
select throws_ok($$ select public.get_client_policy() $$, '42501', null, 'anon cannot read the policy');

-- =========================== legacy fixtures ===========================
select pg_temp.as_admin();
update private.iap_products set enabled = true;
select pg_temp.as_user('b0b0b0b0-0000-0000-0000-000000000001');
select save_profile('{"username":"rt_one","coins":1000}'::jsonb);
select is((select array_agg(k order by k) from jsonb_object_keys(public.get_client_policy()) k),
  array['accountStatus','cosmeticPurchasesEnabled','economyMode','fulfillmentHold','minSupportedBuild',
        'minSupportedVersionLabel','schemaVersion','serverTime'], 'policy has exactly the contract keys');
select is(public.get_client_policy() - 'serverTime',
  '{"schemaVersion":1,"economyMode":"legacy","cosmeticPurchasesEnabled":false,"fulfillmentHold":false,
    "minSupportedBuild":null,"minSupportedVersionLabel":null,"accountStatus":"unreconciled"}'::jsonb,
  'legacy policy: purchases closed, account unreconciled');
select ok(public.get_client_policy()->>'serverTime' ~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$', 'serverTime is UTC ISO-8601');
select pg_temp.as_user('b0b0b0b0-0000-0000-0000-000000000002');
select save_profile('{"username":"rt_two","coins":900000}'::jsonb);
select pg_temp.as_user('b0b0b0b0-0000-0000-0000-000000000003');
select save_profile('{"username":"rt_three","coins":200}'::jsonb);
select pg_temp.as_user('b0b0b0b0-0000-0000-0000-000000000004');
select save_profile('{"username":"rt_four","coins":0}'::jsonb);
select pg_temp.as_user('b0b0b0b0-0000-0000-0000-000000000005');
select save_profile('{"username":"rt_five","coins":0}'::jsonb);
select pg_temp.as_user('b0b0b0b0-0000-0000-0000-000000000006');
select save_profile('{"username":"rt_six","coins":0}'::jsonb);
-- rt7 / rt8: no username yet (may claim a legacy profile after the cutover).
select pg_temp.as_user('b0b0b0b0-0000-0000-0000-000000000007');
select save_profile('{"username":"","coins":10000}'::jsonb);
select pg_temp.as_user('b0b0b0b0-0000-0000-0000-000000000008');
select save_profile('{"username":"","coins":0}'::jsonb);
select pg_temp.as_admin();
-- rt2: a paid Production pack, already consumed by a 1.1-era save.
select pg_temp.rec('b0b0b0b0-0000-0000-0000-000000000002', 'rp-2', 'com.perfecttap.coins.500');
select pg_temp.as_user('b0b0b0b0-0000-0000-0000-000000000002');
select save_profile('{"coins":900500}'::jsonb);
select pg_temp.as_admin();
-- rt3: a paid Production pack still pending (not yet in the profile balance).
select is(pg_temp.rec('b0b0b0b0-0000-0000-0000-000000000003', 'rp-3', 'com.perfecttap.coins.1200'), 'fulfillment_held',
  'legacy: a coin pack is held per transaction (never an aggregate counter)');
select ok(coalesce((select pending_iap_coins from private.economy where user_id = 'b0b0b0b0-0000-0000-0000-000000000003'), 0) = 0
  and (select fulfillment_status from private.purchase_ledger where environment = 'Production' and transaction_id = 'rp-3')
      = 'received_pending_fulfillment',
  'legacy: pending_iap_coins stays 0, the transaction itself waits');

-- =========================== environment isolation ===========================
select throws_ok($$ select pg_temp.rec('b0b0b0b0-0000-0000-0000-000000000001', 'x-1', 'com.perfecttap.removeads', 'Xcode') $$,
  'P0001', 'invalid_environment', 'Xcode transactions are rejected');
select throws_ok($$ select pg_temp.rec('b0b0b0b0-0000-0000-0000-000000000001', 'x-2', 'com.perfecttap.removeads', 'LocalTesting') $$,
  'P0001', 'invalid_environment', 'LocalTesting transactions are rejected');
insert into public.leaderboard_scores (mode, user_id, username, score) values
  ('classic', 'b0b0b0b0-0000-0000-0000-000000000004', 'rt_four', 4000),
  ('classic', 'b0b0b0b0-0000-0000-0000-000000000005', 'rt_five', 3000);
select is(pg_temp.rec('b0b0b0b0-0000-0000-0000-000000000004', 'dup-1', 'com.perfecttap.removeads', 'Sandbox'),
  'environment_mismatch', 'a Sandbox transaction on a Production account is an environment mismatch');
select is(private.env_of('b0b0b0b0-0000-0000-0000-000000000004'), 'Production',
  'a Sandbox transaction never converts a Production account');
select ok(exists (select 1 from public.leaderboard_scores where user_id = 'b0b0b0b0-0000-0000-0000-000000000004'),
  'a Sandbox transaction never deletes Production leaderboard rows');
select ok((select fulfillment_status = 'environment_mismatch' and revoked_at is null from private.purchase_ledger
           where environment = 'Sandbox' and transaction_id = 'dup-1')
  and not coalesce((select no_ads from private.economy where user_id = 'b0b0b0b0-0000-0000-0000-000000000004'), false),
  'the mismatch is kept in the ledger and grants nothing');
select is(pg_temp.rec('b0b0b0b0-0000-0000-0000-000000000004', 'dup-1', 'com.perfecttap.removeads', 'Sandbox'),
  'environment_mismatch', 'a redelivery of the mismatch stays a mismatch (never finished as granted)');
select is(pg_temp.rec('b0b0b0b0-0000-0000-0000-000000000014', 'sbx-1', 'com.perfecttap.removeads', 'Sandbox'), 'granted',
  'a pre-provisioned Sandbox identity is credited in the Sandbox environment');
select is(pg_temp.rec('b0b0b0b0-0000-0000-0000-000000000014', 'sbx-2', 'com.perfecttap.removeads', 'Production'),
  'environment_mismatch', 'a Production transaction on a Sandbox identity is a mismatch too');
insert into public.leaderboard_scores (mode, user_id, username, score)
values ('classic', 'b0b0b0b0-0000-0000-0000-000000000014', 'rt_sbx', 9999);
select pg_temp.as_user('b0b0b0b0-0000-0000-0000-000000000005');
select is((select array_agg(username order by username) from public.get_leaderboard('classic', 20)), array['rt_five', 'rt_four'],
  'a Sandbox identity never appears on the Production leaderboard');
select pg_temp.as_admin();
select is(pg_temp.rec('b0b0b0b0-0000-0000-0000-000000000001', 'dup-1', 'com.perfecttap.removeads', 'Production'), 'granted',
  'the same transaction id in Production is a different ledger row');
select is((select count(*)::int from private.purchase_ledger where transaction_id = 'dup-1'), 2,
  'ledger uniqueness is (environment, transaction_id)');
select is(private.env_of('b0b0b0b0-0000-0000-0000-000000000001'), 'Production',
  'a Production transaction never changes the account environment');
-- Duels never mix a test account with a real player.
select pg_temp.as_user('b0b0b0b0-0000-0000-0000-000000000005');
create temp table duel_code on commit drop as select code from public.create_duel('duel');
select pg_temp.as_user('b0b0b0b0-0000-0000-0000-000000000014');
select throws_ok(format($$ select * from public.join_duel(%L) $$, (select code from duel_code)), 'P0001', 'duel_unavailable',
  'a Sandbox identity cannot join a Production player''s duel');
-- Sandbox notifications only touch Sandbox rows.
select pg_temp.as_admin();
select is(pg_temp.rec('b0b0b0b0-0000-0000-0000-000000000006', 'rp-6', 'com.perfecttap.skin.neonpulse'), 'granted',
  'Production skin purchase');
select is(public.process_app_store_notification('n-sbx-1', 'REFUND', null, now(), 'rp-6', 'rp-6',
  'com.perfecttap.skin.neonpulse', 'Sandbox', 'b0b0b0b0-0000-0000-0000-000000000006', now()), 'revoked',
  'a Sandbox refund for the same id only tombstones the Sandbox environment');
select ok((select revoked_at is null from private.purchase_ledger where environment = 'Production' and transaction_id = 'rp-6')
  and (select data->'owned_items' ? 'theme_neonpulse' from private.profile_data where id = 'b0b0b0b0-0000-0000-0000-000000000006'),
  'the Production row and its skin are untouched by a Sandbox notification');
select throws_ok($$ select public.process_app_store_notification('n-x-1', 'REFUND', null, now(), 'rp-6', 'rp-6',
  'com.perfecttap.skin.neonpulse', 'Xcode', null, now()) $$, 'P0001', 'invalid_environment',
  'notifications outside Production / Sandbox are rejected');

-- =========================== illegal transitions ===========================
select throws_like($$ select private.economy_transition('authoritative', pg_temp.sv(), 'skip the activation') $$,
  '%illegal transition legacy -> authoritative%', 'legacy -> authoritative is illegal');
select throws_like($$ select private.economy_transition('contained', pg_temp.sv(), 'contain a legacy economy') $$,
  '%illegal transition legacy -> contained%', 'legacy -> contained is illegal');
select throws_like($$ select private.economy_transition('activating', pg_temp.sv(), 'activate unapproved', 'balanced-premium-rc1') $$,
  '%approved config%', 'activating needs an approved config');
select throws_like($$ select private.economy_transition('activating', pg_temp.sv(), 'short') $$,
  '%reason%', 'a reason (>= 10 chars) is required');

-- =========================== trial activation + abort ===========================
update private.economy_configs set approved_by = 'pgtap', approved_at = now() where version = 'balanced-premium-rc1';
select is(private.economy_transition('activating', pg_temp.sv(), 'pgtap trial activation', 'balanced-premium-rc1')->>'mode',
  'activating', 'legacy -> activating');
select throws_like($$ select private.economy_transition('contained', pg_temp.sv(), 'contain during activation') $$,
  '%illegal transition activating -> contained%', 'activating -> contained is illegal');
select throws_like($$ select private.economy_transition('legacy', pg_temp.sv() - 1, 'stale abort attempt') $$,
  '%stale state_version%', 'a transition with a stale state_version fails');
select pg_temp.as_user('b0b0b0b0-0000-0000-0000-000000000001');
select throws_ok($$ select save_profile('{"coins":5}'::jsonb) $$, 'P0001', 'economy_transition',
  'activating: save_profile answers economy_transition');
select is(public.get_client_policy()->>'economyMode', 'activating', 'policy reports activating');
select pg_temp.as_admin();
select is(pg_temp.batch_all(), 8, 'trial batches reconcile every account');
select is(pg_temp.status('b0b0b0b0-0000-0000-0000-000000000003') || ':' || pg_temp.coins('b0b0b0b0-0000-0000-0000-000000000003')
  || ':' || (select pending_iap_coins from private.economy where user_id = 'b0b0b0b0-0000-0000-0000-000000000003'),
  'accepted:1400:0', 'trial: pending pack converted (200 + 1200)');
select is(pg_temp.status('b0b0b0b0-0000-0000-0000-000000000007') || ':' || pg_temp.bal('b0b0b0b0-0000-0000-0000-000000000007'),
  'review:0', 'trial: a 10,000-coin balance is review, opened at the floor');
select throws_like($$ select private.support_adjust_balance('b0b0b0b0-0000-0000-0000-000000000001', 100, 'pgtap', 'ACT-1',
  'goodwill during activation') $$, '%activating%', 'support adjustments are refused while activating');
select throws_like($$ select private.support_set_legacy_opening('b0b0b0b0-0000-0000-0000-000000000007', 500, 'pgtap', 'ACT-2',
  'resolve during activation') $$, '%activating%', 'legacy resolutions are refused while activating');
select is(private.economy_abort_activation(pg_temp.sv(), 'pgtap abort before cutover')->>'mode', 'legacy',
  'abort: activating -> legacy before the cutover');
select is(pg_temp.status('b0b0b0b0-0000-0000-0000-000000000001'), 'pending', 'abort returns classified accounts to pending');
select is(pg_temp.status('b0b0b0b0-0000-0000-0000-000000000003') || ':' || pg_temp.coins('b0b0b0b0-0000-0000-0000-000000000003')
  || ':' || (select pending_iap_coins from private.economy where user_id = 'b0b0b0b0-0000-0000-0000-000000000003'),
  'pending:1400:0', 'abort after pending conversion: the paid coins stay in the profile balance, nothing pending is lost');
select is((select count(*)::int from private.economy_events
           where event_key = private.iap_event_key('iap_coins', 'Production', 'rp-3')), 1,
  'abort keeps the conversion ledger credit (a later activation never credits it twice)');
select is(pg_temp.status('b0b0b0b0-0000-0000-0000-000000000007') || ':' || pg_temp.coins('b0b0b0b0-0000-0000-0000-000000000007'),
  'pending:10000', 'abort for a review account: back to pending, profile balance untouched');
select is((select status from private.legacy_economy_reviews where user_id = 'b0b0b0b0-0000-0000-0000-000000000007'),
  'pending', 'abort reopens the review row');
select is((select count(*)::int from private.legacy_economy_snapshots), 8, 'abort keeps the immutable snapshots');
select is((select status from private.economy_reconcile_runs where kind = 'activation'), 'aborted', 'run marked aborted');
select ok(not exists (select 1 from private.economy_configs where active), 'no active config after the abort');

-- =========================== real activation ===========================
select is(private.economy_transition('activating', pg_temp.sv(), 'pgtap activation for real', 'balanced-premium-rc1',
  '{"review_factor": 3}'::jsonb)->'params'->>'review_factor', '3', 'activation records its (owner-approved) thresholds');
-- A coin pack bought during the activation by a not yet reconciled player is held per transaction.
select is(pg_temp.rec('b0b0b0b0-0000-0000-0000-000000000005', 'ra-5', 'com.perfecttap.coins.500'), 'fulfillment_held',
  'activating: a paid transaction is recorded and held');
select is((select fulfillment_status from private.purchase_ledger where environment = 'Production' and transaction_id = 'ra-5'),
  'received_pending_fulfillment', 'activating: unreconciled account keeps the transaction itself pending');
select throws_like($$ select private.economy_transition('authoritative', pg_temp.sv(), 'cutover too early') $$,
  '%unclassified%', 'cutover is refused while accounts are unclassified');
select is(pg_temp.batch_all(), 8, 'batches reconcile every account (resumable, 2 per batch)');
select is((select count(*)::int from private.economy_resume_activation(100)), 0, 'resume finds nothing left');
select is((private.economy_activation_progress()->>'unclassified')::int, 0, 'progress: no unclassified account');
select is(private.economy_transition('authoritative', pg_temp.sv(), 'pgtap cutover')->>'mode', 'authoritative',
  'cutover: activating -> authoritative');
select ok((select activated_at is not null from private.economy_runtime where environment = 'Production')
  and (select active from private.economy_configs where version = 'balanced-premium-rc1'),
  'cutover sets activated_at and derives the active config');

-- classification outcomes
select is(pg_temp.status('b0b0b0b0-0000-0000-0000-000000000002') || ':' || pg_temp.bal('b0b0b0b0-0000-0000-0000-000000000002')
  || ':' || pg_temp.coins('b0b0b0b0-0000-0000-0000-000000000002'), 'rejected:500:901000',
  'rejected: opening = verified floor, the held pack is credited once per transaction, the gap stays in the profile');
select is((select disputed_balance from private.legacy_economy_snapshots s
           join private.economy_reconcile_runs r on r.run_id = s.reconcile_run_id and r.status = 'completed'
           where s.user_id = 'b0b0b0b0-0000-0000-0000-000000000002'), 900500::bigint, 'snapshot keeps the disputed gap (unverified client coins)');
select is(pg_temp.status('b0b0b0b0-0000-0000-0000-000000000003') || ':' || pg_temp.bal('b0b0b0b0-0000-0000-0000-000000000003'),
  'accepted:1400', 'accepted: legacy balance kept + pending pack credited');
select is((select metadata->>'transaction_id' from private.economy_events
           where event_key = private.iap_event_key('iap_coins', 'Production', 'rp-3')), 'rp-3',
  'the pending pack became a ledger credit linked to its transaction');
select is((select pending_iap_coins from private.economy where user_id = 'b0b0b0b0-0000-0000-0000-000000000005'),
  0::bigint, 'activation-time pending coins converted');
select throws_like($$ update private.legacy_economy_snapshots set opening_balance = 0 $$, '%append-only%',
  'snapshots are immutable');
select is(pg_temp.rec('b0b0b0b0-0000-0000-0000-000000000003', 'rp-3', 'com.perfecttap.coins.1200'), 'already_granted',
  'a converted pack replayed after the cutover is not credited twice');
select pg_temp.as_user('b0b0b0b0-0000-0000-0000-000000000002');
select is(public.get_client_policy()->>'accountStatus', 'rejected', 'policy reports the caller''s rejected status');
select pg_temp.as_user('b0b0b0b0-0000-0000-0000-000000000003');
select is(public.get_client_policy()->>'economyMode' || ':' || (public.get_client_policy()->>'accountStatus'),
  'authoritative:accepted', 'policy: authoritative + accepted');

-- =========================== H1: post-activation claims never erase ledger coins ===========================
select pg_temp.as_admin();
insert into legacy.players (firebase_uid, username, friend_code, data) values
  ('fb_h1_7', 'h1seven', null, '{"coins": 0}'::jsonb),
  ('fb_h1_8', 'h1eight', null, '{"coins": 50000, "stats": {"totalGames": 1000}}'::jsonb);
insert into legacy.players (firebase_uid, username, friend_code, data) values
  ('fb_n1_acc', 'n1accepted', null, '{"coins": 1500}'::jsonb),
  ('fb_n1_rev', 'n1review', null, '{"coins": 10000}'::jsonb);
insert into legacy.players (firebase_uid, username, friend_code, data) values
  ('fb_n2_acc', 'n2accepted', null, '{"coins": 1000}'::jsonb),
  ('fb_n2_rev', 'n2review', null, '{"coins": 10000}'::jsonb);
insert into private.legacy_snapshot_uids values ('fb_h1_7'), ('fb_h1_8'), ('fb_n1_acc'), ('fb_n1_rev'), ('fb_n2_acc'), ('fb_n2_rev');
select is(pg_temp.rec('b0b0b0b0-0000-0000-0000-000000000007', 'h1-7', 'com.perfecttap.coins.3000'), 'granted',
  'a review account buys 3,000 coins after the cutover');
select is(pg_temp.bal('b0b0b0b0-0000-0000-0000-000000000007'), 3000::bigint, 'the paid coins are on its ledger balance');
select is(private.support_adjust_balance('b0b0b0b0-0000-0000-0000-000000000008', 4000, 'pgtap', 'H1-8',
  'earned coins before a legacy claim')->>'status', 'applied', 'an accepted account holds 4,000 ledger coins');
select is(public.claim_legacy_profile_fresh('b0b0b0b0-0000-0000-0000-000000000007', 'fb_h1_7')->>'status', 'claimed',
  'review account claims an (empty) legacy profile');
select is(public.claim_legacy_profile_fresh('b0b0b0b0-0000-0000-0000-000000000008', 'fb_h1_8')->>'status', 'claimed',
  'accepted account claims a large legacy profile');
-- N1: brand-new users claim after the cutover (no profile, no ledger history).
select is(public.claim_legacy_profile_fresh('b0b0b0b0-0000-0000-0000-000000000009', 'fb_n1_acc')->>'status', 'claimed',
  'N1: a fresh user claims a small legacy profile');
select is(public.claim_legacy_profile_fresh('b0b0b0b0-0000-0000-0000-000000000010', 'fb_n1_rev')->>'status', 'claimed',
  'N1: a fresh user claims a large legacy profile');
select is(public.claim_legacy_profile_fresh('b0b0b0b0-0000-0000-0000-000000000011', 'fb_n1_jit',
  '{"username":"n1jit","coins":2000}'::jsonb)->>'status', 'claimed', 'N1: a fresh user claims a JIT-only document');
select is((select legacy_status || ':' || legacy_opening_balance || ':' || confirmed_balance from private.economy
           where user_id = 'b0b0b0b0-0000-0000-0000-000000000009'), 'pending:1500:0',
  'N1: claimed coins are not counted twice; the capture-trigger number is not ledger truth');
select is((select legacy_status || ':' || legacy_opening_balance || ':' || confirmed_balance from private.economy
           where user_id = 'b0b0b0b0-0000-0000-0000-000000000011') || ':' || pg_temp.coins('b0b0b0b0-0000-0000-0000-000000000011'),
  'review:2000:0:2000', 'N1: JIT claim goes to review, candidate not doubled, nothing spendable');
-- N2: a coin pack bought BEFORE the first profile save, then a legacy claim.
select is(pg_temp.rec('b0b0b0b0-0000-0000-0000-000000000012', 'n2-12', 'com.perfecttap.coins.500'), 'granted',
  'N2: fresh user (no profile) buys 500 coins');
select pg_temp.rec('b0b0b0b0-0000-0000-0000-000000000013', 'n2-13', 'com.perfecttap.coins.500');
select is(public.claim_legacy_profile_fresh('b0b0b0b0-0000-0000-0000-000000000012', 'fb_n2_acc')->>'status', 'claimed',
  'N2: then claims a 1,000-coin legacy profile');
select is(public.claim_legacy_profile_fresh('b0b0b0b0-0000-0000-0000-000000000013', 'fb_n2_rev')->>'status', 'claimed',
  'N2: another claims a 10,000-coin legacy profile');
select is((select legacy_status || ':' || legacy_opening_balance || ':' || confirmed_balance from private.economy
           where user_id = 'b0b0b0b0-0000-0000-0000-000000000012'), 'pending:1500:500',
  'N2: candidate = legacy coins (from the legacy source) + paid coins, counted once');
select throws_like($$ select * from private.reconcile_legacy_economy(false) $$, '%operator%',
  'a write reconcile needs operator, ticket and reason');
create temp table h1_recon on commit drop as select * from private.reconcile_legacy_economy(false, p_operator => 'pgtap',
  p_ticket => 'H1-RECON', p_reason => 'post-activation reconcile of claims');
select is(pg_temp.status('b0b0b0b0-0000-0000-0000-000000000007') || ':' || pg_temp.bal('b0b0b0b0-0000-0000-0000-000000000007')
  || ':' || pg_temp.coins('b0b0b0b0-0000-0000-0000-000000000007'), 'accepted:3000:3000',
  'H1: review account + claim + reconcile keeps the paid coins');
select is(pg_temp.status('b0b0b0b0-0000-0000-0000-000000000008') || ':' || pg_temp.bal('b0b0b0b0-0000-0000-0000-000000000008')
  || ':' || pg_temp.coins('b0b0b0b0-0000-0000-0000-000000000008'), 'review:4000:54000',
  'H1: earned ledger coins survive a large claim classified review (never opened below confirmed_balance)');
select is((select disputed_balance from private.legacy_economy_reviews where user_id = 'b0b0b0b0-0000-0000-0000-000000000008'),
  50000::bigint, 'H1: the claimed remainder is disputed, not lost');
select is(pg_temp.status('b0b0b0b0-0000-0000-0000-000000000009') || ':' || pg_temp.bal('b0b0b0b0-0000-0000-0000-000000000009')
  || ':' || pg_temp.coins('b0b0b0b0-0000-0000-0000-000000000009'), 'accepted:1500:1500',
  'N1: fresh accepted claim opens at the claimed balance, once');
select is(pg_temp.status('b0b0b0b0-0000-0000-0000-000000000010') || ':' || pg_temp.bal('b0b0b0b0-0000-0000-0000-000000000010')
  || ':' || pg_temp.coins('b0b0b0b0-0000-0000-0000-000000000010'), 'review:0:10000',
  'N1: fresh review claim opens at the verified floor (0); the client number never becomes spendable');
select is((select verified_floor || ':' || disputed_balance from private.legacy_economy_reviews
           where user_id = 'b0b0b0b0-0000-0000-0000-000000000010'), '0:10000', 'N1: review gap kept as disputed');
select is(pg_temp.status('b0b0b0b0-0000-0000-0000-000000000012') || ':' || pg_temp.bal('b0b0b0b0-0000-0000-0000-000000000012')
  || ':' || pg_temp.coins('b0b0b0b0-0000-0000-0000-000000000012'), 'accepted:1500:1500',
  'N2 accepted: legacy coins preserved, paid coins counted exactly once');
select is(pg_temp.status('b0b0b0b0-0000-0000-0000-000000000013') || ':' || pg_temp.bal('b0b0b0b0-0000-0000-0000-000000000013')
  || ':' || (select disputed_balance from private.legacy_economy_reviews where user_id = 'b0b0b0b0-0000-0000-0000-000000000013'),
  'review:500:10000', 'N2 review: opens at the paid coins (once); the legacy coins are disputed, not discarded');
select is((select count(*)::int from private.economy_events where source = 'iap_coins'
           and event_key in (private.iap_event_key('iap_coins', 'Production', 'n2-12'),
                             private.iap_event_key('iap_coins', 'Production', 'n2-13'))), 2,
  'N2: one ledger credit per pack');
select is((select count(*)::int from private.support_actions where action = 'economy_reconcile' and ticket = 'H1-RECON'), 1,
  'post-activation reconcile is audited');

-- =========================== C2: fulfilment hold ===========================
select pg_temp.as_admin();
select private.set_economy_control('fulfillment_hold', 'true'::jsonb, pg_temp.sv(), 'pgtap hold paid credits');
select is(pg_temp.rec('b0b0b0b0-0000-0000-0000-000000000003', 'rh-1', 'com.perfecttap.coins.500'), 'fulfillment_held',
  'C2: a verified purchase is recorded but held');
select is((select fulfillment_status from private.purchase_ledger where transaction_id = 'rh-1'),
  'received_pending_fulfillment', 'C2: ledger status received_pending_fulfillment');
select is(pg_temp.bal('b0b0b0b0-0000-0000-0000-000000000003'), 1400::bigint, 'C2: nothing credited');
select is(pg_temp.rec('b0b0b0b0-0000-0000-0000-000000000003', 'rh-1', 'com.perfecttap.coins.500'), 'fulfillment_held',
  'C2: the retry is still held');
select pg_temp.rec('b0b0b0b0-0000-0000-0000-000000000003', 'rh-2', 'com.perfecttap.coins.500');
select is(public.process_app_store_notification('n-rh-2', 'REFUND', null, now(), 'rh-2', 'rh-2',
  'com.perfecttap.coins.500', 'Production', 'b0b0b0b0-0000-0000-0000-000000000003', now()), 'revoked',
  'C2: a refund of a held transaction is processed');
select is(pg_temp.bal('b0b0b0b0-0000-0000-0000-000000000003'), 1400::bigint, 'C2: refund of a held purchase debits nothing');

-- =========================== C1: containment ===========================
select is(private.economy_transition('contained', pg_temp.sv(), 'pgtap contain the economy')->>'mode', 'contained',
  'authoritative -> contained');
select is(pg_temp.rec('b0b0b0b0-0000-0000-0000-000000000003', 'rh-3', 'com.perfecttap.coins.500'), 'fulfillment_held',
  'contained + hold: still recorded and held');
-- A held row that will fail to credit (its ledger key is already taken by another user).
select pg_temp.rec('b0b0b0b0-0000-0000-0000-000000000003', 'rh-bad', 'com.perfecttap.coins.500');
insert into private.economy_events (user_id, kind, event_key, source, amount)
values ('b0b0b0b0-0000-0000-0000-000000000001', 'ledger_delta',
        private.iap_event_key('iap_coins', 'Production', 'rh-bad'), 'iap_coins', 1);
select throws_like($$ select private.fulfill_held_purchases() $$, '%lift the fulfilment hold first%',
  'held purchases are not credited while the hold is on');
select is(private.set_economy_control('fulfillment_hold', 'false'::jsonb, pg_temp.sv(), 'pgtap lift the hold')->>'hold_lifted',
  'true', 'lifting the hold only flips the flag');
select is(pg_temp.bal('b0b0b0b0-0000-0000-0000-000000000003'), 1400::bigint, 'the lift itself credits nothing');
select is((select f->>'fulfilled' || ':' || jsonb_array_length(f->'failed') || ':' || (f->>'remaining')
           from (select private.fulfill_held_purchases(100) as f) x), '2:1:1',
  'batched crediting: two credited, the failing row reported and skipped (no rollback)');
select is((select fulfillment_hold from private.economy_runtime where environment = 'Production'), false, 'the lift stays committed despite the failing row');
select is(pg_temp.bal('b0b0b0b0-0000-0000-0000-000000000003'), 2400::bigint, 'held purchases credited exactly once (+500 +500)');
select is(pg_temp.rec('b0b0b0b0-0000-0000-0000-000000000003', 'rh-1', 'com.perfecttap.coins.500'), 'already_granted',
  'the client retry after the lift answers already_granted');
select is(pg_temp.bal('b0b0b0b0-0000-0000-0000-000000000003'), 2400::bigint, 'the retry credits nothing more');
select is(pg_temp.rec('b0b0b0b0-0000-0000-0000-000000000003', 'rc-1', 'com.perfecttap.coins.500'), 'granted',
  'C1: contained still credits a verified purchase');
select is(public.process_app_store_notification('n-rc-1', 'REFUND', null, now(), 'rc-1', 'rc-1',
  'com.perfecttap.coins.500', 'Production', 'b0b0b0b0-0000-0000-0000-000000000003', now()), 'revoked',
  'C1: contained processes a refund');
select is(public.process_app_store_notification('n-rc-1b', 'REFUND_REVERSED', null, now() + interval '1 second', 'rc-1', 'rc-1',
  'com.perfecttap.coins.500', 'Production', 'b0b0b0b0-0000-0000-0000-000000000003', null), 'reinstated',
  'C1: contained processes a refund reversal');
select is(pg_temp.bal('b0b0b0b0-0000-0000-0000-000000000003'), 2900::bigint, 'credit, refund and reversal net to +500');

-- =========================== DB-level invariants ===========================
select throws_like($$ select private.economy_transition('legacy', pg_temp.sv(), 'go back to legacy') $$,
  '%illegal transition contained -> legacy%', 'contained -> legacy is impossible');
select set_config('perfecttap.economy_runtime_writer', 'on', true);
select throws_ok($$ update private.economy_runtime set mode = 'legacy', state_version = state_version + 1 where environment = 'Production' $$,
  '23514', null, 'even a raw write cannot return an activated economy to legacy (CHECK)');
select throws_like($$ update private.economy_runtime set activated_at = now() - interval '1 day',
                      state_version = state_version + 1 where environment = 'Production' $$, '%immutable%', 'activated_at is immutable');
select throws_like($$ update private.economy_runtime set note = 'x' where environment = 'Production' $$, '%advance by exactly one%',
  'every raw write must advance state_version');
select set_config('perfecttap.economy_runtime_writer', '', true);
select throws_like($$ update private.economy_configs set approved_at = null, approved_by = null
                      where version = 'balanced-premium-rc1' $$, '%cannot be un-approved%',
  'the runtime config cannot be un-approved');
select throws_like($$ select private.set_economy_control('cosmetic_purchases_enabled', 'true'::jsonb, pg_temp.sv(),
                      'open cosmetics on a non-cosmetic config') $$, '%cosmetic config%',
  'cosmetic purchases cannot open outside an authoritative cosmetic config');
select throws_like($$ select private.set_economy_control('sales_enabled_production', 'true'::jsonb, pg_temp.sv(),
                      'open sales while contained') $$, '%authoritative%', 'sales cannot open while contained');
select is((select count(*)::int from private.support_actions where action in ('economy_transition', 'economy_control')), 8,
  'every transition and control change is audited');

select * from finish();
rollback;
