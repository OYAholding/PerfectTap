-- 1.2.1 avatar ownership (20261210100000; plan V3 §5.4 + addendum §1.3).
-- Production runs authoritative here; Sandbox is left in `legacy` (how a local
-- stack starts) to prove ledger_only is never weaker in Sandbox.
begin;
create extension if not exists pgtap with schema extensions;
do $$
declare s text;
begin
  select n.nspname into s from pg_extension e join pg_namespace n on n.oid = e.extnamespace where e.extname = 'pgtap';
  perform set_config('search_path', 'public, ' || quote_ident(coalesce(s, 'extensions')), false);
end $$;
select plan(92);

insert into private.sandbox_identity_allowlist (email, ticket, reason, created_by)
values ('sbx@avatar.local', 'T-AV', 'pgtap sandbox identity', 'pgtap');
insert into auth.users (id, email, aud, role) values
  ('a7a00000-0000-0000-0000-000000000001', 'buyer@avatar.local', 'authenticated', 'authenticated'),
  ('a7a00000-0000-0000-0000-000000000002', 'season@avatar.local', 'authenticated', 'authenticated'),
  ('a7a00000-0000-0000-0000-000000000003', 'starter@avatar.local', 'authenticated', 'authenticated'),
  ('a7a00000-0000-0000-0000-000000000004', 'grand@avatar.local', 'authenticated', 'authenticated'),
  ('a7a00000-0000-0000-0000-000000000005', 'attack@avatar.local', 'authenticated', 'authenticated'),
  ('a7a00000-0000-0000-0000-000000000006', 'viewer@avatar.local', 'authenticated', 'authenticated'),
  ('a7a00000-0000-0000-0000-000000000007', 'claim@avatar.local', 'authenticated', 'authenticated'),
  ('a7a00000-0000-0000-0000-000000000008', 'claim8@avatar.local', 'authenticated', 'authenticated'),
  ('a7a00000-0000-0000-0000-000000000009', 'sbx@avatar.local', 'authenticated', 'authenticated');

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
create function pg_temp.sv(env text) returns bigint language sql as $$
  select state_version from private.economy_runtime where environment = env
$$;
create function pg_temp.activate(env text) returns void language plpgsql as $$
declare run uuid; n int;
begin
  update private.economy_configs set approved_by = coalesce(approved_by, 'pgtap'), approved_at = coalesce(approved_at, now())
  where version = 'balanced-premium-rc1';
  perform private.economy_transition('activating', pg_temp.sv(env), 'pgtap activation ' || env, 'balanced-premium-rc1',
                                     null, null, null, env);
  select reconcile_run_id into run from private.economy_runtime where environment = env;
  loop
    select count(*) into n from private.economy_reconcile_batch(run, 1000);
    exit when n = 0;
  end loop;
  perform private.economy_transition('authoritative', pg_temp.sv(env), 'pgtap cutover ' || env, null, null, null, null, env);
end $$;
create function pg_temp.avatar(uid uuid) returns text language sql as $$
  select avatar from public.profiles where id = uid
$$;
create function pg_temp.pub(uid uuid) returns jsonb language sql as $$
  select public_data from public.profiles where id = uid
$$;
create function pg_temp.data(uid uuid) returns jsonb language sql as $$
  select data from private.profile_data where id = uid
$$;
create function pg_temp.entitled(uid uuid, item text) returns boolean language sql as $$
  select private.avatar_entitled(uid, item)
$$;
create function pg_temp.duel(code text, host uuid, host_avatar text, guest uuid, guest_avatar text, ago interval) returns uuid
language plpgsql as $$
declare id uuid;
begin
  insert into public.duels (code, mode, status, host_id, host_name, host_avatar, host_score, host_combo, host_verified,
                            host_submitted_at, guest_id, guest_name, guest_avatar, guest_score, guest_combo, guest_verified,
                            guest_submitted_at, created_at, joined_at, completed_at)
  values (code, 'duel', 'completed', host, (select username from public.profiles where profiles.id = host), host_avatar,
          100, 1, true, now() - ago, guest, (select username from public.profiles where profiles.id = guest), guest_avatar,
          200, 1, true, now() - ago, now() - ago - interval '2 minutes', now() - ago - interval '1 minute', now() - ago)
  returning duels.id into id;
  return id;
end $$;
-- EXECUTE grantees of a function (owner excluded), for v1/v2 grant parity.
create function pg_temp.acl(f regprocedure) returns text[] language sql as $$
  select coalesce(array_agg(g order by g), '{}') from (
    select case when x.grantee = 0 then 'PUBLIC' else pg_get_userbyid(x.grantee) end || ':' || x.privilege_type as g
    from pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) x
    where p.oid = f and x.grantee <> p.proowner) s
$$;

-- ============================== catalog ==============================
select is((select count(*)::int from private.avatar_catalog where tier = 'legacy_priced' and active), 9,
  'nine priced pre-1.2.1 avatars are legacy_priced');
select is((select count(*)::int from private.avatar_catalog where tier = 'ledger_only' and active), 0,
  'group B is ledger_only and inactive');
select throws_ok($$ insert into private.avatar_catalog (item_id, tier, active) values ('avatar_newcomer', 'legacy_priced', true) $$,
  'P0001', 'avatar_catalog: legacy_priced is closed; new avatars are ledger_only', 'no new legacy_priced avatar');
select throws_ok($$ update private.avatar_catalog set tier = 'legacy_priced' where item_id = 'avatar_knight' $$,
  'P0001', 'avatar_catalog: legacy_priced is closed; new avatars are ledger_only', 'a ledger_only avatar cannot be promoted');

-- ============================== setup ==============================
select pg_temp.activate('Production');
update private.economy_shop_items set enabled = true where config_version = 'balanced-premium-rc1';

select pg_temp.as_user('a7a00000-0000-0000-0000-000000000001'); select save_profile('{"username":"buyer_one"}'::jsonb);
select pg_temp.as_user('a7a00000-0000-0000-0000-000000000002'); select save_profile('{"username":"season_two"}'::jsonb);
select pg_temp.as_user('a7a00000-0000-0000-0000-000000000003'); select save_profile('{"username":"starter_three"}'::jsonb);
select pg_temp.as_user('a7a00000-0000-0000-0000-000000000004'); select save_profile('{"username":"grand_four"}'::jsonb);
select pg_temp.as_user('a7a00000-0000-0000-0000-000000000005'); select save_profile('{"username":"attack_five"}'::jsonb);
select pg_temp.as_user('a7a00000-0000-0000-0000-000000000006'); select save_profile('{"username":"viewer_six"}'::jsonb);
select pg_temp.as_admin();
update private.economy set legacy_status = 'accepted', confirmed_balance = 5000
where user_id in ('a7a00000-0000-0000-0000-000000000001', 'a7a00000-0000-0000-0000-000000000003');
update private.profile_data set data = jsonb_set(data, '{coins}', '5000')
where id in ('a7a00000-0000-0000-0000-000000000001', 'a7a00000-0000-0000-0000-000000000003');

-- ===================== legitimate owners (§5.4 row 1) =====================
-- ledger: a real coin purchase
select pg_temp.as_user('a7a00000-0000-0000-0000-000000000001');
select is(purchase_economy_item('a7a0eeee-0000-0000-0000-000000000001', 'avatar_ninja')->>'status', 'applied',
  'ledger: coin purchase of a priced avatar');
select save_profile('{"username":"buyer_one","avatar":"avatar_ninja","equipped_avatar":"avatar_ninja"}'::jsonb);
select pg_temp.as_admin();
select is(pg_temp.avatar('a7a00000-0000-0000-0000-000000000001'), 'avatar_ninja', 'ledger: purchased avatar is kept');
select ok(exists (select 1 from private.avatar_ownership where user_id = 'a7a00000-0000-0000-0000-000000000001'
                    and item_id = 'avatar_ninja' and basis = 'ledger'), 'ledger: basis = ledger');

-- grant: season premium tier (economy_grants row as record_verified_rewarded_claim writes it)
insert into private.economy_grants (user_id, source, grant_key, server_day, event_key, amount, item_id, metadata)
values ('a7a00000-0000-0000-0000-000000000002', 'season_tier', 'season_premium:pgtap:20', current_date,
        gen_random_uuid(), 0, 'avatar_dragon', '{}'::jsonb);
select private.set_profile_item('a7a00000-0000-0000-0000-000000000002', 'avatar_dragon', true);
select pg_temp.as_user('a7a00000-0000-0000-0000-000000000002');
select save_profile('{"username":"season_two","avatar":"avatar_dragon","equipped_avatar":"avatar_dragon"}'::jsonb);
select pg_temp.as_admin();
select is(pg_temp.avatar('a7a00000-0000-0000-0000-000000000002'), 'avatar_dragon', 'grant: season reward avatar is kept');

-- grant: starter gift through the real economy path
select pg_temp.as_user('a7a00000-0000-0000-0000-000000000003');
select is(public.submit_economy_event(gen_random_uuid(), 'starter_item', '{"item_id":"avatar_cool"}'::jsonb)->>'itemID',
  'avatar_cool', 'grant: starter avatar claimed');
select save_profile('{"username":"starter_three","avatar":"avatar_cool","equipped_avatar":"avatar_cool"}'::jsonb);
select pg_temp.as_admin();
select is(pg_temp.avatar('a7a00000-0000-0000-0000-000000000003'), 'avatar_cool', 'grant: starter avatar is kept');
select ok(exists (select 1 from private.avatar_ownership where user_id = 'a7a00000-0000-0000-0000-000000000003'
                    and item_id = 'avatar_cool' and basis = 'grant'), 'grant: basis = grant');

-- grandfathered: owned_items stored before the deploy, captured by the migration query
update private.profile_data
   set data = jsonb_set(data, '{owned_items}', '["avatar_unicorn","avatar_knight","theme_fire","not_an_avatar"]'::jsonb)
 where id = 'a7a00000-0000-0000-0000-000000000004';
select is(array(select item_id from private.avatar_baseline_candidates()
                where user_id = 'a7a00000-0000-0000-0000-000000000004'),
  array['avatar_unicorn'], 'baseline capture: legacy_priced ids only (group B, themes and junk ignored)');
insert into private.avatar_ownership_baseline (user_id, item_id, source)
select user_id, item_id, 'migration_snapshot' from private.avatar_baseline_candidates()
where user_id = 'a7a00000-0000-0000-0000-000000000004';
select pg_temp.as_user('a7a00000-0000-0000-0000-000000000004');
select save_profile('{"username":"grand_four","avatar":"avatar_unicorn","equipped_avatar":"avatar_unicorn"}'::jsonb);
select pg_temp.as_admin();
select is(pg_temp.avatar('a7a00000-0000-0000-0000-000000000004'), 'avatar_unicorn', 'grandfathered: legacy avatar is kept');
select ok(exists (select 1 from private.avatar_ownership where user_id = 'a7a00000-0000-0000-0000-000000000004'
                    and item_id = 'avatar_unicorn' and basis = 'grandfathered_unverified'),
  'grandfathered: basis = grandfathered_unverified');

-- grandfathered via a Firebase snapshot account claimed after the deploy
insert into legacy.players (firebase_uid, username, friend_code, data) values
  ('fb_av_seven', 'claim_seven', null,
   '{"username":"claim_seven","owned_items":["avatar_king","avatar_ghost"],"avatar":"avatar_king","equipped_avatar":"avatar_king"}'::jsonb);
insert into private.legacy_snapshot_uids values ('fb_av_seven');
select is(array(select item_id from private.avatar_legacy_baseline_candidates() where firebase_uid = 'fb_av_seven'),
  array['avatar_king'], 'Firebase baseline capture: legacy_priced ids only');
insert into private.avatar_ownership_legacy_baseline (firebase_uid, item_id)
select firebase_uid, item_id from private.avatar_legacy_baseline_candidates() where firebase_uid = 'fb_av_seven';
select is(public.claim_legacy_profile_fresh('a7a00000-0000-0000-0000-000000000007', 'fb_av_seven')->>'status', 'claimed',
  'legacy claim');
-- F-B4-1: no re-save. claim_legacy_profile saves before it inserts the claim row;
-- the owned Firebase avatar must survive that very first save, or a 1.2.0 client
-- reads avatar_default back and saves it over the owned avatar.
select is(pg_temp.avatar('a7a00000-0000-0000-0000-000000000007'), 'avatar_king',
  'legacy claim: Firebase avatar kept by the claim save itself (profiles.avatar, no re-save)');
select is(pg_temp.pub('a7a00000-0000-0000-0000-000000000007')->>'equipped_avatar', 'avatar_king',
  'legacy claim: public_data.equipped_avatar kept (no re-save)');
select is((pg_temp.data('a7a00000-0000-0000-0000-000000000007')->>'avatar') || ':'
          || (pg_temp.data('a7a00000-0000-0000-0000-000000000007')->>'equipped_avatar'), 'avatar_king:avatar_king',
  'legacy claim: own profile_data avatar / equipped_avatar kept (no re-save)');
-- ...but only what the Firebase snapshot entitles: a group-B id is not restored.
insert into legacy.players (firebase_uid, username, friend_code, data) values
  ('fb_av_eight', 'claim_eight', null,
   '{"username":"claim_eight","owned_items":["avatar_ghost"],"avatar":"avatar_ghost","equipped_avatar":"avatar_ghost"}'::jsonb);
insert into private.legacy_snapshot_uids values ('fb_av_eight');
insert into private.avatar_ownership_legacy_baseline (firebase_uid, item_id)
select firebase_uid, item_id from private.avatar_legacy_baseline_candidates() where firebase_uid = 'fb_av_eight';
select is(public.claim_legacy_profile_fresh('a7a00000-0000-0000-0000-000000000008', 'fb_av_eight')->>'status', 'claimed',
  'legacy claim (group-B avatar)');
select is(pg_temp.avatar('a7a00000-0000-0000-0000-000000000008') || ':'
          || (pg_temp.pub('a7a00000-0000-0000-0000-000000000008')->>'equipped_avatar') || ':'
          || (pg_temp.data('a7a00000-0000-0000-0000-000000000008')->>'equipped_avatar'),
  'avatar_default:avatar_default:avatar_default', 'legacy claim: a non-entitled Firebase avatar is not restored');

-- ================== direct API manipulation (§5.4 row 2-3) ==================
select pg_temp.as_user('a7a00000-0000-0000-0000-000000000005');
select save_profile('{"username":"attack_five","avatar":"avatar_wizard","equipped_avatar":"avatar_wizard","owned_items":["avatar_wizard"]}'::jsonb);
select pg_temp.as_admin();
select is(pg_temp.avatar('a7a00000-0000-0000-0000-000000000005'), 'avatar_default', 'unowned priced avatar is reset');
select ok(not coalesce(pg_temp.data('a7a00000-0000-0000-0000-000000000005')->'owned_items' ? 'avatar_wizard', false),
  'forged owned_items entry is refused (authoritative)');
select is(pg_temp.pub('a7a00000-0000-0000-0000-000000000005')->>'equipped_avatar', 'avatar_default',
  'forged public_data.equipped_avatar is reset');
select is(pg_temp.data('a7a00000-0000-0000-0000-000000000005')->>'equipped_avatar', 'avatar_default',
  'forged profile_data.equipped_avatar is reset');
select is(pg_temp.data('a7a00000-0000-0000-0000-000000000005')->>'avatar', 'avatar_default',
  'forged profile_data.avatar is reset');
select pg_temp.as_user('a7a00000-0000-0000-0000-000000000005');
select save_profile('{"username":"attack_five","avatar":"cat","equipped_avatar":{"id":"avatar_king"}}'::jsonb);
select pg_temp.as_admin();
select is(pg_temp.avatar('a7a00000-0000-0000-0000-000000000005'), 'avatar_default', 'arbitrary string is reset');
select is(pg_temp.pub('a7a00000-0000-0000-0000-000000000005')->'equipped_avatar', '"avatar_default"'::jsonb,
  'non-string equipped_avatar is reset');
select pg_temp.as_user('a7a00000-0000-0000-0000-000000000005');
select is(get_my_profile()->>'equipped_avatar', 'avatar_default', 'owner reads the effective equipped avatar');

-- ================== ledger_only and inactive (§5.4 row 3-4) ==================
select pg_temp.as_admin();
update private.profile_data set data = jsonb_set(data, '{owned_items}', '["avatar_knight"]'::jsonb)
where id = 'a7a00000-0000-0000-0000-000000000005';
update private.avatar_catalog set active = true where item_id = 'avatar_knight';
select ok(not pg_temp.entitled('a7a00000-0000-0000-0000-000000000005', 'avatar_knight'),
  'ledger_only: owned_items alone never entitles');
insert into private.avatar_ownership_baseline (user_id, item_id, source)
values ('a7a00000-0000-0000-0000-000000000005', 'avatar_knight', 'legacy_runtime');
select ok(not pg_temp.entitled('a7a00000-0000-0000-0000-000000000005', 'avatar_knight'),
  'ledger_only: a grandfathered row never entitles');
insert into private.economy_grants (user_id, source, grant_key, server_day, event_key, amount, item_id, metadata)
values ('a7a00000-0000-0000-0000-000000000005', 'challenge', 'pgtap:knight', current_date, gen_random_uuid(), 0,
        'avatar_knight', '{}'::jsonb);
select ok(pg_temp.entitled('a7a00000-0000-0000-0000-000000000005', 'avatar_knight'), 'ledger_only: a server grant entitles');
update private.avatar_catalog set active = false where item_id = 'avatar_knight';
select ok(not pg_temp.entitled('a7a00000-0000-0000-0000-000000000005', 'avatar_knight'),
  'inactive avatar is refused even with a ledger record');
select ok(not pg_temp.entitled('a7a00000-0000-0000-0000-000000000001', 'avatar_unknown'), 'unknown id is refused');
select ok(pg_temp.entitled('a7a00000-0000-0000-0000-000000000005', 'default')
          and pg_temp.entitled('a7a00000-0000-0000-0000-000000000005', 'avatar_default'), 'free avatars always allowed');

-- ============ Sandbox in legacy mode: same ledger_only rules ============
select is((select mode from private.economy_runtime where environment = 'Sandbox'), 'legacy', 'precondition: Sandbox runs legacy');
select pg_temp.as_user('a7a00000-0000-0000-0000-000000000009');
select save_profile('{"username":"sandbox_nine","owned_items":["avatar_alien","avatar_knight","junk"],"avatar":"avatar_alien"}'::jsonb);
select pg_temp.as_admin();
select is(array(select item_id from private.avatar_ownership_baseline
                where user_id = 'a7a00000-0000-0000-0000-000000000009' and source = 'legacy_runtime'),
  array['avatar_alien'], 'legacy runtime: only legacy_priced ids are captured');
select is(pg_temp.avatar('a7a00000-0000-0000-0000-000000000009'), 'avatar_alien', 'legacy runtime: legacy avatar kept');
update private.avatar_catalog set active = true where item_id = 'avatar_knight';
select ok(not pg_temp.entitled('a7a00000-0000-0000-0000-000000000009', 'avatar_knight'),
  'Sandbox legacy: ledger_only still refused with owned_items');
insert into private.economy_grants (user_id, source, grant_key, server_day, event_key, amount, item_id, metadata)
values ('a7a00000-0000-0000-0000-000000000009', 'challenge', 'pgtap:knight', current_date, gen_random_uuid(), 0,
        'avatar_knight', '{}'::jsonb);
select ok(pg_temp.entitled('a7a00000-0000-0000-0000-000000000009', 'avatar_knight'),
  'Sandbox: a server grant entitles, exactly as in Production');
update private.avatar_catalog set active = false where item_id = 'avatar_knight';

-- ============== existing exposure, no new save (§5.4 row 5) ==============
-- Pre-deploy state: an avatar the account never owned, stored by a 1.2.0-era save.
alter table public.profiles disable trigger profiles_avatar_guard;
update public.profiles set avatar = 'avatar_devil', public_data = public_data || '{"equipped_avatar":"avatar_devil"}'::jsonb
where id = 'a7a00000-0000-0000-0000-000000000005';
alter table public.profiles enable trigger profiles_avatar_guard;
insert into public.leaderboard_scores (mode, user_id, username, score, max_combo, session_id) values
  ('classic', 'a7a00000-0000-0000-0000-000000000005', 'attack_five', 9999, 10, gen_random_uuid()),
  ('endless', 'a7a00000-0000-0000-0000-000000000001', 'buyer_one', 500, 5, gen_random_uuid());
insert into private.period_bests (period_type, period_key, mode, user_id, score, session_id)
select 'week', k.week_key, 'classic', 'a7a00000-0000-0000-0000-000000000005', 777, gen_random_uuid()
from private.current_period_keys('a7a00000-0000-0000-0000-000000000005') k;
select pg_temp.duel('NOSNAP', 'a7a00000-0000-0000-0000-000000000006', null, 'a7a00000-0000-0000-0000-000000000005', null,
                    interval '1 day') as nosnap \gset
alter table public.duels disable trigger avatar_snapshot_guard;
select pg_temp.duel('HIST01', 'a7a00000-0000-0000-0000-000000000006', 'default', 'a7a00000-0000-0000-0000-000000000005',
                    'avatar_devil', interval '3 days') as hist \gset
alter table public.duels enable trigger avatar_snapshot_guard;

select pg_temp.as_user('a7a00000-0000-0000-0000-000000000006');
select is((select p->>'avatar' from get_player_profiles(array['a7a00000-0000-0000-0000-000000000005'::uuid]) p),
  'avatar_default', 'get_player_profiles: avatar filtered without a new save');
select is((select p->>'equipped_avatar' from get_player_profiles(array['a7a00000-0000-0000-0000-000000000005'::uuid]) p),
  'avatar_default', 'get_player_profiles: public_data.equipped_avatar filtered');
select is((select s->>'avatar' from search_players('attack_fi') s), 'avatar_default', 'search_players filtered');
select is((select r->>'avatar' from get_recent_players(10) r where r->>'username' = 'attack_five'), 'avatar_default',
  'get_recent_players filtered');
select is((select h->'opponent'->>'avatar' from get_match_history(50, null) h where h->>'duel_id' = :'nosnap'),
  'avatar_default', 'get_match_history: no snapshot → effective avatar');
select is((select h->'opponent'->>'avatar' from get_match_history(50, null) h where h->>'duel_id' = :'hist'),
  'avatar_devil', 'get_match_history: completed-duel snapshot is history and stays unchanged');
select is((select jsonb_agg(to_jsonb(t)) from get_leaderboard_v2('classic', 10) t),
  '[{"username":"attack_five","score":9999,"verified":true,"avatar":"avatar_default"}]'::jsonb,
  'get_leaderboard_v2 filtered');
select is((select jsonb_agg(to_jsonb(t)) from get_period_leaderboard_v2('week', 'classic', 10) t),
  '[{"username":"attack_five","score":777,"verified":true,"avatar":"avatar_default"}]'::jsonb,
  'get_period_leaderboard_v2 filtered');
select is((select t.avatar from get_leaderboard_v2('endless', 10) t), 'avatar_ninja', 'get_leaderboard_v2 shows an owned avatar');
select is((select array_agg(p->>'avatar' order by p->>'uid') from get_player_profiles(array[
            'a7a00000-0000-0000-0000-000000000001', 'a7a00000-0000-0000-0000-000000000002', 'a7a00000-0000-0000-0000-000000000003',
            'a7a00000-0000-0000-0000-000000000004', 'a7a00000-0000-0000-0000-000000000007']::uuid[]) p),
  array['avatar_ninja', 'avatar_dragon', 'avatar_cool', 'avatar_unicorn', 'avatar_king'],
  'legitimate owners are shown to other players (ledger, season, starter, baseline, Firebase claim)');
select is((select array_agg(p->>'equipped_avatar' order by p->>'uid') from get_player_profiles(array[
            'a7a00000-0000-0000-0000-000000000001', 'a7a00000-0000-0000-0000-000000000002', 'a7a00000-0000-0000-0000-000000000003',
            'a7a00000-0000-0000-0000-000000000004', 'a7a00000-0000-0000-0000-000000000007']::uuid[]) p),
  array['avatar_ninja', 'avatar_dragon', 'avatar_cool', 'avatar_unicorn', 'avatar_king'],
  'legitimate equipped avatars are shown to other players');

-- 1.2.0 decoders: v1 payloads unchanged and non-empty, exact values.
select is((select jsonb_agg(to_jsonb(t)) from get_leaderboard('classic', 10) t),
  '[{"username":"attack_five","score":9999,"verified":true}]'::jsonb, '1.2.0: get_leaderboard row shape and values unchanged');
select is((select jsonb_agg(to_jsonb(t)) from get_period_leaderboard('week', 'classic', 10) t),
  '[{"username":"attack_five","score":777,"verified":true}]'::jsonb, '1.2.0: get_period_leaderboard unchanged');

-- New snapshots carry the effective avatar (profile_identity, create_friend_request, invite_to_duel).
select pg_temp.as_user('a7a00000-0000-0000-0000-000000000005');
select ok(send_friend_request_to('a7a00000-0000-0000-0000-000000000006') is not null, 'friend request sent');
select (send_rematch(:'nosnap')).id as inv \gset
select pg_temp.as_user('a7a00000-0000-0000-0000-000000000006');
select is((select from_avatar from public.friend_requests where from_uid = 'a7a00000-0000-0000-0000-000000000005'),
  'avatar_default', 'friend_requests snapshot (read directly / Realtime) is filtered');
select is((select from_avatar from public.duel_invitations where id = :'inv'), 'avatar_default',
  'duel_invitations snapshot is filtered');
select pg_temp.as_admin();
select is((select d.host_avatar from public.duels d join public.duel_invitations i on i.duel_id = d.id where i.id = :'inv'),
  'avatar_default', 'new duel host snapshot is filtered');
select is(pg_temp.avatar('a7a00000-0000-0000-0000-000000000005'), 'avatar_devil',
  'no repair: the stored value is untouched until the next save');

select pg_temp.as_user('a7a00000-0000-0000-0000-000000000006');
select block_player('a7a00000-0000-0000-0000-000000000005');
select is((select b->>'avatar' from get_blocked_players() b), 'avatar_default', 'get_blocked_players filtered');

select pg_temp.as_user('a7a00000-0000-0000-0000-000000000005');
select save_profile('{"username":"attack_five","avatar":"avatar_devil","equipped_avatar":"avatar_devil"}'::jsonb);
select pg_temp.as_admin();
select is(pg_temp.avatar('a7a00000-0000-0000-0000-000000000005'), 'avatar_default', 'the next save resets it');

-- F-B4-5 / F-B4-4: forged sender AND recipient snapshots, on INSERT and UPDATE;
-- an UPDATE that leaves a snapshot unchanged never rewrites it.
insert into public.friend_requests (from_uid, to_uid, from_username, from_avatar, to_username, to_avatar)
values ('a7a00000-0000-0000-0000-000000000003', 'a7a00000-0000-0000-0000-000000000001', 'x', 'avatar_dragon', 'y', 'avatar_devil')
returning id as fr \gset
select is((select from_avatar || ':' || to_avatar from public.friend_requests where id = :'fr'), 'avatar_default:avatar_default',
  'forged sender and recipient avatars on INSERT are filtered');
update public.friend_requests set to_avatar = 'avatar_ninja', from_avatar = 'avatar_king' where id = :'fr';
select is((select from_avatar || ':' || to_avatar from public.friend_requests where id = :'fr'), 'avatar_default:avatar_ninja',
  'snapshot UPDATE: forged value filtered, entitled value kept');
alter table public.friend_requests disable trigger avatar_snapshot_guard;
update public.friend_requests set from_avatar = 'avatar_devil' where id = :'fr';
alter table public.friend_requests enable trigger avatar_snapshot_guard;
update public.friend_requests set status = 'cancelled', responded_at = now() where id = :'fr';
select is((select from_avatar from public.friend_requests where id = :'fr'), 'avatar_devil',
  'an UPDATE that does not touch the snapshot leaves the existing value as it is (no repair)');

-- ============================ effective privileges ============================
select ok(not has_column_privilege('anon', 'public.profiles', 'avatar', 'SELECT'), 'anon: no SELECT(avatar)');
select ok(not has_column_privilege('authenticated', 'public.profiles', 'avatar', 'SELECT'), 'authenticated: no SELECT(avatar)');
select ok(not has_column_privilege('public', 'public.profiles', 'avatar', 'SELECT'), 'PUBLIC: no SELECT(avatar)');
select ok(not has_column_privilege('authenticator', 'public.profiles', 'avatar', 'SELECT'), 'authenticator: no SELECT(avatar)');
select is(array(select r from unnest(array['anon', 'authenticated', 'public', 'authenticator']) r
                where has_table_privilege(r, 'public.profiles', 'SELECT')), '{}'::text[],
  'no client role has table-level SELECT on profiles');
select is(array(select r.rolname::text from pg_auth_members m
                join pg_roles r on r.oid = m.roleid join pg_roles a on a.oid = m.member
                where a.rolname = 'authenticator' and r.rolname <> 'service_role'
                  and has_column_privilege(r.oid, 'public.profiles'::regclass, 'avatar', 'SELECT')), '{}'::text[],
  'no role PostgREST can switch to, except service_role, can read profiles.avatar');
select is((select count(*)::int from information_schema.role_column_grants
           where table_schema = 'public' and table_name = 'profiles' and column_name = 'avatar'
             and grantee in ('anon', 'authenticated', 'PUBLIC')), 0, 'role_column_grants: no avatar grant to clients');
select is((select count(*)::int from information_schema.role_table_grants
           where table_schema = 'public' and table_name = 'profiles' and privilege_type = 'SELECT'
             and grantee in ('anon', 'authenticated', 'PUBLIC')), 0, 'role_table_grants: no table SELECT to clients');
select is(array(select r.rolname::text from pg_roles r
                where r.rolname in ('anon', 'authenticated')
                  and (pg_has_role(r.oid, 'service_role', 'MEMBER') or pg_has_role(r.oid, 'postgres', 'MEMBER')
                       or pg_has_role(r.oid, 'pg_read_all_data', 'MEMBER')
                       or pg_has_role(r.oid, case when r.rolname = 'anon' then 'authenticated' else 'anon' end, 'MEMBER'))),
  '{}'::text[], 'role memberships: anon / authenticated inherit nothing privileged');
select is((select count(*)::int from pg_default_acl d
           left join pg_namespace n on n.oid = d.defaclnamespace
           cross join lateral aclexplode(d.defaclacl) x
           where d.defaclrole = 'postgres'::regrole and d.defaclobjtype = 'r' and n.nspname = 'public'
             and x.grantee in ('anon'::regrole, 'authenticated'::regrole)), 0,
  'pg_default_acl: new public tables owned by postgres are not granted to anon / authenticated');
select ok((select relrowsecurity from pg_class where oid = 'public.profiles'::regclass), 'RLS enabled on profiles');
select is((select array_agg(format('%s:%s:%s', policyname, cmd, roles::text) order by policyname)
           from pg_policies where schemaname = 'public' and tablename = 'profiles'),
  array['profiles readable within the same environment:SELECT:{authenticated}'], 'RLS: one SELECT policy, authenticated only');
select ok(not exists (select 1 from pg_publication_tables where tablename = 'profiles'), 'profiles is not published to Realtime');

select pg_temp.as_user('a7a00000-0000-0000-0000-000000000006');
select throws_ok($$ select avatar from public.profiles limit 1 $$, '42501', null, 'authenticated: direct SELECT avatar refused');
select lives_ok($$ select id, username, level from public.profiles limit 1 $$, 'authenticated: other public columns still readable');
select pg_temp.as_anon();
select throws_ok($$ select avatar from public.profiles limit 1 $$, '42501', null, 'anon: direct SELECT avatar refused');
select pg_temp.as_admin();

-- v2: same grants and invoker shape as v1; v1 signatures untouched.
select is(pg_temp.acl('public.get_leaderboard_v2(text,integer)'), pg_temp.acl('public.get_leaderboard(text,integer)'),
  'get_leaderboard_v2 has exactly the grants of v1');
select is(pg_temp.acl('public.get_period_leaderboard_v2(text,text,integer)'),
  pg_temp.acl('public.get_period_leaderboard(text,text,integer)'), 'get_period_leaderboard_v2 has exactly the grants of v1');
select is(pg_temp.acl('private.get_period_leaderboard_v2(text,text,integer)'),
  pg_temp.acl('private.get_period_leaderboard(text,text,integer)'), 'private period body v2 has exactly the grants of v1');
select is(pg_temp.acl('private.board_avatar(uuid)'), pg_temp.acl('public.get_leaderboard(text,integer)'),
  'F-B4-8: board_avatar has exactly the grants of v1 get_leaderboard');
select ok(not (select prosecdef from pg_proc where oid = 'public.get_leaderboard_v2(text,integer)'::regprocedure)
          and not (select prosecdef from pg_proc where oid = 'public.get_period_leaderboard_v2(text,text,integer)'::regprocedure),
  'public v2 functions are SECURITY INVOKER like v1');
select is(pg_get_function_result('public.get_leaderboard(text,integer)'::regprocedure),
  'TABLE(username text, score integer, verified boolean)', 'v1 get_leaderboard return type unchanged');
select is(pg_get_function_result('public.get_period_leaderboard(text,text,integer)'::regprocedure),
  'TABLE(username text, score integer, verified boolean)', 'v1 get_period_leaderboard return type unchanged');

-- ============================ frozen baseline ============================
select throws_ok($$ update private.avatar_ownership_baseline set source = 'legacy_runtime'
                    where user_id = 'a7a00000-0000-0000-0000-000000000004' $$,
  'P0001', 'avatar_ownership_baseline is append-only', 'baseline rows cannot be changed');
select throws_ok($$ delete from private.avatar_ownership_legacy_baseline $$,
  'P0001', 'avatar_ownership_legacy_baseline is frozen', 'Firebase baseline cannot be deleted');
select ok(not has_table_privilege('authenticated', 'private.avatar_ownership_baseline', 'INSERT')
          and not has_table_privilege('service_role', 'private.avatar_ownership_baseline', 'INSERT')
          and not has_table_privilege('authenticated', 'private.avatar_catalog', 'UPDATE'),
  'no client or service-role writes to the ownership tables');

-- F-B4-3: account deletion. Per-account baseline rows go with the auth user
-- (cascade); the Firebase baseline stays frozen but no longer reaches anyone
-- (the legacy_claims link is gone).
delete from auth.users where id in ('a7a00000-0000-0000-0000-000000000004', 'a7a00000-0000-0000-0000-000000000007');
select is((select count(*)::int from private.avatar_ownership_baseline where user_id = 'a7a00000-0000-0000-0000-000000000004'), 0,
  'account deletion: per-account baseline rows are removed');
select is((select count(*)::int from private.avatar_ownership
           where user_id in ('a7a00000-0000-0000-0000-000000000004', 'a7a00000-0000-0000-0000-000000000007')), 0,
  'account deletion: no ownership reaches a deleted account');
select is((select count(*)::int from private.avatar_ownership_legacy_baseline where firebase_uid = 'fb_av_seven'), 1,
  'account deletion: Firebase baseline row is left frozen (documented)');

select * from finish();
rollback;
