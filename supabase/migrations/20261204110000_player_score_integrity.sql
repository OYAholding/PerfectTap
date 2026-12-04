-- PerfectTap 1.2.0 — player score integrity (owner-approved plan, revision 1/2).
--
-- Root cause of the reported "Best 455 instead of 4,000+": the app's codec sent a
-- stale best_classic and private.save_profile_for REPLACED best_scores. Fixed here:
--   * best_scores / best_* / best_scores_extra are merged with a per-key maximum in
--     one upsert (row-locked, concurrency-safe); score_history is merged by id.
--   * A verified score (single-use session + plausibility, submit_score) raises the
--     personal best server-side. submit_score's first-insert race (S7) is closed.
--   * Four distinct layers: local (device), legacy (Firebase snapshot, read-only),
--     server-verified personal best (leaderboard_scores) and competitive board
--     (verified, Production identities only). Self-reported values never reach a
--     competitive surface and are no longer readable by other players.
--   * Legacy Firebase scores are kept as history with provenance and are never
--     written into the verified board again.
--   * Season and ISO-week bests are recorded from verified scores from now on
--     (no back-fill: there is no legitimate data for it).

-- ---------------------------------------------------------------------------
-- A. Helpers
-- ---------------------------------------------------------------------------
create or replace function private.jsonb_merge_max(a jsonb, b jsonb)
returns jsonb language sql immutable set search_path = '' as $$
  select coalesce(jsonb_object_agg(k, to_jsonb(v)), '{}'::jsonb)
  from (
    select k, max(v)::bigint as v from (
      select key as k, trunc((value::text)::numeric) as v
      from jsonb_each(case when jsonb_typeof(a) = 'object' then a else '{}'::jsonb end)
      where jsonb_typeof(value) = 'number' and (value::text)::numeric between 0 and 10000000
      union all
      select key, trunc((value::text)::numeric)
      from jsonb_each(case when jsonb_typeof(b) = 'object' then b else '{}'::jsonb end)
      where jsonb_typeof(value) = 'number' and (value::text)::numeric between 0 and 10000000) x
    group by k) y
$$;
revoke all on function private.jsonb_merge_max(jsonb, jsonb) from public, anon, authenticated, service_role;

-- Last-score history: union by entry id, newest first, at most 10 entries.
create or replace function private.merge_score_history(a jsonb, b jsonb)
returns jsonb language sql immutable set search_path = '' as $$
  select coalesce(jsonb_agg(e order by d desc nulls last), '[]'::jsonb)
  from (
    select e, e->>'date' as d from (
      select distinct on (coalesce(e->>'id', e::text)) e from (
        select jsonb_array_elements(case when jsonb_typeof(a) = 'array' then a else '[]'::jsonb end) as e
        union all
        select jsonb_array_elements(case when jsonb_typeof(b) = 'array' then b else '[]'::jsonb end)) x
      where jsonb_typeof(e) = 'object'
      order by coalesce(e->>'id', e::text)) u
    order by e->>'date' desc nulls last
    limit 10) t
$$;
revoke all on function private.merge_score_history(jsonb, jsonb) from public, anon, authenticated, service_role;

-- Private progress blob: incoming wins, except that personal bests never go
-- down and the score history is never truncated by a stale copy.
create or replace function private.merge_progress_blob(stored jsonb, incoming jsonb)
returns jsonb language sql immutable set search_path = '' as $$
  select incoming
    || private.jsonb_merge_max(
         (select coalesce(jsonb_object_agg(key, value), '{}'::jsonb) from jsonb_each(coalesce(stored, '{}'::jsonb))
          where key like 'best\_%' and key <> 'best_scores_extra'),
         (select coalesce(jsonb_object_agg(key, value), '{}'::jsonb) from jsonb_each(coalesce(incoming, '{}'::jsonb))
          where key like 'best\_%' and key <> 'best_scores_extra'))
    || jsonb_build_object(
         'best_scores_extra', private.jsonb_merge_max(stored->'best_scores_extra', incoming->'best_scores_extra'),
         'score_history', private.merge_score_history(stored->'score_history', incoming->'score_history'))
$$;
revoke all on function private.merge_progress_blob(jsonb, jsonb) from public, anon, authenticated, service_role;

-- Leaderboard mode → profile best key (same names as the app's GameMode.bestScoreKey).
create or replace function private.best_key(p_mode text)
returns text language sql immutable set search_path = '' as $$
  select case p_mode when 'sudden_death' then 'best_sudden' else 'best_' || replace(p_mode, '_', '') end
$$;
revoke all on function private.best_key(text) from public, anon, authenticated, service_role;

create or replace function private.base_best_keys()
returns text[] language sql immutable set search_path = '' as $$
  select array['best_classic', 'best_endless', 'best_timed', 'best_sudden', 'best_combofrenzy']
$$;
revoke all on function private.base_best_keys() from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- B. Legacy scores: history with provenance, never on the verified board
-- ---------------------------------------------------------------------------
create table private.legacy_leaderboard_archive (
  mode        text not null,
  user_id     uuid not null references auth.users(id) on delete cascade,
  username    text not null default '',
  score       integer not null,
  max_combo   integer not null default 0,
  archived_at timestamptz not null default now(),
  reason      text not null,
  primary key (mode, user_id)
);
alter table private.legacy_leaderboard_archive enable row level security;
revoke all on table private.legacy_leaderboard_archive from public, anon, authenticated, service_role;

-- Rows written by the legacy claim have no game session: they were never
-- server-verified. Moved (not lost) out of the verified board. Production: 0 rows
-- (audit 2026-12-03, all 27 rows carry a session).
with moved as (
  delete from public.leaderboard_scores l where l.session_id is null
  returning l.mode, l.user_id, l.username, l.score, l.max_combo)
insert into private.legacy_leaderboard_archive (mode, user_id, username, score, max_combo, reason)
select mode, user_id, username, score, max_combo, 'no verified game session (legacy claim or unverified write)'
from moved
on conflict (mode, user_id) do update set score = greatest(private.legacy_leaderboard_archive.score, excluded.score);

-- Firebase-era bests of an account, keyed like the app (best_*), read-only.
create or replace function private.legacy_bests(p_user uuid)
returns jsonb language sql stable security definer set search_path = '' as $$
  select private.jsonb_merge_max(
    (select coalesce(jsonb_object_agg(k, v), '{}'::jsonb) from (
       select key as k, max(trunc((value::text)::numeric))::bigint as v
       from private.legacy_claims lc
       join legacy.players lp on lp.firebase_uid = lc.firebase_uid
       cross join lateral jsonb_each(lp.data)
       where lc.user_id = p_user and key like 'best\_%' and key <> 'best_scores_extra'
         and jsonb_typeof(value) = 'number' and (value::text)::numeric > 0
       group by key) x),
    (select coalesce(jsonb_object_agg(k, v), '{}'::jsonb) from (
       select private.best_key(l.mode) as k, max(l.score)::bigint as v
       from private.legacy_claims lc join legacy.leaderboard l on l.firebase_uid = lc.firebase_uid
       where lc.user_id = p_user and l.score > 0 group by private.best_key(l.mode)
       union all
       select private.best_key(a.mode), max(a.score)::bigint
       from private.legacy_leaderboard_archive a where a.user_id = p_user and a.score > 0
       group by private.best_key(a.mode)) y))
$$;
revoke all on function private.legacy_bests(uuid) from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- C. Verified personal bests and period bests
-- ---------------------------------------------------------------------------
create table private.period_bests (
  period_type text not null check (period_type in ('season', 'week')),
  period_key  text not null check (char_length(period_key) between 1 and 32),
  mode        text not null,
  user_id     uuid not null references auth.users(id) on delete cascade,
  score       integer not null check (score >= 0),
  session_id  uuid,
  updated_at  timestamptz not null default now(),
  primary key (period_type, period_key, mode, user_id)
);
alter table private.period_bests enable row level security;
revoke all on table private.period_bests from public, anon, authenticated, service_role;
create index period_bests_board_idx on private.period_bests (period_type, period_key, mode, score desc);

create or replace function private.current_period_keys(p_user uuid, p_at timestamptz default now())
returns table(season_key text, week_key text)
language plpgsql stable security definer set search_path = '' as $$
declare cfg jsonb;
begin
  select c.config into cfg
  from private.economy_runtime r join private.economy_configs c on c.version = r.active_config_version
  where r.environment = private.env_of(p_user);
  if cfg is null or cfg->'season_calendar' is null then
    select c.config into cfg from private.economy_configs c
    where c.approved_at is not null and c.config ? 'season_calendar' order by c.approved_at desc limit 1;
  end if;
  if cfg is null or cfg->'season_calendar' is null then
    cfg := '{"season_calendar":{"anchor":"2026-03-01","length_months":3,"id_format":"season_<n>"}}'::jsonb;
  end if;
  select s.season_id into season_key from private.season_at(cfg, p_at) s;
  week_key := to_char(p_at at time zone 'utc', 'IYYY-"W"IW');
  return next;
end $$;
revoke all on function private.current_period_keys(uuid, timestamptz) from public, anon, authenticated, service_role;

-- Called only after a verified (session + plausibility) score.
create or replace function private.record_verified_best(p_user uuid, p_mode text, p_score int, p_session uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare k text := private.best_key(p_mode); pk record;
begin
  update public.profiles
     set best_scores = best_scores || jsonb_build_object(k, greatest(coalesce((best_scores->>k)::bigint, 0), p_score))
   where id = p_user and coalesce((best_scores->>k)::bigint, 0) < p_score;
  -- Keep the private progress copy in step (base keys top-level, others in best_scores_extra).
  if k = any(private.base_best_keys()) then
    update private.profile_data
       set data = data || jsonb_build_object(k, p_score)
     where id = p_user and coalesce((data->>k)::bigint, 0) < p_score;
  else
    update private.profile_data
       set data = jsonb_set(data, '{best_scores_extra}',
                            coalesce(data->'best_scores_extra', '{}'::jsonb) || jsonb_build_object(k, p_score))
     where id = p_user and coalesce((data->'best_scores_extra'->>k)::bigint, 0) < p_score;
  end if;
  if private.env_of(p_user) <> 'Production' then return; end if;     -- competitive periods: Production only
  select * into pk from private.current_period_keys(p_user);
  if pk.season_key is not null then
    insert into private.period_bests as pb (period_type, period_key, mode, user_id, score, session_id)
    values ('season', pk.season_key, p_mode, p_user, p_score, p_session)
    on conflict (period_type, period_key, mode, user_id) do update
      set score = excluded.score, session_id = excluded.session_id, updated_at = now()
      where excluded.score > pb.score;
  end if;
  insert into private.period_bests as pb (period_type, period_key, mode, user_id, score, session_id)
  values ('week', pk.week_key, p_mode, p_user, p_score, p_session)
  on conflict (period_type, period_key, mode, user_id) do update
    set score = excluded.score, session_id = excluded.session_id, updated_at = now()
    where excluded.score > pb.score;
end $$;
revoke all on function private.record_verified_best(uuid, text, int, uuid) from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- D. save_profile_for: monotonic personal bests, atomic merge (from head 20261114120000)
-- ---------------------------------------------------------------------------
create or replace function private.save_profile_for(uid uuid, p jsonb)
returns void
language plpgsql security definer set search_path = '' as $$
declare
  cur public.profiles;
  cur_code text;
  new_username text;
  new_code text;
  bests jsonb := '{}'::jsonb;
  pub jsonb := '{}'::jsonb;
  priv jsonb;
  k text; v jsonb;
begin
  if p is null or jsonb_typeof(p) <> 'object' then perform private.fail('invalid_payload'); end if;
  if octet_length(p::text) > 262144 then perform private.fail('payload_too_large'); end if;

  select * into cur from public.profiles where id = uid for update;
  select friend_code into cur_code from private.profile_data where id = uid;

  -- Username: format-checked by the column constraint, permanent once chosen.
  new_username := coalesce(p->>'username', coalesce(cur.username, ''));
  if cur.username is not null and cur.username <> '' and new_username <> cur.username then
    -- A moderated (renamed) player keeps the server name. The app may still hold the old
    -- name and send it with every save; ignoring it keeps progress sync working.
    if exists (select 1 from private.moderation_log m where m.user_id = uid) then
      new_username := cur.username;
    else
      perform private.fail('username_immutable');
    end if;
  end if;
  -- First choice of a name: the app asks is_username_available() first, which refuses blocked
  -- names. If a blocked name still arrives (offline / older client), replace it with a neutral
  -- one instead of failing: a failed save here would stop all later progress sync.
  if coalesce(cur.username, '') = '' and new_username <> '' and private.username_blocked(new_username) then
    insert into private.moderation_log (user_id, old_username, new_username, reason)
    values (uid, new_username, private.neutral_username(uid), 'blocked_on_save');
    new_username := private.neutral_username(uid);
  end if;

  -- Friend code: set once.
  new_code := upper(nullif(p->>'friend_code', ''));
  if cur_code is not null then new_code := cur_code; end if;

  -- Numeric sanity (mirrors firestore.rules bounds).
  foreach k in array array['coins','level','xp','season_xp','season_tier','daily_reward_streak',
                           'revives_used_today','season_ad_progress'] loop
    v := p->k;
    if v is not null and jsonb_typeof(v) <> 'null' then
      if jsonb_typeof(v) <> 'number' or (v::text)::numeric <> trunc((v::text)::numeric) then
        perform private.fail('invalid_' || k);
      end if;
    end if;
  end loop;
  if coalesce((p->>'coins')::numeric, 0) not between 0 and 100000000 then perform private.fail('invalid_coins'); end if;
  if coalesce((p->>'level')::numeric, 1) not between 1 and 10000 then perform private.fail('invalid_level'); end if;
  if coalesce((p->>'xp')::numeric, 0) not between 0 and 100000000 then perform private.fail('invalid_xp'); end if;
  if coalesce((p->>'season_xp')::numeric, 0) not between 0 and 100000000 then perform private.fail('invalid_season_xp'); end if;
  if coalesce((p->>'season_tier')::numeric, 0) not between 0 and 1000 then perform private.fail('invalid_season_tier'); end if;
  foreach k in array array['no_ads','season_premium'] loop
    if p ? k and jsonb_typeof(p->k) not in ('boolean','null') then perform private.fail('invalid_' || k); end if;
  end loop;
  if p ? 'stats' and jsonb_typeof(p->'stats') not in ('object','null') then perform private.fail('invalid_stats'); end if;

  -- Best scores: every top-level best_* integer + best_scores_extra.
  for k, v in select key, value from jsonb_each(p) where key like 'best\_%' and key <> 'best_scores_extra' loop
    if jsonb_typeof(v) = 'number' then
      if (v::text)::numeric not between 0 and private.max_score() then perform private.fail('invalid_' || k); end if;
      bests := bests || jsonb_build_object(k, trunc((v::text)::numeric)::int);
    end if;
  end loop;
  if jsonb_typeof(p->'best_scores_extra') = 'object' then
    for k, v in select key, value from jsonb_each(p->'best_scores_extra') loop
      if jsonb_typeof(v) = 'number' and (v::text)::numeric between 0 and private.max_score() then
        bests := bests || jsonb_build_object(k, greatest(coalesce((bests->>k)::int, 0), trunc((v::text)::numeric)::int));
      end if;
    end loop;
  end if;

  select coalesce(jsonb_object_agg(key, value), '{}'::jsonb) into pub
  from jsonb_each(p) where key = any(private.public_profile_keys());

  -- Private blob: drop keys that live in typed columns or are server-owned.
  priv := p - array['uid','username','username_lower','friend_code','server_day_probe_ts'];

  -- Personal bests never go down: per-key maximum with the stored row, inside the
  -- upsert itself (a concurrent save cannot interleave between read and write).
  insert into public.profiles as pr (id, username, avatar, level, best_scores, public_data)
  values (uid, new_username, left(coalesce(p->>'avatar', 'default'), 64),
          coalesce((p->>'level')::int, 1), bests, pub)
  on conflict (id) do update
    set username = excluded.username, avatar = excluded.avatar, level = excluded.level,
        best_scores = private.jsonb_merge_max(pr.best_scores, excluded.best_scores),
        public_data = excluded.public_data;

  insert into private.profile_data as pd (id, friend_code, data)
  values (uid, new_code, priv)
  on conflict (id) do update
    set friend_code = excluded.friend_code, data = private.merge_progress_blob(pd.data, excluded.data);
exception
  when unique_violation then
    if sqlerrm like '%username%' then perform private.fail('username_taken'); end if;
    if sqlerrm like '%friend_code%' then perform private.fail('friend_code_taken'); end if;
    raise;
  when check_violation then
    perform private.fail('invalid_profile');
end $$;

-- ---------------------------------------------------------------------------
-- E. submit_score: race-free verified board + server-side personal best (from head core)
-- ---------------------------------------------------------------------------
create or replace function private.submit_score(
  p_session_id uuid, p_mode text, p_score int, p_max_combo int, p_taps int, p_perfects int)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := private.require_uid();
  v_elapsed numeric;
  v_reason text;
  v_verdict text;
  prev int;
  uname text;
begin
  perform private.check_rate(uid, 'submit_score', 30, interval '1 minute');
  if p_session_id is null then return jsonb_build_object('accepted', false, 'reason', 'session_required'); end if;
  if p_score is null or p_max_combo is null or p_taps is null or p_perfects is null then
    perform private.fail('invalid_payload');
  end if;

  select c.elapsed, c.reason into v_elapsed, v_reason
    from private.consume_session(uid, p_session_id, p_mode, null) c;
  if v_reason is not null then return jsonb_build_object('accepted', false, 'reason', v_reason); end if;

  v_verdict := private.check_plausibility(p_mode, p_score, p_max_combo, p_taps, p_perfects, v_elapsed, true);
  update private.game_sessions set verdict = coalesce(v_verdict, 'accepted') where id = p_session_id;
  if v_verdict is not null then
    raise log 'submit_score rejected uid=% mode=% reason=%', uid, p_mode, v_verdict;
    return jsonb_build_object('accepted', false, 'reason', v_verdict);
  end if;

  select username into uname from public.profiles where id = uid;
  if uname is null then return jsonb_build_object('accepted', false, 'reason', 'profile_required'); end if;

  select score into prev from public.leaderboard_scores where mode = p_mode and user_id = uid for update;
  if prev is null or p_score > prev then
    -- S7: with no row yet nothing is locked; the WHERE keeps the higher of two
    -- concurrent first submissions.
    insert into public.leaderboard_scores as lb (mode, user_id, username, score, max_combo, session_id, updated_at)
    values (p_mode, uid, uname, p_score, p_max_combo, p_session_id, now())
    on conflict (mode, user_id) do update
      set username = excluded.username, score = excluded.score, max_combo = excluded.max_combo,
          session_id = excluded.session_id, updated_at = now()
      where excluded.score > lb.score;
  end if;
  perform private.record_verified_best(uid, p_mode, p_score, p_session_id);
  return jsonb_build_object('accepted', true, 'ranked', true,
                            'newBest', prev is null or p_score > prev, 'verifiedScore', p_score);
end $$;

-- ---------------------------------------------------------------------------
-- F. Legacy claim: profile bests merge (never lower), no write to the verified board
-- ---------------------------------------------------------------------------
create or replace function public.claim_legacy_profile(p_user uuid, p_firebase_uid text)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  existing private.legacy_claims;
  lp legacy.players;
  cur public.profiles;
  payload jsonb;
  username_conflict boolean := false;
  n_friends int := 0;
begin
  if p_user is null or coalesce(p_firebase_uid, '') = '' then perform private.fail('invalid_payload'); end if;

  -- Serialise concurrent claims of the same Firebase account.
  perform pg_advisory_xact_lock(hashtext('legacy_claim:' || p_firebase_uid));

  if exists (select 1 from private.legacy_tombstones where firebase_uid = p_firebase_uid) then
    return jsonb_build_object('status', 'account_deleted');
  end if;

  select * into existing from private.legacy_claims where firebase_uid = p_firebase_uid;
  if found then
    return jsonb_build_object('status', case when existing.user_id = p_user then 'already_claimed' else 'claimed_elsewhere' end,
                              'user_id', existing.user_id);
  end if;
  if exists (select 1 from private.legacy_claims where user_id = p_user) then
    return jsonb_build_object('status', 'user_already_linked');
  end if;

  select * into lp from legacy.players where firebase_uid = p_firebase_uid;
  select * into cur from public.profiles where id = p_user;

  if lp.firebase_uid is not null then
    if cur.id is not null and cur.username <> '' and cur.username <> lp.username then
      return jsonb_build_object('status', 'user_has_profile');
    end if;

    payload := lp.data - array['uid', 'friends', 'server_day_probe_ts'];
    -- Taken or blocked legacy name → empty; the app then asks the player to choose a new one.
    if lp.username <> '' and (private.username_blocked(lp.username) or exists (select 1 from public.profiles
                                     where lower(username) = lower(lp.username) and id <> p_user)) then
      username_conflict := true;
      payload := payload || jsonb_build_object('username', '');
    end if;
    if lp.friend_code is not null and exists (select 1 from private.profile_data
                                              where friend_code = lp.friend_code and id <> p_user) then
      payload := payload - 'friend_code';
    end if;
    -- Legacy data may predate validation; clamp instead of failing the claim.
    payload := payload
      || jsonb_build_object('coins', least(greatest(coalesce((payload->>'coins')::numeric, 0), 0), 100000000)::int)
      || jsonb_build_object('level', least(greatest(coalesce((payload->>'level')::numeric, 1), 1), 10000)::int);
    perform private.save_profile_for(p_user, payload);
    -- Firebase scores stay history (private.legacy_bests), never verified board rows.
  end if;

  insert into private.legacy_claims (firebase_uid, user_id) values (p_firebase_uid, p_user);

  -- Re-create friendships whose other side has already claimed.
  insert into public.friendships (user_a, user_b, created_at)
  select least(p_user, c.user_id), greatest(p_user, c.user_id), coalesce(f.created_at, now())
  from legacy.friendships f
  join private.legacy_claims c
    on c.firebase_uid = case when f.uid_a = p_firebase_uid then f.uid_b else f.uid_a end
  where (f.uid_a = p_firebase_uid or f.uid_b = p_firebase_uid) and c.user_id <> p_user
    -- Never restore across environments or onto a blocked pair: the pair guard
    -- would raise and roll back the whole claim (security review H1).
    and private.env_of(c.user_id) = private.env_of(p_user)
    and not exists (select 1 from public.blocks b
                    where (b.blocker = p_user and b.blocked = c.user_id) or (b.blocker = c.user_id and b.blocked = p_user))
  on conflict do nothing;
  get diagnostics n_friends = row_count;

  return jsonb_build_object('status', case when lp.firebase_uid is null then 'no_legacy_data' else 'claimed' end,
                            'username_conflict', username_conflict, 'friendships_restored', n_friends);
end $$;

-- ---------------------------------------------------------------------------
-- G. Reads
-- ---------------------------------------------------------------------------
-- Own profile: best_scores_extra no longer repeats the five base keys (a stale
-- extra copy is what overwrote best_classic in 1.1.0 clients).
create or replace function private.get_my_profile()
returns jsonb
language sql stable security definer set search_path = '' as $$
  select d.data
         || pr.best_scores
         || jsonb_build_object('uid', pr.id, 'username', pr.username, 'avatar', pr.avatar,
                               'level', pr.level, 'friend_code', coalesce(d.friend_code, ''),
                               'best_scores_extra', pr.best_scores - private.base_best_keys())
  from public.profiles pr
  left join private.profile_data d on d.id = pr.id
  where pr.id = auth.uid()
$$;

-- Verified personal bests of an account, keyed like the app.
create or replace function private.verified_bests(p_user uuid)
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_object_agg(private.best_key(l.mode), l.score), '{}'::jsonb)
  from public.leaderboard_scores l where l.user_id = p_user
$$;
revoke all on function private.verified_bests(uuid) from public, anon, authenticated, service_role;

create or replace function private.multiplayer_best(p_user uuid)
returns int language sql stable security definer set search_path = '' as $$
  select max(case when d.host_id = p_user then d.host_score else d.guest_score end)
  from public.duels d
  where d.status = 'completed' and (d.host_id = p_user or d.guest_id = p_user)
    and coalesce(d.host_verified, false) and coalesce(d.guest_verified, false)   -- verified completed match (R3)
$$;
revoke all on function private.multiplayer_best(uuid) from public, anon, authenticated, service_role;

-- Other players: verified and legacy bests only (never self-reported values),
-- same environment only; self-reported duel counters are not shown to others.
create or replace function private.get_player_profiles(p_ids uuid[])
returns setof jsonb
language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := private.require_uid(); me text := private.env_of(uid);
begin
  return query
  select (pr.public_data - 'stats')
         || jsonb_build_object('stats', coalesce(pr.public_data->'stats', '{}'::jsonb)
                                        - array['duelWins', 'duelLosses', 'duelTies'])
         || private.verified_bests(pr.id)
         || jsonb_build_object('uid', pr.id, 'username', pr.username, 'avatar', pr.avatar, 'level', pr.level,
                               'best_scores_extra', private.verified_bests(pr.id) - private.base_best_keys(),
                               'legacy_best_scores', private.legacy_bests(pr.id),
                               'multiplayer_best', private.multiplayer_best(pr.id))
  from public.profiles pr
  join private.account_environment ae on ae.user_id = pr.id and ae.environment = me
  where pr.id = any(p_ids[1:100]);
end $$;
revoke all on function private.get_player_profiles(uuid[]) from public, anon, service_role;
create or replace function public.get_player_profiles(p_ids uuid[])
returns setof jsonb language sql stable security invoker set search_path = '' as $$
  select * from private.get_player_profiles(p_ids)
$$;
revoke all on function public.get_player_profiles(uuid[]) from public, anon, service_role;
grant execute on function private.get_player_profiles(uuid[]), public.get_player_profiles(uuid[]) to authenticated;

-- Every best of the caller, per layer (the Best card in the app).
create or replace function private.get_my_bests()
returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := private.require_uid(); pk record; personal jsonb; verified jsonb; legacy jsonb;
        season jsonb; week jsonb; last jsonb;
begin
  select * into pk from private.current_period_keys(uid);
  select coalesce(best_scores, '{}'::jsonb) into personal from public.profiles where id = uid;
  verified := private.verified_bests(uid);
  legacy := private.legacy_bests(uid);
  select coalesce(jsonb_object_agg(private.best_key(mode), score), '{}'::jsonb) into season
  from private.period_bests where user_id = uid and period_type = 'season' and period_key = pk.season_key;
  select coalesce(jsonb_object_agg(private.best_key(mode), score), '{}'::jsonb) into week
  from private.period_bests where user_id = uid and period_type = 'week' and period_key = pk.week_key;
  select d.data->'score_history'->0 into last from private.profile_data d where d.id = uid;
  return jsonb_build_object(
    'schemaVersion', 1,
    'environment', private.env_of(uid),
    'season_id', pk.season_key, 'week_id', pk.week_key,
    'personal', coalesce(personal, '{}'::jsonb),
    'verified', verified,
    'legacy', legacy,
    'season', season,
    'week', week,
    'multiplayer_best', private.multiplayer_best(uid),
    'last_score', last);
end $$;
revoke all on function private.get_my_bests() from public, anon, service_role;
create or replace function public.get_my_bests()
returns jsonb language sql stable security invoker set search_path = '' as $$
  select private.get_my_bests()
$$;
revoke all on function public.get_my_bests() from public, anon, service_role;
grant execute on function private.get_my_bests(), public.get_my_bests() to authenticated;

-- Season / weekly competitive boards: verified, Production identities only.
create or replace function private.get_period_leaderboard(p_period text, p_mode text, p_limit int default 20)
returns table(username text, score int, verified boolean)
language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := private.require_uid(); pk record; k text;
begin
  if p_period not in ('season', 'week') then perform private.fail('invalid_period'); end if;
  if private.env_of(uid) <> 'Production' then return; end if;   -- competitive boards are Production-only
  select * into pk from private.current_period_keys(uid);
  k := case p_period when 'season' then pk.season_key else pk.week_key end;
  return query
  select pr.username, pb.score, true
  from private.period_bests pb
  join public.profiles pr on pr.id = pb.user_id and pr.username <> ''
  join private.account_environment ae on ae.user_id = pb.user_id and ae.environment = 'Production'
  where pb.period_type = p_period and pb.period_key = k and pb.mode = p_mode
  order by pb.score desc
  limit least(greatest(coalesce(p_limit, 20), 1), 100);
end $$;
revoke all on function private.get_period_leaderboard(text, text, int) from public, anon, service_role;
create or replace function public.get_period_leaderboard(p_period text, p_mode text, p_limit int default 20)
returns table(username text, score int, verified boolean)
language sql stable security invoker set search_path = '' as $$
  select * from private.get_period_leaderboard(p_period, p_mode, p_limit)
$$;
revoke all on function public.get_period_leaderboard(text, text, int) from public, anon, service_role;
grant execute on function private.get_period_leaderboard(text, text, int),
                          public.get_period_leaderboard(text, text, int) to authenticated;

-- ---------------------------------------------------------------------------
-- H. Direct reads: self-reported bests are not readable by other players
-- ---------------------------------------------------------------------------
revoke select on table public.profiles from anon, authenticated;
grant select (id, username, avatar, level, public_data, created_at, updated_at) on table public.profiles to authenticated;

-- ---------------------------------------------------------------------------
-- H2. One-way repair of personal bests from verified records (owner-gated).
--     Raises a personal best to the verified best when the verified one is
--     higher; never lowers anything; never writes the verified board; never
--     promotes a self-reported or legacy value. Dry-run by default.
-- ---------------------------------------------------------------------------
alter table private.support_actions drop constraint support_actions_action_check;
alter table private.support_actions add constraint support_actions_action_check check (action in (
  'adjust_balance', 'set_legacy_opening', 'economy_containment', 'purchase_containment',
  'economy_transition', 'economy_control', 'economy_reconcile',
  'sandbox_identity_allow', 'unattributed_iap_resolve', 'environment_mismatch_resolve',
  'best_scores_reconcile'));

create or replace function private.reconcile_best_scores(
  p_dry_run boolean default true, p_operator text default null, p_ticket text default null, p_reason text default null)
returns table(user_id uuid, best_key text, personal_before bigint, verified bigint, applied boolean)
language plpgsql security definer set search_path = '' as $$
#variable_conflict use_column
declare rec record; n int := 0;
begin
  if not p_dry_run then perform private.support_require(p_operator, p_ticket, p_reason); end if;
  for rec in
    select l.user_id as uid, private.best_key(l.mode) as k,
           coalesce((pr.best_scores->>private.best_key(l.mode))::bigint, 0) as before_v, l.score::bigint as ver
    from public.leaderboard_scores l
    join public.profiles pr on pr.id = l.user_id
    where l.session_id is not null
      and l.score > coalesce((pr.best_scores->>private.best_key(l.mode))::bigint, 0)
    order by l.user_id, l.mode
    for update of pr
  loop
    if not p_dry_run then
      update public.profiles p2
         set best_scores = p2.best_scores || jsonb_build_object(rec.k,
               greatest(coalesce((p2.best_scores->>rec.k)::bigint, 0), rec.ver))
       where p2.id = rec.uid;
      update private.profile_data d
         set data = d.data || jsonb_build_object(rec.k, greatest(coalesce((d.data->>rec.k)::bigint, 0), rec.ver))
       where d.id = rec.uid and rec.k = any(private.base_best_keys());
      n := n + 1;
    end if;
    user_id := rec.uid; best_key := rec.k; personal_before := rec.before_v; verified := rec.ver;
    applied := not p_dry_run;
    return next;
  end loop;
  if not p_dry_run then
    insert into private.support_actions (operator, action, user_id, ticket, reason, details)
    values (left(p_operator, 64), 'best_scores_reconcile', null, p_ticket, p_reason,
            jsonb_build_object('raised', n));
  end if;
end $$;
revoke all on function private.reconcile_best_scores(boolean, text, text, text) from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- I. Guard
-- ---------------------------------------------------------------------------
do $check$
begin
  if exists (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.prosecdef
      and has_function_privilege('authenticated', p.oid, 'EXECUTE')
  ) then
    raise exception 'public SECURITY DEFINER function still executable by authenticated';
  end if;
  if has_column_privilege('authenticated', 'public.profiles', 'best_scores', 'SELECT') then
    raise exception 'profiles.best_scores must not be directly readable';
  end if;
  if has_function_privilege('authenticated', 'private.reconcile_best_scores(boolean,text,text,text)', 'EXECUTE')
     or has_function_privilege('service_role', 'private.reconcile_best_scores(boolean,text,text,text)', 'EXECUTE') then
    raise exception 'reconcile_best_scores must be owner-only';
  end if;
  if exists (select 1 from public.leaderboard_scores where session_id is null) then
    raise exception 'the verified board still holds rows without a verified session';
  end if;
end $check$;
