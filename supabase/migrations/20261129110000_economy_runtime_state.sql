-- ============================================================================
-- 1.2.0 — canonical economy runtime state, activation, containment (C1/C2),
-- environment isolation and the client policy RPC.
-- Contract: docs/ECONOMY_RUNTIME_CONTRACT.md (§1–§5, §7).
-- ============================================================================
-- Nothing here activates the economy, opens a sales switch or changes a balance.
-- The runtime row is seeded from the current state: no active config ⇒ legacy.
--
--  * private.economy_runtime (single row) is the ONLY truth for the economy mode.
--    Modes: legacy → activating → authoritative ↔ contained; activating → legacy
--    (abort) only before cutover; never back to legacy once activated_at is set.
--    Enforced by CHECK constraints, a writer guard and a constraint trigger.
--    economy_configs.active is derived (written only by the transition function).
--  * private.economy_transition / private.set_economy_control: SECURITY DEFINER,
--    search_path = '', owner-only (no client or service_role grant), audited in
--    private.support_actions, optimistic concurrency on state_version.
--  * Activation: legacy → activating freezes legacy economic writes
--    (save_profile / legacy claims answer `economy_transition`), batches of
--    private.economy_reconcile_batch write one immutable
--    private.legacy_economy_snapshots row per account and classify it, pending
--    IAP coins become ledger credits linked to their transactions, and the
--    cutover (activating → authoritative) refuses while any account is
--    unclassified.
--  * Containment: contained refuses purchases and gameplay/SSV grants
--    (`economy_contained`, retryable) but StoreKit purchases, refunds,
--    revocations, reversals and restores are always processed (C1).
--    fulfillment_hold (C2) records verified purchases as
--    received_pending_fulfillment without credit; lifting it credits once.
--  * Environment: purchase_ledger keyed by (environment, transaction_id); only
--    Production / Sandbox accepted; the first verified Sandbox transaction flags
--    the account is_test_account, which removes it from leaderboards and duels
--    with non-test players; notifications only touch rows of their environment.
--  * public.get_client_policy() for the iOS fail-closed gate.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- A. Audit log: new actions; account deletion must not be blocked
-- ---------------------------------------------------------------------------
alter table private.support_actions drop constraint support_actions_action_check;
alter table private.support_actions add constraint support_actions_action_check check (action in (
  'adjust_balance', 'set_legacy_opening', 'economy_containment', 'purchase_containment',
  'economy_transition', 'economy_control', 'economy_reconcile'));

-- support_actions.user_id is ON DELETE SET NULL; the append-only trigger used to
-- refuse that UPDATE, so deleting a player with a support history failed.
-- Still refused: any other UPDATE and every DELETE.
create or replace function private.support_actions_append_only()
returns trigger language plpgsql set search_path = '' as $$
begin
  if tg_op = 'UPDATE' and old.user_id is not null and new.user_id is null
     and (to_jsonb(new) - 'user_id') = (to_jsonb(old) - 'user_id')
     and not exists (select 1 from auth.users u where u.id = old.user_id) then
    return new;
  end if;
  raise exception 'support_actions is append-only';
end $$;
revoke all on function private.support_actions_append_only() from public, anon, authenticated, service_role;

-- Generic append-only guard for the new immutable tables (rows of deleted
-- accounts may still go away through their ON DELETE CASCADE).
create or replace function private.append_only_rows()
returns trigger language plpgsql set search_path = '' as $$
begin
  if tg_op = 'DELETE' and not exists (select 1 from auth.users u where u.id = old.user_id) then
    return old;
  end if;
  raise exception '% is append-only', tg_table_name;
end $$;
revoke all on function private.append_only_rows() from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- B. Test accounts, ledger environment key, fulfilment status
-- ---------------------------------------------------------------------------
alter table private.economy
  add column is_test_account boolean not null default false,
  add column test_account_since timestamptz;

alter table private.purchase_ledger drop constraint purchase_ledger_pkey;
alter table private.purchase_ledger add primary key (environment, transaction_id);
create index purchase_ledger_transaction_idx on private.purchase_ledger (transaction_id);
alter table private.purchase_ledger
  add column fulfillment_status text not null default 'fulfilled'
    check (fulfillment_status in ('fulfilled', 'received_pending_fulfillment')),
  add column fulfilled_at timestamptz;
create index purchase_ledger_held_idx on private.purchase_ledger (environment, transaction_id)
  where fulfillment_status = 'received_pending_fulfillment';

-- ---------------------------------------------------------------------------
-- C. Canonical runtime row
-- ---------------------------------------------------------------------------
create table private.economy_runtime (
  id                          boolean primary key default true check (id),
  mode                        text not null check (mode in ('legacy', 'activating', 'authoritative', 'contained')),
  active_config_version       text references private.economy_configs(version),
  activated_at                timestamptz,
  cosmetic_purchases_enabled  boolean not null default false,
  fulfillment_hold            boolean not null default false,
  min_supported_build         integer check (min_supported_build is null or min_supported_build > 0),
  min_supported_version_label text check (min_supported_version_label is null
                                          or char_length(min_supported_version_label) between 1 and 32),
  reconcile_run_id            uuid,
  state_version               bigint not null default 1 check (state_version >= 1),
  updated_at                  timestamptz not null default now(),
  updated_by                  text,
  note                        text,
  constraint economy_runtime_legacy_shape check (mode <> 'legacy' or (
    activated_at is null and active_config_version is null and not cosmetic_purchases_enabled
    and reconcile_run_id is null)),
  constraint economy_runtime_activating_shape check (mode <> 'activating' or (
    activated_at is null and active_config_version is not null and reconcile_run_id is not null
    and not cosmetic_purchases_enabled)),
  constraint economy_runtime_activated_shape check (mode not in ('authoritative', 'contained') or (
    activated_at is not null and active_config_version is not null))
);
alter table private.economy_runtime enable row level security;
revoke all on table private.economy_runtime from public, anon, authenticated, service_role;

-- Seed from the current state (production today: no active config ⇒ legacy).
insert into private.economy_runtime (mode, active_config_version, activated_at, updated_by, note)
select case when c.version is null then 'legacy' else 'authoritative' end,
       c.version, case when c.version is null then null else coalesce(c.approved_at, now()) end,
       'migration:20261129110000',
       case when c.version is null then 'seeded: no active config' else 'seeded from the active config' end
from (select 1) one
left join private.economy_configs c on c.active;

-- Writer guard: only the transition / control functions may change the row.
create or replace function private.economy_runtime_writer_guard()
returns trigger language plpgsql set search_path = '' as $$
begin
  if tg_op = 'DELETE' then raise exception 'economy_runtime: the runtime row cannot be deleted'; end if;
  if coalesce(current_setting('perfecttap.economy_runtime_writer', true), '') <> 'on' then
    raise exception 'economy_runtime: change it only through private.economy_transition or private.set_economy_control';
  end if;
  if tg_op = 'UPDATE' then
    if new.state_version <> old.state_version + 1 then
      raise exception 'economy_runtime: state_version must advance by exactly one';
    end if;
    new.updated_at := now();
  end if;
  return new;
end $$;
revoke all on function private.economy_runtime_writer_guard() from public, anon, authenticated, service_role;
create trigger economy_runtime_writer_guard
  before insert or update or delete on private.economy_runtime
  for each row execute function private.economy_runtime_writer_guard();

-- Invariants that a CHECK cannot express (transition graph, approval, immutability).
create or replace function private.economy_runtime_invariants()
returns trigger language plpgsql set search_path = '' as $$
begin
  if new.mode <> 'legacy' and not exists (
       select 1 from private.economy_configs c
       where c.version = new.active_config_version and c.approved_at is not null and c.approved_by is not null) then
    raise exception 'economy_runtime: mode % needs an approved config', new.mode;
  end if;
  if tg_op = 'UPDATE' then
    if old.activated_at is not null and new.activated_at is distinct from old.activated_at then
      raise exception 'economy_runtime: activated_at is immutable once set';
    end if;
    if new.mode <> old.mode and (old.mode, new.mode) not in (
         ('legacy', 'activating'), ('activating', 'authoritative'), ('activating', 'legacy'),
         ('authoritative', 'contained'), ('contained', 'authoritative')) then
      raise exception 'economy_runtime: illegal transition % -> %', old.mode, new.mode;
    end if;
    if new.mode in ('authoritative', 'contained') and old.mode in ('authoritative', 'contained')
       and new.active_config_version is distinct from old.active_config_version
       and not (old.mode = 'contained' and new.mode = 'authoritative') then
      raise exception 'economy_runtime: the config can only change on contained -> authoritative';
    end if;
  end if;
  return null;
end $$;
revoke all on function private.economy_runtime_invariants() from public, anon, authenticated, service_role;
create constraint trigger economy_runtime_invariants
  after insert or update on private.economy_runtime
  for each row execute function private.economy_runtime_invariants();

-- economy_configs.active is derived from the runtime row.
create or replace function private.economy_configs_guard()
returns trigger language plpgsql set search_path = '' as $$
begin
  if ((tg_op = 'INSERT' and new.active) or (tg_op = 'UPDATE' and new.active is distinct from old.active))
     and coalesce(current_setting('perfecttap.economy_runtime_writer', true), '') <> 'on' then
    raise exception 'economy_configs.active is derived from private.economy_runtime; use private.economy_transition';
  end if;
  if tg_op = 'UPDATE' and (new.approved_at is null or new.approved_by is null)
     and exists (select 1 from private.economy_runtime r where r.active_config_version = old.version) then
    raise exception 'economy_configs: the runtime config cannot be un-approved';
  end if;
  return new;
end $$;
revoke all on function private.economy_configs_guard() from public, anon, authenticated, service_role;
create trigger economy_configs_guard
  before insert or update on private.economy_configs
  for each row execute function private.economy_configs_guard();

-- Reads the runtime row with a share lock: every economy writer takes it first
-- (lock order: runtime → purchase_ledger → economy → profiles → profile_data),
-- so a transition (FOR UPDATE) waits for in-flight writes and blocks new ones.
create or replace function private.economy_runtime_share()
returns private.economy_runtime
language plpgsql volatile security definer set search_path = '' as $$
declare rt private.economy_runtime;
begin
  select * into rt from private.economy_runtime where id for share;
  if not found then raise exception 'economy_runtime row missing'; end if;
  return rt;
end $$;
revoke all on function private.economy_runtime_share() from public, anon, authenticated, service_role;

-- Every client economy RPC gate. Same error shape as before (private.fail).
create or replace function private.require_active_economy()
returns private.economy_configs
language plpgsql volatile security definer set search_path = '' as $$
declare rt private.economy_runtime; cfg private.economy_configs;
begin
  rt := private.economy_runtime_share();
  if rt.mode = 'legacy' then perform private.fail('economy_disabled'); end if;
  if rt.mode = 'activating' then perform private.fail('economy_transition'); end if;
  if rt.mode = 'contained' then perform private.fail('economy_contained'); end if;
  select * into cfg from private.economy_configs where version = rt.active_config_version;
  return cfg;
end $$;
revoke all on function private.require_active_economy() from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- D. Reconciliation runs and immutable snapshots
-- ---------------------------------------------------------------------------
create table private.economy_reconcile_runs (
  run_id         uuid primary key,
  kind           text not null check (kind in ('activation', 'post_activation')),
  config_version text not null references private.economy_configs(version),
  params         jsonb not null check (jsonb_typeof(params) = 'object'),
  status         text not null check (status in ('running', 'completed', 'aborted')),
  started_at     timestamptz not null default now(),
  started_by     text not null,
  finished_at    timestamptz
);
alter table private.economy_reconcile_runs enable row level security;
revoke all on table private.economy_reconcile_runs from public, anon, authenticated, service_role;

create table private.legacy_economy_snapshots (
  id                       bigserial primary key,
  reconcile_run_id         uuid not null references private.economy_reconcile_runs(run_id),
  user_id                  uuid not null references auth.users(id) on delete cascade,
  captured_at              timestamptz not null default now(),
  profile_coins            bigint not null,
  confirmed_balance_before bigint not null,
  pending_iap_coins        bigint not null,
  owned_items              jsonb not null default '[]'::jsonb,
  paid_production_coins    bigint not null,
  verified_floor           bigint not null,
  refunded_coin_purchases  int not null,
  account_age_days         int not null,
  games                    bigint not null,
  legacy_account           boolean not null,
  allowance                bigint not null,
  classification           text not null check (classification in ('accepted', 'review', 'rejected')),
  reason_code              text not null,
  opening_balance          bigint not null check (opening_balance >= 0),
  disputed_balance         bigint not null check (disputed_balance >= 0),
  params                   jsonb not null,
  unique (reconcile_run_id, user_id)
);
create index legacy_economy_snapshots_user_idx on private.legacy_economy_snapshots (user_id);
alter table private.legacy_economy_snapshots enable row level security;
revoke all on table private.legacy_economy_snapshots from public, anon, authenticated, service_role;
create trigger legacy_economy_snapshots_append_only
  before update or delete on private.legacy_economy_snapshots
  for each row execute function private.append_only_rows();

-- Rejected / review thresholds. AWAITING OWNER APPROVAL: these are the
-- 20261127110000 defaults; pass overrides to economy_transition('activating',
-- …, p_params => '{"review_factor": 4}') once approved.
create or replace function private.legacy_reconcile_default_params()
returns jsonb language sql immutable set search_path = '' as $$
  select jsonb_build_object('base_allowance', 2000, 'daily_allowance', 2500, 'per_game_allowance', 120,
                            'review_factor', 3, 'max_age_days', 180)
$$;
revoke all on function private.legacy_reconcile_default_params() from public, anon, authenticated;

create or replace function private.legacy_reconcile_params(p jsonb)
returns jsonb language plpgsql immutable set search_path = '' as $$
declare k text; v jsonb; out jsonb := private.legacy_reconcile_default_params();
begin
  if p is null then return out; end if;
  if jsonb_typeof(p) <> 'object' then raise exception 'reconcile params must be a JSON object'; end if;
  for k, v in select key, value from jsonb_each(p) loop
    if not out ? k then raise exception 'unknown reconcile param %', k; end if;
    if jsonb_typeof(v) <> 'number' or (v #>> '{}')::numeric < 0 or (v #>> '{}')::numeric > 100000000 then
      raise exception 'reconcile param % must be a number between 0 and 100000000', k;
    end if;
    out := out || jsonb_build_object(k, v);
  end loop;
  if (out->>'review_factor')::numeric < 1 then raise exception 'review_factor must be >= 1'; end if;
  return out;
end $$;
revoke all on function private.legacy_reconcile_params(jsonb) from public, anon, authenticated;

-- The 20261127110000 classification, unchanged, as one reusable function.
create or replace function private.classify_legacy_balance(
  p_candidate bigint, p_paid bigint, p_refunds int, p_age_days int, p_is_legacy boolean,
  p_games bigint, p_params jsonb,
  out classification text, out reason_code text, out allowance bigint)
language plpgsql immutable set search_path = '' as $$
declare base bigint := (p_params->>'base_allowance')::bigint;
        game_allow bigint;
begin
  allowance := p_paid + base + (p_params->>'daily_allowance')::bigint
               * least(greatest(p_age_days, 1), (p_params->>'max_age_days')::int);
  -- Client-reported play history only ever supports `review`, never `accepted`.
  game_allow := p_paid + base + (p_params->>'per_game_allowance')::bigint * p_games;
  if p_refunds > 0 then
    classification := 'review'; reason_code := 'refunded_coin_purchase';
  elsif p_candidate <= allowance then
    classification := 'accepted';
    reason_code := case when p_candidate <= p_paid + base then 'within_verified_floor' else 'plausible_accrual' end;
  elsif p_candidate <= allowance * (p_params->>'review_factor')::numeric then
    classification := 'review'; reason_code := 'above_accrual_allowance';
  elsif p_is_legacy and p_candidate <= game_allow then
    classification := 'review'; reason_code := 'legacy_history_supported';
  else
    classification := 'rejected'; reason_code := 'implausible_balance';
  end if;
end $$;
revoke all on function private.classify_legacy_balance(bigint, bigint, int, int, boolean, bigint, jsonb)
  from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- E. Helpers: ledger routing, StoreKit keys, test accounts
-- ---------------------------------------------------------------------------
-- Config version for a ledger (authoritative) write for this player, or NULL
-- for the legacy path (pending_iap_coins / profile coins).
create or replace function private.economy_ledger_config(p_user uuid)
returns text
language plpgsql volatile security definer set search_path = '' as $$
declare rt private.economy_runtime;
begin
  rt := private.economy_runtime_share();
  if rt.mode in ('authoritative', 'contained') then return rt.active_config_version; end if;
  if rt.mode = 'activating' and exists (
       select 1 from private.legacy_economy_snapshots s
       where s.reconcile_run_id = rt.reconcile_run_id and s.user_id = p_user) then
    return rt.active_config_version;      -- already reconciled in this activation
  end if;
  return null;
end $$;
revoke all on function private.economy_ledger_config(uuid) from public, anon, authenticated, service_role;

-- Production keys are unchanged from 20261125200000; other environments are
-- namespaced so the same transaction id can never collide across environments.
create or replace function private.iap_event_key(p_kind text, p_environment text, p_transaction_id text,
                                                 p_suffix text default null)
returns uuid language sql immutable set search_path = '' as $$
  select private.deterministic_uuid(p_kind || ':'
    || case when p_environment = 'Production' then '' else coalesce(p_environment, 'unknown') || ':' end
    || p_transaction_id || coalesce(':' || p_suffix, ''))
$$;
revoke all on function private.iap_event_key(text, text, text, text) from public, anon, authenticated;

-- Ledger-derived balance: the last opening written by a reconcile or a support
-- resolution (economy_events kind legacy_reconciled, detail.to; 0 if none)
-- plus every ledger delta (paid / earned / spent coins) recorded after it.
-- Never reads a client-supplied number.
create or replace function private.ledger_balance(p_user uuid)
returns bigint language sql stable security definer set search_path = '' as $$
  with mark as (
    select ev.id, coalesce((ev.detail->>'to')::bigint, 0) as base
    from private.economy_events ev
    where ev.user_id = p_user and ev.kind = 'legacy_reconciled'
    order by ev.id desc limit 1)
  select greatest(0, coalesce((select base from mark), 0) + coalesce((
    select sum(ev.amount) from private.economy_events ev
    where ev.user_id = p_user and ev.kind = 'ledger_delta'
      and ev.id > coalesce((select id from mark), 0)), 0))::bigint
$$;
revoke all on function private.ledger_balance(uuid) from public, anon, authenticated;

create or replace function private.is_test_account(p_user uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select coalesce((select e.is_test_account from private.economy e where e.user_id = p_user), false)
$$;
revoke all on function private.is_test_account(uuid) from public, anon, authenticated;

create or replace function private.mark_test_account(p_user uuid)
returns void language plpgsql security definer set search_path = '' as $$
begin
  insert into private.economy (user_id) values (p_user) on conflict (user_id) do nothing;
  update private.economy set is_test_account = true, test_account_since = now(), updated_at = now()
  where user_id = p_user and not is_test_account;
  if found then
    delete from public.leaderboard_scores where user_id = p_user;
    insert into private.economy_events (user_id, kind, detail)
    values (p_user, 'test_account_flagged', jsonb_build_object('reason', 'verified_sandbox_transaction'));
  end if;
end $$;
revoke all on function private.mark_test_account(uuid) from public, anon, authenticated, service_role;

-- Test accounts never appear on a global board (submit_score, legacy claim, …).
create or replace function private.leaderboard_exclude_test_accounts()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if private.is_test_account(new.user_id) then return null; end if;
  return new;
end $$;
revoke all on function private.leaderboard_exclude_test_accounts() from public, anon, authenticated;
create trigger leaderboard_scores_exclude_test_accounts
  before insert or update on public.leaderboard_scores
  for each row execute function private.leaderboard_exclude_test_accounts();

-- Backfill: accounts that already hold a non-Production ledger row are test
-- accounts (staging / TestFlight history). Production has no ledger rows yet.
insert into private.economy (user_id)
select distinct pl.user_id from private.purchase_ledger pl
where pl.environment <> 'Production' and pl.user_id is not null
on conflict (user_id) do nothing;
update private.economy e set is_test_account = true, test_account_since = now(), updated_at = now()
where not e.is_test_account and exists (
  select 1 from private.purchase_ledger pl where pl.user_id = e.user_id and pl.environment <> 'Production');
delete from public.leaderboard_scores l
where exists (select 1 from private.economy e where e.user_id = l.user_id and e.is_test_account);

-- Duels never mix a test account with a real player (join + invitation accept).
create or replace function private.join_duel_row(p_uid uuid, p_duel public.duels)
returns public.duels language plpgsql set search_path = '' as $$
declare ident record; d public.duels;
begin
  if p_duel.host_id = p_uid then perform private.fail('cannot_join_own_duel'); end if;
  if p_duel.status <> 'waiting' or p_duel.guest_id is not null then perform private.fail('duel_unavailable'); end if;
  if p_duel.created_at < now() - interval '24 hours' then perform private.fail('duel_expired'); end if;
  if private.is_test_account(p_uid) <> private.is_test_account(p_duel.host_id) then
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

-- ---------------------------------------------------------------------------
-- F. StoreKit fulfilment, refunds, reversals (C1 / C2 / environments)
-- ---------------------------------------------------------------------------
-- Grants one recorded, not yet fulfilled transaction exactly once.
create or replace function private.fulfill_purchase(p_environment text, p_transaction_id text)
returns text
language plpgsql security definer set search_path = '' as $$
declare l private.purchase_ledger; prod private.iap_products; cfg text;
begin
  perform private.economy_runtime_share();
  select * into l from private.purchase_ledger
  where environment = p_environment and transaction_id = p_transaction_id for update;
  if not found then return 'unknown_transaction'; end if;
  if l.revoked_at is not null then return 'revoked'; end if;
  if l.fulfillment_status = 'fulfilled' then return 'already_granted'; end if;
  if l.user_id is null then return 'unknown_owner'; end if;
  select * into prod from private.iap_products where product_id = l.product_id;

  insert into private.economy (user_id) values (l.user_id) on conflict (user_id) do nothing;
  perform 1 from private.economy where user_id = l.user_id for update;
  if prod.kind = 'coins' then
    cfg := private.economy_ledger_config(l.user_id);
    if cfg is not null then
      -- Verified money: credited even while a legacy balance awaits review.
      perform private.apply_economy_delta(l.user_id, private.iap_event_key('iap_coins', l.environment, l.transaction_id),
        'iap_coins', prod.coins, cfg,
        jsonb_build_object('transaction_id', l.transaction_id, 'product_id', l.product_id,
                           'environment', l.environment));
    else
      update private.economy set pending_iap_coins = pending_iap_coins + prod.coins, updated_at = now()
      where user_id = l.user_id;
    end if;
  elsif prod.kind = 'remove_ads' then
    update private.economy set no_ads = true, updated_at = now() where user_id = l.user_id;
    update private.profile_data set data = data || '{"no_ads": true}'::jsonb where id = l.user_id;
  else
    update private.economy
    set premium_items = case when prod.item_id = any(premium_items) then premium_items else premium_items || prod.item_id end,
        updated_at = now()
    where user_id = l.user_id;
    perform private.set_profile_item(l.user_id, prod.item_id, true);
  end if;
  update private.purchase_ledger set fulfillment_status = 'fulfilled', fulfilled_at = now()
  where environment = p_environment and transaction_id = p_transaction_id;
  return 'granted';
end $$;
revoke all on function private.fulfill_purchase(text, text) from public, anon, authenticated, service_role;

create or replace function private.record_verified_purchase(
  p_user uuid, p_transaction_id text, p_original_transaction_id text, p_product_id text,
  p_environment text, p_purchased_at timestamptz, p_revoked_at timestamptz default null)
returns text
language plpgsql security definer set search_path = '' as $$
declare
  rt private.economy_runtime;
  prod private.iap_products;
  inserted text;
  existing private.purchase_ledger;
begin
  rt := private.economy_runtime_share();
  if p_user is null or coalesce(p_transaction_id, '') = '' then perform private.fail('invalid_payload'); end if;
  -- Environment comes from the verified JWS only; Xcode / LocalTesting never reach the ledger.
  if p_environment is null or p_environment not in ('Production', 'Sandbox') then
    perform private.fail('invalid_environment');
  end if;
  select * into prod from private.iap_products where product_id = p_product_id;
  if not found then perform private.fail('unknown_product'); end if;
  if not prod.enabled and not exists (
    select 1 from private.purchase_ledger where environment = p_environment and transaction_id = p_transaction_id
  ) then perform private.fail('disabled_product'); end if;
  insert into private.purchase_ledger
    (transaction_id, original_transaction_id, user_id, product_id, environment, purchased_at, fulfillment_status)
  values (p_transaction_id, coalesce(nullif(p_original_transaction_id, ''), p_transaction_id), p_user,
          p_product_id, p_environment, coalesce(p_purchased_at, now()), 'received_pending_fulfillment')
  on conflict (environment, transaction_id) do nothing
  returning transaction_id into inserted;
  -- Sandbox value only ever reaches a test account (flagged server-side, once,
  -- before anything is credited). After the ledger row: lock order ledger → economy.
  if p_environment = 'Sandbox' and inserted is not null then perform private.mark_test_account(p_user); end if;

  if inserted is null then
    select * into existing from private.purchase_ledger
    where environment = p_environment and transaction_id = p_transaction_id;
    if existing.revoked_at is not null then return 'revoked'; end if;   -- incl. refund tombstones
    -- A transaction belongs to the first account that recorded it.
    if existing.user_id is distinct from p_user then perform private.fail('owned_by_other_account'); end if;
    if p_revoked_at is not null then
      return private.revoke_purchase(p_transaction_id, p_revoked_at, null, null, p_environment);
    end if;
    if existing.fulfillment_status = 'fulfilled' then return 'already_granted'; end if;
    if rt.fulfillment_hold then return 'fulfillment_held'; end if;
    return private.fulfill_purchase(p_environment, p_transaction_id);   -- hold lifted: credit once
  end if;

  if p_revoked_at is not null then
    -- Delivered already revoked: record, grant nothing.
    update private.purchase_ledger set revoked_at = p_revoked_at
    where environment = p_environment and transaction_id = p_transaction_id;
    return 'revoked';
  end if;
  if rt.fulfillment_hold then
    insert into private.economy_events (user_id, kind, detail)
    values (p_user, 'purchase_fulfillment_held', jsonb_build_object('transaction_id', p_transaction_id,
            'environment', p_environment, 'product_id', p_product_id));
    return 'fulfillment_held';
  end if;
  return private.fulfill_purchase(p_environment, p_transaction_id);
end $$;
revoke all on function private.record_verified_purchase(uuid, text, text, text, text, timestamptz, timestamptz)
  from public, anon, authenticated;

-- p_environment NULL (operator call) matches the transaction in any environment
-- when it is unambiguous. App Store notifications always pass their signed one.
create or replace function private.find_purchase_for_update(p_transaction_id text, p_environment text)
returns private.purchase_ledger
language plpgsql security definer set search_path = '' as $$
declare l private.purchase_ledger;
begin
  if p_environment is null then
    if (select count(*) from private.purchase_ledger where transaction_id = p_transaction_id) > 1 then
      perform private.fail('ambiguous_transaction');
    end if;
    select * into l from private.purchase_ledger where transaction_id = p_transaction_id for update;
  else
    select * into l from private.purchase_ledger
    where environment = p_environment and transaction_id = p_transaction_id for update;
  end if;
  return l;
end $$;
revoke all on function private.find_purchase_for_update(text, text) from public, anon, authenticated, service_role;

create or replace function private.revoke_purchase(
  p_transaction_id text, p_revoked_at timestamptz,
  p_product_id text default null, p_original_transaction_id text default null,
  p_environment text default null, p_user uuid default null)
returns text
language plpgsql security definer set search_path = '' as $$
declare
  l private.purchase_ledger;
  prod private.iap_products;
  e private.economy;
  cfg text;
  debit bigint;
  from_pending bigint;
  revoked timestamptz := coalesce(p_revoked_at, now());
  revoke_key uuid;
begin
  perform private.economy_runtime_share();
  l := private.find_purchase_for_update(p_transaction_id, p_environment);
  if l.transaction_id is null then
    -- Refund arrived before the purchase was recorded: tombstone in ITS environment.
    if p_product_id is null or not exists (select 1 from private.iap_products where product_id = p_product_id) then
      return 'unknown_transaction';
    end if;
    insert into private.purchase_ledger
      (transaction_id, original_transaction_id, user_id, product_id, environment, purchased_at, revoked_at)
    values (p_transaction_id, coalesce(nullif(p_original_transaction_id, ''), p_transaction_id),
            (select u.id from auth.users u where u.id = p_user), p_product_id,
            coalesce(p_environment, 'Production'), revoked, revoked)
    on conflict (environment, transaction_id) do nothing;
    return 'revoked';
  end if;
  if l.revoked_at is not null then return 'already_revoked'; end if;
  update private.purchase_ledger set revoked_at = revoked
  where environment = l.environment and transaction_id = l.transaction_id;
  if l.user_id is null then return 'revoked'; end if;
  if l.fulfillment_status <> 'fulfilled' then
    -- Held (C2): nothing was granted, nothing to take back.
    insert into private.economy_events (user_id, kind, detail)
    values (l.user_id, 'purchase_revoked', jsonb_build_object('transaction_id', l.transaction_id,
            'product_id', l.product_id, 'environment', l.environment, 'held', true));
    return 'revoked';
  end if;

  select * into prod from private.iap_products where product_id = l.product_id;
  insert into private.economy (user_id) values (l.user_id) on conflict (user_id) do nothing;
  select * into e from private.economy where user_id = l.user_id for update;

  if prod.kind = 'coins' then
    from_pending := least(e.pending_iap_coins, prod.coins);
    debit := prod.coins - from_pending;
    update private.economy set pending_iap_coins = pending_iap_coins - from_pending, updated_at = now()
    where user_id = l.user_id;
    cfg := private.economy_ledger_config(l.user_id);
    if cfg is not null then
      -- Ledger debit down to zero; the shortfall is recorded, never coin_debt.
      revoke_key := private.iap_event_key('iap_revoke', l.environment, l.transaction_id, extract(epoch from revoked)::text);
      if least(debit, e.confirmed_balance) > 0 then
        perform private.apply_economy_delta(l.user_id, revoke_key, 'iap_revoke', -least(debit, e.confirmed_balance),
          cfg, jsonb_build_object('transaction_id', l.transaction_id, 'product_id', l.product_id,
            'environment', l.environment, 'from_pending', from_pending, 'debited', least(debit, e.confirmed_balance),
            'uncollected', debit - least(debit, e.confirmed_balance)));
      else
        perform private.record_economy_event(l.user_id, revoke_key, 'iap_revoke', cfg,
          jsonb_build_object('transaction_id', l.transaction_id, 'product_id', l.product_id,
            'environment', l.environment, 'from_pending', from_pending, 'debited', 0, 'uncollected', debit));
      end if;
    elsif debit > 0 then
      update private.profile_data
      set data = jsonb_set(data, '{coins}', to_jsonb(greatest(0, coalesce((data->>'coins')::bigint, 0) - debit)))
      where id = l.user_id;
    end if;
  elsif prod.kind = 'remove_ads' then
    if not exists (select 1 from private.purchase_ledger
                   where user_id = l.user_id and product_id = l.product_id and revoked_at is null
                     and fulfillment_status = 'fulfilled') then
      update private.economy set no_ads = false, updated_at = now() where user_id = l.user_id;
      update private.profile_data set data = data || '{"no_ads": false}'::jsonb where id = l.user_id;
    end if;
  elsif not exists (select 1 from private.purchase_ledger
                    where user_id = l.user_id and product_id = l.product_id and revoked_at is null
                      and fulfillment_status = 'fulfilled') then
    update private.economy set premium_items = array_remove(premium_items, prod.item_id), updated_at = now()
    where user_id = l.user_id;
    perform private.set_profile_item(l.user_id, prod.item_id, false);
  end if;
  insert into private.economy_events (user_id, kind, detail)
  values (l.user_id, 'purchase_revoked', jsonb_build_object('transaction_id', l.transaction_id,
          'product_id', l.product_id, 'environment', l.environment));
  return 'revoked';
end $$;
revoke all on function private.revoke_purchase(text, timestamptz, text, text, text, uuid) from public, anon, authenticated;

drop function private.reinstate_purchase(text);
create or replace function private.reinstate_purchase(p_transaction_id text, p_environment text default null)
returns text
language plpgsql security definer set search_path = '' as $$
declare
  rt private.economy_runtime;
  l private.purchase_ledger;
  prod private.iap_products;
  cfg text;
  rev private.economy_events;
  restore bigint;
begin
  rt := private.economy_runtime_share();
  l := private.find_purchase_for_update(p_transaction_id, p_environment);
  if l.transaction_id is null then return 'unknown_transaction'; end if;
  if l.revoked_at is null then return 'already_active'; end if;
  if l.user_id is null then return 'unknown_owner'; end if;
  select * into prod from private.iap_products where product_id = l.product_id;
  if not found then return 'unknown_product'; end if;

  update private.purchase_ledger set revoked_at = null
  where environment = l.environment and transaction_id = l.transaction_id;
  if l.fulfillment_status <> 'fulfilled' then
    -- Never granted (held): it is granted now, or when the hold is lifted.
    if not rt.fulfillment_hold then perform private.fulfill_purchase(l.environment, l.transaction_id); end if;
    insert into private.economy_events (user_id, kind, detail)
    values (l.user_id, 'purchase_reinstated', jsonb_build_object('transaction_id', l.transaction_id,
            'product_id', l.product_id, 'environment', l.environment, 'held', rt.fulfillment_hold));
    return 'reinstated';
  end if;

  insert into private.economy (user_id) values (l.user_id) on conflict (user_id) do nothing;
  perform 1 from private.economy where user_id = l.user_id for update;
  if prod.kind = 'coins' then
    cfg := private.economy_ledger_config(l.user_id);
    if cfg is not null then
      -- Give back exactly what this refund took (pending + debited). Revocations
      -- recorded on the legacy path have no ledger record: full pack.
      select * into rev from private.economy_events
      where user_id = l.user_id and event_key = private.iap_event_key('iap_revoke', l.environment,
        l.transaction_id, extract(epoch from l.revoked_at)::text);
      restore := case when found
        then coalesce((rev.metadata->>'from_pending')::bigint, 0) + coalesce((rev.metadata->>'debited')::bigint, 0)
        else prod.coins end;
      if restore > 0 then
        perform private.apply_economy_delta(l.user_id,
          private.iap_event_key('iap_reinstate', l.environment, l.transaction_id, extract(epoch from l.revoked_at)::text),
          'iap_reinstate', restore, cfg,
          jsonb_build_object('transaction_id', l.transaction_id, 'product_id', l.product_id, 'environment', l.environment));
      end if;
    else
      update private.economy set pending_iap_coins = pending_iap_coins + prod.coins, updated_at = now()
      where user_id = l.user_id;
    end if;
  elsif prod.kind = 'remove_ads' then
    update private.economy set no_ads = true, updated_at = now() where user_id = l.user_id;
    update private.profile_data set data = data || '{"no_ads": true}'::jsonb where id = l.user_id;
  else
    update private.economy
    set premium_items = case when prod.item_id = any(premium_items) then premium_items else premium_items || prod.item_id end,
        updated_at = now()
    where user_id = l.user_id;
    perform private.set_profile_item(l.user_id, prod.item_id, true);
  end if;
  insert into private.economy_events (user_id, kind, detail)
  values (l.user_id, 'purchase_reinstated', jsonb_build_object('transaction_id', l.transaction_id,
          'product_id', l.product_id, 'environment', l.environment));
  return 'reinstated';
end $$;
revoke all on function private.reinstate_purchase(text, text) from public, anon, authenticated;

create or replace function private.process_app_store_notification(
  p_notification_uuid text, p_notification_type text, p_subtype text, p_signed_at timestamptz,
  p_transaction_id text, p_original_transaction_id text, p_product_id text,
  p_environment text, p_user uuid, p_revoked_at timestamptz default null)
returns text
language plpgsql security definer set search_path = '' as $$
declare
  inserted text;
  outcome text;
begin
  perform private.economy_runtime_share();
  if coalesce(p_notification_uuid, '') = '' or coalesce(p_notification_type, '') = '' then
    perform private.fail('invalid_payload');
  end if;
  -- Actionable notifications act only inside their own (signed) environment.
  if p_notification_type in ('REFUND', 'REVOKE', 'REFUND_REVERSED')
     and coalesce(p_environment, '') not in ('Production', 'Sandbox') then
    perform private.fail('invalid_environment');
  end if;
  insert into private.app_store_notifications
    (notification_uuid, notification_type, subtype, signed_at, transaction_id, environment)
  values
    (p_notification_uuid, p_notification_type, p_subtype, coalesce(p_signed_at, now()), p_transaction_id, p_environment)
  on conflict (notification_uuid) do nothing
  returning notification_uuid into inserted;
  if inserted is null then return 'duplicate'; end if;

  if p_transaction_id is not null and exists (
    select 1 from private.app_store_notifications n
    where n.transaction_id = p_transaction_id
      and n.environment is not distinct from p_environment
      and n.notification_uuid <> p_notification_uuid
      and n.status = 'processed'
      and n.signed_at > coalesce(p_signed_at, now())
  ) then
    update private.app_store_notifications
    set status = 'stale', result = 'newer_event_exists', processed_at = now()
    where notification_uuid = p_notification_uuid;
    return 'stale';
  end if;

  if p_notification_type in ('REFUND', 'REVOKE') then
    outcome := private.revoke_purchase(
      p_transaction_id, coalesce(p_revoked_at, p_signed_at, now()), p_product_id,
      p_original_transaction_id, p_environment, p_user);
  elsif p_notification_type = 'REFUND_REVERSED' then
    outcome := private.reinstate_purchase(p_transaction_id, p_environment);
  else
    update private.app_store_notifications
    set status = 'ignored', result = 'unsupported_type', processed_at = now()
    where notification_uuid = p_notification_uuid;
    return 'ignored';
  end if;

  update private.app_store_notifications
  set status = 'processed', result = outcome, processed_at = now()
  where notification_uuid = p_notification_uuid;
  return outcome;
exception when others then
  update private.app_store_notifications
  set status = 'failed', result = 'internal_error', processed_at = now()
  where notification_uuid = p_notification_uuid;
  raise;
end $$;
revoke all on function private.process_app_store_notification(text, text, text, timestamptz, text, text, text, text, uuid, timestamptz)
  from public, anon, authenticated;

create or replace function public.revoke_purchase(
  p_transaction_id text, p_revoked_at timestamptz,
  p_product_id text default null, p_original_transaction_id text default null,
  p_environment text default null, p_user uuid default null)
returns text language sql volatile security invoker set search_path = '' as $$
  select private.revoke_purchase(p_transaction_id, p_revoked_at, p_product_id, p_original_transaction_id, p_environment, p_user)
$$;
revoke all on function public.revoke_purchase(text, timestamptz, text, text, text, uuid) from public, anon, authenticated;

grant execute on function private.record_verified_purchase(uuid, text, text, text, text, timestamptz, timestamptz),
  private.revoke_purchase(text, timestamptz, text, text, text, uuid),
  private.reinstate_purchase(text, text),
  private.process_app_store_notification(text, text, text, timestamptz, text, text, text, text, uuid, timestamptz),
  public.revoke_purchase(text, timestamptz, text, text, text, uuid)
  to service_role;

-- ---------------------------------------------------------------------------
-- G. Pending IAP coins → ledger credits linked to their transactions
-- ---------------------------------------------------------------------------
create or replace function private.convert_pending_iap_coins(p_user uuid, p_config_version text, p_tag text)
returns bigint
language plpgsql security definer set search_path = '' as $$
declare e private.economy; rec record; remaining bigint; amt bigint; k uuid;
begin
  select * into e from private.economy where user_id = p_user for update;
  if not found or e.pending_iap_coins <= 0 then return 0; end if;
  remaining := e.pending_iap_coins;
  -- Newest first: older packs are the ones a 1.1-era save already consumed.
  for rec in
    select pl.environment, pl.transaction_id, pl.product_id, ip.coins
    from private.purchase_ledger pl join private.iap_products ip on ip.product_id = pl.product_id
    where pl.user_id = p_user and ip.kind = 'coins' and pl.revoked_at is null and pl.fulfillment_status = 'fulfilled'
      and pl.environment in ('Production', 'Sandbox')       -- never Xcode / LocalTesting history
    order by pl.purchased_at desc, pl.transaction_id
  loop
    exit when remaining <= 0;
    k := private.iap_event_key('iap_coins', rec.environment, rec.transaction_id);
    continue when exists (select 1 from private.economy_events ev where ev.event_key = k and ev.source = 'iap_coins');
    amt := least(remaining, rec.coins::bigint);
    perform private.apply_economy_delta(p_user, k, 'iap_coins', amt, p_config_version,
      jsonb_build_object('transaction_id', rec.transaction_id, 'product_id', rec.product_id,
                         'environment', rec.environment, 'from', 'pending_iap_coins', 'pack_coins', rec.coins,
                         'tag', p_tag));
    remaining := remaining - amt;
  end loop;
  if remaining > 0 then
    perform private.apply_economy_delta(p_user, gen_random_uuid(), 'iap_coins', remaining, p_config_version,
      jsonb_build_object('from', 'pending_iap_coins', 'unattributed', true, 'tag', p_tag));
  end if;
  update private.economy set pending_iap_coins = 0, updated_at = now() where user_id = p_user;
  return e.pending_iap_coins;
end $$;
revoke all on function private.convert_pending_iap_coins(uuid, text, text) from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- H. save_profile / sanitize / legacy claims
-- ---------------------------------------------------------------------------
create or replace function private.save_profile(p jsonb)
returns void
language plpgsql security definer set search_path = '' as $$
declare uid uuid := private.require_uid(); rt private.economy_runtime;
begin
  perform private.check_rate(uid, 'save_profile', 120, interval '1 minute');
  rt := private.economy_runtime_share();
  -- Activation freeze: nothing is applied (coins, items, loadout or any other
  -- field); the client keeps its local data and retries later.
  if rt.mode = 'activating' then perform private.fail('economy_transition'); end if;
  perform private.save_profile_for(uid, private.sanitize_economy(uid, p));
end $$;

-- legacy: 1.1 rules (sanitize_economy_legacy). authoritative / contained: the
-- 20261127110000 pinned body, with the config taken from the runtime row.
-- Protected Studio ids are removed in every mode by profile_data_ownership_guard.
create or replace function private.sanitize_economy(uid uuid, p jsonb)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  rt private.economy_runtime;
  cfg private.economy_configs;
  stored jsonb;
  stored_coins bigint;
  e private.economy;
  out jsonb;
  server_items text[];
  stored_items jsonb;
  items jsonb;
  verified_ads int;
  k text;
begin
  rt := private.economy_runtime_share();
  if rt.mode = 'legacy' then return private.sanitize_economy_legacy(uid, p); end if;
  if rt.mode = 'activating' then perform private.fail('economy_transition'); end if;
  select * into cfg from private.economy_configs where version = rt.active_config_version;
  if p is null or jsonb_typeof(p) <> 'object' then return p; end if;

  select data into stored from private.profile_data where id = uid;
  stored_coins := case when stored->>'coins' ~ '^[0-9]{1,15}$' then (stored->>'coins')::bigint end;
  if stored is not null then
    -- Existing profile without an economy row: preserve it as a legacy balance.
    insert into private.economy (user_id, confirmed_balance, legacy_opening_balance, legacy_status)
    values (uid, coalesce(stored_coins, 0), coalesce(stored_coins, 0), 'pending')
    on conflict (user_id) do nothing;
  else
    insert into private.economy (user_id) values (uid) on conflict (user_id) do nothing;
  end if;
  select * into e from private.economy where user_id = uid for update;

  if e.pending_iap_coins > 0 then
    perform private.convert_pending_iap_coins(uid, cfg.version, 'save_profile');
    select * into e from private.economy where user_id = uid;
    select data into stored from private.profile_data where id = uid;
    stored_coins := case when stored->>'coins' ~ '^[0-9]{1,15}$' then (stored->>'coins')::bigint end;
  end if;

  -- no_ads / premium skins / season (legacy rules), without its coin budget.
  out := private.sanitize_economy_legacy(uid, p - 'coins');
  if out is null or jsonb_typeof(out) <> 'object' then return out; end if;

  out := out || jsonb_build_object('coins',
    case when e.legacy_status = 'accepted' or stored_coins is null then e.confirmed_balance else stored_coins end);

  server_items := private.server_owned_items(cfg);
  stored_items := case when jsonb_typeof(stored->'owned_items') = 'array' then stored->'owned_items' else '[]'::jsonb end;
  if jsonb_typeof(out->'owned_items') = 'array' then
    select coalesce(jsonb_agg(x), '[]'::jsonb) into items from (
      select x from jsonb_array_elements_text(out->'owned_items') t(x)
      where not (x = any(server_items)) or stored_items ? x
      union
      select x from jsonb_array_elements_text(stored_items) t(x) where x = any(server_items)
    ) s;
    out := jsonb_set(out, '{owned_items}', items);
  elsif stored ? 'owned_items' then
    out := out || jsonb_build_object('owned_items', stored_items);
  end if;

  foreach k in array array['daily_reward_last_claim', 'daily_reward_streak'] loop
    if stored ? k then out := out || jsonb_build_object(k, stored->k); else out := out - k; end if;
  end loop;

  select count(*) into verified_ads from private.economy_reward_claims
  where user_id = uid and source = 'season_progress'
    and server_day >= coalesce((select (s.starts_at at time zone 'utc')::date from private.season_at(cfg.config, now()) s), '-infinity'::date);
  out := out || jsonb_build_object('season_premium',
    verified_ads >= coalesce((cfg.config->>'season_ads_required')::int, 2147483647));
  return out;
end $$;
revoke all on function private.sanitize_economy(uuid, jsonb) from public, anon, authenticated;

create or replace function private.after_legacy_claim_economy(p_user uuid, p_firebase_uid text)
returns void
language plpgsql security definer set search_path = '' as $$
declare rt private.economy_runtime; cfg private.economy_configs; pd private.profile_data; e private.economy;
        jit boolean; claimed bigint; server_items text[]; premium_ids text[]; v_data jsonb;
        new_status text; candidate bigint; v_ledger bigint;
begin
  rt := private.economy_runtime_share();
  if rt.mode = 'legacy' then return; end if;      -- before activation: unchanged 1.1 behaviour
  select * into cfg from private.economy_configs where version = rt.active_config_version;

  jit := not exists (select 1 from private.legacy_snapshot_uids where firebase_uid = p_firebase_uid);
  insert into private.economy (user_id) values (p_user) on conflict (user_id) do nothing;
  select * into e from private.economy where user_id = p_user for update;
  select * into pd from private.profile_data where id = p_user for update;
  if not found then return; end if;

  v_data := pd.data;
  -- Claimed coins come from the legacy source itself (legacy.players, already
  -- refreshed from p_fresh by the claim), never from profile_data after the
  -- insert triggers (prepare_new_economy_profile may have replaced them).
  -- Same clamp as claim_legacy_profile.
  select case when jsonb_typeof(lp.data->'coins') = 'number'
              then least(greatest((lp.data->>'coins')::numeric, 0), 100000000)::bigint else 0 end
    into claimed
  from legacy.players lp where lp.firebase_uid = p_firebase_uid;
  claimed := coalesce(claimed, 0);
  v_data := v_data - array['daily_reward_last_claim', 'daily_reward_streak']
               || jsonb_build_object('no_ads', e.no_ads, 'season_premium', false);
  if jit then
    server_items := private.server_owned_items(cfg);
    select coalesce(array_agg(item_id), '{}') into premium_ids from private.iap_products where item_id is not null;
    if jsonb_typeof(v_data->'owned_items') = 'array' then
      v_data := jsonb_set(v_data, '{owned_items}', coalesce((
        select jsonb_agg(x) from jsonb_array_elements_text(v_data->'owned_items') t(x)
        where not (x = any(server_items)) and (not (x = any(premium_ids)) or x = any(e.premium_items))), '[]'::jsonb));
    end if;
  end if;

  -- Candidate = legacy coins + the ledger-derived balance (paid / earned coins,
  -- or the verified floor of a reconciled account), on every claim path: paid
  -- coins are counted exactly once, a client-supplied number never counts, and
  -- the post-activation reconcile classifies the sum (excess → disputed).
  v_ledger := private.ledger_balance(p_user);
  candidate := claimed + v_ledger;
  new_status := case when jit then 'review' else 'pending' end;
  update private.economy
  set legacy_status = new_status, legacy_opening_balance = candidate,
      confirmed_balance = v_ledger,
      updated_at = now()
  where user_id = p_user;
  update private.profile_data set data = jsonb_set(v_data, '{coins}', to_jsonb(candidate)), updated_at = now()
  where id = p_user;
  insert into private.legacy_economy_reviews as r
    (user_id, snapshot, legacy_candidate, confirmed_balance, status, reason_code)
  values (p_user, jsonb_build_object('claimed_at', now(), 'claimed_coins', claimed, 'jit_only', jit,
                                     'previous_status', e.legacy_status, 'previous_balance', e.confirmed_balance),
          candidate, coalesce(e.confirmed_balance, 0), new_status,
          case when jit then 'jit_only_legacy_claim' else 'legacy_claim_after_activation' end)
  on conflict (user_id) do update
    set snapshot = r.snapshot || excluded.snapshot, legacy_candidate = excluded.legacy_candidate,
        status = excluded.status, reason_code = excluded.reason_code, updated_at = now();
end $$;
revoke all on function private.after_legacy_claim_economy(uuid, text) from public, anon, authenticated, service_role;

create or replace function public.claim_legacy_profile_fresh(p_user uuid, p_firebase_uid text,
                                                             p_fresh jsonb default null, p_friend_uids text[] default '{}')
returns jsonb language plpgsql security definer set search_path = '' as $$
declare refresh text := 'skipped'; res jsonb; rt private.economy_runtime;
begin
  rt := private.economy_runtime_share();
  -- Activation freeze: a claim writes coins and items; retry after the cutover.
  if rt.mode = 'activating' then perform private.fail('economy_transition'); end if;
  -- Lock order economy -> profile_data, like every purchase (no claim/purchase
  -- deadlock). Only an existing row: creating one here would change how a brand
  -- new profile is opened.
  perform 1 from private.economy where user_id = p_user for update;
  if p_fresh is not null then
    begin
      refresh := private.legacy_refresh_player(p_firebase_uid, p_fresh, p_friend_uids);
    exception when others then
      refresh := 'error';
    end;
  end if;
  res := public.claim_legacy_profile(p_user, p_firebase_uid);
  if res->>'status' = 'claimed' then
    perform private.after_legacy_claim_economy(p_user, p_firebase_uid);
  end if;
  return res || jsonb_build_object('fresh', refresh);
end $$;
revoke execute on function public.claim_legacy_profile_fresh(uuid, text, jsonb, text[]) from public, anon, authenticated;
grant execute on function public.claim_legacy_profile_fresh(uuid, text, jsonb, text[]) to service_role;
-- The Edge Function only calls claim_legacy_profile_fresh (which applies the
-- activation freeze and the post-activation rules); the bare claim is internal.
revoke execute on function public.claim_legacy_profile(uuid, text) from service_role;

-- ---------------------------------------------------------------------------
-- I. Coin purchases: mode, cosmetic switch, account status (contract §3)
-- ---------------------------------------------------------------------------
create or replace function private.purchase_economy_item(p_user uuid, p_event_key uuid, p_item_id text)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare cfg private.economy_configs; rt private.economy_runtime; item private.economy_shop_items;
        pd private.profile_data; prior private.economy_events; e private.economy; out jsonb;
begin
  cfg := private.require_active_economy();
  select * into rt from private.economy_runtime where id;
  perform private.check_rate(p_user, 'economy_shop_purchase', 30, interval '1 minute');
  if p_event_key is null or coalesce(p_item_id, '') = '' then perform private.fail('invalid_payload'); end if;
  select * into item from private.economy_shop_items
  where item_id = p_item_id and enabled and config_version = cfg.version;
  if not found then perform private.fail('item_unavailable'); end if;
  if private.is_protected_item_id(p_item_id) and not rt.cosmetic_purchases_enabled then
    perform private.fail('cosmetic_purchases_disabled');
  end if;

  insert into private.economy (user_id) values (p_user) on conflict (user_id) do nothing;
  select * into e from private.economy where user_id = p_user for update;
  select * into pd from private.profile_data where id = p_user for update;
  if not found then perform private.fail('profile_required'); end if;

  select * into prior from private.economy_events where user_id = p_user and event_key = p_event_key;
  if found then
    if prior.source = 'shop_purchase' and prior.metadata->>'item_id' = p_item_id then
      return jsonb_build_object('status','duplicate','balance',e.confirmed_balance,
                                'coinDebt',e.coin_debt,'itemID',p_item_id);
    end if;
    perform private.fail('invalid_payload');
  end if;
  if e.legacy_status <> 'accepted' then perform private.fail('account_under_review'); end if;

  if coalesce(pd.data->'owned_items','[]'::jsonb) ? p_item_id then
    return jsonb_build_object('status','already_owned','itemID',p_item_id);
  end if;
  out := private.apply_economy_delta(p_user, p_event_key, 'shop_purchase', -item.price,
    cfg.version, jsonb_build_object('item_id', p_item_id));
  if out->>'status' is distinct from 'applied' then perform private.fail('invalid_payload'); end if;
  perform private.set_profile_item(p_user, p_item_id, true);
  return out || jsonb_build_object('itemID', p_item_id);
end $$;
revoke all on function private.purchase_economy_item(uuid, uuid, text) from public, anon, authenticated;

create or replace function private.purchase_economy_bundle(p_user uuid, p_event_key uuid, p_bundle_id text)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare cfg private.economy_configs; rt private.economy_runtime; b private.economy_bundles; pd private.profile_data;
        e private.economy; prior private.economy_events;
        owned jsonb; n_items int; total bigint; missing text[]; missing_value bigint;
        charge bigint; out jsonb; item text;
begin
  cfg := private.require_active_economy();
  select * into rt from private.economy_runtime where id;
  perform private.check_rate(p_user, 'economy_shop_purchase', 30, interval '1 minute');
  if p_event_key is null or coalesce(p_bundle_id, '') = '' then perform private.fail('invalid_payload'); end if;
  select * into b from private.economy_bundles
  where bundle_id = p_bundle_id and enabled and config_version = cfg.version;
  if not found then perform private.fail('item_unavailable'); end if;
  if not rt.cosmetic_purchases_enabled then perform private.fail('cosmetic_purchases_disabled'); end if;

  select count(distinct s.item_id), coalesce(sum(s.price), 0) into n_items, total
  from private.economy_shop_items s
  where s.config_version = cfg.version and s.enabled and s.item_id = any(b.item_ids);
  if n_items <> cardinality(b.item_ids) or total <= 0 then perform private.fail('item_unavailable'); end if;

  -- F2 / L1: lock order economy -> profile_data.
  insert into private.economy (user_id) values (p_user) on conflict (user_id) do nothing;
  select * into e from private.economy where user_id = p_user for update;
  select * into pd from private.profile_data where id = p_user for update;
  if not found then perform private.fail('profile_required'); end if;

  -- F3: same key + same bundle = duplicate; any other reuse refused; before already_owned.
  select * into prior from private.economy_events where user_id = p_user and event_key = p_event_key;
  if found then
    if prior.source = 'shop_purchase' and prior.metadata->>'bundle_id' = p_bundle_id then
      return jsonb_build_object('status', 'duplicate', 'balance', e.confirmed_balance,
                                'coinDebt', e.coin_debt, 'bundleID', p_bundle_id);
    end if;
    perform private.fail('invalid_payload');
  end if;
  if e.legacy_status <> 'accepted' then perform private.fail('account_under_review'); end if;

  owned := coalesce(pd.data->'owned_items', '[]'::jsonb);
  select array_agg(u.x order by u.ord), coalesce(sum(s.price), 0) into missing, missing_value
  from unnest(b.item_ids) with ordinality as u(x, ord)
  join private.economy_shop_items s on s.item_id = u.x and s.config_version = cfg.version
  where not (owned ? u.x);

  if missing is null or cardinality(missing) = 0 then
    return jsonb_build_object('status', 'already_owned', 'bundleID', p_bundle_id);
  end if;

  charge := least(missing_value,
                  greatest(1, (2 * b.price::bigint * missing_value + total) / (2 * total)));

  out := private.apply_economy_delta(p_user, p_event_key, 'shop_purchase', -charge, cfg.version,
    jsonb_build_object('bundle_id', p_bundle_id, 'item_ids', to_jsonb(missing),
                       'missing_list_value', missing_value));
  if out->>'status' is distinct from 'applied' then perform private.fail('invalid_payload'); end if;

  foreach item in array missing loop
    perform private.set_profile_item(p_user, item, true);
  end loop;
  return out || jsonb_build_object('bundleID', p_bundle_id, 'itemIDs', to_jsonb(missing), 'charged', charge);
end $$;
revoke all on function private.purchase_economy_bundle(uuid, uuid, text) from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- J. Reconciliation (one account) — shared by the activation batches and the
--    post-activation reconcile_legacy_economy(false)
-- ---------------------------------------------------------------------------
-- accepted       → opening = current legacy balance (never reduced)
-- review/rejected→ opening = verified_floor (paid Production coins already in
--                  the profile balance); the gap stays in the profile balance
--                  and in disputed_balance for a human — never deleted.
-- Pending IAP coins (paid, not yet in the profile) become ledger credits.
create or replace function private.reconcile_legacy_account(p_user uuid, p_run_id uuid)
returns private.legacy_economy_snapshots
language plpgsql security definer set search_path = '' as $$
declare
  run private.economy_reconcile_runs;
  e private.economy;
  pd private.profile_data;
  snap private.legacy_economy_snapshots;
  v_candidate bigint; v_paid bigint; v_floor bigint; v_refunds int; v_age int; v_legacy boolean; v_games bigint;
  c record; v_opening bigint;
begin
  select * into run from private.economy_reconcile_runs where run_id = p_run_id;
  if not found or run.status <> 'running' then raise exception 'reconcile run % is not running', p_run_id; end if;
  select * into e from private.economy where user_id = p_user for update;
  if not found then return null; end if;
  select * into snap from private.legacy_economy_snapshots where reconcile_run_id = p_run_id and user_id = p_user;
  if found then return snap; end if;                         -- idempotent (resume)
  select * into pd from private.profile_data where id = p_user for update;

  v_candidate := greatest(0, coalesce(case when pd.data->>'coins' ~ '^[0-9]{1,15}$' then (pd.data->>'coins')::bigint end,
                                      e.legacy_opening_balance, 0));
  select coalesce(sum(ip.coins), 0)::bigint into v_paid
  from private.purchase_ledger pl join private.iap_products ip on ip.product_id = pl.product_id
  where pl.user_id = p_user and ip.kind = 'coins' and pl.revoked_at is null
    and pl.fulfillment_status = 'fulfilled' and pl.environment = 'Production';
  select count(*)::int into v_refunds
  from private.purchase_ledger pl join private.iap_products ip on ip.product_id = pl.product_id
  where pl.user_id = p_user and ip.kind = 'coins' and pl.revoked_at is not null;
  select greatest(0, floor(extract(epoch from now() - least(u.created_at, coalesce(pr.created_at, u.created_at))) / 86400))::int
    into v_age
  from auth.users u left join public.profiles pr on pr.id = u.id where u.id = p_user;
  v_legacy := exists (select 1 from private.legacy_claims lc where lc.user_id = p_user);
  v_games := case when jsonb_typeof(pd.data->'stats'->'totalGames') = 'number'
                  then least(greatest((pd.data->'stats'->>'totalGames')::numeric, 0), 1000000)::bigint else 0 end;
  -- Paid coins still pending are not in the profile balance yet: they are
  -- credited separately below, so they are not part of the floor.
  v_floor := greatest(0, v_paid - e.pending_iap_coins);

  select * into c from private.classify_legacy_balance(v_candidate, v_floor, v_refunds, coalesce(v_age, 0),
                                                       v_legacy, v_games, run.params);
  v_opening := case when c.classification = 'accepted' then v_candidate else least(v_candidate, v_floor) end;
  -- A post-activation run never opens below the ledger-derived balance (last
  -- opening + paid / earned deltas since); the rest of the candidate is disputed.
  -- Never floored on confirmed_balance, which may hold a client-supplied number.
  if run.kind = 'post_activation' then v_opening := greatest(v_opening, private.ledger_balance(p_user)); end if;

  insert into private.legacy_economy_snapshots
    (reconcile_run_id, user_id, profile_coins, confirmed_balance_before, pending_iap_coins, owned_items,
     paid_production_coins, verified_floor, refunded_coin_purchases, account_age_days, games, legacy_account,
     allowance, classification, reason_code, opening_balance, disputed_balance, params)
  values (p_run_id, p_user, v_candidate, e.confirmed_balance, e.pending_iap_coins,
          case when jsonb_typeof(pd.data->'owned_items') = 'array' then pd.data->'owned_items' else '[]'::jsonb end,
          v_paid, v_floor, v_refunds, coalesce(v_age, 0), v_games, v_legacy,
          c.allowance, c.classification, c.reason_code, v_opening, greatest(0, v_candidate - v_opening), run.params)
  returning * into snap;

  update private.economy
  set confirmed_balance = v_opening, legacy_opening_balance = v_candidate,
      legacy_status = c.classification, config_version = run.config_version, updated_at = now()
  where user_id = p_user;
  if c.classification = 'accepted' and pd.id is not null then
    update private.profile_data set data = jsonb_set(data, '{coins}', to_jsonb(v_opening)) where id = p_user;
  end if;
  insert into private.economy_events (user_id, kind, detail, event_key, source, amount, config_version, metadata)
  values (p_user, 'legacy_reconciled',
          jsonb_build_object('from', e.confirmed_balance, 'to', v_opening, 'classification', c.classification),
          private.deterministic_uuid('legacy_reconcile:' || p_run_id::text || ':' || p_user::text), 'legacy_opening',
          v_opening - e.confirmed_balance, run.config_version,
          jsonb_build_object('reason', c.reason_code, 'reconcile_run_id', p_run_id, 'snapshot_id', snap.id));
  insert into private.legacy_economy_reviews as lr
    (user_id, snapshot, verified_floor, legacy_candidate, confirmed_balance, disputed_balance,
     plausibility_score, status, reason_code, reviewed_by, reviewed_at)
  values (p_user, jsonb_build_object('reconciled_at', now(), 'reconcile_run_id', p_run_id, 'snapshot_id', snap.id,
                                     'profile_coins', v_candidate, 'paid_coins', v_paid,
                                     'account_age_days', v_age, 'games', v_games, 'legacy', v_legacy),
          v_floor, v_candidate, v_opening, greatest(0, v_candidate - v_opening),
          round(v_candidate::numeric / greatest(c.allowance, 1), 4), c.classification, c.reason_code,
          'reconcile_legacy_account', now())
  on conflict on constraint legacy_economy_reviews_pkey do update
    set snapshot = lr.snapshot || excluded.snapshot, verified_floor = excluded.verified_floor,
        legacy_candidate = excluded.legacy_candidate, confirmed_balance = excluded.confirmed_balance,
        disputed_balance = excluded.disputed_balance, plausibility_score = excluded.plausibility_score,
        status = excluded.status, reason_code = excluded.reason_code,
        reviewed_by = excluded.reviewed_by, reviewed_at = excluded.reviewed_at, updated_at = now();
  perform private.convert_pending_iap_coins(p_user, run.config_version, 'reconcile:' || p_run_id::text);
  return snap;
end $$;
revoke all on function private.reconcile_legacy_account(uuid, uuid) from public, anon, authenticated, service_role;

-- One idempotent batch of the running activation. Resume = call it again; it
-- returns no row once every account has a snapshot in this run.
create or replace function private.economy_reconcile_batch(p_run_id uuid, p_limit int default 500)
returns setof private.legacy_economy_snapshots
language plpgsql security definer set search_path = '' as $$
declare rt private.economy_runtime; rec record; snap private.legacy_economy_snapshots; n int := 0;
begin
  rt := private.economy_runtime_share();
  if rt.mode <> 'activating' or rt.reconcile_run_id is distinct from p_run_id then
    raise exception 'economy: no activation in progress for run %', p_run_id;
  end if;
  for rec in
    select e.user_id from private.economy e
    where not exists (select 1 from private.legacy_economy_snapshots s
                      where s.reconcile_run_id = p_run_id and s.user_id = e.user_id)
    order by e.user_id
    limit greatest(1, least(coalesce(p_limit, 500), 10000))
    for update of e skip locked
  loop
    snap := private.reconcile_legacy_account(rec.user_id, p_run_id);
    n := n + 1;
    return next snap;
  end loop;
  if n > 0 then
    insert into private.support_actions (operator, action, user_id, ticket, reason, details)
    values (left(session_user::text, 64), 'economy_reconcile', null, p_run_id::text,
            'activation reconcile batch of ' || n || ' accounts',
            jsonb_build_object('reconcile_run_id', p_run_id, 'accounts', n));
  end if;
end $$;
revoke all on function private.economy_reconcile_batch(uuid, int) from public, anon, authenticated, service_role;

create or replace function private.economy_resume_activation(p_limit int default 500)
returns setof private.legacy_economy_snapshots
language plpgsql security definer set search_path = '' as $$
declare rt private.economy_runtime;
begin
  rt := private.economy_runtime_share();
  if rt.mode <> 'activating' then raise exception 'economy: no activation in progress (mode %)', rt.mode; end if;
  return query select * from private.economy_reconcile_batch(rt.reconcile_run_id, p_limit);
end $$;
revoke all on function private.economy_resume_activation(int) from public, anon, authenticated, service_role;

create or replace function private.economy_activation_progress()
returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'mode', r.mode, 'state_version', r.state_version, 'config_version', r.active_config_version,
    'reconcile_run_id', r.reconcile_run_id,
    'accounts', (select count(*) from private.economy),
    'snapshotted', (select count(*) from private.legacy_economy_snapshots s where s.reconcile_run_id = r.reconcile_run_id),
    'unclassified', (select count(*) from private.economy e
                     where e.legacy_status = 'pending'
                        or (r.mode = 'activating' and not exists (
                              select 1 from private.legacy_economy_snapshots s
                              where s.reconcile_run_id = r.reconcile_run_id and s.user_id = e.user_id))),
    'by_class', coalesce((select jsonb_object_agg(classification, n) from (
        select classification, count(*) as n from private.legacy_economy_snapshots s
        where s.reconcile_run_id = r.reconcile_run_id group by classification) x), '{}'::jsonb),
    'pending_iap_coins', (select coalesce(sum(pending_iap_coins), 0) from private.economy),
    'held_purchases', (select count(*) from private.purchase_ledger
                       where fulfillment_status = 'received_pending_fulfillment' and revoked_at is null))
  from private.economy_runtime r where r.id
$$;
revoke all on function private.economy_activation_progress() from public, anon, authenticated, service_role;

-- Dry run (default): classification preview, no write, any mode.
-- p_dry_run = false: post-activation only (authoritative / contained), for
-- accounts that became `pending` after the cutover (legacy claims). During an
-- activation use economy_reconcile_batch; in legacy mode it is refused.
-- Owner-only (no service_role): the write path requires operator, ticket and
-- reason and is audited in private.support_actions.
drop function private.reconcile_legacy_economy(boolean, bigint, bigint, bigint, numeric);
create or replace function private.reconcile_legacy_economy(
  p_dry_run boolean default true,
  p_base_allowance bigint default 2000,
  p_daily_allowance bigint default 2500,
  p_per_game_allowance bigint default 120,
  p_review_factor numeric default 3,
  p_operator text default null,
  p_ticket text default null,
  p_reason text default null)
returns table (
  user_id uuid, classification text, reason_code text, legacy_candidate bigint,
  verified_floor bigint, allowance bigint, account_age_days int, refunded_coin_purchases int,
  legacy_account boolean, applied boolean)
language plpgsql security definer set search_path = '' as $$
#variable_conflict use_column
declare
  rt private.economy_runtime;
  params jsonb;
  v_run uuid;
  rec record;
  c record;
  snap private.legacy_economy_snapshots;
begin
  params := private.legacy_reconcile_params(jsonb_build_object(
    'base_allowance', p_base_allowance, 'daily_allowance', p_daily_allowance,
    'per_game_allowance', p_per_game_allowance, 'review_factor', p_review_factor));
  if p_dry_run then
    for rec in
      select e.user_id as uid,
             greatest(0, coalesce(case when pd.data->>'coins' ~ '^[0-9]{1,15}$' then (pd.data->>'coins')::bigint end,
                                  e.legacy_opening_balance, 0)) as candidate,
             greatest(0, coalesce((select sum(ip.coins) from private.purchase_ledger pl
                       join private.iap_products ip on ip.product_id = pl.product_id
                       where pl.user_id = e.user_id and ip.kind = 'coins' and pl.revoked_at is null
                         and pl.fulfillment_status = 'fulfilled' and pl.environment = 'Production'), 0)
                         - e.pending_iap_coins)::bigint as paid,
             (select count(*) from private.purchase_ledger pl
              join private.iap_products ip on ip.product_id = pl.product_id
              where pl.user_id = e.user_id and ip.kind = 'coins' and pl.revoked_at is not null)::int as refunds,
             greatest(0, floor(extract(epoch from now() - least(u.created_at, coalesce(pr.created_at, u.created_at))) / 86400))::int as age_days,
             exists (select 1 from private.legacy_claims lc where lc.user_id = e.user_id) as is_legacy,
             case when jsonb_typeof(pd.data->'stats'->'totalGames') = 'number'
                  then least(greatest((pd.data->'stats'->>'totalGames')::numeric, 0), 1000000)::bigint else 0 end as games
      from private.economy e
      join auth.users u on u.id = e.user_id
      left join public.profiles pr on pr.id = e.user_id
      left join private.profile_data pd on pd.id = e.user_id
      where e.legacy_status = 'pending'
      order by e.user_id
    loop
      select * into c from private.classify_legacy_balance(rec.candidate, rec.paid, rec.refunds, rec.age_days,
                                                           rec.is_legacy, rec.games, params);
      user_id := rec.uid; classification := c.classification; reason_code := c.reason_code;
      legacy_candidate := rec.candidate; verified_floor := rec.paid; allowance := c.allowance;
      account_age_days := rec.age_days; refunded_coin_purchases := rec.refunds;
      legacy_account := rec.is_legacy; applied := false;
      return next;
    end loop;
    return;
  end if;

  perform private.support_require(p_operator, p_ticket, p_reason);
  rt := private.economy_runtime_share();
  if rt.mode not in ('authoritative', 'contained') then
    raise exception 'economy: reconcile_legacy_economy(false) runs after the cutover only (mode %); use economy_reconcile_batch during an activation', rt.mode;
  end if;
  v_run := gen_random_uuid();
  insert into private.economy_reconcile_runs (run_id, kind, config_version, params, status, started_by)
  values (v_run, 'post_activation', rt.active_config_version, params, 'running', left(session_user::text, 64));
  for rec in
    select e.user_id as uid from private.economy e where e.legacy_status = 'pending'
    order by e.user_id for update of e
  loop
    snap := private.reconcile_legacy_account(rec.uid, v_run);
    user_id := snap.user_id; classification := snap.classification; reason_code := snap.reason_code;
    legacy_candidate := snap.profile_coins; verified_floor := snap.verified_floor; allowance := snap.allowance;
    account_age_days := snap.account_age_days; refunded_coin_purchases := snap.refunded_coin_purchases;
    legacy_account := snap.legacy_account; applied := true;
    return next;
  end loop;
  update private.economy_reconcile_runs set status = 'completed', finished_at = now() where economy_reconcile_runs.run_id = v_run;
  insert into private.support_actions (operator, action, user_id, ticket, reason, details)
  values (left(p_operator, 64), 'economy_reconcile', null, p_ticket, p_reason,
          jsonb_build_object('reconcile_run_id', v_run, 'kind', 'post_activation', 'params', params));
end $$;
revoke all on function private.reconcile_legacy_economy(boolean, bigint, bigint, bigint, numeric, text, text, text)
  from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- K. Transitions and commercial controls (owner only, audited)
-- ---------------------------------------------------------------------------
create or replace function private.economy_set_active_config(p_version text)
returns void language plpgsql security definer set search_path = '' as $$
begin
  -- Caller holds the runtime row FOR UPDATE and has set the writer flag.
  update private.economy_configs set active = false where active and version is distinct from p_version;
  if p_version is not null then
    update private.economy_configs set active = true where version = p_version and not active;
  end if;
end $$;
revoke all on function private.economy_set_active_config(text) from public, anon, authenticated, service_role;

create or replace function private.economy_transition(
  p_target text, p_expected_state_version bigint, p_reason text,
  p_config_version text default null, p_params jsonb default null,
  p_operator text default null, p_ticket text default null)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  rt private.economy_runtime;
  nxt private.economy_runtime;
  cfg private.economy_configs;
  v_operator text := left(coalesce(nullif(trim(p_operator), ''), session_user::text), 64);
  v_ticket text;
  v_run uuid;
  v_unclassified bigint;
  rec record;
  v_converted bigint := 0;
  v_details jsonb := '{}'::jsonb;
begin
  select * into rt from private.economy_runtime where id for update;
  if not found then raise exception 'economy_runtime row missing'; end if;
  if p_expected_state_version is distinct from rt.state_version then
    raise exception 'economy: stale state_version (expected %, current %)', p_expected_state_version, rt.state_version;
  end if;
  v_ticket := coalesce(nullif(trim(p_ticket), ''), 'economy-sv' || (rt.state_version + 1)::text);
  perform private.support_require(v_operator, v_ticket, p_reason);
  nxt := rt;
  nxt.state_version := rt.state_version + 1;
  nxt.updated_by := v_operator;
  nxt.note := p_reason;

  if rt.mode = 'legacy' and p_target = 'activating' then
    select * into cfg from private.economy_configs where version = p_config_version;
    if not found or cfg.approved_at is null or cfg.approved_by is null then
      raise exception 'economy: activating needs an approved config (got %)', coalesce(p_config_version, 'null');
    end if;
    v_run := gen_random_uuid();
    insert into private.economy_reconcile_runs (run_id, kind, config_version, params, status, started_by)
    values (v_run, 'activation', cfg.version, private.legacy_reconcile_params(p_params), 'running', v_operator);
    -- Every profile is reconciled, including one that never got an economy row.
    insert into private.economy (user_id, confirmed_balance, legacy_opening_balance, legacy_status)
    select pd.id, coalesce(case when pd.data->>'coins' ~ '^[0-9]{1,15}$' then (pd.data->>'coins')::bigint end, 0),
           coalesce(case when pd.data->>'coins' ~ '^[0-9]{1,15}$' then (pd.data->>'coins')::bigint end, 0), 'pending'
    from private.profile_data pd
    where not exists (select 1 from private.economy e where e.user_id = pd.id)
    on conflict (user_id) do nothing;
    nxt.mode := 'activating'; nxt.active_config_version := cfg.version; nxt.reconcile_run_id := v_run;
    nxt.cosmetic_purchases_enabled := false;
    v_details := jsonb_build_object('reconcile_run_id', v_run,
                                    'params', private.legacy_reconcile_params(p_params));

  elsif rt.mode = 'activating' and p_target = 'authoritative' then
    -- Cutover: atomic, refused while any account is unclassified.
    select count(*) into v_unclassified from private.economy e
    where e.legacy_status = 'pending'
       or not exists (select 1 from private.legacy_economy_snapshots s
                      where s.reconcile_run_id = rt.reconcile_run_id and s.user_id = e.user_id);
    if v_unclassified > 0 then
      raise exception 'economy: cutover refused, % account(s) unclassified; run economy_reconcile_batch', v_unclassified;
    end if;
    -- Paid coins that arrived during the activation for not yet reconciled accounts.
    for rec in select e.user_id from private.economy e where e.pending_iap_coins > 0 order by e.user_id loop
      v_converted := v_converted + private.convert_pending_iap_coins(rec.user_id, rt.active_config_version,
                                                                   'cutover:' || rt.reconcile_run_id::text);
    end loop;
    update private.economy_reconcile_runs set status = 'completed', finished_at = now()
    where run_id = rt.reconcile_run_id;
    nxt.mode := 'authoritative'; nxt.activated_at := now(); nxt.reconcile_run_id := null;
    v_details := jsonb_build_object('reconcile_run_id', rt.reconcile_run_id, 'pending_converted', v_converted);

  elsif rt.mode = 'activating' and p_target = 'legacy' then
    -- Abort (only possible before cutover). Snapshots, ledger rows and reviews
    -- are kept; classified accounts go back to `pending` for the next attempt.
    update private.economy e set legacy_status = 'pending', updated_at = now()
    where exists (select 1 from private.legacy_economy_snapshots s
                  where s.reconcile_run_id = rt.reconcile_run_id and s.user_id = e.user_id);
    update private.legacy_economy_reviews r set status = 'pending', reason_code = 'activation_aborted', updated_at = now()
    where exists (select 1 from private.legacy_economy_snapshots s
                  where s.reconcile_run_id = rt.reconcile_run_id and s.user_id = r.user_id);
    update private.economy_reconcile_runs set status = 'aborted', finished_at = now()
    where run_id = rt.reconcile_run_id;
    v_details := jsonb_build_object('reconcile_run_id', rt.reconcile_run_id);
    nxt.mode := 'legacy'; nxt.active_config_version := null; nxt.reconcile_run_id := null;
    nxt.cosmetic_purchases_enabled := false;

  elsif rt.mode = 'authoritative' and p_target = 'contained' then
    if p_config_version is not null and p_config_version is distinct from rt.active_config_version then
      raise exception 'economy: containment keeps the active config';
    end if;
    nxt.mode := 'contained';

  elsif rt.mode = 'contained' and p_target = 'authoritative' then
    if p_config_version is not null and p_config_version is distinct from rt.active_config_version then
      select * into cfg from private.economy_configs where version = p_config_version;
      if not found or cfg.approved_at is null or cfg.approved_by is null then
        raise exception 'economy: resuming on another config needs an approved config (got %)', p_config_version;
      end if;
      nxt.active_config_version := cfg.version;
      if not coalesce((cfg.config->>'cosmetic_studio')::boolean, false) then nxt.cosmetic_purchases_enabled := false; end if;
      v_details := jsonb_build_object('previous_config', rt.active_config_version);
    end if;
    nxt.mode := 'authoritative';

  else
    raise exception 'economy: illegal transition % -> %', rt.mode, coalesce(p_target, 'null');
  end if;

  perform set_config('perfecttap.economy_runtime_writer', 'on', true);
  update private.economy_runtime
  set mode = nxt.mode, active_config_version = nxt.active_config_version, activated_at = nxt.activated_at,
      cosmetic_purchases_enabled = nxt.cosmetic_purchases_enabled, reconcile_run_id = nxt.reconcile_run_id,
      state_version = nxt.state_version, updated_by = nxt.updated_by, note = nxt.note
  where id;
  perform private.economy_set_active_config(case when nxt.mode in ('authoritative', 'contained')
                                                 then nxt.active_config_version end);
  perform set_config('perfecttap.economy_runtime_writer', '', true);

  insert into private.support_actions (operator, action, user_id, ticket, reason, details)
  values (v_operator, 'economy_transition', null, v_ticket, p_reason,
          v_details || jsonb_build_object('from', rt.mode, 'to', nxt.mode, 'state_version', nxt.state_version,
                                          'config_version', nxt.active_config_version));
  return jsonb_build_object('mode', nxt.mode, 'state_version', nxt.state_version,
                            'config_version', nxt.active_config_version) || v_details;
end $$;
revoke all on function private.economy_transition(text, bigint, text, text, jsonb, text, text)
  from public, anon, authenticated, service_role;

create or replace function private.economy_abort_activation(
  p_expected_state_version bigint, p_reason text, p_operator text default null, p_ticket text default null)
returns jsonb language sql security definer set search_path = '' as $$
  select private.economy_transition('legacy', p_expected_state_version, p_reason, null, null, p_operator, p_ticket)
$$;
revoke all on function private.economy_abort_activation(bigint, text, text, text)
  from public, anon, authenticated, service_role;

-- Controls: cosmetic_purchases_enabled, fulfillment_hold (C2),
-- min_supported_build, min_supported_version_label, sales_enabled_sandbox,
-- sales_enabled_production. Opening a switch needs the authoritative economy;
-- closing is always allowed.
create or replace function private.set_economy_control(
  p_control text, p_value jsonb, p_expected_state_version bigint, p_reason text,
  p_operator text default null, p_ticket text default null)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  rt private.economy_runtime;
  nxt private.economy_runtime;
  v_operator text := left(coalesce(nullif(trim(p_operator), ''), session_user::text), 64);
  v_ticket text;
  v_bool boolean;
  v_lifted boolean := false;
  v_env text;
begin
  select * into rt from private.economy_runtime where id for update;
  if p_expected_state_version is distinct from rt.state_version then
    raise exception 'economy: stale state_version (expected %, current %)', p_expected_state_version, rt.state_version;
  end if;
  v_ticket := coalesce(nullif(trim(p_ticket), ''), 'economy-sv' || (rt.state_version + 1)::text);
  perform private.support_require(v_operator, v_ticket, p_reason);
  nxt := rt;

  if p_control in ('cosmetic_purchases_enabled', 'fulfillment_hold', 'sales_enabled_sandbox', 'sales_enabled_production') then
    if p_value is null or jsonb_typeof(p_value) <> 'boolean' then
      raise exception 'economy: % expects true or false', p_control;
    end if;
    v_bool := (p_value #>> '{}')::boolean;
  end if;

  case p_control
  when 'cosmetic_purchases_enabled' then
    if v_bool and (rt.mode <> 'authoritative' or not coalesce((select (c.config->>'cosmetic_studio')::boolean
                     from private.economy_configs c where c.version = rt.active_config_version), false)) then
      raise exception 'economy: cosmetic purchases open only in authoritative mode on a cosmetic config';
    end if;
    nxt.cosmetic_purchases_enabled := v_bool;
  when 'fulfillment_hold' then
    v_lifted := rt.fulfillment_hold and not v_bool;
    nxt.fulfillment_hold := v_bool;
  when 'min_supported_build' then
    if p_value is not null and jsonb_typeof(p_value) <> 'null' and (jsonb_typeof(p_value) <> 'number'
       or (p_value #>> '{}')::numeric <> trunc((p_value #>> '{}')::numeric) or (p_value #>> '{}')::numeric < 1
       or (p_value #>> '{}')::numeric > 2147483647) then
      raise exception 'economy: min_supported_build expects a positive integer or null';
    end if;
    nxt.min_supported_build := case when jsonb_typeof(p_value) = 'number' then (p_value #>> '{}')::int end;
  when 'min_supported_version_label' then
    if p_value is not null and jsonb_typeof(p_value) not in ('string', 'null') then
      raise exception 'economy: min_supported_version_label expects a string or null';
    end if;
    nxt.min_supported_version_label := case when jsonb_typeof(p_value) = 'string' then p_value #>> '{}' end;
  when 'sales_enabled_sandbox', 'sales_enabled_production' then
    v_env := case when p_control = 'sales_enabled_sandbox' then 'Sandbox' else 'Production' end;
    if v_bool and rt.mode <> 'authoritative' then
      raise exception 'economy: sales open only in authoritative mode (mode %)', rt.mode;
    end if;
    update private.iap_sales_control set sales_enabled = v_bool, updated_by = v_operator, note = p_reason
    where environment = v_env;
  else
    raise exception 'economy: unknown control %', coalesce(p_control, 'null');
  end case;

  perform set_config('perfecttap.economy_runtime_writer', 'on', true);
  update private.economy_runtime
  set cosmetic_purchases_enabled = nxt.cosmetic_purchases_enabled, fulfillment_hold = nxt.fulfillment_hold,
      min_supported_build = nxt.min_supported_build, min_supported_version_label = nxt.min_supported_version_label,
      state_version = rt.state_version + 1, updated_by = v_operator, note = p_reason
  where id;
  perform set_config('perfecttap.economy_runtime_writer', '', true);

  insert into private.support_actions (operator, action, user_id, ticket, reason, details)
  values (v_operator, 'economy_control', null, v_ticket, p_reason,
          jsonb_build_object('control', p_control, 'value', p_value, 'state_version', rt.state_version + 1,
                             'hold_lifted', v_lifted));
  return jsonb_build_object('control', p_control, 'value', p_value, 'state_version', rt.state_version + 1,
                            'hold_lifted', v_lifted,
                            'held_purchases', (select count(*) from private.purchase_ledger
                                               where fulfillment_status = 'received_pending_fulfillment'
                                                 and revoked_at is null and user_id is not null));
end $$;
revoke all on function private.set_economy_control(text, jsonb, bigint, text, text, text)
  from public, anon, authenticated, service_role;

-- C2 lifted: credits held, non-refunded purchases in idempotent batches. Each
-- row runs in its own subtransaction: one failing row is reported and skipped,
-- it never rolls back the lift or the other credits. Re-run until held = 0
-- (client retries also fulfil a held row once the hold is off).
create or replace function private.fulfill_held_purchases(
  p_limit int default 500, p_operator text default null, p_ticket text default null)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare rt private.economy_runtime; rec record; v_ok int := 0; v_failed jsonb := '[]'::jsonb; v_left bigint;
        v_operator text := left(coalesce(nullif(trim(p_operator), ''), session_user::text), 64);
begin
  rt := private.economy_runtime_share();
  if rt.fulfillment_hold then raise exception 'economy: lift the fulfilment hold first'; end if;
  for rec in select environment, transaction_id from private.purchase_ledger
             where fulfillment_status = 'received_pending_fulfillment' and revoked_at is null and user_id is not null
             order by created_at, environment, transaction_id
             limit greatest(1, least(coalesce(p_limit, 500), 10000)) loop
    begin
      if private.fulfill_purchase(rec.environment, rec.transaction_id) = 'granted' then v_ok := v_ok + 1; end if;
    exception when others then
      v_failed := v_failed || jsonb_build_object('environment', rec.environment,
                                                 'transaction_id', rec.transaction_id, 'error', sqlerrm);
    end;
  end loop;
  select count(*) into v_left from private.purchase_ledger
  where fulfillment_status = 'received_pending_fulfillment' and revoked_at is null and user_id is not null;
  if v_ok > 0 or jsonb_array_length(v_failed) > 0 then
    insert into private.support_actions (operator, action, user_id, ticket, reason, details)
    values (v_operator, 'economy_control', null,
            coalesce(nullif(trim(p_ticket), ''), 'fulfill-held-sv' || rt.state_version::text),
            'credit purchases held by the fulfilment hold',
            jsonb_build_object('control', 'fulfill_held_purchases', 'fulfilled', v_ok, 'failed', v_failed,
                               'remaining', v_left));
  end if;
  return jsonb_build_object('fulfilled', v_ok, 'failed', v_failed, 'remaining', v_left);
end $$;
revoke all on function private.fulfill_held_purchases(int, text, text) from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- L. Client policy (contract §1). Exact keys; any deviation closes purchases.
-- ---------------------------------------------------------------------------
create or replace function private.get_client_policy()
returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := private.require_uid(); rt private.economy_runtime; st text;
begin
  select * into rt from private.economy_runtime where id;
  select e.legacy_status into st from private.economy e where e.user_id = uid;
  return jsonb_build_object(
    'schemaVersion', 1,
    'economyMode', coalesce(rt.mode, 'legacy'),
    'cosmeticPurchasesEnabled', coalesce(rt.cosmetic_purchases_enabled, false),
    'fulfillmentHold', coalesce(rt.fulfillment_hold, false),
    'minSupportedBuild', rt.min_supported_build,
    'minSupportedVersionLabel', rt.min_supported_version_label,
    'accountStatus', case st when 'accepted' then 'accepted' when 'review' then 'review'
                             when 'rejected' then 'rejected' else 'unreconciled' end,
    'serverTime', to_char(now() at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'));
end $$;
revoke all on function private.get_client_policy() from public, anon, service_role;

create or replace function public.get_client_policy()
returns jsonb
language sql stable security invoker set search_path = '' as $$
  select private.get_client_policy()
$$;
revoke all on function public.get_client_policy() from public, anon, service_role;
grant execute on function private.get_client_policy(), public.get_client_policy() to authenticated;

-- ---------------------------------------------------------------------------
-- L2. Support writes refused during an activation (balances are being
--     snapshotted; resolve review cases after the cutover).
-- ---------------------------------------------------------------------------
create or replace function private.support_adjust_balance(
  p_user uuid, p_delta bigint, p_operator text, p_ticket text, p_reason text)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_key uuid; out jsonb; prior private.support_actions;
begin
  perform private.support_require(p_operator, p_ticket, p_reason);
  if (private.economy_runtime_share()).mode = 'activating' then
    raise exception 'support: refused while the economy is activating (finish the cutover or abort first)';
  end if;
  if p_user is null or not exists (select 1 from auth.users where id = p_user) then
    raise exception 'support: unknown user';
  end if;
  if p_delta is null or p_delta = 0 or abs(p_delta) > 50000 then
    raise exception 'support: delta must be non-zero and within +/-50000';
  end if;
  select * into prior from private.support_actions
  where action = 'adjust_balance' and ticket = p_ticket and user_id = p_user;
  if found then
    if (prior.details->>'delta')::bigint <> p_delta then
      raise exception 'support: ticket % already used for a different adjustment', p_ticket;
    end if;
    return jsonb_build_object('status', 'duplicate', 'support_action_id', prior.id);
  end if;

  v_key := private.deterministic_uuid('support_adjust:' || p_ticket || ':' || p_user::text);
  out := private.apply_economy_delta(p_user, v_key, 'support_adjustment', p_delta,
           (select config_version from private.economy where user_id = p_user),
           jsonb_build_object('ticket', p_ticket, 'operator', p_operator));
  insert into private.support_actions (operator, action, user_id, ticket, reason, event_key, details)
  values (p_operator, 'adjust_balance', p_user, p_ticket, p_reason, v_key,
          jsonb_build_object('delta', p_delta, 'result', out));
  return out;
end $$;
revoke all on function private.support_adjust_balance(uuid, bigint, text, text, text) from public, anon, authenticated, service_role;

create or replace function private.support_set_legacy_opening(
  p_user uuid, p_balance bigint, p_operator text, p_ticket text, p_reason text)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare e private.economy; lr private.legacy_economy_reviews; v_ceiling bigint; v_key uuid;
begin
  perform private.support_require(p_operator, p_ticket, p_reason);
  if (private.economy_runtime_share()).mode = 'activating' then
    raise exception 'support: refused while the economy is activating (finish the cutover or abort first)';
  end if;
  select * into e from private.economy where user_id = p_user for update;
  if not found then raise exception 'support: no economy row for user'; end if;
  if e.legacy_status = 'accepted' then
    raise exception 'support: legacy already accepted; use support_adjust_balance';
  end if;
  select * into lr from private.legacy_economy_reviews where user_id = p_user;
  v_ceiling := greatest(coalesce(lr.legacy_candidate, 0), coalesce(e.confirmed_balance, 0),
                        coalesce(e.legacy_opening_balance, 0));
  if p_balance is null or p_balance < 0 or p_balance > v_ceiling then
    raise exception 'support: balance must be between 0 and % (legacy ceiling)', v_ceiling;
  end if;

  v_key := private.deterministic_uuid('support_legacy:' || p_ticket || ':' || p_user::text);
  update private.economy
  set confirmed_balance = p_balance, legacy_status = 'accepted', updated_at = now()
  where user_id = p_user;
  update private.profile_data set data = jsonb_set(data, '{coins}', to_jsonb(p_balance)), updated_at = now()
  where id = p_user;
  insert into private.legacy_economy_reviews as r
    (user_id, confirmed_balance, disputed_balance, status, reason_code, reviewed_by, reviewed_at)
  values (p_user, p_balance, 0, 'accepted', 'support_resolved', p_operator, now())
  on conflict (user_id) do update
    set confirmed_balance = excluded.confirmed_balance, disputed_balance = 0, status = 'accepted',
        reason_code = 'support_resolved', reviewed_by = excluded.reviewed_by,
        reviewed_at = excluded.reviewed_at, updated_at = now();
  insert into private.economy_events (user_id, kind, detail, event_key, source, amount, metadata)
  values (p_user, 'legacy_reconciled',
          jsonb_build_object('from', e.confirmed_balance, 'to', p_balance, 'previous_status', e.legacy_status),
          v_key, 'legacy_opening', p_balance - coalesce(e.confirmed_balance, 0),
          jsonb_build_object('ticket', p_ticket, 'operator', p_operator));
  insert into private.support_actions (operator, action, user_id, ticket, reason, event_key, details)
  values (p_operator, 'set_legacy_opening', p_user, p_ticket, p_reason, v_key,
          jsonb_build_object('from', e.confirmed_balance, 'to', p_balance,
                             'previous_status', e.legacy_status, 'ceiling', v_ceiling));
  return jsonb_build_object('status', 'applied', 'balance', p_balance, 'legacy_status', 'accepted');
end $$;
revoke all on function private.support_set_legacy_opening(uuid, bigint, text, text, text) from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- L3. TRUNCATE closed; sales switches audited. The
--     `perfecttap.economy_runtime_writer` setting is an OWNER-LEVEL bypass of the
--     writer guard (a client cannot set it through PostgREST and has no table
--     grant anyway); the CHECK constraints and the constraint trigger still apply.
-- ---------------------------------------------------------------------------
revoke truncate on private.economy_runtime, private.legacy_economy_snapshots, private.economy_reconcile_runs,
  private.iap_sales_control, private.support_actions from public, anon, authenticated, service_role;

create or replace function private.refuse_truncate()
returns trigger language plpgsql set search_path = '' as $$
begin
  raise exception '% cannot be truncated', tg_table_name;
end $$;
revoke all on function private.refuse_truncate() from public, anon, authenticated, service_role;
create trigger economy_runtime_no_truncate before truncate on private.economy_runtime
  for each statement execute function private.refuse_truncate();
create trigger legacy_economy_snapshots_no_truncate before truncate on private.legacy_economy_snapshots
  for each statement execute function private.refuse_truncate();
create trigger economy_reconcile_runs_no_truncate before truncate on private.economy_reconcile_runs
  for each statement execute function private.refuse_truncate();
create trigger iap_sales_control_no_truncate before truncate on private.iap_sales_control
  for each statement execute function private.refuse_truncate();
create trigger support_actions_no_truncate before truncate on private.support_actions
  for each statement execute function private.refuse_truncate();

create or replace function private.audit_iap_sales_control()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  insert into private.economy_events (user_id, kind, detail)
  values (null, 'iap_sales_control_changed', jsonb_build_object(
    'op', tg_op, 'old', case when tg_op <> 'INSERT' then to_jsonb(old) end,
    'new', case when tg_op <> 'DELETE' then to_jsonb(new) end,
    'db_user', session_user::text, 'role', current_user::text));
  return null;
end $$;
revoke all on function private.audit_iap_sales_control() from public, anon, authenticated, service_role;
create trigger iap_sales_control_audit after insert or update or delete on private.iap_sales_control
  for each row execute function private.audit_iap_sales_control();

-- ---------------------------------------------------------------------------
-- M. Guard (unchanged invariant): nothing client-callable in `public` is
--    SECURITY DEFINER, and no runtime-control function is reachable by a client
--    or by the Edge Function key.
-- ---------------------------------------------------------------------------
do $check$
declare f text;
begin
  if exists (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.prosecdef
      and has_function_privilege('authenticated', p.oid, 'EXECUTE')
  ) then
    raise exception 'public SECURITY DEFINER function still executable by authenticated';
  end if;
  foreach f in array array[
    'private.economy_transition(text,bigint,text,text,jsonb,text,text)',
    'private.set_economy_control(text,jsonb,bigint,text,text,text)',
    'private.economy_reconcile_batch(uuid,integer)',
    'private.economy_resume_activation(integer)',
    'private.economy_abort_activation(bigint,text,text,text)',
    'private.fulfill_held_purchases(integer,text,text)',
    'private.reconcile_legacy_economy(boolean,bigint,bigint,bigint,numeric,text,text,text)'] loop
    if has_function_privilege('authenticated', f, 'EXECUTE') or has_function_privilege('anon', f, 'EXECUTE')
       or has_function_privilege('service_role', f, 'EXECUTE') then
      raise exception '% must be owner-only', f;
    end if;
  end loop;
end $check$;
