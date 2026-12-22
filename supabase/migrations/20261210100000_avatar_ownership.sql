-- ============================================================================
-- PerfectTap 1.2.1 — server-side avatar ownership (plan V3 §5 + addendum §1.3).
-- Design and write-path map: docs/security/AVATAR_OWNERSHIP_1.2.1.md
--
-- Before this file any client could publish any avatar id: save_profile_for
-- stored `avatar` / `public_data.equipped_avatar` as sent, and every social
-- read path returned it. This file adds:
--   A. private.avatar_catalog (tier free / legacy_priced / ledger_only)
--   B. ownership: ledger (economy_events shop_purchase), grant (economy_grants
--      starter_item / season_tier / challenge) and grandfathered_unverified (a
--      one-time snapshot of the stored owned_items, legacy_priced ids only),
--      exposed together as the view private.avatar_ownership(…, basis, …)
--   C. private.avatar_entitled / avatar_or_default / effective_avatar
--   D. write triggers (profiles, profile_data, snapshot tables) — an id the
--      account is not entitled to is stored as 'avatar_default'
--   E. read filtering in every social read path (+ the owner's own profile)
--   F. get_leaderboard_v2 / get_period_leaderboard_v2 (v1 untouched)
--   G. no direct SELECT of profiles.avatar for anon / authenticated / PUBLIC
--
-- Not in this file, on purpose: no UPDATE / DELETE of any existing profile,
-- profile_data, duel, invitation or friend-request row. Stored values change
-- only on the next write by their normal path; reads are filtered from now on.
-- Completed-duel snapshots are history and are never rewritten.
-- ============================================================================
-- Triggers on live tables need a short lock. Give up (and roll this file back) instead
-- of making players wait behind a long transaction; the upgrade can then be repeated.
set local lock_timeout = '5s';

-- ---------------------------------------------------------------------------
-- A. Catalog
-- ---------------------------------------------------------------------------
create table private.avatar_catalog (
  item_id    text primary key check (item_id ~ '^[a-z0-9_]{1,64}$'),
  tier       text not null check (tier in ('free', 'legacy_priced', 'ledger_only')),
  active     boolean not null default false,
  created_at timestamptz not null default now()
);
alter table private.avatar_catalog enable row level security;
revoke all on table private.avatar_catalog from public, anon, authenticated, service_role;

insert into private.avatar_catalog (item_id, tier, active) values
  -- free: the 1.0 stored value and the canonical id
  ('default', 'free', true), ('avatar_default', 'free', true),
  -- legacy_priced: the nine priced avatars sold before 1.2.1 (coins, starter, season)
  ('avatar_cool', 'legacy_priced', true), ('avatar_ninja', 'legacy_priced', true),
  ('avatar_alien', 'legacy_priced', true), ('avatar_robot', 'legacy_priced', true),
  ('avatar_wizard', 'legacy_priced', true), ('avatar_dragon', 'legacy_priced', true),
  ('avatar_unicorn', 'legacy_priced', true), ('avatar_king', 'legacy_priced', true),
  ('avatar_devil', 'legacy_priced', true),
  -- ledger_only, inactive: group B (art only; activation is owner decision D5)
  ('avatar_knight', 'ledger_only', false), ('avatar_pirate', 'ledger_only', false),
  ('avatar_samurai', 'ledger_only', false), ('avatar_viking', 'ledger_only', false),
  ('avatar_astronaut', 'ledger_only', false), ('avatar_racing_pilot', 'ledger_only', false),
  ('avatar_cyberpunk', 'ledger_only', false), ('avatar_werewolf', 'ledger_only', false),
  ('avatar_phoenix', 'ledger_only', false), ('avatar_ghost', 'ledger_only', false);

-- The legacy_priced set is closed: every avatar added later is ledger_only (or
-- free) and can never be entitled by a grandfathered row. Rows are never deleted.
create or replace function private.avatar_catalog_guard()
returns trigger language plpgsql set search_path = '' as $$
begin
  if tg_op = 'DELETE' then raise exception 'avatar_catalog rows are never deleted (set active = false)'; end if;
  if tg_op = 'UPDATE' and new.item_id <> old.item_id then raise exception 'avatar_catalog.item_id is immutable'; end if;
  if new.tier = 'legacy_priced' and (tg_op = 'INSERT' or old.tier <> 'legacy_priced') then
    raise exception 'avatar_catalog: legacy_priced is closed; new avatars are ledger_only';
  end if;
  return new;
end $$;
revoke all on function private.avatar_catalog_guard() from public, anon, authenticated, service_role;
create trigger avatar_catalog_guard before insert or update or delete on private.avatar_catalog
  for each row execute function private.avatar_catalog_guard();
create trigger avatar_catalog_no_truncate before truncate on private.avatar_catalog
  for each statement execute function private.refuse_truncate();

-- ---------------------------------------------------------------------------
-- B. Ownership
-- ---------------------------------------------------------------------------
-- grandfathered_unverified, per Supabase account. Sources:
--   migration_snapshot — stored owned_items of every existing account, captured once below
--   legacy_runtime     — owned_items written while the account's environment runs
--                        in `legacy` mode (client-owned by design; known weakness)
-- Append-only: rows go away only with their auth.users row (ON DELETE CASCADE).
create table private.avatar_ownership_baseline (
  user_id     uuid not null references auth.users(id) on delete cascade,
  item_id     text not null references private.avatar_catalog(item_id),
  source      text not null check (source in ('migration_snapshot', 'legacy_runtime')),
  captured_at timestamptz not null default now(),
  primary key (user_id, item_id)
);
alter table private.avatar_ownership_baseline enable row level security;
revoke all on table private.avatar_ownership_baseline from public, anon, authenticated, service_role;
create trigger avatar_ownership_baseline_append_only
  before update or delete on private.avatar_ownership_baseline
  for each row execute function private.append_only_rows();
create trigger avatar_ownership_baseline_no_truncate before truncate on private.avatar_ownership_baseline
  for each statement execute function private.refuse_truncate();

-- grandfathered_unverified, per Firebase account of the import snapshot
-- (private.legacy_snapshot_uids), captured once below from legacy.players. It
-- reaches a Supabase account only through private.legacy_claims, i.e. after a
-- claim — the same set the claim copies into owned_items (non-JIT claims keep
-- the Firebase owned_items; JIT claims strip server items, and JIT uids are not
-- in the snapshot). No FK to legacy.players so a re-import is never blocked.
create table private.avatar_ownership_legacy_baseline (
  firebase_uid text not null,
  item_id      text not null references private.avatar_catalog(item_id),
  captured_at  timestamptz not null default now(),
  primary key (firebase_uid, item_id)
);
alter table private.avatar_ownership_legacy_baseline enable row level security;
revoke all on table private.avatar_ownership_legacy_baseline from public, anon, authenticated, service_role;
create or replace function private.avatar_legacy_baseline_frozen()
returns trigger language plpgsql set search_path = '' as $$
begin
  raise exception 'avatar_ownership_legacy_baseline is frozen';
end $$;
revoke all on function private.avatar_legacy_baseline_frozen() from public, anon, authenticated, service_role;
create trigger avatar_ownership_legacy_baseline_frozen
  before update or delete on private.avatar_ownership_legacy_baseline
  for each row execute function private.avatar_legacy_baseline_frozen();
create trigger avatar_ownership_legacy_baseline_no_truncate before truncate on private.avatar_ownership_legacy_baseline
  for each statement execute function private.refuse_truncate();

-- Every avatar ownership with its basis (addendum §1.3). ledger and grant are
-- read live from the server ledgers (no copy to keep in sync).
create view private.avatar_ownership as
  select o.user_id, o.item_id, o.basis, o.source_ref, o.acquired_at
  from (
    select ev.user_id, x.item_id, 'ledger'::text as basis,
           'economy_events:' || ev.id::text as source_ref, ev.created_at as acquired_at
    from private.economy_events ev
    cross join lateral (
      select ev.metadata->>'item_id' as item_id
      union all
      select jsonb_array_elements_text(case when jsonb_typeof(ev.metadata->'item_ids') = 'array'
                                            then ev.metadata->'item_ids' else '[]'::jsonb end)) x
    where ev.source = 'shop_purchase' and ev.kind = 'ledger_delta' and ev.user_id is not null
    union all
    select g.user_id, g.item_id, 'grant'::text,
           'economy_grants:' || g.source || ':' || g.grant_key, g.created_at
    from private.economy_grants g
    where g.item_id is not null and g.source in ('starter_item', 'season_tier', 'challenge')
    union all
    select b.user_id, b.item_id, 'grandfathered_unverified'::text, 'baseline:' || b.source, b.captured_at
    from private.avatar_ownership_baseline b
    union all
    select lc.user_id, lb.item_id, 'grandfathered_unverified'::text, 'baseline:legacy_firebase_snapshot', lb.captured_at
    from private.avatar_ownership_legacy_baseline lb
    join private.legacy_claims lc on lc.firebase_uid = lb.firebase_uid
  ) o
  where o.item_id is not null
    and exists (select 1 from private.avatar_catalog c where c.item_id = o.item_id);
revoke all on table private.avatar_ownership from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- C. Entitlement
-- ---------------------------------------------------------------------------
-- True when the account's environment runs the economy in `legacy` mode. No
-- environment row → false (strict), never an exception.
create or replace function private.avatar_runtime_is_legacy(p_user uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select coalesce((select r.mode = 'legacy'
                   from private.account_environment a
                   join private.economy_runtime r on r.environment = a.environment
                   where a.user_id = p_user), false)
$$;
revoke all on function private.avatar_runtime_is_legacy(uuid) from public, anon, authenticated, service_role;

-- Plan §5.2: catalog → tier → basis. Unknown or inactive id → false.
--   free           → true
--   ledger_only    → ledger or grant only, in every environment and runtime mode
--   legacy_priced  → ledger, grant, grandfathered_unverified, or (environment in
--                    legacy mode, where owned_items is client-owned anyway)
create or replace function private.avatar_entitled(p_user uuid, p_item text)
returns boolean language sql stable security definer set search_path = '' as $$
  select case when p_user is null or p_item is null then false else coalesce((
    select case c.tier
      when 'free' then true
      else exists (select 1 from private.avatar_ownership o
                   where o.user_id = p_user and o.item_id = c.item_id
                     and (o.basis in ('ledger', 'grant')
                          or (c.tier = 'legacy_priced' and o.basis = 'grandfathered_unverified')))
           or (c.tier = 'legacy_priced' and private.avatar_runtime_is_legacy(p_user))
      end
    from private.avatar_catalog c
    where c.item_id = p_item and c.active), false) end
$$;
revoke all on function private.avatar_entitled(uuid, text) from public, anon, authenticated, service_role;

-- The id itself when entitled, else 'avatar_default' (NULL stays NULL).
create or replace function private.avatar_or_default(p_user uuid, p_item text)
returns text language sql stable security definer set search_path = '' as $$
  select case when p_item is null then null
              when private.avatar_entitled(p_user, p_item) then p_item
              else 'avatar_default' end
$$;
revoke all on function private.avatar_or_default(uuid, text) from public, anon, authenticated, service_role;

-- jsonb form for the profile dictionaries: absent / JSON null kept as is, any
-- non-string or non-entitled value → "avatar_default".
create or replace function private.avatar_json_or_default(p_user uuid, p_value jsonb)
returns jsonb language sql stable security definer set search_path = '' as $$
  select case when p_value is null or jsonb_typeof(p_value) = 'null' then p_value
              when jsonb_typeof(p_value) <> 'string' then to_jsonb('avatar_default'::text)
              else to_jsonb(private.avatar_or_default(p_user, p_value #>> '{}')) end
$$;
revoke all on function private.avatar_json_or_default(uuid, jsonb) from public, anon, authenticated, service_role;

-- The avatar other players may see (V3 §5.3). NULL when the profile is gone.
create or replace function private.effective_avatar(p_user uuid)
returns text language sql stable security definer set search_path = '' as $$
  select private.avatar_or_default(pr.id, pr.avatar) from public.profiles pr where pr.id = p_user
$$;
revoke all on function private.effective_avatar(uuid) from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- D. Write enforcement
-- ---------------------------------------------------------------------------
-- profiles: `avatar` and public_data.equipped_avatar. Column-scoped, so only
-- writes that set those columns (save_profile_for, i.e. save_profile and the
-- legacy claim) are checked; best-score and moderation updates are untouched.
create or replace function private.profiles_avatar_guard()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  new.avatar := private.avatar_or_default(new.id, new.avatar);
  if new.public_data ? 'equipped_avatar' then
    new.public_data := jsonb_set(new.public_data, '{equipped_avatar}',
                                 private.avatar_json_or_default(new.id, new.public_data->'equipped_avatar'));
  end if;
  return new;
end $$;
revoke all on function private.profiles_avatar_guard() from public, anon, authenticated, service_role;
create trigger profiles_avatar_guard before insert or update of avatar, public_data on public.profiles
  for each row execute function private.profiles_avatar_guard();

-- profile_data: data.avatar and data.equipped_avatar (the owner's own copy).
create or replace function private.profile_data_avatar_guard()
returns trigger language plpgsql security definer set search_path = '' as $$
declare k text;
begin
  foreach k in array array['avatar', 'equipped_avatar'] loop
    if new.data ? k then
      new.data := jsonb_set(new.data, array[k], private.avatar_json_or_default(new.id, new.data->k));
    end if;
  end loop;
  return new;
end $$;
revoke all on function private.profile_data_avatar_guard() from public, anon, authenticated, service_role;
create trigger profile_data_avatar_guard before insert or update of data on private.profile_data
  for each row execute function private.profile_data_avatar_guard();

-- Legacy runtime (plan §5.2): a legacy_priced id in owned_items is added to the
-- baseline only while the account's environment runs in `legacy` mode.
create or replace function private.avatar_capture_legacy_runtime()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if jsonb_typeof(new.data->'owned_items') = 'array' and private.avatar_runtime_is_legacy(new.id) then
    insert into private.avatar_ownership_baseline (user_id, item_id, source)
    select distinct new.id, c.item_id, 'legacy_runtime'
    from jsonb_array_elements_text(new.data->'owned_items') o(x)
    join private.avatar_catalog c on c.item_id = o.x and c.tier = 'legacy_priced'
    on conflict (user_id, item_id) do nothing;
  end if;
  return null;
end $$;
revoke all on function private.avatar_capture_legacy_runtime() from public, anon, authenticated, service_role;
create trigger profile_data_avatar_legacy_capture after insert or update of data on private.profile_data
  for each row execute function private.avatar_capture_legacy_runtime();

-- Snapshot tables (read directly by the app and published to Realtime): a
-- snapshot avatar that is written (INSERT, or an UPDATE that changes it) must be
-- entitled, whatever the code path (profile_identity, invite_to_duel /
-- create_friend_request reading profiles.avatar, operator SQL). Values an UPDATE
-- leaves unchanged are kept as they are, so existing rows and completed-duel
-- history are never rewritten.
create or replace function private.avatar_snapshot_guard()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if tg_table_name in ('friend_requests', 'duel_invitations') then
    if tg_op = 'INSERT' or new.from_avatar is distinct from old.from_avatar or new.from_uid is distinct from old.from_uid then
      new.from_avatar := private.avatar_or_default(new.from_uid, new.from_avatar);
    end if;
    if tg_op = 'INSERT' or new.to_avatar is distinct from old.to_avatar or new.to_uid is distinct from old.to_uid then
      new.to_avatar := private.avatar_or_default(new.to_uid, new.to_avatar);
    end if;
  elsif tg_table_name = 'duels' then
    if new.host_avatar is not null and (tg_op = 'INSERT' or new.host_avatar is distinct from old.host_avatar
                                         or new.host_id is distinct from old.host_id) then
      new.host_avatar := private.avatar_or_default(new.host_id, new.host_avatar);
    end if;
    if new.guest_avatar is not null and (tg_op = 'INSERT' or new.guest_avatar is distinct from old.guest_avatar
                                          or new.guest_id is distinct from old.guest_id) then
      new.guest_avatar := private.avatar_or_default(new.guest_id, new.guest_avatar);
    end if;
  end if;
  return new;
end $$;
revoke all on function private.avatar_snapshot_guard() from public, anon, authenticated, service_role;
create trigger avatar_snapshot_guard before insert or update of from_uid, from_avatar, to_uid, to_avatar
  on public.friend_requests for each row execute function private.avatar_snapshot_guard();
create trigger avatar_snapshot_guard before insert or update of from_uid, from_avatar, to_uid, to_avatar
  on public.duel_invitations for each row execute function private.avatar_snapshot_guard();
create trigger avatar_snapshot_guard before insert or update of host_id, host_avatar, guest_id, guest_avatar
  on public.duels for each row execute function private.avatar_snapshot_guard();

-- Legacy claim (F-B4-1). claim_legacy_profile saves the Firebase profile
-- (save_profile_for) BEFORE it inserts the private.legacy_claims row, so at save
-- time the Firebase-snapshot baseline is not linked yet and the write guards
-- store 'avatar_default'. Once the claim row exists (same transaction), put back
-- the avatar the claim itself wrote — read from the same legacy.players row the
-- claim copied — when it is now entitled and the guard replaced it. Touches only
-- the claiming account, only fields that hold 'avatar_default', only with the
-- legacy snapshot value; a claim that saved no profile (no legacy.players row)
-- changes nothing.
create or replace function private.avatar_restore_on_legacy_claim()
returns trigger language plpgsql security definer set search_path = '' as $$
declare lp jsonb; k text; v text;
begin
  select p.data into lp from legacy.players p where p.firebase_uid = new.firebase_uid;
  if lp is null then return null; end if;
  foreach k in array array['avatar', 'equipped_avatar'] loop
    v := case when jsonb_typeof(lp->k) = 'string' then lp->>k end;
    if v is not null and v <> 'avatar_default' and private.avatar_entitled(new.user_id, v) then
      update private.profile_data set data = jsonb_set(data, array[k], to_jsonb(v))
      where id = new.user_id and data->>k = 'avatar_default';
      if k = 'avatar' then
        update public.profiles set avatar = v where id = new.user_id and avatar = 'avatar_default';
      else
        update public.profiles set public_data = jsonb_set(public_data, '{equipped_avatar}', to_jsonb(v))
        where id = new.user_id and public_data->>'equipped_avatar' = 'avatar_default';
      end if;
    end if;
  end loop;
  return null;
end $$;
revoke all on function private.avatar_restore_on_legacy_claim() from public, anon, authenticated, service_role;
create trigger avatar_restore_on_legacy_claim after insert on private.legacy_claims
  for each row execute function private.avatar_restore_on_legacy_claim();

-- ---------------------------------------------------------------------------
-- E. Read filtering (bodies from their head definitions; only avatar fields change)
-- ---------------------------------------------------------------------------
-- From 20261112083607.
create or replace function private.profile_identity(p_uid uuid, out username text, out avatar text)
language plpgsql stable set search_path = '' as $$
begin
  select pr.username, private.avatar_or_default(pr.id, pr.avatar) into username, avatar
  from public.profiles pr where pr.id = p_uid;
  if username is null or username = '' then perform private.fail('username_required'); end if;
end $$;

-- From 20261204110000 (owner's own profile): stored values keep their shape;
-- an avatar the owner is not entitled to reads as "avatar_default".
create or replace function private.get_my_profile()
returns jsonb
language sql stable security definer set search_path = '' as $$
  select d.data
         || pr.best_scores
         || jsonb_build_object('uid', pr.id, 'username', pr.username,
                               'avatar', private.avatar_or_default(pr.id, pr.avatar),
                               'level', pr.level, 'friend_code', coalesce(d.friend_code, ''),
                               'best_scores_extra', pr.best_scores - private.base_best_keys())
         || case when d.data ? 'equipped_avatar'
                 then jsonb_build_object('equipped_avatar', private.avatar_json_or_default(pr.id, d.data->'equipped_avatar'))
                 else '{}'::jsonb end
  from public.profiles pr
  left join private.profile_data d on d.id = pr.id
  where pr.id = auth.uid()
$$;

-- From 20261204120000. The app shows public_data.equipped_avatar first, so it
-- is filtered too (per field: each value must itself be entitled).
create or replace function private.get_player_profiles(p_ids uuid[])
returns setof jsonb
language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := private.require_uid(); me text := private.env_of(uid);
begin
  return query
  select (pr.public_data - 'stats')
         || jsonb_build_object('stats', coalesce(pr.public_data->'stats', '{}'::jsonb)
                                        - array['duelWins', 'duelLosses', 'duelTies'])
         || case when pr.public_data ? 'equipped_avatar'
                 then jsonb_build_object('equipped_avatar', private.avatar_json_or_default(pr.id, pr.public_data->'equipped_avatar'))
                 else '{}'::jsonb end
         || private.verified_bests(pr.id)
         || jsonb_build_object('uid', pr.id, 'username', pr.username,
                               'avatar', private.avatar_or_default(pr.id, pr.avatar), 'level', pr.level,
                               'best_scores_extra', private.verified_bests(pr.id) - private.base_best_keys(),
                               'legacy_best_scores', private.legacy_bests(pr.id),
                               'multiplayer_best', private.multiplayer_best(pr.id))
  from public.profiles pr
  join private.account_environment ae on ae.user_id = pr.id and ae.environment = me
  where pr.id = any(p_ids[1:100])
    and not exists (select 1 from public.blocks b where b.blocker = pr.id and b.blocked = uid);
end $$;

-- From 20261204120000. Completed-duel snapshots are history and stay as stored;
-- the live profile is used only when the snapshot has no avatar.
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
      else jsonb_build_object('uid', x.opp, 'username', x.opp_name,
                              'avatar', coalesce(x.opp_avatar, private.effective_avatar(x.opp), 'avatar_default')) end,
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

-- From 20261204120000.
create or replace function private.get_recent_players(p_limit int default 20)
returns setof jsonb
language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := private.require_uid();
begin
  return query
  select jsonb_build_object(
    'uid', r.opp, 'username', pr.username, 'avatar', private.avatar_or_default(pr.id, pr.avatar), 'level', pr.level,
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

-- From 20261204120000.
create or replace function private.get_blocked_players()
returns setof jsonb
language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := private.require_uid();
begin
  return query
  select jsonb_build_object('uid', b.blocked, 'username', coalesce(pr.username, ''),
                            'avatar', coalesce(private.avatar_or_default(pr.id, pr.avatar), 'default'),
                            'blocked_at', b.created_at)
  from public.blocks b left join public.profiles pr on pr.id = b.blocked
  join private.account_environment ae on ae.user_id = b.blocked and ae.environment = private.env_of(uid)
  where b.blocker = uid order by b.created_at desc;
end $$;

-- From 20261204120000.
create or replace function private.search_players(p_query text)
returns setof jsonb
language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := private.require_uid(); q text := lower(trim(coalesce(p_query, ''))); me text := private.env_of(uid);
begin
  if q !~ '^[a-z0-9_]{3,20}$' then perform private.fail('invalid_query'); end if;
  return query
  select jsonb_build_object('uid', pr.id, 'username', pr.username, 'avatar', private.avatar_or_default(pr.id, pr.avatar),
                            'level', pr.level, 'friendship_state', private.friendship_state(uid, pr.id))
  from public.profiles pr
  join private.account_environment ae on ae.user_id = pr.id and ae.environment = me
  where lower(pr.username) like replace(q, '_', '\_') || '%' and pr.id <> uid and pr.username <> ''
    and not private.is_blocked_pair(uid, pr.id)
  order by lower(pr.username) = q desc, pr.username
  limit 20;
end $$;

-- ---------------------------------------------------------------------------
-- F. Leaderboards v2 (addendum §1.3). v1 keeps its signature, body and grants.
-- ---------------------------------------------------------------------------
-- v1 get_leaderboard is an invoker function over leaderboard_scores (RLS: same
-- environment). v2 keeps exactly that (same caller, same RLS, same rows) and
-- adds the avatar through this definer helper, because the caller can no
-- longer read profiles.avatar (section G). Documented deviation: one definer
-- helper, reachable only from the invoker body (private is not exposed by
-- PostgREST), returning only the effective avatar of a same-environment player.
create or replace function private.board_avatar(p_user uuid)
returns text language sql stable security definer set search_path = '' as $$
  select case when private.rls_same_env(p_user)
              then coalesce(private.effective_avatar(p_user), 'avatar_default')
              else 'avatar_default' end
$$;

create or replace function public.get_leaderboard_v2(p_mode text, p_limit int default 20)
returns table (username text, score int, verified boolean, avatar text)
language sql stable security invoker set search_path = '' as $$
  select l.username, l.score, true, private.board_avatar(l.user_id)
  from public.leaderboard_scores l
  where l.mode = p_mode and l.username <> ''
  order by l.score desc
  limit least(greatest(coalesce(p_limit, 20), 1), 100)
$$;

-- From 20261204110000 + avatar.
create or replace function private.get_period_leaderboard_v2(p_period text, p_mode text, p_limit int default 20)
returns table(username text, score int, verified boolean, avatar text)
language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := private.require_uid(); pk record; k text;
begin
  if p_period not in ('season', 'week') then perform private.fail('invalid_period'); end if;
  if private.env_of(uid) <> 'Production' then return; end if;   -- competitive boards are Production-only
  select * into pk from private.current_period_keys(uid);
  k := case p_period when 'season' then pk.season_key else pk.week_key end;
  return query
  select pr.username, pb.score, true, coalesce(private.avatar_or_default(pr.id, pr.avatar), 'avatar_default')
  from private.period_bests pb
  join public.profiles pr on pr.id = pb.user_id and pr.username <> ''
  join private.account_environment ae on ae.user_id = pb.user_id and ae.environment = 'Production'
  where pb.period_type = p_period and pb.period_key = k and pb.mode = p_mode
  order by pb.score desc
  limit least(greatest(coalesce(p_limit, 20), 1), 100);
end $$;

create or replace function public.get_period_leaderboard_v2(p_period text, p_mode text, p_limit int default 20)
returns table(username text, score int, verified boolean, avatar text)
language sql stable security invoker set search_path = '' as $$
  select * from private.get_period_leaderboard_v2(p_period, p_mode, p_limit)
$$;

-- Grants: each v2 object gets exactly the EXECUTE grantees of its v1
-- counterpart (copied from the catalog, owner excluded), nothing else.
do $acl$
declare pair record; a record;
begin
  for pair in select * from (values
      ('public.get_leaderboard(text,integer)'::regprocedure,            'public.get_leaderboard_v2(text,integer)'::regprocedure),
      ('public.get_leaderboard(text,integer)'::regprocedure,            'private.board_avatar(uuid)'::regprocedure),
      ('private.get_period_leaderboard(text,text,integer)'::regprocedure, 'private.get_period_leaderboard_v2(text,text,integer)'::regprocedure),
      ('public.get_period_leaderboard(text,text,integer)'::regprocedure,  'public.get_period_leaderboard_v2(text,text,integer)'::regprocedure)
    ) v(src, dst)
  loop
    execute format('revoke all on function %s from public, anon, authenticated, service_role', pair.dst);
    for a in
      select x.grantee
      from pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) x
      where p.oid = pair.src and x.privilege_type = 'EXECUTE' and x.grantee <> p.proowner
    loop
      execute format('grant execute on function %s to %s', pair.dst,
                     case when a.grantee = 0 then 'public' else quote_ident(pg_get_userbyid(a.grantee)) end);
    end loop;
  end loop;
end $acl$;

-- ---------------------------------------------------------------------------
-- G. Direct reads: profiles.avatar only through the functions above
-- ---------------------------------------------------------------------------
revoke select (avatar) on table public.profiles from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- H. One-time baseline capture (read-only on existing data)
-- ---------------------------------------------------------------------------
-- The candidate queries are functions (read-only, owner-only) so the pgTAP suite
-- exercises exactly the selection used here. Only legacy_priced ids qualify:
-- group B / unknown ids in owned_items never become ownership.
create or replace function private.avatar_baseline_candidates()
returns table(user_id uuid, item_id text)
language sql stable security definer set search_path = '' as $$
  select distinct pd.id, c.item_id
  from private.profile_data pd
  cross join lateral jsonb_array_elements_text(case when jsonb_typeof(pd.data->'owned_items') = 'array'
                                                    then pd.data->'owned_items' else '[]'::jsonb end) o(x)
  join private.avatar_catalog c on c.item_id = o.x and c.tier = 'legacy_priced'
$$;
revoke all on function private.avatar_baseline_candidates() from public, anon, authenticated, service_role;

create or replace function private.avatar_legacy_baseline_candidates()
returns table(firebase_uid text, item_id text)
language sql stable security definer set search_path = '' as $$
  select distinct lp.firebase_uid, c.item_id
  from legacy.players lp
  join private.legacy_snapshot_uids s on s.firebase_uid = lp.firebase_uid
  cross join lateral jsonb_array_elements_text(case when jsonb_typeof(lp.data->'owned_items') = 'array'
                                                    then lp.data->'owned_items' else '[]'::jsonb end) o(x)
  join private.avatar_catalog c on c.item_id = o.x and c.tier = 'legacy_priced'
$$;
revoke all on function private.avatar_legacy_baseline_candidates() from public, anon, authenticated, service_role;

insert into private.avatar_ownership_baseline (user_id, item_id, source)
select b.user_id, b.item_id, 'migration_snapshot' from private.avatar_baseline_candidates() b
on conflict (user_id, item_id) do nothing;

insert into private.avatar_ownership_legacy_baseline (firebase_uid, item_id)
select b.firebase_uid, b.item_id from private.avatar_legacy_baseline_candidates() b
on conflict (firebase_uid, item_id) do nothing;

-- ---------------------------------------------------------------------------
-- I. Guard
-- ---------------------------------------------------------------------------
do $check$
declare r text;
begin
  if exists (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.prosecdef
      and has_function_privilege('authenticated', p.oid, 'EXECUTE')
  ) then
    raise exception 'public SECURITY DEFINER function still executable by authenticated';
  end if;
  foreach r in array array['anon', 'authenticated', 'public'] loop
    if has_column_privilege(r, 'public.profiles', 'avatar', 'SELECT')
       or has_table_privilege(r, 'public.profiles', 'SELECT') then
      raise exception 'profiles.avatar must not be directly readable by %', r;
    end if;
  end loop;
  if pg_get_function_result('public.get_leaderboard(text,integer)'::regprocedure)
       <> 'TABLE(username text, score integer, verified boolean)'
     or pg_get_function_result('public.get_period_leaderboard(text,text,integer)'::regprocedure)
       <> 'TABLE(username text, score integer, verified boolean)' then
    raise exception 'v1 leaderboard return types must not change (1.2.0 decoder)';
  end if;
  if (select count(*) from private.avatar_catalog where tier = 'legacy_priced') <> 9 then
    raise exception 'avatar_catalog: expected 9 legacy_priced avatars';
  end if;
  if exists (select 1 from private.avatar_ownership_baseline b
             join private.avatar_catalog c using (item_id) where c.tier <> 'legacy_priced')
     or exists (select 1 from private.avatar_ownership_legacy_baseline b
                join private.avatar_catalog c using (item_id) where c.tier <> 'legacy_priced') then
    raise exception 'grandfathered rows are legacy_priced only';
  end if;
end $check$;
