-- Social system (20261204120000): match history, recent players, head-to-head,
-- add / remove / block / search, rematch, environment isolation, deletion, retention.
-- Realtime postgres_changes delivers only rows the subscriber can SELECT (RLS), so
-- the direct-read assertions below are also the Realtime isolation checks.
begin;
create extension if not exists pgtap with schema extensions;
do $$
declare s text;
begin
  select n.nspname into s from pg_extension e join pg_namespace n on n.oid = e.extnamespace where e.extname = 'pgtap';
  perform set_config('search_path', 'public, ' || quote_ident(coalesce(s, 'extensions')), false);
end $$;
select plan(68);

insert into private.sandbox_identity_allowlist (email, ticket, reason, created_by)
values ('sbx@social.local', 'T-SO', 'pgtap sandbox identity', 'pgtap');
insert into auth.users (id, email, aud, role) values
  ('50c00000-0000-0000-0000-000000000001', 'ohav@social.local', 'authenticated', 'authenticated'),
  ('50c00000-0000-0000-0000-000000000002', 'ethan@social.local', 'authenticated', 'authenticated'),
  ('50c00000-0000-0000-0000-000000000003', 'third@social.local', 'authenticated', 'authenticated'),
  ('50c00000-0000-0000-0000-000000000004', 'gone@social.local', 'authenticated', 'authenticated'),
  ('50c00000-0000-0000-0000-000000000009', 'sbx@social.local', 'authenticated', 'authenticated');

create function pg_temp.as_user(uid uuid) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', uid, 'role', 'authenticated')::text, true);
  select set_config('role', 'authenticated', true);
$$;
create function pg_temp.as_admin() returns void language sql as $$
  select set_config('role', 'postgres', true);
  select set_config('request.jwt.claims', '', true);
$$;
-- A completed duel row exactly as submit_duel_score leaves it.
create function pg_temp.duel(code text, host uuid, hs int, guest uuid, gs int, ok boolean, ago interval) returns uuid
language plpgsql as $$
declare id uuid;
begin
  insert into public.duels (code, mode, status, host_id, host_name, host_avatar, host_score, host_combo, host_verified,
                            host_submitted_at, guest_id, guest_name, guest_avatar, guest_score, guest_combo, guest_verified,
                            guest_submitted_at, created_at, joined_at, completed_at)
  values (code, 'duel', 'completed', host, (select username from public.profiles where profiles.id = host), 'avatar_unicorn',
          hs, 10, true, now() - ago, guest, (select username from public.profiles where profiles.id = guest), 'avatar_default',
          gs, 12, ok, now() - ago, now() - ago - interval '2 minutes', now() - ago - interval '1 minute', now() - ago)
  returning duels.id into id;
  return id;
end $$;
create function pg_temp.hist(uid uuid) returns setof jsonb language plpgsql as $$
begin
  perform pg_temp.as_user(uid);
  return query select * from public.get_match_history(50, null);
end $$;

select pg_temp.as_user('50c00000-0000-0000-0000-000000000001'); select save_profile('{"username":"Ohav","friend_code":"OHAV01"}'::jsonb);
select pg_temp.as_user('50c00000-0000-0000-0000-000000000002'); select save_profile('{"username":"ethan"}'::jsonb);
select pg_temp.as_user('50c00000-0000-0000-0000-000000000003'); select save_profile('{"username":"ethel_three","friend_code":"THRD03"}'::jsonb);
select pg_temp.as_user('50c00000-0000-0000-0000-000000000004'); select save_profile('{"username":"gone_four"}'::jsonb);
select pg_temp.as_user('50c00000-0000-0000-0000-000000000009'); select save_profile('{"username":"ethsbx"}'::jsonb);
select pg_temp.as_admin();

-- The owner's real case: a code duel with ethan, Ohav 4195 vs ethan 5280.
select pg_temp.duel('P4PSND', '50c00000-0000-0000-0000-000000000001', 4195, '50c00000-0000-0000-0000-000000000002', 5280,
                    true, interval '6 days') as d1 \gset
-- Two more: a verified win, a verified tie, and an unverified one.
select pg_temp.duel('WIN001', '50c00000-0000-0000-0000-000000000002', 1000, '50c00000-0000-0000-0000-000000000001', 2000, true, interval '3 days');
select pg_temp.duel('TIE001', '50c00000-0000-0000-0000-000000000001', 1500, '50c00000-0000-0000-0000-000000000002', 1500, true, interval '2 days');
select pg_temp.duel('UNV001', '50c00000-0000-0000-0000-000000000001', 9000, '50c00000-0000-0000-0000-000000000002', 10, false, interval '1 day');
select pg_temp.duel('OLD001', '50c00000-0000-0000-0000-000000000001', 100, '50c00000-0000-0000-0000-000000000003', 50, true, interval '200 days');

-- ============================== history ==============================
select is((select count(*)::int from pg_temp.hist('50c00000-0000-0000-0000-000000000001')), 5, 'every completed match is listed');
select ok((select h->>'outcome' = 'loss' and (h->>'my_score')::int = 4195 and (h->>'opponent_score')::int = 5280
                  and h->'opponent'->>'username' = 'ethan' and (h->>'verified')::boolean
           from pg_temp.hist('50c00000-0000-0000-0000-000000000001') h where h->>'duel_id' = :'d1'),
  'the code duel with ethan shows opponent, scores, verified flag and outcome');
select ok((select bool_and(h ? 'completed_at') from pg_temp.hist('50c00000-0000-0000-0000-000000000001') h), 'with dates');
select is((select h->>'outcome' from pg_temp.hist('50c00000-0000-0000-0000-000000000002') h where h->>'duel_id' = :'d1'), 'win',
  'the opponent sees the same match from their side');
select is((select (h->>'verified')::boolean from pg_temp.hist('50c00000-0000-0000-0000-000000000001') h
           where (h->>'my_score')::int = 9000), false, 'an unverified match is labelled');
select pg_temp.as_admin();
select is((select count(*)::int from public.friendships), 0, 'playing never creates a friendship by itself');

-- ====================== record, head-to-head, recent ======================
select pg_temp.as_user('50c00000-0000-0000-0000-000000000001');
select is(get_duel_record()->'verified', '{"wins":2,"losses":1,"ties":1,"verified_matches":4,"unverified_matches":1,"win_rate":0.5000}'::jsonb,
  'W/L/T and win rate count verified matches only; a tie is in the denominator');
select is(get_duel_record()->'legacy', 'null'::jsonb, 'no Firebase counters for a non-legacy account');
select is(get_head_to_head('50c00000-0000-0000-0000-000000000002')->'record'->>'losses', '1', 'head-to-head vs ethan');
select is(get_head_to_head('50c00000-0000-0000-0000-000000000002')->'record'->>'unverified_matches', '1',
  'head-to-head reports unverified matches separately');
select is((select r->>'username' from get_recent_players(10) r limit 1), 'ethan', 'ethan is the most recent player');
select is((select r->>'friendship_state' from get_recent_players(10) r where r->>'username' = 'ethan'), 'none',
  'not a friend yet');
select is(get_duel_record()->>'multiplayer_best', '4195', 'multiplayer best: best verified own duel score');
select is((select (h->>'can_rematch')::boolean from pg_temp.hist('50c00000-0000-0000-0000-000000000001') h
           where h->'opponent'->>'username' = 'ethel_three'), false, 'no rematch after 30 days');

-- ============================ add friend / remove ============================
select pg_temp.as_user('50c00000-0000-0000-0000-000000000001');
select ok(send_friend_request_to('50c00000-0000-0000-0000-000000000002') is not null, 'add friend straight from the match');
select is((select r->>'friendship_state' from get_recent_players(10) r where r->>'username' = 'ethan'), 'pending_out',
  'outgoing request state');
select throws_ok($$ select send_friend_request_to('50c00000-0000-0000-0000-000000000002') $$, 'P0001', 'request_pending',
  'no duplicate request');
select pg_temp.as_user('50c00000-0000-0000-0000-000000000002');
select is((select r->>'friendship_state' from get_recent_players(10) r where r->>'username' = 'Ohav'), 'pending_in',
  'incoming request state');
select throws_ok($$ select send_friend_request_to('50c00000-0000-0000-0000-000000000001') $$, 'P0001', 'request_pending',
  'no crossing request');
select respond_friend_request((select id from friend_requests where to_uid = '50c00000-0000-0000-0000-000000000002'), true);
select pg_temp.as_admin();
select is((select count(*)::int from public.friendships), 1, 'accepted with consent: one persistent friendship row');
select pg_temp.as_user('50c00000-0000-0000-0000-000000000003');
select throws_ok($$ select respond_friend_request((select id from public.friend_requests limit 1), true) $$,
  'P0001', 'request_not_found', 'nobody can accept on someone else''s behalf');
select pg_temp.as_user('50c00000-0000-0000-0000-000000000001');
select remove_friend('50c00000-0000-0000-0000-000000000002');
select pg_temp.as_admin();
select is((select count(*)::int from public.friendships), 0, 'remove friend');
select is((select count(*)::int from pg_temp.hist('50c00000-0000-0000-0000-000000000001')), 5, 'history survives removal');

-- ================================= rematch =================================
select pg_temp.as_user('50c00000-0000-0000-0000-000000000001');
select is((send_rematch(:'d1'::uuid)).to_uid, '50c00000-0000-0000-0000-000000000002'::uuid,
  'rematch invites the opponent without a friendship');
select throws_ok(format($$ select send_rematch(%L) $$, :'d1'), 'P0001', 'invite_pending', 'one pending rematch per pair');
select throws_ok(format($$ select send_rematch(%L) $$, (select id from public.duels where code = 'OLD001')),
  'P0001', 'rematch_expired', 'rematch only within 30 days');
select pg_temp.as_user('50c00000-0000-0000-0000-000000000003');
select throws_ok(format($$ select send_rematch(%L) $$, :'d1'), 'P0001', 'duel_not_found',
  'a non-participant cannot rematch someone else''s match');
select is((select count(*)::int from public.duels where code = 'P4PSND'), 0, 'and cannot read it either (RLS)');

-- ================================== block ==================================
select pg_temp.as_user('50c00000-0000-0000-0000-000000000002');
select send_friend_request_to('50c00000-0000-0000-0000-000000000001');
select pg_temp.as_user('50c00000-0000-0000-0000-000000000001');
select block_player('50c00000-0000-0000-0000-000000000002');
select pg_temp.as_admin();
select ok((select count(*) = 0 from public.friend_requests where status = 'pending')
  and (select count(*) = 0 from public.duel_invitations where status = 'pending'),
  'a block cancels pending requests and invitations');
select pg_temp.as_user('50c00000-0000-0000-0000-000000000002');
select throws_ok($$ select send_friend_request_to('50c00000-0000-0000-0000-000000000001') $$, 'P0001', 'player_unavailable',
  'the blocked player cannot send a request');
select is(send_friend_request('OHAV01'),
  null, 'nor by friend code (looks like an unknown code)');
select is((select count(*)::int from get_player_profiles(array['50c00000-0000-0000-0000-000000000001'::uuid])), 0,
  'nor see the blocker''s profile');
select throws_ok($$ select get_duel_record('50c00000-0000-0000-0000-000000000001') $$, 'P0001', 'player_unavailable',
  'nor the blocker''s record');
select ok((select h->'opponent'->>'uid' is null and h->'opponent'->>'username' is null and (h->'opponent'->>'unavailable')::boolean
           from pg_temp.hist('50c00000-0000-0000-0000-000000000002') h where h->>'duel_id' = :'d1'),
  'the blocked player still has the match, with the blocker shown as unavailable');
select ok((select h->'opponent'->>'username' = 'ethan' and not (h->>'can_rematch')::boolean and not (h->>'can_add_friend')::boolean
           from pg_temp.hist('50c00000-0000-0000-0000-000000000001') h where h->>'duel_id' = :'d1'),
  'the blocker keeps the match without any action');
select pg_temp.as_user('50c00000-0000-0000-0000-000000000001');
select is(get_duel_record()->'verified'->>'wins', '2', 'a block never changes W/L');
select is((select count(*)::int from get_recent_players(10) r where r->>'username' = 'ethan'), 0, 'blocked players leave Recent');
select is((select count(*)::int from blocks), 1, 'the blocker sees their block');
select pg_temp.as_user('50c00000-0000-0000-0000-000000000002');
select is((select count(*)::int from blocks), 0, 'the blocked player cannot see it');
create temp table blk_duel on commit drop as select code from public.create_duel('duel');
grant select on blk_duel to authenticated;
select pg_temp.as_user('50c00000-0000-0000-0000-000000000001');
select throws_ok(format($$ select * from join_duel(%L) $$, (select code from blk_duel)), 'P0001', 'duel_unavailable',
  'a blocked pair cannot meet through a duel code');
select pg_temp.as_admin();
select throws_ok($$ insert into public.friendships (user_a, user_b) values
  ('50c00000-0000-0000-0000-000000000001', '50c00000-0000-0000-0000-000000000002') $$, 'P0001', 'player_unavailable',
  'even a direct write cannot befriend a blocked pair');
select pg_temp.as_user('50c00000-0000-0000-0000-000000000001');
select unblock_player('50c00000-0000-0000-0000-000000000002');
select is((select count(*)::int from get_recent_players(10) r where r->>'username' = 'ethan'), 1, 'unblock restores visibility');
select is((select r->>'friendship_state' from get_recent_players(10) r where r->>'username' = 'ethan'), 'none',
  'but never a friendship');

-- ================================== search ==================================
select is((select array_agg(s->>'username' order by s->>'username') from search_players('eth') s), array['ethan','ethel_three'],
  'prefix search: same environment, not self');
select throws_ok($$ select * from search_players('et') $$, 'P0001', 'invalid_query', 'at least three characters');
select throws_ok($$ select * from search_players('e%') $$, 'P0001', 'invalid_query', 'no wildcards');

-- ====================== environment isolation (direct reads) ======================
select pg_temp.as_user('50c00000-0000-0000-0000-000000000009');
select is((select array_agg(username) from public.profiles), array['ethsbx'],
  'a Sandbox identity reads only Sandbox profiles (direct select)');
select is((select count(*)::int from search_players('eth')), 0, 'and finds no Production player');
select throws_ok($$ select send_friend_request_to('50c00000-0000-0000-0000-000000000001') $$, 'P0001', 'player_unavailable',
  'cannot send a request to Production');
select is(send_friend_request('THRD03'),
  null, 'a Production friend code looks unknown');
select is((select count(*)::int from get_player_profiles(array['50c00000-0000-0000-0000-000000000001'::uuid])), 0,
  'no Production profile through the RPC');
select throws_ok($$ select get_head_to_head('50c00000-0000-0000-0000-000000000001') $$, 'P0001', 'player_unavailable',
  'no head-to-head across environments');
select pg_temp.as_user('50c00000-0000-0000-0000-000000000001');
select is((select count(*)::int from public.profiles where username = 'ethsbx'), 0, 'and Production cannot see Sandbox');
select pg_temp.as_admin();
select throws_ok($$ insert into public.friendships (user_a, user_b) values
  ('50c00000-0000-0000-0000-000000000001', '50c00000-0000-0000-0000-000000000009') $$, 'P0001', 'player_unavailable',
  'a cross-environment friendship cannot be written by any path');
select throws_ok($$ select pg_temp.duel('XENV01', '50c00000-0000-0000-0000-000000000001', 1, '50c00000-0000-0000-0000-000000000009', 2,
  true, interval '1 hour') $$, 'P0001', 'duel_unavailable', 'nor a cross-environment duel');

-- ============================ deletion & retention ============================
select pg_temp.duel('DEL001', '50c00000-0000-0000-0000-000000000004', 700, '50c00000-0000-0000-0000-000000000001', 800, true, interval '4 days');
select public.purge_account_data('50c00000-0000-0000-0000-000000000004');
delete from auth.users where id = '50c00000-0000-0000-0000-000000000004';
select ok((select h->'opponent'->>'uid' is null and h->'opponent'->>'username' = 'Deleted player'
                  and (h->>'my_score')::int = 800 and not (h->>'can_rematch')::boolean
           from pg_temp.hist('50c00000-0000-0000-0000-000000000001') h where (h->>'opponent_score')::int = 700),
  'a deleted opponent is anonymised; scores and date are kept for the other player');
select pg_temp.as_admin();
select is((select count(*)::int from public.duels where host_name = 'gone_four' or guest_name = 'gone_four'), 0,
  'the deleted name is gone from every match');
select private.cleanup();
select ok(exists (select 1 from public.duels where code = 'OLD001'), 'completed matches are kept permanently');
select pg_temp.as_user('50c00000-0000-0000-0000-000000000001');
select is((select count(*)::int from get_recent_players(10) r where r->>'username' = 'gone_four'), 0,
  'a deleted player is not a recent player');

-- ====================== security review regressions ======================
-- H1: a restored Firebase friend who blocked the claimer cannot break the claim.
select pg_temp.as_admin();
insert into legacy.players (firebase_uid, username, friend_code, data) values
  ('fb_h1_a', 'h1_alpha', 'H1AAAA', '{"username":"h1_alpha","coins":1}'::jsonb),
  ('fb_h1_b', 'h1_bravo', 'H1BBBB', '{"username":"h1_bravo","coins":2}'::jsonb);
insert into legacy.friendships (uid_a, uid_b) values ('fb_h1_a', 'fb_h1_b');
insert into auth.users (id, email, aud, role) values
  ('50c00000-0000-0000-0000-0000000000a1', 'h1a@social.local', 'authenticated', 'authenticated'),
  ('50c00000-0000-0000-0000-0000000000b1', 'h1b@social.local', 'authenticated', 'authenticated');
select public.claim_legacy_profile('50c00000-0000-0000-0000-0000000000a1', 'fb_h1_a');
insert into public.blocks (blocker, blocked) values ('50c00000-0000-0000-0000-0000000000a1', '50c00000-0000-0000-0000-0000000000b1');
select is(public.claim_legacy_profile('50c00000-0000-0000-0000-0000000000b1', 'fb_h1_b')->>'status', 'claimed',
  'H1: a block cannot break someone else''s legacy claim');
select ok(not exists (select 1 from public.friendships where '50c00000-0000-0000-0000-0000000000b1' in (user_a, user_b)),
  'H1: the blocked pair is simply not restored as friends');
-- M2: a blocker is hidden from the blocked player even in direct reads; self-reported counters are not readable.
insert into public.blocks (blocker, blocked) values ('50c00000-0000-0000-0000-000000000003', '50c00000-0000-0000-0000-000000000002');
select pg_temp.as_user('50c00000-0000-0000-0000-000000000002');
select is((select count(*)::int from public.profiles where id = '50c00000-0000-0000-0000-000000000003'), 0,
  'M2: the blocker is not readable by the blocked player (direct select)');
select throws_ok($$ select public_data from public.profiles limit 1 $$, '42501', null,
  'M2: self-reported public_data is not directly readable');
-- L1 / L3: one answer for unknown, other-environment and blocked-by-them.
select throws_ok($$ select block_player('50c00000-0000-0000-0000-000000000009') $$, 'P0001', 'player_unavailable',
  'L1: cannot block across environments');
select throws_ok($$ select get_head_to_head('50c00000-0000-0000-0000-00000000ffff') $$, 'P0001', 'player_unavailable',
  'L3: an unknown uid looks like any unavailable player');
select throws_ok($$ select get_duel_record('50c00000-0000-0000-0000-000000000003') $$, 'P0001', 'player_unavailable',
  'L3: so does a player who blocked the caller');
-- search: '_' is a literal character, not a LIKE wildcard
select pg_temp.as_user('50c00000-0000-0000-0000-000000000001');
select is((select count(*)::int from search_players('eth_n')), 0, 'search treats _ literally');
-- P5: deletion through any path anonymises the opponent's history.
select pg_temp.as_admin();
insert into auth.users (id, email, aud, role) values ('50c00000-0000-0000-0000-0000000000d5', 'p5@social.local', 'authenticated', 'authenticated');
select pg_temp.as_user('50c00000-0000-0000-0000-0000000000d5'); select save_profile('{"username":"p5_direct"}'::jsonb);
select pg_temp.as_admin();
select pg_temp.duel('P5DEL1', '50c00000-0000-0000-0000-0000000000d5', 10, '50c00000-0000-0000-0000-000000000001', 20, true, interval '1 day');
delete from auth.users where id = '50c00000-0000-0000-0000-0000000000d5';      -- no purge_account_data call
select is((select host_name from public.duels where code = 'P5DEL1'), 'Deleted player',
  'P5: a dashboard/admin deletion also anonymises');

select * from finish();
rollback;
