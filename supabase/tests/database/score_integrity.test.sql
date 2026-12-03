-- Player score integrity (20261204110000): monotonic personal bests, verified vs
-- self-reported vs legacy layers, S7 race guard, period bests, owner-gated repair.
begin;
create extension if not exists pgtap with schema extensions;
do $$
declare s text;
begin
  select n.nspname into s from pg_extension e join pg_namespace n on n.oid = e.extnamespace where e.extname = 'pgtap';
  perform set_config('search_path', 'public, ' || quote_ident(coalesce(s, 'extensions')), false);
end $$;
select plan(41);

insert into private.sandbox_identity_allowlist (email, ticket, reason, created_by)
values ('sbx@score.local', 'T-S', 'pgtap sandbox identity', 'pgtap');
insert into auth.users (id, email, aud, role) values
  ('5c000000-0000-0000-0000-000000000001', 'owner@score.local', 'authenticated', 'authenticated'),
  ('5c000000-0000-0000-0000-000000000002', 'friend@score.local', 'authenticated', 'authenticated'),
  ('5c000000-0000-0000-0000-000000000003', 'legacy@score.local', 'authenticated', 'authenticated'),
  ('5c000000-0000-0000-0000-000000000009', 'sbx@score.local', 'authenticated', 'authenticated');

create function pg_temp.as_user(uid uuid) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', uid, 'role', 'authenticated')::text, true);
  select set_config('role', 'authenticated', true);
$$;
create function pg_temp.as_admin() returns void language sql as $$
  select set_config('role', 'postgres', true);
  select set_config('request.jwt.claims', '', true);
$$;
create function pg_temp.best(uid uuid, k text) returns bigint language sql as $$
  select (best_scores->>k)::bigint from public.profiles where id = uid
$$;
-- A verified score: server session, back-dated so the tap-rate bound allows it.
create function pg_temp.verified(uid uuid, p_mode text, p_score int) returns jsonb language plpgsql as $$
declare sid uuid; r jsonb;
begin
  perform pg_temp.as_user(uid);
  sid := public.start_game_session(p_mode);
  perform pg_temp.as_admin();
  update private.game_sessions set started_at = now() - interval '300 seconds' where id = sid;
  perform pg_temp.as_user(uid);
  r := public.submit_score(sid, p_mode, p_score, 20, 400, 300);
  perform pg_temp.as_admin();
  return r;
end $$;

select pg_temp.as_user('5c000000-0000-0000-0000-000000000001');
select save_profile('{"username":"score_owner","best_classic":455,"best_combofrenzy":7210,"best_scores_extra":{"best_classic":455}}'::jsonb);
select pg_temp.as_user('5c000000-0000-0000-0000-000000000002');
select save_profile('{"username":"score_friend"}'::jsonb);
select pg_temp.as_user('5c000000-0000-0000-0000-000000000009');
select save_profile('{"username":"score_sbx"}'::jsonb);
select pg_temp.as_admin();

-- ======================= the reported bug, end to end =======================
select is(pg_temp.verified('5c000000-0000-0000-0000-000000000001', 'classic', 4070)->>'accepted', 'true',
  'a verified Classic 4070');
select is(pg_temp.best('5c000000-0000-0000-0000-000000000001', 'best_classic'), 4070::bigint,
  'a verified score raises the personal best server-side');
-- The 1.1.0 client then saves its stale copy: best_classic 455 (and the stale extra).
select pg_temp.as_user('5c000000-0000-0000-0000-000000000001');
select save_profile('{"username":"score_owner","best_classic":455,"best_scores_extra":{"best_classic":455},"score_history":[{"id":"a","score":4070,"date":"2026-12-03T10:08:44Z"}]}'::jsonb);
select pg_temp.as_admin();
select is(pg_temp.best('5c000000-0000-0000-0000-000000000001', 'best_classic'), 4070::bigint,
  'a stale client save can no longer lower best_classic');
select is((select (data->>'best_classic')::bigint from private.profile_data where id = '5c000000-0000-0000-0000-000000000001'),
  4070::bigint, 'nor the private copy of it');
select is(pg_temp.best('5c000000-0000-0000-0000-000000000001', 'best_combofrenzy'), 7210::bigint,
  'a key missing from a save is kept');
select pg_temp.as_user('5c000000-0000-0000-0000-000000000001');
select is((get_my_profile()->>'best_classic')::bigint, 4070::bigint, 'the home screen source now reads 4070');
select ok(not (get_my_profile()->'best_scores_extra' ? 'best_classic'),
  'best_scores_extra no longer repeats base keys (the 1.1.0 codec overwrite source)');
select save_profile('{"username":"score_owner","score_history":[{"id":"b","score":120,"date":"2026-12-03T11:00:00Z"}]}'::jsonb);
select is(jsonb_array_length(get_my_profile()->'score_history'), 2, 'a stale history cannot drop an entry');
select is((get_my_profile()->'score_history'->0->>'id'), 'b', 'history stays newest first');
select pg_temp.as_admin();

-- ============================ forged high scores ============================
select pg_temp.as_user('5c000000-0000-0000-0000-000000000002');
select save_profile('{"username":"score_friend","best_classic":9999999}'::jsonb);
select pg_temp.as_admin();
select ok(not exists (select 1 from public.leaderboard_scores where user_id = '5c000000-0000-0000-0000-000000000002'),
  'a forged personal best never reaches the verified board');
select ok(not exists (select 1 from private.period_bests where user_id = '5c000000-0000-0000-0000-000000000002'),
  'nor the season / weekly boards');
select pg_temp.as_user('5c000000-0000-0000-0000-000000000001');
select is((select count(*)::int from get_leaderboard('classic', 50) where score = 9999999), 0, 'nor get_leaderboard');
select is((select (p->>'best_classic') from get_player_profiles(array['5c000000-0000-0000-0000-000000000002'::uuid]) p), null,
  'other players never see a self-reported best');
select is((select (p->>'best_classic')::int from get_player_profiles(array['5c000000-0000-0000-0000-000000000001'::uuid]) p),
  4070, 'other players see the verified best');
select throws_ok($$ select best_scores from public.profiles where id = '5c000000-0000-0000-0000-000000000002' $$,
  '42501', null, 'profiles.best_scores is not directly readable');
select lives_ok($$ select username, level from public.profiles limit 1 $$, 'public columns stay readable');
select ok(not ((select p->'stats' from get_player_profiles(array['5c000000-0000-0000-0000-000000000001'::uuid]) p) ? 'duelWins'),
  'self-reported duel counters are not shown to others');
select pg_temp.as_admin();

-- ============================== offline scores ==============================
select pg_temp.as_user('5c000000-0000-0000-0000-000000000001');
select is((submit_score(null, 'classic', 9000, 10, 100, 80))->>'reason', 'session_required',
  'an offline score (no server session) is not accepted');
select pg_temp.as_admin();
select is((select score from public.leaderboard_scores where user_id = '5c000000-0000-0000-0000-000000000001' and mode = 'classic'),
  4070, 'the verified board is unchanged');

-- ======================= verified board ordering / S7 =======================
select is(pg_temp.verified('5c000000-0000-0000-0000-000000000001', 'classic', 3000)->>'newBest', 'false', 'a lower verified score');
select is((select score from public.leaderboard_scores where user_id = '5c000000-0000-0000-0000-000000000001' and mode = 'classic'),
  4070, 'never replaces a higher verified score');
select ok(exists (select 1 from pg_proc where proname = 'submit_score'
                  and pronamespace = 'private'::regnamespace and prosrc like '%where excluded.score > lb.score%'),
  'S7: the first-insert upsert keeps the higher of two concurrent scores');
select is(private.jsonb_merge_max('{"a":5,"b":1}'::jsonb, '{"a":3,"c":2}'::jsonb), '{"a":5,"b":1,"c":2}'::jsonb,
  'jsonb_merge_max keeps the per-key maximum');

-- ============================== period bests ==============================
select ok(exists (select 1 from private.period_bests where user_id = '5c000000-0000-0000-0000-000000000001'
                  and period_type = 'week' and mode = 'classic' and score = 4070), 'weekly best recorded from a verified score');
select ok(exists (select 1 from private.period_bests where user_id = '5c000000-0000-0000-0000-000000000001'
                  and period_type = 'season' and mode = 'classic' and score = 4070), 'season best recorded');
select is(pg_temp.verified('5c000000-0000-0000-0000-000000000009', 'classic', 5000)->>'accepted', 'true',
  'a Sandbox identity can still play verified games');
select ok(not exists (select 1 from private.period_bests where user_id = '5c000000-0000-0000-0000-000000000009')
  and not exists (select 1 from public.leaderboard_scores where user_id = '5c000000-0000-0000-0000-000000000009'),
  'but never reaches a competitive board');
select pg_temp.as_user('5c000000-0000-0000-0000-000000000009');
select is((select count(*)::int from get_period_leaderboard('week', 'classic', 10)), 0,
  'L2: a Sandbox identity never reads the Production period boards');
select pg_temp.as_user('5c000000-0000-0000-0000-000000000002');
select is((select array_agg(username) from get_period_leaderboard('week', 'classic', 10)), array['score_owner'],
  'weekly board: verified Production identities only');
select pg_temp.as_user('5c000000-0000-0000-0000-000000000001');
select ok((get_my_bests()->'verified'->>'best_classic')::int = 4070
  and (get_my_bests()->'week'->>'best_classic')::int = 4070
  and (get_my_bests()->'personal'->>'best_combofrenzy')::int = 7210,
  'get_my_bests separates verified, weekly and personal');
select pg_temp.as_admin();

-- ================================ legacy claim ================================
insert into legacy.players (firebase_uid, username, friend_code, data)
values ('fb_score_3', 'legacy_three', 'LGC003', '{"username":"legacy_three","best_classic":6000,"best_timed":120,"coins":5}'::jsonb);
insert into legacy.leaderboard (mode, firebase_uid, username, score, max_combo)
values ('classic', 'fb_score_3', 'legacy_three', 6000, 9);
select pg_temp.as_user('5c000000-0000-0000-0000-000000000003');
select save_profile('{"username":"legacy_three","best_timed":900}'::jsonb);
select pg_temp.as_admin();
select is(public.claim_legacy_profile('5c000000-0000-0000-0000-000000000003', 'fb_score_3')->>'status', 'claimed', 'legacy claim');
select ok(not exists (select 1 from public.leaderboard_scores where user_id = '5c000000-0000-0000-0000-000000000003'),
  'a Firebase score is never written to the verified board');
select is(pg_temp.best('5c000000-0000-0000-0000-000000000003', 'best_timed'), 900::bigint,
  'a claim never lowers a current personal best');
select is((private.legacy_bests('5c000000-0000-0000-0000-000000000003')->>'best_classic')::int, 6000,
  'the Firebase best is kept as history');
select pg_temp.as_user('5c000000-0000-0000-0000-000000000001');
select is((select (p->'legacy_best_scores'->>'best_classic')::int
           from get_player_profiles(array['5c000000-0000-0000-0000-000000000003'::uuid]) p), 6000,
  'shown with its provenance (legacy_best_scores)');
select is((select array_agg(username) from get_leaderboard('classic', 50) where username = 'legacy_three'), null,
  'and excluded from the competitive board');
select pg_temp.as_admin();

-- ============================ owner-gated repair ============================
update public.profiles set best_scores = best_scores || '{"best_classic":455}'::jsonb
where id = '5c000000-0000-0000-0000-000000000001';      -- the pre-fix production state
select is((select count(*)::int from private.reconcile_best_scores(true)), 1, 'dry run lists the one repair');
select is(pg_temp.best('5c000000-0000-0000-0000-000000000001', 'best_classic'), 455::bigint, 'dry run changes nothing');
select is((select verified from private.reconcile_best_scores(false, 'pgtap', 'T-R', 'repair from verified records')),
  4070::bigint, 'apply raises 455 to the verified 4070');
select is((select count(*)::int from private.reconcile_best_scores(false, 'pgtap', 'T-R', 'second run is a no-op')), 0,
  'idempotent');
select is((select count(*)::int from public.leaderboard_scores where user_id = '5c000000-0000-0000-0000-000000000002'), 0,
  'repair never promotes a self-reported value');

select * from finish();
rollback;
