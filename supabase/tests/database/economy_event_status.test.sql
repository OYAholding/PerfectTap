-- 1.2.1 get_economy_event_status (20261211100000; plan V3 §9.3 / D7, addendum §1.4).
-- Covers: signature + VOLATILE + definer/invoker + search_path, ACL, auth,
-- owner vs stranger vs anon, every status the lookup can produce, the
-- not_found shape for foreign / unknown / null keys, the 60/min rate limit,
-- and that NO economy table changes (content hash + pg_stat_xact), only
-- private.rate_limits.
begin;
create extension if not exists pgtap with schema extensions;
do $$
declare s text;
begin
  select n.nspname into s from pg_extension e join pg_namespace n on n.oid = e.extnamespace where e.extname = 'pgtap';
  perform set_config('search_path', 'public, ' || quote_ident(coalesce(s, 'extensions')), false);
end $$;
select plan(56);

-- ------------------------------------------------------------------ fixtures
insert into auth.users (id, email, aud, role) values
  ('e1e00000-0000-0000-0000-00000000000a', 'owner@status.local',    'authenticated', 'authenticated'),
  ('e1e00000-0000-0000-0000-00000000000b', 'stranger@status.local', 'authenticated', 'authenticated'),
  ('e1e00000-0000-0000-0000-00000000000c', 'fresh@status.local',    'authenticated', 'authenticated'),
  ('e1e00000-0000-0000-0000-00000000000d', 'rate@status.local',     'authenticated', 'authenticated');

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

-- Owner (A) rows, one per source table / outcome, with fixed timestamps.
insert into private.economy_grants (user_id, source, grant_key, server_day, event_key, amount, capped, created_at)
values
  ('e1e00000-0000-0000-0000-00000000000a', 'gameplay', 'pgtap:status:gameplay', current_date,
   'e1e10000-0000-0000-0000-000000000001', 30, 0, '2026-12-01 10:00:00+00'),
  ('e1e00000-0000-0000-0000-00000000000a', 'quest', 'pgtap:status:quest', current_date,
   'e1e10000-0000-0000-0000-000000000002', 0, 20, '2026-12-01 10:01:00+00');
insert into private.economy_events (user_id, kind, event_key, source, amount, created_at)
values
  ('e1e00000-0000-0000-0000-00000000000a', 'credit', 'e1e10000-0000-0000-0000-000000000003', 'home_rewarded', 50,
   '2026-12-01 10:02:00+00'),
  ('e1e00000-0000-0000-0000-00000000000a', 'recorded', 'e1e10000-0000-0000-0000-000000000004', 'season_progress', 0,
   '2026-12-01 10:03:00+00');
insert into private.economy_reward_claims (user_id, source, server_day, claim_index, event_key, created_at)
values ('e1e00000-0000-0000-0000-00000000000a', 'revive', current_date, 1,
        'e1e10000-0000-0000-0000-000000000005', '2026-12-01 10:04:00+00');

create function pg_temp.st(k uuid) returns jsonb language sql as $$ select public.get_economy_event_status(k) $$;
create function pg_temp.nf() returns text language sql as $$
  select '{"status": "not_found", "granted": 0, "recorded_at": null}'::jsonb::text
$$;

-- Economy content hash (C-10: content, not row counts).
create function pg_temp.h(tbl regclass) returns text language plpgsql as $$
declare r text;
begin
  execute format('select coalesce(md5(string_agg(t::text, %L order by t::text)), %L) from %s t', ',', 'empty', tbl) into r;
  return r;
end $$;
create temp table econ_tables (tbl regclass primary key);
insert into econ_tables values
  ('private.economy'), ('private.economy_events'), ('private.economy_grants'), ('private.economy_reward_claims'),
  ('private.rewarded_ad_receipts'), ('private.purchase_ledger'), ('private.legacy_economy_reviews'),
  ('private.economy_runtime'), ('private.profile_data'), ('public.profiles'), ('private.support_actions');
create temp table h_before as select tbl, pg_temp.h(tbl) as h from econ_tables;
create temp table rl_before as select pg_temp.h('private.rate_limits') as h;
create temp table xact_before as
  select coalesce(sum(n_tup_ins + n_tup_upd + n_tup_del), 0) as n
  from pg_stat_xact_user_tables s join econ_tables e on e.tbl = format('%I.%I', s.schemaname, s.relname)::regclass;
create temp table fresh_before as
  select count(*) as n from private.economy where user_id = 'e1e00000-0000-0000-0000-00000000000c';

-- ------------------------------------------------------------------ catalog
select has_function('public', 'get_economy_event_status', array['uuid'], 'public wrapper exists (uuid)');
select has_function('private', 'get_economy_event_status', array['uuid'], 'private body exists (uuid)');
select is((select provolatile::text from pg_proc where oid = 'public.get_economy_event_status(uuid)'::regprocedure),
          'v', 'wrapper is VOLATILE (addendum §1.4)');
select is((select provolatile::text from pg_proc where oid = 'private.get_economy_event_status(uuid)'::regprocedure),
          'v', 'body is VOLATILE (check_rate writes)');
select is((select prosecdef from pg_proc where oid = 'public.get_economy_event_status(uuid)'::regprocedure),
          false, 'wrapper is SECURITY INVOKER');
select is((select prosecdef from pg_proc where oid = 'private.get_economy_event_status(uuid)'::regprocedure),
          true, 'body is SECURITY DEFINER');
select is((select array_to_string(proconfig, ',') from pg_proc where oid = 'public.get_economy_event_status(uuid)'::regprocedure),
          'search_path=""', 'wrapper search_path is empty');
select is((select array_to_string(proconfig, ',') from pg_proc where oid = 'private.get_economy_event_status(uuid)'::regprocedure),
          'search_path=""', 'body search_path is empty');
select is((select prorettype::regtype::text from pg_proc where oid = 'public.get_economy_event_status(uuid)'::regprocedure),
          'jsonb', 'returns jsonb');
select is((select pronargs::int from pg_proc where oid = 'public.get_economy_event_status(uuid)'::regprocedure),
          1, 'exactly one argument (no caller-supplied user id)');

-- ------------------------------------------------------------------ ACL
select ok(has_function_privilege('authenticated', 'public.get_economy_event_status(uuid)', 'EXECUTE'),
          'authenticated may execute the wrapper');
select ok(not has_function_privilege('anon', 'public.get_economy_event_status(uuid)', 'EXECUTE'),
          'anon may not execute the wrapper');
select ok(not has_function_privilege('service_role', 'public.get_economy_event_status(uuid)', 'EXECUTE'),
          'service_role may not execute the wrapper');
select ok(not exists (select 1 from pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
                      where p.oid = 'public.get_economy_event_status(uuid)'::regprocedure and a.grantee = 0),
          'PUBLIC has no grant on the wrapper');
select ok(has_function_privilege('authenticated', 'private.get_economy_event_status(uuid)', 'EXECUTE'),
          'authenticated may execute the body (required by the invoker wrapper; private is not served by PostgREST)');
select ok(not has_function_privilege('anon', 'private.get_economy_event_status(uuid)', 'EXECUTE'),
          'anon may not execute the body');
select ok(not has_function_privilege('service_role', 'private.get_economy_event_status(uuid)', 'EXECUTE'),
          'service_role may not execute the body');
select ok(not exists (select 1 from pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
                      where p.oid = 'private.get_economy_event_status(uuid)'::regprocedure and a.grantee = 0),
          'PUBLIC has no grant on the body');
select ok(pg_get_functiondef('private.get_economy_event_status(uuid)'::regprocedure)
            !~* '(require_active_economy|economy_runtime_share|apply_economy_delta|record_economy_event|for update|for share|insert into private\.economy )',
          'body never locks, creates economy rows or touches the runtime/ledger helpers');

-- ------------------------------------------------------------------ auth
select pg_temp.as_anon();
select throws_ok($$ select public.get_economy_event_status('e1e10000-0000-0000-0000-000000000001') $$,
                 '42501', null, 'anon: permission denied, no data');
select pg_temp.as_admin();
select set_config('request.jwt.claims', '{"role":"authenticated"}', true);
select set_config('role', 'authenticated', true);
select throws_ok($$ select public.get_economy_event_status('e1e10000-0000-0000-0000-000000000001') $$,
                 'P0001', 'not_authenticated', 'authenticated role without a uid: not_authenticated');

-- ------------------------------------------------------------------ owner
select pg_temp.as_user('e1e00000-0000-0000-0000-00000000000a');
select is(pg_temp.st('e1e10000-0000-0000-0000-000000000001'),
          jsonb_build_object('status', 'applied', 'granted', 30, 'recorded_at', '2026-12-01 10:00:00+00'::timestamptz),
          'owner: grant row → applied with its amount');
select is(pg_temp.st('e1e10000-0000-0000-0000-000000000002'),
          jsonb_build_object('status', 'capped', 'granted', 0, 'recorded_at', '2026-12-01 10:01:00+00'::timestamptz),
          'owner: fully capped grant → capped, granted 0');
select is(pg_temp.st('e1e10000-0000-0000-0000-000000000003'),
          jsonb_build_object('status', 'applied', 'granted', 50, 'recorded_at', '2026-12-01 10:02:00+00'::timestamptz),
          'owner: ledger event → applied with its amount');
select is(pg_temp.st('e1e10000-0000-0000-0000-000000000004'),
          jsonb_build_object('status', 'applied', 'granted', 0, 'recorded_at', '2026-12-01 10:03:00+00'::timestamptz),
          'owner: recorded (amount 0) ad event → applied, granted 0 (documented mapping)');
select is(pg_temp.st('e1e10000-0000-0000-0000-000000000005'),
          jsonb_build_object('status', 'applied', 'granted', 0, 'recorded_at', '2026-12-01 10:04:00+00'::timestamptz),
          'owner: reward claim only → applied, granted 0');
select is(pg_temp.st('e1e1ffff-0000-0000-0000-000000000000')::text, pg_temp.nf(), 'owner: unknown key → not_found');
select is(pg_temp.st(null)::text, pg_temp.nf(), 'owner: null key → not_found');
select is((select array_agg(k order by k) from jsonb_object_keys(pg_temp.st('e1e10000-0000-0000-0000-000000000001')) k),
          array['granted', 'recorded_at', 'status'], 'output has exactly {status, granted, recorded_at}');
select ok(pg_temp.st('e1e10000-0000-0000-0000-000000000003')->>'status' not in ('duplicate', 'rejected'),
          'the lookup never reports duplicate/rejected (C-23: synchronous replies only)');

-- ------------------------------------------------------------------ stranger
select pg_temp.as_user('e1e00000-0000-0000-0000-00000000000b');
select is(pg_temp.st('e1e10000-0000-0000-0000-000000000001')::text, pg_temp.nf(), 'stranger: owner grant key → not_found');
select is(pg_temp.st('e1e10000-0000-0000-0000-000000000002')::text, pg_temp.nf(), 'stranger: owner capped key → not_found');
select is(pg_temp.st('e1e10000-0000-0000-0000-000000000003')::text, pg_temp.nf(), 'stranger: owner event key → not_found');
select is(pg_temp.st('e1e10000-0000-0000-0000-000000000004')::text, pg_temp.nf(), 'stranger: owner recorded key → not_found');
select is(pg_temp.st('e1e10000-0000-0000-0000-000000000005')::text, pg_temp.nf(), 'stranger: owner claim key → not_found');
select is(pg_temp.st('e1e1ffff-0000-0000-0000-000000000000')::text, pg_temp.nf(),
          'stranger: random key → byte-identical not_found (no foreign/absent distinction)');

-- ------------------------------------------------------------------ no economy row
select pg_temp.as_user('e1e00000-0000-0000-0000-00000000000c');
select is(pg_temp.st('e1e10000-0000-0000-0000-000000000003')::text, pg_temp.nf(), 'player without economy row → not_found');
select pg_temp.as_admin();
select is((select count(*) from private.economy where user_id = 'e1e00000-0000-0000-0000-00000000000c'),
          (select n from fresh_before), 'no private.economy row is created by the call');

-- ------------------------------------------------------------------ rate limit (60/min)
select pg_temp.as_user('e1e00000-0000-0000-0000-00000000000d');
select lives_ok($$ select count(pg_temp.st(gen_random_uuid())) from generate_series(1, 60) $$,
                '60 calls in one window succeed');
select throws_ok($$ select pg_temp.st(gen_random_uuid()) $$, 'P0001', 'rate_limited', 'call 61 → rate_limited');
select pg_temp.as_admin();
select is((select hits from private.rate_limits where user_id = 'e1e00000-0000-0000-0000-00000000000d'
             and action = 'economy_event_status'), 60, 'the refused call does not drift the counter');
select is((select count(*)::int from private.rate_limits where action = 'economy_event_status'), 4,
          'one rate_limits row per caller, action economy_event_status');

-- ------------------------------------------------------------------ economy tables unchanged
select is(pg_temp.h('private.economy'),                (select h from h_before where tbl = 'private.economy'::regclass),                'private.economy unchanged');
select is(pg_temp.h('private.economy_events'),         (select h from h_before where tbl = 'private.economy_events'::regclass),         'private.economy_events unchanged');
select is(pg_temp.h('private.economy_grants'),         (select h from h_before where tbl = 'private.economy_grants'::regclass),         'private.economy_grants unchanged');
select is(pg_temp.h('private.economy_reward_claims'),  (select h from h_before where tbl = 'private.economy_reward_claims'::regclass),  'private.economy_reward_claims unchanged');
select is(pg_temp.h('private.rewarded_ad_receipts'),   (select h from h_before where tbl = 'private.rewarded_ad_receipts'::regclass),   'private.rewarded_ad_receipts unchanged');
select is(pg_temp.h('private.purchase_ledger'),        (select h from h_before where tbl = 'private.purchase_ledger'::regclass),        'private.purchase_ledger unchanged');
select is(pg_temp.h('private.legacy_economy_reviews'), (select h from h_before where tbl = 'private.legacy_economy_reviews'::regclass), 'private.legacy_economy_reviews unchanged');
select is(pg_temp.h('private.economy_runtime'),        (select h from h_before where tbl = 'private.economy_runtime'::regclass),        'private.economy_runtime unchanged');
select is(pg_temp.h('private.profile_data'),           (select h from h_before where tbl = 'private.profile_data'::regclass),           'private.profile_data unchanged');
select is(pg_temp.h('public.profiles'),                (select h from h_before where tbl = 'public.profiles'::regclass),                'public.profiles unchanged');
select is(pg_temp.h('private.support_actions'),        (select h from h_before where tbl = 'private.support_actions'::regclass),        'private.support_actions unchanged');
select isnt(pg_temp.h('private.rate_limits'), (select h from rl_before), 'private.rate_limits is the only table that changed');
select is((select coalesce(sum(n_tup_ins + n_tup_upd + n_tup_del), 0)
           from pg_stat_xact_user_tables s join econ_tables e on e.tbl = format('%I.%I', s.schemaname, s.relname)::regclass),
          (select n from xact_before), 'pg_stat_xact: 0 inserts/updates/deletes on economy tables during the calls');
select ok((select coalesce(sum(n_tup_ins + n_tup_upd), 0) from pg_stat_xact_user_tables
           where schemaname = 'private' and relname = 'rate_limits') > 0, 'pg_stat_xact: rate_limits was written');

select * from finish();
rollback;
