-- Rollback of the 1.2.1 changes to 1.2.0 objects (avatar ownership + send_rematch).
-- Run only against the confirmed PerfectTap project, as the database owner, with
-- psql variables: -v ON_ERROR_STOP=1 -v operator=… -v ticket=… -v reason='…(>= 10 chars)'
-- Project convention: no down-migration. Idempotent, one transaction, no data deleted.
--
-- Effect: every object that existed in 1.2.0 behaves as in 1.2.0 again:
--   * 8 functions get their 1.2.0 definition back, byte for byte: profile_identity,
--     get_my_profile, get_player_profiles, get_match_history, get_recent_players,
--     get_blocked_players, search_players (replaced by 20261210100000) and
--     send_rematch (replaced by 20261212100000);
--   * the 7 avatar triggers on 1.2.0 tables are DISABLED (not dropped);
--   * authenticated may SELECT profiles.avatar again (column grant of 20261204120000).
-- Kept: every new table, row, view and function. The baselines above all
-- (avatar_ownership_baseline, avatar_ownership_legacy_baseline): they were captured
-- once and cannot be rebuilt reliably once clients write unchecked avatars again.
--
-- RE-OPENS: avatar ownership is NOT enforced. A modified client can again publish
-- any avatar id, and players see it. Paid items, coins and purchases are unaffected.
--
-- Stored avatars: the migration rewrote no row. A non-entitled id that was only
-- filtered on read shows again immediately. One that was SAVED (or snapshotted into
-- a duel / invitation / friend request) while the guards were on was stored as
-- 'avatar_default'; this script does not restore it. 20261220_avatar_restore.sql does,
-- from the snapshot taken before the migrations (20261220_pre_upgrade_snapshot.sql).
-- Without that snapshot only a full backup has the original id.
-- Entitled avatars were never changed.
--
-- A 1.2.1 app keeps working: get_leaderboard_v2, get_period_leaderboard_v2,
-- get_economy_event_status and the push RPCs stay callable. The v2 boards still
-- show entitled avatars only (they use the kept private.avatar_entitled).
--
-- Push is NOT stopped here: run 20261220_push_containment.sql FIRST for a full
-- rollback. If push stays on, rematches are announced (and filtered by category)
-- as ordinary duel invitations, because the 1.2.0 send_rematch sets no marker.
--
-- 20261211100000 (event status) and 20261220100000 (first push opt-in) only ADD
-- RPCs that 1.2.0 never calls: nothing to roll back. To switch one off:
--   revoke execute on function public.get_economy_event_status(uuid) from authenticated;
--   revoke execute on function public.init_push_preferences() from authenticated;
-- (undo: the same line with "grant … to authenticated").
--
-- Going forward again needs a NEW migration with the 1.2.1 definitions, the triggers
-- enabled and the column revoked: `supabase db push` will not re-run 20261210100000.
begin;
set local lock_timeout = '10s';
select set_config('pt.operator', :'operator', true), set_config('pt.ticket', :'ticket', true),
       set_config('pt.reason', :'reason', true) \g /dev/null
select private.support_require(current_setting('pt.operator'), current_setting('pt.ticket'), current_setting('pt.reason')) \g /dev/null

do $$
declare t record;
begin
  if to_regclass('private.avatar_catalog') is null then
    raise exception 'avatar rollback: 20261210100000_avatar_ownership is not applied here; nothing to roll back';
  end if;
  for t in
    select g.tgrelid::regclass as rel, g.tgname
    from pg_trigger g
    join (values ('public.profiles', 'profiles_avatar_guard'),
                 ('private.profile_data', 'profile_data_avatar_guard'),
                 ('private.profile_data', 'profile_data_avatar_legacy_capture'),
                 ('public.friend_requests', 'avatar_snapshot_guard'),
                 ('public.duel_invitations', 'avatar_snapshot_guard'),
                 ('public.duels', 'avatar_snapshot_guard'),
                 ('private.legacy_claims', 'avatar_restore_on_legacy_claim')) v(rel, tg)
      on g.tgrelid = v.rel::regclass and g.tgname = v.tg
    order by 1, 2
  loop
    execute format('alter table %s disable trigger %I', t.rel, t.tgname);
  end loop;
end $$;

-- From 20261112083607 (1.2.0), unchanged.
create or replace function private.profile_identity(p_uid uuid, out username text, out avatar text)
language plpgsql stable set search_path = '' as $$
begin
  select pr.username, pr.avatar into username, avatar from public.profiles pr where pr.id = p_uid;
  if username is null or username = '' then perform private.fail('username_required'); end if;
end $$;

-- From 20261204110000 (1.2.0), unchanged.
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

-- From 20261204120000 (1.2.0), unchanged.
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
  where pr.id = any(p_ids[1:100])
    and not exists (select 1 from public.blocks b where b.blocker = pr.id and b.blocked = uid);
end $$;

-- From 20261204120000 (1.2.0), unchanged.
create or replace function private.get_match_history(p_limit int default 50, p_before timestamptz default null)
returns setof jsonb
language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := private.require_uid();
begin
  return query
  select jsonb_build_object(
    'duel_id', d.id, 'mode', d.mode, 'created_at', d.created_at, 'completed_at', d.completed_at,
    'my_score', x.mine, 'opponent_score', x.theirs,
    'my_verified', x.my_v, 'opponent_verified', x.their_v, 'verified', x.my_v and x.their_v,
    'outcome', case when x.mine > x.theirs then 'win' when x.mine < x.theirs then 'loss' else 'tie' end,
    'opponent', case
      when x.opp is null then jsonb_build_object('uid', null, 'username', x.opp_name, 'avatar', x.opp_avatar, 'deleted', true)
      when st = 'unavailable' then jsonb_build_object('uid', null, 'username', null, 'avatar', 'avatar_default', 'unavailable', true)
      else jsonb_build_object('uid', x.opp, 'username', x.opp_name, 'avatar', x.opp_avatar) end,
    'friendship_state', case when x.opp is null then 'deleted' else st end,
    'can_rematch', x.opp is not null and st in ('friend', 'none', 'pending_out', 'pending_in')
                   and d.completed_at > now() - interval '30 days',
    'can_add_friend', x.opp is not null and st = 'none')
  from public.duels d
  cross join lateral (
    select case when d.host_id = uid then d.guest_id else d.host_id end as opp,
           case when d.host_id = uid then d.guest_name else d.host_name end as opp_name,
           case when d.host_id = uid then d.guest_avatar else d.host_avatar end as opp_avatar,
           case when d.host_id = uid then d.host_score else d.guest_score end as mine,
           case when d.host_id = uid then d.guest_score else d.host_score end as theirs,
           coalesce(case when d.host_id = uid then d.host_verified else d.guest_verified end, false) as my_v,
           coalesce(case when d.host_id = uid then d.guest_verified else d.host_verified end, false) as their_v) x
  cross join lateral (select case when x.opp is null then 'deleted' else private.friendship_state(uid, x.opp) end as st) s
  where d.status = 'completed' and (d.host_id = uid or d.guest_id = uid)
    and (p_before is null or d.completed_at < p_before)
  order by d.completed_at desc
  limit least(greatest(coalesce(p_limit, 50), 1), 100);
end $$;

-- From 20261204120000 (1.2.0), unchanged.
create or replace function private.get_recent_players(p_limit int default 20)
returns setof jsonb
language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := private.require_uid();
begin
  return query
  select jsonb_build_object(
    'uid', r.opp, 'username', pr.username, 'avatar', pr.avatar, 'level', pr.level,
    'last_played_at', r.last_at, 'matches', r.n,
    'friendship_state', private.friendship_state(uid, r.opp),
    'head_to_head', private.duel_record(uid, r.opp),
    'can_rematch', r.last_at > now() - interval '30 days')
  from (
    select case when d.host_id = uid then d.guest_id else d.host_id end as opp,
           max(d.completed_at) as last_at, count(*) as n
    from public.duels d
    where d.status = 'completed' and (d.host_id = uid or d.guest_id = uid)
    group by 1) r
  join public.profiles pr on pr.id = r.opp
  where r.opp is not null and not private.is_blocked_pair(uid, r.opp)
    and private.env_of(r.opp) = private.env_of(uid)
  order by r.last_at desc
  limit least(greatest(coalesce(p_limit, 20), 1), 50);
end $$;

-- From 20261204120000 (1.2.0), unchanged.
create or replace function private.get_blocked_players()
returns setof jsonb
language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := private.require_uid();
begin
  return query
  select jsonb_build_object('uid', b.blocked, 'username', coalesce(pr.username, ''), 'avatar', coalesce(pr.avatar, 'default'),
                            'blocked_at', b.created_at)
  from public.blocks b left join public.profiles pr on pr.id = b.blocked
  join private.account_environment ae on ae.user_id = b.blocked and ae.environment = private.env_of(uid)
  where b.blocker = uid order by b.created_at desc;
end $$;

-- From 20261204120000 (1.2.0), unchanged.
create or replace function private.search_players(p_query text)
returns setof jsonb
language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := private.require_uid(); q text := lower(trim(coalesce(p_query, ''))); me text := private.env_of(uid);
begin
  if q !~ '^[a-z0-9_]{3,20}$' then perform private.fail('invalid_query'); end if;
  return query
  select jsonb_build_object('uid', pr.id, 'username', pr.username, 'avatar', pr.avatar, 'level', pr.level,
                            'friendship_state', private.friendship_state(uid, pr.id))
  from public.profiles pr
  join private.account_environment ae on ae.user_id = pr.id and ae.environment = me
  where lower(pr.username) like replace(q, '_', '\_') || '%' and pr.id <> uid and pr.username <> ''
    and not private.is_blocked_pair(uid, pr.id)
  order by lower(pr.username) = q desc, pr.username
  limit 20;
end $$;

-- From 20261204120000 (1.2.0), unchanged.
create or replace function private.send_rematch(p_duel_id uuid)
returns public.duel_invitations
language plpgsql security definer set search_path = '' as $$
declare uid uuid := private.require_uid(); d public.duels; opp uuid;
begin
  perform private.check_rate(uid, 'duel_invite', 10, interval '1 minute');
  select * into d from public.duels where id = p_duel_id;
  if not found or d.status <> 'completed' or (d.host_id is distinct from uid and d.guest_id is distinct from uid) then
    perform private.fail('duel_not_found');
  end if;
  if d.completed_at < now() - interval '30 days' then perform private.fail('rematch_expired'); end if;
  opp := case when d.host_id = uid then d.guest_id else d.host_id end;
  if opp is null then perform private.fail('player_unavailable'); end if;
  return private.invite_to_duel(uid, opp, d.mode);
end $$;

grant select (avatar) on table public.profiles to authenticated;

-- Durable marker on a 1.2.1 table (private.support_actions has no action for this).
do $$
begin
  execute format('comment on table private.avatar_catalog is %L',
                 'ROLLED BACK to 1.2.0 at ' || now() || ' by ' || current_setting('pt.operator') || ', '
                 || current_setting('pt.ticket') || ': ' || current_setting('pt.reason'));
end $$;
select g.tgrelid::regclass as table_name, g.tgname as trigger_name, g.tgenabled = 'D' as disabled
from pg_trigger g
where not g.tgisinternal and g.tgname in ('profiles_avatar_guard', 'profile_data_avatar_guard',
  'profile_data_avatar_legacy_capture', 'avatar_snapshot_guard', 'avatar_restore_on_legacy_claim') order by 1, 2;
select has_column_privilege('authenticated', 'public.profiles', 'avatar', 'SELECT') as avatar_readable_again,
       (select count(*) from private.avatar_ownership_baseline) as baseline_kept,
       (select count(*) from private.avatar_ownership_legacy_baseline) as legacy_baseline_kept,
       exists (select 1 from pg_trigger where tgname in ('duel_invitations_push', 'friend_requests_push')
                and tgenabled <> 'D') as push_still_on;
commit;
