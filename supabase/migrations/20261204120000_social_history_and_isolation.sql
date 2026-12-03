-- PerfectTap 1.2.0 — social system: match history, recent players, head-to-head,
-- add / remove / block / search, rematch, environment isolation (owner-approved
-- plan revisions 1–2). Reuses public.duels / friendships / friend_requests /
-- duel_invitations; the only new table is public.blocks.
--
-- Definitions (plan R3):
--   verified completed match = status completed AND host_verified AND guest_verified
--   W/L/T and win rate = verified completed matches only; win rate = W / (W+L+T)
--   (a tie counts in the denominator, not as a win); legacy Firebase counters
--   are reported separately and never mixed into any ratio or history list.
--   Completed matches are kept permanently; a deleted player's name/avatar in
--   them is anonymised; a block hides the blocker from the blocked player and
--   removes every action, but never deletes match history or changes W/L.

-- ---------------------------------------------------------------------------
-- A. Blocks
-- ---------------------------------------------------------------------------
create table public.blocks (
  blocker    uuid not null references auth.users(id) on delete cascade,
  blocked    uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (blocker, blocked),
  check (blocker <> blocked)
);
alter table public.blocks enable row level security;
revoke all on table public.blocks from public, anon, authenticated, service_role;
grant select on table public.blocks to authenticated;
create policy "blocks visible to the blocker" on public.blocks for select to authenticated
  using ((select auth.uid()) = blocker);
create index blocks_blocked_idx on public.blocks (blocked);

create or replace function private.is_blocked_pair(a uuid, b uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.blocks where (blocker = a and blocked = b) or (blocker = b and blocked = a))
$$;
revoke all on function private.is_blocked_pair(uuid, uuid) from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- B. Database-level pair guard: no social row can ever join two environments
--    or a blocked pair, whatever the code path (RPC, legacy claim, operator).
-- ---------------------------------------------------------------------------
create or replace function private.enforce_social_pair()
returns trigger language plpgsql security definer set search_path = '' as $$
declare a uuid; b uuid; err text; v_old_guest uuid;
begin
  case tg_table_name
    when 'friendships' then a := new.user_a; b := new.user_b; err := 'player_unavailable';
    when 'friend_requests' then a := new.from_uid; b := new.to_uid; err := 'player_unavailable';
    when 'duel_invitations' then a := new.from_uid; b := new.to_uid; err := 'player_unavailable';
    when 'duels' then
      if tg_op = 'UPDATE' then v_old_guest := old.guest_id; end if;
      if new.guest_id is null or new.guest_id is not distinct from v_old_guest then return new; end if;
      a := new.host_id; b := new.guest_id; err := 'duel_unavailable';
  end case;
  if a is null or b is null then return new; end if;
  if private.env_of(a) <> private.env_of(b) then perform private.fail(err); end if;
  if private.is_blocked_pair(a, b) then perform private.fail(err); end if;
  return new;
end $$;
revoke all on function private.enforce_social_pair() from public, anon, authenticated, service_role;
create trigger friendships_social_pair before insert on public.friendships
  for each row execute function private.enforce_social_pair();
create trigger friend_requests_social_pair before insert on public.friend_requests
  for each row execute function private.enforce_social_pair();
create trigger duel_invitations_social_pair before insert on public.duel_invitations
  for each row execute function private.enforce_social_pair();
create trigger duels_social_pair before insert or update of guest_id on public.duels
  for each row execute function private.enforce_social_pair();

-- RLS helper (fail closed: false when either side is unassigned).
create or replace function private.rls_same_env(p_other uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from private.account_environment a
                 join private.account_environment b on b.user_id = (select auth.uid())
                 where a.user_id = p_other and a.environment = b.environment)
$$;
revoke all on function private.rls_same_env(uuid) from public, anon, service_role;
grant execute on function private.rls_same_env(uuid) to authenticated;

drop policy "profiles readable by signed-in players" on public.profiles;
-- Same environment and not blocked by that player. Definer: the caller cannot
-- see the block row itself (blocks RLS), so the check must not run as the caller.
create or replace function private.rls_profile_visible(p_other uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select private.rls_same_env(p_other)
     and not exists (select 1 from public.blocks b where b.blocker = p_other and b.blocked = (select auth.uid()))
$$;
revoke all on function private.rls_profile_visible(uuid) from public, anon, service_role;
grant execute on function private.rls_profile_visible(uuid) to authenticated;
create policy "profiles readable within the same environment" on public.profiles for select to authenticated
  using (private.rls_profile_visible(id));
-- Self-reported counters (public_data) are served only through get_player_profiles.
revoke select on table public.profiles from authenticated;
grant select (id, username, avatar, level, created_at, updated_at) on table public.profiles to authenticated;
drop policy "leaderboard readable by signed-in players" on public.leaderboard_scores;
create policy "leaderboard readable within the same environment" on public.leaderboard_scores for select to authenticated
  using (private.rls_same_env(user_id));

-- ---------------------------------------------------------------------------
-- C. Shared helpers
-- ---------------------------------------------------------------------------
-- True when `other` exists in the caller's environment and has not blocked
-- the caller. Never raises: unknown, other-environment and blocked-by-them all
-- look the same to the caller (security review L3).
create or replace function private.player_visible(me uuid, other uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select other is not null and other <> me
     and exists (select 1 from private.account_environment a
                 join private.account_environment b on b.user_id = me
                 where a.user_id = other and a.environment = b.environment)
     and not exists (select 1 from public.blocks where blocker = other and blocked = me)
$$;
revoke all on function private.player_visible(uuid, uuid) from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- ---------------------------------------------------------------------------
create or replace function private.friendship_state(me uuid, other uuid)
returns text language sql stable security definer set search_path = '' as $$
  select case
    when exists (select 1 from public.blocks where blocker = other and blocked = me) then 'unavailable'
    when exists (select 1 from public.blocks where blocker = me and blocked = other) then 'blocked'
    when private.are_friends(me, other) then 'friend'
    when exists (select 1 from public.friend_requests where status = 'pending' and from_uid = me and to_uid = other) then 'pending_out'
    when exists (select 1 from public.friend_requests where status = 'pending' and from_uid = other and to_uid = me) then 'pending_in'
    else 'none' end
$$;
revoke all on function private.friendship_state(uuid, uuid) from public, anon, authenticated, service_role;

-- One verified-completed record (plan R3), optionally restricted to one opponent.
create or replace function private.duel_record(p_user uuid, p_other uuid default null)
returns jsonb language sql stable security definer set search_path = '' as $$
  with m as (
    select case when d.host_id = p_user then d.host_score else d.guest_score end as mine,
           case when d.host_id = p_user then d.guest_score else d.host_score end as theirs,
           coalesce(d.host_verified, false) and coalesce(d.guest_verified, false) as verified
    from public.duels d
    where d.status = 'completed' and (d.host_id = p_user or d.guest_id = p_user)
      and (p_other is null or d.host_id = p_other or d.guest_id = p_other))
  select jsonb_build_object(
    'wins', count(*) filter (where verified and mine > theirs),
    'losses', count(*) filter (where verified and mine < theirs),
    'ties', count(*) filter (where verified and mine = theirs),
    'verified_matches', count(*) filter (where verified),
    'unverified_matches', count(*) filter (where not verified),
    'win_rate', case when count(*) filter (where verified) = 0 then null
                     else round((count(*) filter (where verified and mine > theirs))::numeric
                                / (count(*) filter (where verified)), 4) end)
  from m
$$;
revoke all on function private.duel_record(uuid, uuid) from public, anon, authenticated, service_role;

create or replace function private.legacy_duel_counters(p_user uuid)
returns jsonb language sql stable security definer set search_path = '' as $$
  select case when count(*) = 0 then null else jsonb_build_object(
    'wins', coalesce(sum(case when jsonb_typeof(lp.data->'stats'->'duelWins') = 'number'
                              then greatest((lp.data->'stats'->>'duelWins')::numeric, 0) end), 0)::bigint,
    'losses', coalesce(sum(case when jsonb_typeof(lp.data->'stats'->'duelLosses') = 'number'
                                then greatest((lp.data->'stats'->>'duelLosses')::numeric, 0) end), 0)::bigint,
    'source', 'firebase') end
  from private.legacy_claims lc join legacy.players lp on lp.firebase_uid = lc.firebase_uid
  where lc.user_id = p_user
$$;
revoke all on function private.legacy_duel_counters(uuid) from public, anon, authenticated, service_role;

-- Creates a duel hosted by p_from and invites p_to (pair rules + one pending invite).
create or replace function private.invite_to_duel(p_from uuid, p_to uuid, p_mode text)
returns public.duel_invitations
language plpgsql security definer set search_path = '' as $$
declare d public.duels; them record; inv public.duel_invitations;
begin
  if p_to is null or p_to = p_from then perform private.fail('cannot_invite_self'); end if;
  if not private.player_visible(p_from, p_to) or private.is_blocked_pair(p_from, p_to) then
    perform private.fail('player_unavailable');
  end if;
  -- Lapse stale pending invites for this pair so they stop blocking.
  update public.duel_invitations set status = 'expired', responded_at = now()
   where status = 'pending' and expires_at <= now()
     and least(from_uid, to_uid) = least(p_from, p_to)
     and greatest(from_uid, to_uid) = greatest(p_from, p_to);
  if exists (select 1 from public.duel_invitations where status = 'pending'
               and least(from_uid, to_uid) = least(p_from, p_to)
               and greatest(from_uid, to_uid) = greatest(p_from, p_to)) then
    perform private.fail('invite_pending');
  end if;
  d := private.create_duel_for(p_from, coalesce(p_mode, 'duel'));
  select username, avatar into them from public.profiles where id = p_to;
  begin
    insert into public.duel_invitations (from_uid, to_uid, from_username, from_avatar, to_username, to_avatar,
                                         duel_id, duel_code, mode)
    values (p_from, p_to, d.host_name, coalesce(d.host_avatar, 'default'),
            coalesce(them.username, ''), coalesce(them.avatar, 'default'), d.id, d.code, d.mode)
    returning * into inv;
  exception when unique_violation then
    perform private.fail('invite_pending');
  end;
  return inv;
end $$;
revoke all on function private.invite_to_duel(uuid, uuid, text) from public, anon, authenticated, service_role;

-- Request from p_from to p_to (shared by friend-code, search and match paths).
create or replace function private.create_friend_request(p_from uuid, p_to uuid)
returns uuid language plpgsql security definer set search_path = '' as $$
declare me record; them record; rid uuid;
begin
  if p_to = p_from then perform private.fail('cannot_add_self'); end if;
  if not private.player_visible(p_from, p_to) or private.is_blocked_pair(p_from, p_to) then
    perform private.fail('player_unavailable');
  end if;
  if private.are_friends(p_from, p_to) then perform private.fail('already_friends'); end if;
  -- They already asked me: accept instead of creating a crossing request.
  if exists (select 1 from public.friend_requests where status = 'pending' and from_uid = p_to and to_uid = p_from) then
    perform private.fail('request_pending');
  end if;
  select * into me from private.profile_identity(p_from);
  select username, avatar into them from public.profiles where id = p_to;
  if coalesce(them.username, '') = '' then perform private.fail('player_unavailable'); end if;
  begin
    insert into public.friend_requests (from_uid, to_uid, from_username, from_avatar, to_username, to_avatar)
    values (p_from, p_to, me.username, me.avatar, them.username, coalesce(them.avatar, 'default'))
    returning id into rid;
  exception when unique_violation then
    perform private.fail('request_pending');
  end;
  return rid;
end $$;
revoke all on function private.create_friend_request(uuid, uuid) from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- D. Existing RPCs with environment / block rules (from head definitions)
-- ---------------------------------------------------------------------------
create or replace function private.send_friend_request(p_friend_code text)
returns uuid
language plpgsql security definer set search_path = '' as $$
declare uid uuid := private.require_uid(); target uuid;
begin
  perform private.check_rate(uid, 'friend_request', 10, interval '1 minute');
  select id into target from private.profile_data where friend_code = upper(trim(coalesce(p_friend_code, '')));
  -- NULL (not an exception) so the rate-limit hit commits: friend codes can't be enumerated.
  -- Another environment or a blocked pair looks exactly like an unknown code.
  if target is null then return null; end if;
  if target <> uid and (not private.player_visible(uid, target) or private.is_blocked_pair(uid, target)) then
    return null;
  end if;
  return private.create_friend_request(uid, target);
end $$;

create or replace function private.respond_friend_request(p_request_id uuid, p_accept boolean)
returns void
language plpgsql security definer set search_path = '' as $$
declare uid uuid := private.require_uid(); r public.friend_requests;
begin
  select * into r from public.friend_requests where id = p_request_id for update;
  if not found or r.to_uid <> uid then perform private.fail('request_not_found'); end if;
  if r.status <> 'pending' then perform private.fail('request_not_pending'); end if;
  if p_accept and (private.env_of(r.from_uid) <> private.env_of(uid) or private.is_blocked_pair(uid, r.from_uid)) then
    perform private.fail('request_not_found');
  end if;
  update public.friend_requests
     set status = case when p_accept then 'accepted' else 'rejected' end, responded_at = now()
   where id = r.id;
  if p_accept then
    insert into public.friendships (user_a, user_b)
    values (least(r.from_uid, r.to_uid), greatest(r.from_uid, r.to_uid))
    on conflict do nothing;
  end if;
end $$;

create or replace function private.send_duel_invitation(p_to_uid uuid, p_mode text default 'duel')
returns public.duel_invitations
language plpgsql security definer set search_path = '' as $$
declare uid uuid := private.require_uid();
begin
  perform private.check_rate(uid, 'duel_invite', 10, interval '1 minute');
  if p_to_uid is null or p_to_uid = uid then perform private.fail('cannot_invite_self'); end if;
  if not private.are_friends(uid, p_to_uid) then perform private.fail('not_friends'); end if;
  return private.invite_to_duel(uid, p_to_uid, p_mode);
end $$;

-- From 20261129110000: same rules, generalised from "test account" to the
-- canonical environment, plus blocks.
create or replace function private.join_duel_row(p_uid uuid, p_duel public.duels)
returns public.duels language plpgsql set search_path = '' as $$
declare ident record; d public.duels;
begin
  if p_duel.host_id = p_uid then perform private.fail('cannot_join_own_duel'); end if;
  if p_duel.status <> 'waiting' or p_duel.guest_id is not null then perform private.fail('duel_unavailable'); end if;
  if p_duel.created_at < now() - interval '24 hours' then perform private.fail('duel_expired'); end if;
  if p_duel.host_id is null or private.env_of(p_uid) <> private.env_of(p_duel.host_id)
     or private.is_blocked_pair(p_uid, p_duel.host_id) then
    perform private.fail('duel_unavailable');
  end if;
  select * into ident from private.profile_identity(p_uid);
  update public.duels
     set guest_id = p_uid, guest_name = ident.username, guest_avatar = ident.avatar,
         status = 'in_progress', joined_at = now()
   where id = p_duel.id
  returning * into d;
  return d;
end $$;

-- Completed matches are kept permanently (owner decision); rows go away only
-- when both participants deleted their accounts.
create or replace function private.cleanup()
returns void
language plpgsql security definer set search_path = '' as $$
begin
  update public.duel_invitations set status = 'expired', responded_at = now()
   where status = 'pending' and expires_at <= now();
  delete from public.duels where status = 'waiting' and created_at < now() - interval '24 hours';
  delete from public.duels where status = 'in_progress' and coalesce(joined_at, created_at) < now() - interval '7 days';
  delete from public.duels where host_id is null and guest_id is null;
  delete from public.duel_invitations where created_at < now() - interval '30 days';
  delete from public.friend_requests where status <> 'pending' and created_at < now() - interval '30 days';
  delete from private.game_sessions where expires_at < now() - interval '1 day';
  delete from private.rate_limits where window_start < now() - interval '1 day';
end $$;

-- Account deletion: anonymise the deleted player's snapshot in the opponents'
-- history before the FK sets their id to NULL.
create or replace function public.purge_account_data(p_user uuid)
returns void
language plpgsql security definer set search_path = '' as $$
declare fb text;
begin
  select firebase_uid into fb from private.legacy_claims where user_id = p_user;
  if fb is not null then
    insert into private.legacy_tombstones (firebase_uid) values (fb) on conflict do nothing;
    delete from legacy.players where firebase_uid = fb;
    delete from legacy.leaderboard where firebase_uid = fb;
    delete from legacy.friendships where uid_a = fb or uid_b = fb;
    delete from legacy.raw_docs
     where doc_id = fb or (collection = 'friendships' and data->'user_ids' ? fb);
  end if;
  -- Unjoined duels this player hosted are useless to anyone else.
  delete from public.duels where host_id = p_user and status = 'waiting';
  update public.duels set host_name = 'Deleted player', host_avatar = 'avatar_default' where host_id = p_user;
  update public.duels set guest_name = 'Deleted player', guest_avatar = 'avatar_default' where guest_id = p_user;
end $$;

-- From 20261204110000 + blocks: a player who blocked the caller is not returned.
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

-- Every deletion path (Edge Function, dashboard, admin API) anonymises the
-- deleted player's snapshot in the opponents' history before the FK nulls it.
create or replace function private.anonymize_deleted_player()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  update public.duels set host_name = 'Deleted player', host_avatar = 'avatar_default' where host_id = old.id;
  update public.duels set guest_name = 'Deleted player', guest_avatar = 'avatar_default' where guest_id = old.id;
  return old;
end $$;
revoke all on function private.anonymize_deleted_player() from public, anon, authenticated, service_role;
create trigger anonymize_deleted_player before delete on auth.users
  for each row execute function private.anonymize_deleted_player();

-- ---------------------------------------------------------------------------
-- E. New player-facing RPCs (private definer bodies, public invoker wrappers)
-- ---------------------------------------------------------------------------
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

-- A player's record (self, or another player of the same environment who has
-- not blocked the caller). Legacy counters are separate on purpose.
create or replace function private.get_duel_record(p_user uuid default null)
returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := private.require_uid(); target uuid := coalesce(p_user, uid);
begin
  if target <> uid and not private.player_visible(uid, target) then
    perform private.fail('player_unavailable');
  end if;
  return jsonb_build_object('schemaVersion', 1, 'uid', target,
                            'verified', private.duel_record(target),
                            'legacy', private.legacy_duel_counters(target),
                            'multiplayer_best', private.multiplayer_best(target));
end $$;

create or replace function private.get_head_to_head(p_other uuid)
returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := private.require_uid();
begin
  if p_other is null or p_other = uid or not private.player_visible(uid, p_other) then
    perform private.fail('player_unavailable');
  end if;
  return jsonb_build_object('schemaVersion', 1, 'opponent', p_other,
    'friendship_state', private.friendship_state(uid, p_other),
    'record', private.duel_record(uid, p_other),
    'recent', coalesce((select jsonb_agg(m order by m->>'completed_at' desc) from (
        select h as m from private.get_match_history(100, null) h
        where h->'opponent'->>'uid' = p_other::text limit 10) q), '[]'::jsonb));
end $$;

create or replace function private.send_friend_request_to(p_uid uuid)
returns uuid
language plpgsql security definer set search_path = '' as $$
declare uid uuid := private.require_uid();
begin
  perform private.check_rate(uid, 'friend_request', 10, interval '1 minute');
  if p_uid is null then perform private.fail('player_unavailable'); end if;
  return private.create_friend_request(uid, p_uid);
end $$;

create or replace function private.remove_friend(p_uid uuid)
returns void
language plpgsql security definer set search_path = '' as $$
declare uid uuid := private.require_uid();
begin
  delete from public.friendships where user_a = least(uid, p_uid) and user_b = greatest(uid, p_uid);
  update public.friend_requests set status = 'cancelled', responded_at = now()
   where status = 'pending' and ((from_uid = uid and to_uid = p_uid) or (from_uid = p_uid and to_uid = uid));
end $$;

create or replace function private.block_player(p_uid uuid)
returns void
language plpgsql security definer set search_path = '' as $$
declare uid uuid := private.require_uid();
begin
  perform private.check_rate(uid, 'block_player', 30, interval '1 minute');
  if p_uid is null or p_uid = uid then perform private.fail('player_unavailable'); end if;
  -- Same environment only; unknown and other-environment uids look identical.
  if not exists (select 1 from private.account_environment a
                 join private.account_environment b on b.user_id = uid
                 where a.user_id = p_uid and a.environment = b.environment) then
    perform private.fail('player_unavailable');
  end if;
  insert into public.blocks (blocker, blocked) values (uid, p_uid) on conflict do nothing;
  delete from public.friendships where user_a = least(uid, p_uid) and user_b = greatest(uid, p_uid);
  update public.friend_requests set status = 'cancelled', responded_at = now()
   where status = 'pending' and ((from_uid = uid and to_uid = p_uid) or (from_uid = p_uid and to_uid = uid));
  update public.duel_invitations set status = 'cancelled', responded_at = now()
   where status = 'pending' and ((from_uid = uid and to_uid = p_uid) or (from_uid = p_uid and to_uid = uid));
end $$;

create or replace function private.unblock_player(p_uid uuid)
returns void
language plpgsql security definer set search_path = '' as $$
declare uid uuid := private.require_uid();
begin
  delete from public.blocks where blocker = uid and blocked = p_uid;
end $$;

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

-- Username prefix search: same environment, no blocked pair, rate limited.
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
-- search is STABLE for the planner but must consume the rate limit: wrapper.
create or replace function private.search_players_rated(p_query text)
returns setof jsonb
language plpgsql volatile security definer set search_path = '' as $$
begin
  perform private.check_rate(private.require_uid(), 'search_players', 20, interval '1 minute');
  return query select * from private.search_players(p_query);
end $$;

-- Rematch: invite the opponent of a completed match (≤ 30 days), even without a
-- friendship (owner decision), subject to environment and blocks.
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

-- Grants: private bodies callable by authenticated only through the wrappers.
do $grants$
declare f text;
begin
  foreach f in array array[
    'get_match_history(integer,timestamp with time zone)', 'get_recent_players(integer)',
    'get_duel_record(uuid)', 'get_head_to_head(uuid)', 'send_friend_request_to(uuid)', 'remove_friend(uuid)',
    'block_player(uuid)', 'unblock_player(uuid)', 'get_blocked_players()', 'search_players_rated(text)',
    'send_rematch(uuid)'] loop
    execute format('revoke all on function private.%s from public, anon, service_role', f);
    execute format('grant execute on function private.%s to authenticated', f);
  end loop;
  revoke all on function private.search_players(text) from public, anon, authenticated, service_role;
end $grants$;

create or replace function public.get_match_history(p_limit int default 50, p_before timestamptz default null)
returns setof jsonb language sql stable security invoker set search_path = '' as $$
  select * from private.get_match_history(p_limit, p_before) $$;
create or replace function public.get_recent_players(p_limit int default 20)
returns setof jsonb language sql stable security invoker set search_path = '' as $$
  select * from private.get_recent_players(p_limit) $$;
create or replace function public.get_duel_record(p_user uuid default null)
returns jsonb language sql stable security invoker set search_path = '' as $$
  select private.get_duel_record(p_user) $$;
create or replace function public.get_head_to_head(p_other uuid)
returns jsonb language sql stable security invoker set search_path = '' as $$
  select private.get_head_to_head(p_other) $$;
create or replace function public.send_friend_request_to(p_uid uuid)
returns uuid language sql security invoker set search_path = '' as $$
  select private.send_friend_request_to(p_uid) $$;
create or replace function public.remove_friend(p_uid uuid)
returns void language sql security invoker set search_path = '' as $$
  select private.remove_friend(p_uid) $$;
create or replace function public.block_player(p_uid uuid)
returns void language sql security invoker set search_path = '' as $$
  select private.block_player(p_uid) $$;
create or replace function public.unblock_player(p_uid uuid)
returns void language sql security invoker set search_path = '' as $$
  select private.unblock_player(p_uid) $$;
create or replace function public.get_blocked_players()
returns setof jsonb language sql stable security invoker set search_path = '' as $$
  select * from private.get_blocked_players() $$;
create or replace function public.search_players(p_query text)
returns setof jsonb language sql security invoker set search_path = '' as $$
  select * from private.search_players_rated(p_query) $$;
create or replace function public.send_rematch(p_duel_id uuid)
returns public.duel_invitations language sql security invoker set search_path = '' as $$
  select * from private.send_rematch(p_duel_id) $$;

do $grants$
declare f text;
begin
  foreach f in array array[
    'get_match_history(integer,timestamp with time zone)', 'get_recent_players(integer)',
    'get_duel_record(uuid)', 'get_head_to_head(uuid)', 'send_friend_request_to(uuid)', 'remove_friend(uuid)',
    'block_player(uuid)', 'unblock_player(uuid)', 'get_blocked_players()', 'search_players(text)',
    'send_rematch(uuid)'] loop
    execute format('revoke all on function public.%s from public, anon, service_role', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $grants$;

-- ---------------------------------------------------------------------------
-- F. Guard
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
  if exists (select 1 from public.friendships f where private.env_of(f.user_a) <> private.env_of(f.user_b))
     or exists (select 1 from public.friend_requests r where private.env_of(r.from_uid) <> private.env_of(r.to_uid))
     or exists (select 1 from public.duel_invitations i where private.env_of(i.from_uid) <> private.env_of(i.to_uid))
     or exists (select 1 from public.duels d where d.host_id is not null and d.guest_id is not null
                and private.env_of(d.host_id) <> private.env_of(d.guest_id)) then
    raise exception 'a social row joins two environments';
  end if;
end $check$;
