-- Owner decision 2026-12-03: canonical environment identity, per-environment
-- runtime, transaction-level IAP accounting (migration 20261204100000).
begin;
create extension if not exists pgtap with schema extensions;
do $$
declare s text;
begin
  select n.nspname into s from pg_extension e join pg_namespace n on n.oid = e.extnamespace where e.extname = 'pgtap';
  perform set_config('search_path', 'public, ' || quote_ident(coalesce(s, 'extensions')), false);
end $$;
select plan(61);

-- Sandbox identities exist only because they were allowlisted before the account.
insert into private.sandbox_identity_allowlist (email, ticket, reason, created_by) values
  ('sbx1@env.local', 'T-ENV', 'pgtap sandbox identity', 'pgtap'),
  ('sbx2@env.local', 'T-ENV', 'pgtap sandbox identity', 'pgtap');
insert into auth.users (id, email, aud, role) values
  ('e0000000-0000-0000-0000-000000000001', 'prod1@env.local', 'authenticated', 'authenticated'),
  ('e0000000-0000-0000-0000-000000000002', 'prod2@env.local', 'authenticated', 'authenticated'),
  ('e0000000-0000-0000-0000-000000000003', null, 'authenticated', 'authenticated'),
  ('e5000000-0000-0000-0000-000000000001', 'sbx1@env.local', 'authenticated', 'authenticated'),
  ('e5000000-0000-0000-0000-000000000002', 'SBX2@env.local', 'authenticated', 'authenticated');

create function pg_temp.as_user(uid uuid) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', uid, 'role', 'authenticated')::text, true);
  select set_config('role', 'authenticated', true);
$$;
create function pg_temp.as_admin() returns void language sql as $$
  select set_config('role', 'postgres', true);
  select set_config('request.jwt.claims', '', true);
$$;
create function pg_temp.sv(env text) returns bigint language sql as $$
  select state_version from private.economy_runtime where environment = env
$$;
create function pg_temp.rec(uid uuid, tx text, product text, env text) returns text language sql as $$
  select public.record_verified_purchase(uid, tx, tx, product, env, now())
$$;
create function pg_temp.bal(uid uuid) returns bigint language sql as $$
  select private.ledger_balance(uid)
$$;
create function pg_temp.credits(env text, tx text) returns int language sql as $$
  select count(*)::int from private.economy_events where event_key = private.iap_event_key('iap_coins', env, tx)
$$;
create function pg_temp.activate(env text, batch int) returns void language plpgsql as $$
declare run uuid; n int;
begin
  update private.economy_configs set approved_by = coalesce(approved_by, 'pgtap'), approved_at = coalesce(approved_at, now())
  where version = 'balanced-premium-rc1';
  perform private.economy_transition('activating', pg_temp.sv(env), 'pgtap activation ' || env, 'balanced-premium-rc1',
                                     null, null, null, env);
  select reconcile_run_id into run from private.economy_runtime where environment = env;
  loop
    select count(*) into n from private.economy_reconcile_batch(run, batch);
    exit when n = 0;
  end loop;
  perform private.economy_transition('authoritative', pg_temp.sv(env), 'pgtap cutover ' || env, null, null, null, null, env);
end $$;

-- profiles
select pg_temp.as_user('e0000000-0000-0000-0000-000000000001'); select save_profile('{"username":"env_p1","coins":100}'::jsonb);
select pg_temp.as_user('e0000000-0000-0000-0000-000000000002'); select save_profile('{"username":"env_p2","coins":50}'::jsonb);
select pg_temp.as_user('e5000000-0000-0000-0000-000000000001'); select save_profile('{"username":"env_s1","coins":0}'::jsonb);
select pg_temp.as_user('e5000000-0000-0000-0000-000000000002'); select save_profile('{"username":"env_s2","coins":0}'::jsonb);
select pg_temp.as_admin();
update private.iap_products set enabled = true;

-- ============================ identity ============================
select is(private.env_of('e0000000-0000-0000-0000-000000000001'), 'Production', 'a new account is Production by default');
select is(private.env_of('e0000000-0000-0000-0000-000000000003'), 'Production', 'an anonymous account is Production');
select is(private.env_of('e5000000-0000-0000-0000-000000000001'), 'Sandbox', 'an allowlisted email is born Sandbox');
select is(private.env_of('e5000000-0000-0000-0000-000000000002'), 'Sandbox', 'allowlist matching is case-insensitive');
select ok((select claimed_by = 'e5000000-0000-0000-0000-000000000001' from private.sandbox_identity_allowlist
           where email = 'sbx1@env.local'), 'the allowlist entry is claimed once');
select throws_like($$ update private.account_environment set environment = 'Sandbox'
                      where user_id = 'e0000000-0000-0000-0000-000000000001' $$, '%append-only%',
  'an account environment can never be changed (no conversion, even for an empty account)');
select throws_like($$ insert into private.account_environment (user_id, environment, provisioned_by)
                      values ('e0000000-0000-0000-0000-000000000003', 'Sandbox', 'x') $$,
  '%assigned at account creation only%', 'no direct assignment');
select throws_like($$ select private.support_allow_sandbox_identity('prod1@env.local', 'pgtap', 'T-1', 'convert attempt for test') $$,
  '%never converted%', 'support cannot allowlist the email of an existing account');
update auth.users set email = 'sbx3@env.local' where id = 'e0000000-0000-0000-0000-000000000003';
insert into private.sandbox_identity_allowlist (email, ticket, reason, created_by)
values ('sbx3@env.local', 'T-ENV', 'late allowlist of an existing email', 'pgtap');
update auth.users set email = 'sbx3@env.local', updated_at = now() where id = 'e0000000-0000-0000-0000-000000000003';
select is(private.env_of('e0000000-0000-0000-0000-000000000003'), 'Production',
  'an email change onto an allowlisted address does not convert an existing account');
-- fail closed
insert into auth.users (id, email, aud, role) values ('e9000000-0000-0000-0000-000000000001', null, 'authenticated', 'authenticated');
alter table private.account_environment disable trigger account_environment_append_only;
delete from private.account_environment where user_id = 'e9000000-0000-0000-0000-000000000001';   -- simulated missing row
alter table private.account_environment enable trigger account_environment_append_only;
select throws_ok($$ select private.env_of('e9000000-0000-0000-0000-000000000001') $$, 'P0001', 'environment_unassigned',
  'a missing assignment fails closed');
select throws_ok($$ select pg_temp.rec('e9000000-0000-0000-0000-000000000001', 'u-1', 'com.perfecttap.coins.500', 'Production') $$,
  'P0001', 'environment_unassigned', 'a purchase for an unassigned account fails closed (nothing recorded)');
select ok(not exists (select 1 from private.purchase_ledger where transaction_id = 'u-1'), 'no ledger row for it');
select throws_like($$ select private.economy_runtime_share() $$, '%needs an environment%',
  'the environment-less runtime accessor is gone');
select pg_temp.as_user('e5000000-0000-0000-0000-000000000001');
select is(public.get_my_environment()->>'environment', 'Sandbox', 'a player can read only their own environment');
select pg_temp.as_admin();

-- ======================= independent runtimes =======================
select pg_temp.activate('Sandbox', 1);
select is((select string_agg(environment || '=' || mode, ',' order by environment) from private.economy_runtime),
  'Production=legacy,Sandbox=authoritative', 'Sandbox runs authoritative while Production stays legacy');
select ok(not exists (select 1 from private.economy_configs where active),
  'economy_configs.active mirrors Production only (still none)');
select ok(not exists (select 1 from private.legacy_economy_snapshots s
                      join private.account_environment ae on ae.user_id = s.user_id where ae.environment = 'Production'),
  'a Sandbox activation never snapshots a Production account');
select pg_temp.as_user('e5000000-0000-0000-0000-000000000001');
select is(public.get_client_policy()->>'economyMode', 'authoritative', 'Sandbox identity sees its authoritative runtime');
select pg_temp.as_user('e0000000-0000-0000-0000-000000000001');
select is(public.get_client_policy()->>'economyMode', 'legacy', 'Production player still sees legacy');
select throws_ok($$ select public.claim_daily_economy_reward(gen_random_uuid()) $$, 'P0001', 'economy_disabled',
  'Production economy RPCs stay disabled');
select pg_temp.as_admin();
select throws_like($$ select private.set_economy_control('sales_enabled', 'true'::jsonb, pg_temp.sv('Production'),
                      'open production sales for test', 'pgtap', 'T-2', 'Production') $$,
  '%authoritative%', 'Production sales cannot open on a legacy Production runtime');
select is(private.set_economy_control('sales_enabled', 'true'::jsonb, pg_temp.sv('Sandbox'),
          'open sandbox sales for review', 'pgtap', 'T-3', 'Sandbox')->>'environment', 'Sandbox',
  'Sandbox sales open on the Sandbox runtime only');
select is(public.get_iap_sales_status()->'production'->>'salesEnabled', 'false', 'Production sales stay closed');
select throws_like($$ select private.set_economy_control('sales_enabled_sandbox', 'false'::jsonb, pg_temp.sv('Production'),
                      'wrong runtime for the sandbox switch', 'pgtap', 'T-4') $$,
  '%belongs to the Sandbox runtime%', 'a switch cannot be flipped through the other environment');

-- ===================== Sandbox value stays in Sandbox =====================
select is(pg_temp.rec('e5000000-0000-0000-0000-000000000001', 's-1', 'com.perfecttap.coins.500', 'Sandbox'), 'granted',
  'Sandbox identity: coins credited at once (Sandbox authoritative)');
select is(pg_temp.bal('e5000000-0000-0000-0000-000000000001'), 500::bigint, 'on its Sandbox ledger');
select is(pg_temp.rec('e5000000-0000-0000-0000-000000000001', 's-1', 'com.perfecttap.coins.500', 'Sandbox'), 'already_granted',
  'duplicate delivery is idempotent');
select is(pg_temp.credits('Sandbox', 's-1'), 1, 'exactly one credit for the transaction');
select throws_ok($$ select pg_temp.rec('e5000000-0000-0000-0000-000000000002', 's-1', 'com.perfecttap.coins.500', 'Sandbox') $$,
  'P0001', 'owned_by_other_account', 'cross-account replay is refused');

-- ========================= environment mismatch =========================
insert into public.leaderboard_scores (mode, user_id, username, score)
values ('classic', 'e0000000-0000-0000-0000-000000000001', 'env_p1', 777);
select is(pg_temp.rec('e0000000-0000-0000-0000-000000000001', 'm-1', 'com.perfecttap.coins.1200', 'Sandbox'),
  'environment_mismatch', 'Sandbox JWS on a Production account: mismatch');
select ok(private.env_of('e0000000-0000-0000-0000-000000000001') = 'Production'
  and exists (select 1 from public.leaderboard_scores where user_id = 'e0000000-0000-0000-0000-000000000001')
  and pg_temp.credits('Sandbox', 'm-1') = 0 and pg_temp.bal('e0000000-0000-0000-0000-000000000001') = 0,
  'no conversion, no leaderboard deletion, no value');
select is((select fulfillment_status from private.purchase_ledger where environment = 'Sandbox' and transaction_id = 'm-1'),
  'environment_mismatch', 'the verified obligation is kept in the ledger');
select is(public.process_app_store_notification('n-m-1', 'REFUND', null, now(), 'm-1', 'm-1', 'com.perfecttap.coins.1200',
  'Sandbox', 'e0000000-0000-0000-0000-000000000001', now()), 'revoked', 'a refund of a mismatch is recorded');
select is(pg_temp.bal('e0000000-0000-0000-0000-000000000001'), 0::bigint, 'the refund debits nothing (nothing was granted)');
select is(public.process_app_store_notification('n-m-2', 'REFUND_REVERSED', null, now() + interval '1 minute', 'm-1', 'm-1',
  'com.perfecttap.coins.1200', 'Sandbox', 'e0000000-0000-0000-0000-000000000001', null), 'reinstated',
  'a reversal of a mismatch is recorded');
select ok(pg_temp.credits('Sandbox', 'm-1') = 0
  and (select fulfillment_status from private.purchase_ledger where environment = 'Sandbox' and transaction_id = 'm-1')
      = 'environment_mismatch', 'a reversed mismatch is still never credited');
select is(pg_temp.rec('e5000000-0000-0000-0000-000000000001', 'm-2', 'com.perfecttap.removeads', 'Production'),
  'environment_mismatch', 'Production JWS on a Sandbox identity: mismatch too');
select is(private.support_resolve_environment_mismatch('Production', 'm-2', 'refund_advised', 'pgtap', 'T-5',
          'checked with Apple, advised refund')->>'decision', 'refund_advised', 'support closes a mismatch, audited');
select ok((select revoked_at is not null from private.purchase_ledger where environment = 'Production' and transaction_id = 'm-2')
  and not coalesce((select no_ads from private.economy where user_id = 'e5000000-0000-0000-0000-000000000001'), false),
  'closed without crediting either environment');

-- =================== per-transaction holds (Production legacy) ===================
select is(pg_temp.rec('e0000000-0000-0000-0000-000000000002', 'h-1', 'com.perfecttap.coins.500', 'Production'),
  'fulfillment_held', 'legacy: coin pack held per transaction');
select is(pg_temp.rec('e0000000-0000-0000-0000-000000000002', 'h-2', 'com.perfecttap.coins.1200', 'Production'),
  'fulfillment_held', 'second pack held');
select is(pg_temp.rec('e0000000-0000-0000-0000-000000000002', 'h-3', 'com.perfecttap.coins.3000', 'Production'),
  'fulfillment_held', 'third pack held');
select is(public.process_app_store_notification('n-h-3', 'REFUND', null, now(), 'h-3', 'h-3', 'com.perfecttap.coins.3000',
  'Production', 'e0000000-0000-0000-0000-000000000002', now()), 'revoked', 'refund before fulfilment is recorded');
select is(coalesce((select pending_iap_coins from private.economy where user_id = 'e0000000-0000-0000-0000-000000000002'), 0),
  0::bigint, 'no aggregate pending counter');
select throws_like($$ update private.economy set pending_iap_coins = 10 where user_id = 'e0000000-0000-0000-0000-000000000002' $$,
  '%frozen%', 'pending_iap_coins can no longer grow');
-- A historical aggregate (written before 20261204100000) for p1.
alter table private.economy disable trigger economy_pending_iap_coins_frozen;
update private.economy set pending_iap_coins = 700 where user_id = 'e0000000-0000-0000-0000-000000000001';
alter table private.economy enable trigger economy_pending_iap_coins_frozen;

-- interrupted activation: one account per batch, then resume
update private.economy_configs set approved_by = coalesce(approved_by, 'pgtap'), approved_at = coalesce(approved_at, now())
where version = 'balanced-premium-rc1';
select private.economy_transition('activating', pg_temp.sv('Production'), 'pgtap production activation',
                                  'balanced-premium-rc1', null, null, null, 'Production');
select is((select count(*)::int from private.economy_reconcile_batch(
           (select reconcile_run_id from private.economy_runtime where environment = 'Production'), 1)), 1,
  'first batch reconciles one account');
select ok((select count(*) from private.economy_resume_activation(100, 'Production')) >= 1, 'resume finishes the rest');
select is((select count(*)::int from private.economy_resume_activation(100, 'Production')), 0, 'a second resume is a no-op');
select ok(not exists (select 1 from private.legacy_economy_snapshots s
                      join private.economy_reconcile_runs r on r.run_id = s.reconcile_run_id
                      join private.account_environment ae on ae.user_id = s.user_id
                      where r.environment = 'Production' and ae.environment = 'Sandbox'),
  'a Production activation never snapshots a Sandbox identity');
select private.economy_transition('authoritative', pg_temp.sv('Production'), 'pgtap production cutover',
                                  null, null, null, null, 'Production');
select ok(pg_temp.credits('Production', 'h-1') = 1 and pg_temp.credits('Production', 'h-2') = 1,
  'each held pack is credited exactly once, linked to its transaction');
select is(pg_temp.credits('Production', 'h-3'), 0, 'the pack refunded before fulfilment is never credited');
select is(pg_temp.rec('e0000000-0000-0000-0000-000000000002', 'h-1', 'com.perfecttap.coins.500', 'Production'),
  'already_granted', 'StoreKit redelivery after the cutover is idempotent');
select is((select count(*)::int from private.economy_events
           where user_id = 'e0000000-0000-0000-0000-000000000002' and source = 'iap_coins'), 2,
  'no unattributed or duplicate credits');

-- ===================== historical aggregate → review =====================
select ok((select amount = 700 and status = 'open' and environment = 'Production' from private.unattributed_iap_review
           where user_id = 'e0000000-0000-0000-0000-000000000001'),
  'the unattributable historical aggregate went to the review queue');
select is((select coalesce(sum(ev.amount), 0)::bigint from private.economy_events ev
           where ev.user_id = 'e0000000-0000-0000-0000-000000000001' and ev.source = 'iap_coins'), 0::bigint,
  'it was not credited by guesswork');
select is(private.support_resolve_unattributed_iap(
          (select id from private.unattributed_iap_review where user_id = 'e0000000-0000-0000-0000-000000000001'),
          'credit', 'pgtap', 'T-6', 'receipts verified with Apple')->>'status', 'credited', 'support credits after review');
select is((private.support_resolve_unattributed_iap(
          (select id from private.unattributed_iap_review where user_id = 'e0000000-0000-0000-0000-000000000001'),
          'credit', 'pgtap', 'T-6', 'receipts verified with Apple')->>'changed')::boolean, false,
  'resolving twice changes nothing');
select is((select count(*)::int from private.economy_events
           where event_key = private.deterministic_uuid('unattributed_iap:' ||
             (select id from private.unattributed_iap_review where user_id = 'e0000000-0000-0000-0000-000000000001')::text)),
  1, 'the review credit has a deterministic key (never a random id)');
select is((select count(*)::int from private.support_actions where action = 'unattributed_iap_resolve'), 1,
  'the review decision is audited');

-- ======================= social / competitive surfaces =======================
insert into public.leaderboard_scores (mode, user_id, username, score)
values ('classic', 'e5000000-0000-0000-0000-000000000001', 'env_s1', 99999);
select ok(not exists (select 1 from public.leaderboard_scores where user_id = 'e5000000-0000-0000-0000-000000000001'),
  'a Sandbox identity never reaches the Production leaderboard');
select pg_temp.as_user('e0000000-0000-0000-0000-000000000001');
create temp table env_duel on commit drop as select code from public.create_duel('duel');
select pg_temp.as_user('e5000000-0000-0000-0000-000000000001');
select throws_ok(format($$ select * from public.join_duel(%L) $$, (select code from env_duel)), 'P0001', 'duel_unavailable',
  'a Sandbox identity cannot join a Production duel');

select * from finish();
rollback;
