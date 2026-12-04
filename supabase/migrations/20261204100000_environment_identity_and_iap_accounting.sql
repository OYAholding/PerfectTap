-- PerfectTap 1.2.0 — canonical environment identity, per-environment economy
-- runtime and transaction-level IAP accounting.
--
-- Owner decision 2026-12-03 (supersedes approval packet §6 and
-- ECONOMY_RUNTIME_CONTRACT §5 "first Sandbox transaction flags the account"):
--   * Every account has exactly one server-assigned environment, set when the
--     auth user is created and never changed afterwards. Production is the
--     default. Sandbox identities are pre-provisioned only: an operator puts an
--     email on private.sandbox_identity_allowlist BEFORE the account exists.
--     No Production account is ever converted, not even an empty one.
--   * A missing or inconsistent assignment fails closed (environment_unassigned).
--   * The economy runtime (mode, config, holds, client policy, sales gate) is
--     independent per environment: Sandbox can run the authoritative economy
--     while Production stays legacy.
--   * A verified transaction whose signed environment differs from the account
--     environment is recorded (environment_mismatch), never credited, never
--     finished by the client, and kept for support review.
--   * A Sandbox transaction never deletes or changes Production data
--     (mark_test_account and its leaderboard deletion are removed).
--   * pending_iap_coins (an aggregate counter) is frozen. Coin purchases that
--     arrive while the account's economy is not authoritative are held per
--     transaction and credited per transaction (deterministic event key) when it
--     becomes authoritative. A historical aggregate that cannot be attributed is
--     never credited by guesswork: it goes to an audited support review queue.
--
-- Every redefined function starts from its latest definition at prod head
-- 20261129120000 (pg_get_functiondef snapshot); the only differences are the
-- ones described above. scripts/qa/function_drift_check.sh verifies that.

-- ---------------------------------------------------------------------------
-- A. Audit actions
-- ---------------------------------------------------------------------------
alter table private.support_actions drop constraint support_actions_action_check;
alter table private.support_actions add constraint support_actions_action_check check (action in (
  'adjust_balance', 'set_legacy_opening', 'economy_containment', 'purchase_containment',
  'economy_transition', 'economy_control', 'economy_reconcile',
  'sandbox_identity_allow', 'unattributed_iap_resolve', 'environment_mismatch_resolve'));

-- ---------------------------------------------------------------------------
-- B. Canonical account environment
-- ---------------------------------------------------------------------------
create table private.sandbox_identity_allowlist (
  email       text primary key check (email = lower(email) and email ~ '^[^@[:space:]]+@[^@[:space:]]+$'),
  ticket      text not null check (char_length(ticket) between 1 and 128),
  reason      text not null check (char_length(reason) between 1 and 500),
  created_by  text not null,
  created_at  timestamptz not null default now(),
  claimed_by  uuid unique references auth.users(id) on delete set null,
  claimed_at  timestamptz
);
alter table private.sandbox_identity_allowlist enable row level security;
revoke all on table private.sandbox_identity_allowlist from public, anon, authenticated, service_role;

create table private.account_environment (
  user_id        uuid primary key references auth.users(id) on delete cascade,
  environment    text not null check (environment in ('Production', 'Sandbox')),
  provisioned_by text not null,
  reason         text,
  created_at     timestamptz not null default now()
);
alter table private.account_environment enable row level security;
revoke all on table private.account_environment from public, anon, authenticated, service_role;
create index account_environment_env_idx on private.account_environment (environment);

-- Written only by the auth.users trigger (and the one-time backfill below).
create or replace function private.account_environment_writer_guard()
returns trigger language plpgsql set search_path = '' as $$
begin
  if coalesce(current_setting('perfecttap.account_environment_writer', true), '') <> 'on' then
    raise exception 'account_environment is assigned at account creation only';
  end if;
  return new;
end $$;
revoke all on function private.account_environment_writer_guard() from public, anon, authenticated, service_role;
create trigger account_environment_writer_guard
  before insert on private.account_environment
  for each row execute function private.account_environment_writer_guard();
-- Immutable: no UPDATE ever; DELETE only through the auth.users cascade.
create trigger account_environment_append_only
  before update or delete on private.account_environment
  for each row execute function private.append_only_rows();

create or replace function private.assign_account_environment()
returns trigger language plpgsql security definer set search_path = '' as $$
declare v_env text := 'Production'; v_email text := lower(nullif(trim(new.email), ''));
begin
  if v_email is not null then
    update private.sandbox_identity_allowlist
       set claimed_by = new.id, claimed_at = now()
     where email = v_email and claimed_by is null and claimed_at is null;
    if found then v_env := 'Sandbox'; end if;
  end if;
  perform set_config('perfecttap.account_environment_writer', 'on', true);
  insert into private.account_environment (user_id, environment, provisioned_by, reason)
  values (new.id, v_env, case when v_env = 'Sandbox' then 'allowlist' else 'default' end,
          case when v_env = 'Sandbox' then 'pre-provisioned sandbox identity' end);
  perform set_config('perfecttap.account_environment_writer', '', true);
  return new;
end $$;
revoke all on function private.assign_account_environment() from public, anon, authenticated, service_role;
create trigger assign_account_environment
  after insert on auth.users
  for each row execute function private.assign_account_environment();

-- Backfill. Production has no flagged accounts (audit 2026-12-03); accounts an
-- earlier build already isolated as test accounts (staging / local) stay
-- isolated, everything else is Production. Nothing is converted.
select set_config('perfecttap.account_environment_writer', 'on', true);
insert into private.account_environment (user_id, environment, provisioned_by, reason)
select u.id,
       case when coalesce(e.is_test_account, false) then 'Sandbox' else 'Production' end,
       'migration:20261204100000',
       case when coalesce(e.is_test_account, false) then 'already isolated before 1.2.0 policy' else 'backfill' end
from auth.users u left join private.economy e on e.user_id = u.id
on conflict (user_id) do nothing;
select set_config('perfecttap.account_environment_writer', '', true);

-- Fail closed: no silent default.
create or replace function private.env_of(p_user uuid)
returns text language plpgsql stable security definer set search_path = '' as $$
declare v text;
begin
  if p_user is null then perform private.fail('environment_unassigned'); end if;
  select environment into v from private.account_environment where user_id = p_user;
  if v is null then perform private.fail('environment_unassigned'); end if;
  return v;
end $$;
revoke all on function private.env_of(uuid) from public, anon, authenticated, service_role;

create or replace function private.same_env(a uuid, b uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select private.env_of(a) = private.env_of(b)
$$;
revoke all on function private.same_env(uuid, uuid) from public, anon, authenticated, service_role;

-- Kept for existing callers (leaderboard trigger, duels): now derived from the
-- canonical assignment. economy.is_test_account is no longer written.
create or replace function private.is_test_account(p_user uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select private.env_of(p_user) = 'Sandbox'
$$;
revoke all on function private.is_test_account(uuid) from public, anon, authenticated;
comment on column private.economy.is_test_account is
  'Deprecated (20261204100000): use private.env_of(user_id). Never written.';

-- The player's own environment (shown by the client; drives purchase gating).
create or replace function private.get_my_environment()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := private.require_uid();
begin
  return jsonb_build_object('schemaVersion', 1, 'environment', private.env_of(uid));
end $$;
revoke all on function private.get_my_environment() from public, anon, service_role;
create or replace function public.get_my_environment()
returns jsonb language sql stable security invoker set search_path = '' as $$
  select private.get_my_environment()
$$;
revoke all on function public.get_my_environment() from public, anon, service_role;
grant execute on function private.get_my_environment(), public.get_my_environment() to authenticated;

-- verify-purchase (service role) checks the caller's environment before it
-- honours anything, including a local restore of a non-consumable.
create or replace function public.edge_account_environment(p_user uuid)
returns text language sql stable security definer set search_path = '' as $$
  select environment from private.account_environment where user_id = p_user
$$;
revoke all on function public.edge_account_environment(uuid) from public, anon, authenticated;
grant execute on function public.edge_account_environment(uuid) to service_role;

-- ---------------------------------------------------------------------------
-- C. Economy runtime: one row per environment
-- ---------------------------------------------------------------------------
alter table private.economy_runtime
  add column environment text not null default 'Production' check (environment in ('Production', 'Sandbox'));
alter table private.economy_runtime drop constraint economy_runtime_pkey;
alter table private.economy_runtime drop constraint economy_runtime_id_check;
alter table private.economy_runtime add primary key (environment);
alter table private.economy_runtime alter column environment drop default;

select set_config('perfecttap.economy_runtime_writer', 'on', true);
insert into private.economy_runtime (environment, mode, updated_by, note)
values ('Sandbox', 'legacy', 'migration:20261204100000', 'seeded: independent Sandbox runtime');
select set_config('perfecttap.economy_runtime_writer', '', true);

alter table private.economy_reconcile_runs
  add column environment text not null default 'Production' check (environment in ('Production', 'Sandbox'));
alter table private.economy_reconcile_runs alter column environment drop default;

-- Lock order is unchanged: runtime → purchase_ledger → economy → profiles → profile_data.
create or replace function private.economy_runtime_share(p_environment text)
returns private.economy_runtime
language plpgsql volatile security definer set search_path = '' as $$
declare rt private.economy_runtime;
begin
  select * into rt from private.economy_runtime where environment = p_environment for share;
  if not found then raise exception 'economy_runtime row missing for environment %', coalesce(p_environment, 'null'); end if;
  return rt;
end $$;
revoke all on function private.economy_runtime_share(text) from public, anon, authenticated, service_role;

-- Purchase paths that may touch either environment take both rows (always in
-- the same order) before the ledger.
create or replace function private.economy_runtime_share_all()
returns void language plpgsql volatile security definer set search_path = '' as $$
begin
  perform 1 from private.economy_runtime order by environment for share;
end $$;
revoke all on function private.economy_runtime_share_all() from public, anon, authenticated, service_role;

-- The environment-less form is gone: a forgotten caller fails loudly.
create or replace function private.economy_runtime_share()
returns private.economy_runtime
language plpgsql volatile security definer set search_path = '' as $$
begin
  raise exception 'economy_runtime_share() needs an environment (20261204100000)';
end $$;
revoke all on function private.economy_runtime_share() from public, anon, authenticated, service_role;

create or replace function private.require_active_economy(p_user uuid)
returns private.economy_configs
language plpgsql volatile security definer set search_path = '' as $$
declare rt private.economy_runtime; cfg private.economy_configs;
begin
  rt := private.economy_runtime_share(private.env_of(p_user));
  if rt.mode = 'legacy' then perform private.fail('economy_disabled'); end if;
  if rt.mode = 'activating' then perform private.fail('economy_transition'); end if;
  if rt.mode = 'contained' then perform private.fail('economy_contained'); end if;
  select * into cfg from private.economy_configs where version = rt.active_config_version;
  return cfg;
end $$;
revoke all on function private.require_active_economy(uuid) from public, anon, authenticated, service_role;

create or replace function private.require_active_economy()
returns private.economy_configs
language plpgsql volatile security definer set search_path = '' as $$
begin
  return private.require_active_economy(private.require_uid());
end $$;
revoke all on function private.require_active_economy() from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- D. Ledger statuses, frozen aggregate, review queue
-- ---------------------------------------------------------------------------
alter table private.purchase_ledger drop constraint purchase_ledger_fulfillment_status_check;
alter table private.purchase_ledger add constraint purchase_ledger_fulfillment_status_check
  check (fulfillment_status in ('fulfilled', 'received_pending_fulfillment', 'environment_mismatch'));
create index purchase_ledger_mismatch_idx on private.purchase_ledger (environment, transaction_id)
  where fulfillment_status = 'environment_mismatch';

create or replace function private.pending_iap_coins_frozen()
returns trigger language plpgsql set search_path = '' as $$
begin
  if (tg_op = 'INSERT' and new.pending_iap_coins > 0)
     or (tg_op = 'UPDATE' and new.pending_iap_coins > old.pending_iap_coins) then
    raise exception 'pending_iap_coins is frozen: coin purchases are accounted per transaction';
  end if;
  return new;
end $$;
revoke all on function private.pending_iap_coins_frozen() from public, anon, authenticated, service_role;
create trigger economy_pending_iap_coins_frozen
  before insert or update of pending_iap_coins on private.economy
  for each row execute function private.pending_iap_coins_frozen();

create table private.unattributed_iap_review (
  id           bigint generated always as identity primary key,
  user_id      uuid references auth.users(id) on delete set null,
  environment  text not null check (environment in ('Production', 'Sandbox')),
  amount       bigint not null check (amount > 0),
  source       text not null check (source in ('pending_iap_coins')),
  tag          text,
  status       text not null default 'open' check (status in ('open', 'credited', 'voided')),
  captured_at  timestamptz not null default now(),
  resolved_at  timestamptz,
  resolved_by  text,
  ticket       text,
  reason       text
);
alter table private.unattributed_iap_review enable row level security;
revoke all on table private.unattributed_iap_review from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- E. Account-environment runtime in existing callers (mechanical, from head)
-- ---------------------------------------------------------------------------
-- private.save_profile(p jsonb): runtime of the account environment (mechanical change from the head definition)
CREATE OR REPLACE FUNCTION private.save_profile(p jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare uid uuid := private.require_uid(); rt private.economy_runtime;
begin
  perform private.check_rate(uid, 'save_profile', 120, interval '1 minute');
  rt := private.economy_runtime_share(private.env_of(uid));
  -- Activation freeze: nothing is applied (coins, items, loadout or any other
  -- field); the client keeps its local data and retries later.
  if rt.mode = 'activating' then perform private.fail('economy_transition'); end if;
  perform private.save_profile_for(uid, private.sanitize_economy(uid, p));
end $function$;

-- private.sanitize_economy(uid uuid, p jsonb): runtime of the account environment (mechanical change from the head definition)
CREATE OR REPLACE FUNCTION private.sanitize_economy(uid uuid, p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
  rt := private.economy_runtime_share(private.env_of(uid));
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
end $function$;

-- private.after_legacy_claim_economy(p_user uuid, p_firebase_uid text): runtime of the account environment (mechanical change from the head definition)
CREATE OR REPLACE FUNCTION private.after_legacy_claim_economy(p_user uuid, p_firebase_uid text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare rt private.economy_runtime; cfg private.economy_configs; pd private.profile_data; e private.economy;
        jit boolean; claimed bigint; server_items text[]; premium_ids text[]; v_data jsonb;
        new_status text; candidate bigint; v_ledger bigint;
begin
  rt := private.economy_runtime_share(private.env_of(p_user));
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
end $function$;

-- public.claim_legacy_profile_fresh(p_user uuid, p_firebase_uid text, p_fresh jsonb, p_friend_uids text[]): runtime of the account environment (mechanical change from the head definition)
CREATE OR REPLACE FUNCTION public.claim_legacy_profile_fresh(p_user uuid, p_firebase_uid text, p_fresh jsonb DEFAULT NULL::jsonb, p_friend_uids text[] DEFAULT '{}'::text[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare refresh text := 'skipped'; res jsonb; rt private.economy_runtime;
begin
  rt := private.economy_runtime_share(private.env_of(p_user));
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
end $function$;

-- private.economy_ledger_config(p_user uuid): runtime of the account environment (mechanical change from the head definition)
CREATE OR REPLACE FUNCTION private.economy_ledger_config(p_user uuid)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare rt private.economy_runtime;
begin
  rt := private.economy_runtime_share(private.env_of(p_user));
  if rt.mode in ('authoritative', 'contained') then return rt.active_config_version; end if;
  if rt.mode = 'activating' and exists (
       select 1 from private.legacy_economy_snapshots s
       where s.reconcile_run_id = rt.reconcile_run_id and s.user_id = p_user) then
    return rt.active_config_version;      -- already reconciled in this activation
  end if;
  return null;
end $function$;

-- private.support_adjust_balance(p_user uuid, p_delta bigint, p_operator text, p_ticket text, p_reason text): runtime of the account environment (mechanical change from the head definition)
CREATE OR REPLACE FUNCTION private.support_adjust_balance(p_user uuid, p_delta bigint, p_operator text, p_ticket text, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_key uuid; out jsonb; prior private.support_actions;
begin
  perform private.support_require(p_operator, p_ticket, p_reason);
  if (private.economy_runtime_share(private.env_of(p_user))).mode = 'activating' then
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
end $function$;

-- private.support_set_legacy_opening(p_user uuid, p_balance bigint, p_operator text, p_ticket text, p_reason text): runtime of the account environment (mechanical change from the head definition)
CREATE OR REPLACE FUNCTION private.support_set_legacy_opening(p_user uuid, p_balance bigint, p_operator text, p_ticket text, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare e private.economy; lr private.legacy_economy_reviews; v_ceiling bigint; v_key uuid;
begin
  perform private.support_require(p_operator, p_ticket, p_reason);
  if (private.economy_runtime_share(private.env_of(p_user))).mode = 'activating' then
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
end $function$;

-- private.purchase_economy_item(p_user uuid, p_event_key uuid, p_item_id text): runtime of the account environment (mechanical change from the head definition)
CREATE OR REPLACE FUNCTION private.purchase_economy_item(p_user uuid, p_event_key uuid, p_item_id text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare cfg private.economy_configs; rt private.economy_runtime; item private.economy_shop_items;
        pd private.profile_data; prior private.economy_events; e private.economy; out jsonb;
begin
  cfg := private.require_active_economy(p_user);
  select * into rt from private.economy_runtime where environment = private.env_of(p_user);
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
end $function$;

-- private.purchase_economy_bundle(p_user uuid, p_event_key uuid, p_bundle_id text): runtime of the account environment (mechanical change from the head definition)
CREATE OR REPLACE FUNCTION private.purchase_economy_bundle(p_user uuid, p_event_key uuid, p_bundle_id text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare cfg private.economy_configs; rt private.economy_runtime; b private.economy_bundles; pd private.profile_data;
        e private.economy; prior private.economy_events;
        owned jsonb; n_items int; total bigint; missing text[]; missing_value bigint;
        charge bigint; out jsonb; item text;
begin
  cfg := private.require_active_economy(p_user);
  select * into rt from private.economy_runtime where environment = private.env_of(p_user);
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
end $function$;

-- private.claim_daily_reward(p_user uuid, p_event_key uuid): runtime of the account environment (mechanical change from the head definition)
CREATE OR REPLACE FUNCTION private.claim_daily_reward(p_user uuid, p_event_key uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare cfg private.economy_configs; e private.economy; pd private.profile_data;
        today date := (now() at time zone 'utc')::date; last_day date; streak int; reward int;
begin
  cfg := private.require_active_economy(p_user);
  perform private.check_rate(p_user, 'economy_daily_reward', 10, interval '1 hour');
  select * into pd from private.profile_data where id = p_user for update;
  if not found then perform private.fail('profile_required'); end if;
  last_day := nullif(pd.data->>'daily_reward_last_claim','')::date;
  if last_day = today then perform private.fail('already_claimed'); end if;
  streak := case when last_day = today - 1 then coalesce((pd.data->>'daily_reward_streak')::int,0) else 0 end;
  reward := ((cfg.config->'daily_rewards')->>(streak % 7))::int;

  insert into private.economy_reward_claims (user_id, source, server_day, event_key)
  values (p_user, 'daily_reward', today, p_event_key);
  update private.profile_data set data = data || jsonb_build_object(
    'daily_reward_last_claim', today::text,
    'daily_reward_streak', streak + 1
  ) where id = p_user;
  return private.apply_economy_delta(p_user, p_event_key, 'daily_reward', reward, cfg.version,
    jsonb_build_object('server_day', today, 'streak', streak + 1));
exception when unique_violation then
  perform private.fail('already_claimed');
end $function$;

-- private.submit_economy_event_for(p_user uuid, p_event_key uuid, p_source text, p_payload jsonb): runtime of the account environment (mechanical change from the head definition)
CREATE OR REPLACE FUNCTION private.submit_economy_event_for(p_user uuid, p_event_key uuid, p_source text, p_payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  cfg private.economy_configs;
  c jsonb;
  e private.economy;
  pd private.profile_data;
  g private.economy_grants;
  d public.duels;
  gs private.game_sessions;
  today date := (now() at time zone 'utc')::date;
  p jsonb := coalesce(p_payload, '{}'::jsonb);
  v_key text;
  grant_day date := today;
  coins bigint := 0;
  granted bigint := 0;
  capped bigint := 0;
  item text;
  premium_item text;
  seg int;
  meta jsonb := '{}'::jsonb;
  out jsonb;
  status text;
  -- per-source scratch
  v_mode text; v_score bigint; v_combo bigint; v_taps bigint; v_perfects bigint; v_duration bigint;
  v_played timestamptz; v_session uuid; v_elapsed numeric; v_verdict text;
  v_id text; v_day date; v_tier bigint; v_reward jsonb;
  v_used bigint; v_count int; v_premium boolean;
begin
  cfg := private.require_active_economy(p_user);
  c := cfg.config;
  if p_event_key is null or p_source is null
     or p_source not in ('gameplay','duel','quest','achievement','challenge','season_tier','wheel','starter_item')
     or jsonb_typeof(p) <> 'object' or octet_length(p::text) > 2048 then
    perform private.fail('invalid_payload');
  end if;
  perform private.check_rate(p_user, 'economy_event', 120, interval '1 minute');

  if not exists (select 1 from private.profile_data where id = p_user) then
    perform private.fail('profile_required');
  end if;
  -- Serialise every economy write of this player (caps, uniqueness, balance).
  insert into private.economy (user_id) values (p_user) on conflict (user_id) do nothing;
  select * into e from private.economy where user_id = p_user for update;
  select * into pd from private.profile_data where id = p_user;

  -- Idempotency: the same event_key always answers `duplicate`.
  select * into g from private.economy_grants where user_id = p_user and event_key = p_event_key;
  if found then
    return jsonb_strip_nulls(jsonb_build_object(
      'status', 'duplicate', 'granted', g.amount, 'balance', e.confirmed_balance, 'coinDebt', e.coin_debt,
      'segmentIndex', (g.metadata->>'segment_index')::int, 'itemID', g.item_id));
  end if;
  if exists (select 1 from private.economy_events where user_id = p_user and event_key = p_event_key) then
    return jsonb_build_object('status','duplicate','granted',0,'balance',e.confirmed_balance,'coinDebt',e.coin_debt);
  end if;
  if e.legacy_status <> 'accepted' then perform private.fail('legacy_review_required'); end if;

  case p_source
  when 'gameplay' then
    v_mode := private.payload_text(p, 'mode', '^[a-z_]{1,32}$');
    if v_mode = 'duel' or not coalesce(c->'mode_bonus', '{}'::jsonb) ? v_mode then
      perform private.fail('invalid_payload');      -- mode does not earn coins
    end if;
    v_score    := private.payload_int(p, 'score', 0, private.max_score());
    v_combo    := private.payload_int(p, 'max_combo', 0, 1000000);
    v_perfects := private.payload_int(p, 'perfects', 0, 1000000);
    v_taps     := private.payload_int(p, 'taps', 0, 1000000);
    v_duration := private.payload_int(p, 'duration_ms', 1, 7200000);
    v_played   := private.payload_timestamptz(p, 'played_at');
    v_session  := private.payload_uuid(p, 'session_id');
    if v_played > now() + make_interval(secs => coalesce((c->>'gameplay_clock_skew_seconds')::int, 300))
       or v_played < now() - make_interval(hours => coalesce((c->>'gameplay_max_age_hours')::int, 72)) then
      perform private.fail('implausible_result');
    end if;
    v_elapsed := v_duration / 1000.0;
    -- A server-timed session with this id (start_game_session) tightens the bound.
    select * into gs from private.game_sessions where id = v_session and user_id = p_user;
    if found then
      if gs.mode <> v_mode then perform private.fail('implausible_result'); end if;
      v_elapsed := least(v_elapsed, extract(epoch from now() - gs.started_at));
    end if;
    v_verdict := private.check_plausibility(v_mode, v_score::int, v_combo::int, v_taps::int,
                                            v_perfects::int, v_elapsed, false);
    if v_verdict is not null then
      raise log 'submit_economy_event gameplay rejected uid=% reason=%', p_user, v_verdict;
      perform private.fail('implausible_result');
    end if;
    coins := private.economy_game_coins(c, v_mode, v_score, v_combo);
    v_key := 'gameplay:' || v_session::text;
    meta := jsonb_build_object('mode', v_mode, 'score', v_score, 'max_combo', v_combo,
                               'session_id', v_session, 'played_at', v_played);

  when 'duel' then
    select * into d from public.duels where id = private.payload_uuid(p, 'duel_id');
    if not found or (p_user is distinct from d.host_id and p_user is distinct from d.guest_id) then
      perform private.fail('duel_not_found');
    end if;
    if p_user = d.host_id then
      v_score := d.host_score; v_combo := d.host_combo; v_played := d.host_submitted_at;
    else
      v_score := d.guest_score; v_combo := d.guest_combo; v_played := d.guest_submitted_at;
    end if;
    if v_score is null then perform private.fail('duel_score_pending'); end if;
    if v_played < now() - make_interval(hours => coalesce((c->>'gameplay_max_age_hours')::int, 72)) then
      perform private.fail('implausible_result');
    end if;
    coins := private.economy_game_coins(c, 'duel', v_score, coalesce(v_combo, 0));
    v_key := 'duel:' || d.id::text;
    meta := jsonb_build_object('duel_id', d.id, 'score', v_score, 'max_combo', v_combo);

  when 'quest' then
    v_id := private.payload_text(p, 'quest_id', '^[a-z0-9_]{1,48}$');
    v_mode := private.payload_text(p, 'difficulty', '^(easy|medium|hard)$');
    v_day := private.payload_text(p, 'server_day', '^\d{4}-\d{2}-\d{2}$')::date;
    if v_day not in (today, today - 1) then perform private.fail('invalid_payload'); end if;
    if c ? 'quest_difficulties' and (c->'quest_difficulties'->>v_id) is distinct from v_mode then
      perform private.fail('invalid_payload');
    end if;
    coins := (c->'quest_rewards'->>v_mode)::bigint;
    if coins is null then perform private.fail('invalid_payload'); end if;
    v_key := 'quest:' || v_day::text || ':' || v_id;
    grant_day := v_day;
    meta := jsonb_build_object('quest_id', v_id, 'difficulty', v_mode, 'server_day', v_day);

  when 'achievement' then
    v_id := private.payload_text(p, 'achievement_id', '^[a-z0-9_]{1,48}$');
    coins := (c->'achievement_rewards'->>v_id)::bigint;
    if coins is null then perform private.fail('invalid_payload'); end if;
    v_key := 'achievement:' || v_id;
    meta := jsonb_build_object('achievement_id', v_id);

  when 'challenge' then
    v_id := private.payload_text(p, 'challenge_id', '^[a-z0-9_]{1,48}$');
    v_reward := c->'challenge_rewards'->v_id;
    if v_reward is null or jsonb_typeof(v_reward) <> 'object' then perform private.fail('invalid_payload'); end if;
    coins := coalesce((v_reward->>'coins')::bigint, 0);
    item := nullif(v_reward->>'item', '');
    v_key := 'challenge:' || v_id;
    meta := jsonb_build_object('challenge_id', v_id);

  when 'season_tier' then
    v_id := private.payload_text(p, 'season_id', '^[A-Za-z0-9_.-]{1,64}$');
    v_tier := private.payload_int(p, 'tier', 1, 1000);
    -- Season calendar rule (current season, or the previous one inside the
    -- grace window) + tier bound + per-season claim rate. Same rule as iOS
    -- SeasonSchedule.claimVerdict. Claims of other tiers of this season count
    -- (a premium-only replay of an already paid tier does not count twice).
    select count(*) into v_count from private.economy_grants
    where user_id = p_user and source = 'season_tier'
      and left(grant_key, char_length('season:' || v_id || ':')) = 'season:' || v_id || ':'
      and grant_key <> 'season:' || v_id || ':' || v_tier::text;
    v_verdict := private.season_tier_verdict(c, v_id, v_tier, v_count, now());
    if v_verdict is not null then perform private.fail(v_verdict); end if;
    coins := (c->'season_coin_cycle'->>(((v_tier - 1) % greatest(1, jsonb_array_length(c->'season_coin_cycle')))::int))::bigint;
    v_key := 'season:' || v_id || ':' || v_tier::text;
    premium_item := c->'season_premium_items'->>v_tier::text;
    v_premium := coalesce(pd.data->'season_premium' = 'true'::jsonb, false);
    meta := jsonb_build_object('season_id', v_id, 'tier', v_tier);
    if exists (select 1 from private.economy_grants
               where user_id = p_user and source = 'season_tier' and grant_key = 'season:' || v_id || ':' || v_tier::text) then
      -- Coins already paid. Premium unlocked later: this event pays the premium item only.
      if premium_item is null or not v_premium or exists (
        select 1 from private.economy_grants where user_id = p_user and source = 'season_tier'
          and grant_key = 'season_premium:' || v_id || ':' || v_tier::text) then
        perform private.fail('already_claimed');
      end if;
      v_key := 'season_premium:' || v_id || ':' || v_tier::text;
      coins := 0;
      item := premium_item;
      premium_item := null;
    elsif not v_premium then
      premium_item := null;
    end if;

  when 'wheel' then
    v_key := 'wheel:' || today::text;
    seg := floor(random() * jsonb_array_length(c->'wheel_rewards'))::int;
    coins := (c->'wheel_rewards'->>seg)::bigint;
    meta := jsonb_build_object('segment_index', seg, 'server_day', today);

  when 'starter_item' then
    v_id := private.payload_text(p, 'item_id', '^[a-z0-9_]{1,64}$');
    if not coalesce(c->'starter_items', '[]'::jsonb) ? v_id then perform private.fail('item_unavailable'); end if;
    v_key := 'starter';
    if not exists (select 1 from private.economy_grants
                   where user_id = p_user and source = 'starter_item' and grant_key = 'starter') then
      -- A 1.1 client already granted a starter (marker + item): that was the one pick.
      if coalesce(pd.data->'owned_items', '[]'::jsonb) ? 'grant_starter_v1' and exists (
        select 1 from jsonb_array_elements_text(coalesce(pd.data->'owned_items', '[]'::jsonb)) o(x)
        where coalesce(c->'starter_items', '[]'::jsonb) ? o.x) then
        perform private.fail('already_claimed');
      end if;
      if coalesce(pd.data->'owned_items', '[]'::jsonb) ? v_id then
        return jsonb_build_object('status','already_owned','granted',0,'balance',e.confirmed_balance,
                                  'coinDebt',e.coin_debt,'itemID',v_id);
      end if;
    end if;
    item := v_id;
    meta := jsonb_build_object('item_id', v_id);
  end case;

  if exists (select 1 from private.economy_grants
             where user_id = p_user and source = p_source and grant_key = v_key) then
    perform private.fail('already_claimed');
  end if;

  -- Limits / caps.
  if p_source = 'quest' then
    select count(*) into v_count from private.economy_grants
    where user_id = p_user and source = 'quest' and server_day = grant_day;
    if v_count >= coalesce((c->>'quest_daily_limit')::int, 3) then perform private.fail('claim_limit'); end if;
  end if;
  granted := coins;
  if p_source in ('gameplay', 'duel') then
    select coalesce(sum(amount), 0) into v_used from private.economy_grants
    where user_id = p_user and source in ('gameplay', 'duel') and server_day = today;
    granted := least(coins, greatest(0, coalesce((c->>'gameplay_daily_cap')::bigint, coins) - v_used));
    capped := coins - granted;
  end if;
  meta := meta || jsonb_build_object('computed', coins, 'capped', capped);

  insert into private.economy_grants
    (user_id, source, grant_key, server_day, event_key, amount, capped, item_id, metadata)
  values (p_user, p_source, v_key, grant_day, p_event_key, granted, capped, item, meta);
  if premium_item is not null then
    insert into private.economy_grants
      (user_id, source, grant_key, server_day, event_key, amount, item_id, metadata)
    values (p_user, 'season_tier', 'season_premium:' || v_id || ':' || v_tier::text, grant_day,
            private.deterministic_uuid('season_premium:' || p_event_key::text), 0, premium_item, meta);
  end if;

  if granted > 0 then
    out := private.apply_economy_delta(p_user, p_event_key, p_source, granted, cfg.version, meta);
  else
    perform private.record_economy_event(p_user, p_event_key, p_source, cfg.version, meta);
    out := jsonb_build_object('balance', e.confirmed_balance, 'coinDebt', e.coin_debt);
  end if;
  if item is not null then perform private.set_profile_item(p_user, item, true); end if;
  if premium_item is not null then perform private.set_profile_item(p_user, premium_item, true); end if;

  status := case when capped > 0 then 'capped'
                 when granted > 0 or item is not null then 'applied'
                 else 'recorded' end;
  return jsonb_strip_nulls(out || jsonb_build_object(
    'status', status, 'granted', granted,
    'segmentIndex', seg, 'itemID', coalesce(item, premium_item)));
exception when unique_violation then
  perform private.fail('already_claimed');
end $function$;

-- private.record_verified_rewarded_claim(p_user uuid, p_event_key uuid, p_source text, p_ad_transaction_id text, p_reference_event_key uuid, p_claim_index smallint): runtime of the account environment (mechanical change from the head definition)
CREATE OR REPLACE FUNCTION private.record_verified_rewarded_claim(p_user uuid, p_event_key uuid, p_source text, p_ad_transaction_id text, p_reference_event_key uuid DEFAULT NULL::uuid, p_claim_index smallint DEFAULT NULL::smallint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  cfg private.economy_configs;
  e private.economy;
  r private.rewarded_ad_receipts;
  ref private.economy_grants;
  today date := (now() at time zone 'utc')::date;
  max_claims int;
  n int;
  amount bigint := 0;
  meta jsonb;
  out jsonb;
begin
  cfg := private.require_active_economy(p_user);
  if p_user is null or p_event_key is null
     or coalesce(p_ad_transaction_id, '') !~ '^[A-Za-z0-9._:-]{1,128}$' then
    perform private.fail('invalid_payload');
  end if;
  if p_source is null or p_source not in ('home_rewarded','double_coins','revive','season_progress') then
    perform private.fail('invalid_source');
  end if;
  if not exists (select 1 from private.profile_data where id = p_user) then
    perform private.fail('profile_required');
  end if;

  insert into private.economy (user_id) values (p_user) on conflict (user_id) do nothing;
  select * into e from private.economy where user_id = p_user for update;

  -- One ad impression pays once, to one player.
  select * into r from private.rewarded_ad_receipts where ad_transaction_id = p_ad_transaction_id;
  if found then
    if r.user_id = p_user and r.event_key = p_event_key then
      return jsonb_build_object('status','duplicate','granted',0,'balance',e.confirmed_balance,'coinDebt',e.coin_debt);
    end if;
    perform private.fail('already_claimed');
  end if;
  if exists (select 1 from private.economy_reward_claims where user_id = p_user and event_key = p_event_key) then
    return jsonb_build_object('status','duplicate','granted',0,'balance',e.confirmed_balance,'coinDebt',e.coin_debt);
  end if;

  max_claims := case when p_source = 'revive' then 3 else 1 end;
  select count(*) into n from private.economy_reward_claims
  where user_id = p_user and source = p_source and server_day = today;
  if n >= max_claims then perform private.fail('claim_limit'); end if;

  meta := jsonb_build_object('server_day', today, 'claim_index', n + 1,
                             'client_claim_index', p_claim_index, 'ad_transaction_id', p_ad_transaction_id);
  if p_source = 'home_rewarded' then
    amount := coalesce((cfg.config->>'home_rewarded_coins')::bigint, 0);
  elsif p_source = 'double_coins' then
    select * into ref from private.economy_grants
    where user_id = p_user and event_key = p_reference_event_key and source in ('gameplay', 'duel');
    if not found or ref.created_at < now() - interval '24 hours' then perform private.fail('invalid_payload'); end if;
    amount := ref.amount;
    meta := meta || jsonb_build_object('reference_event_key', p_reference_event_key);
    insert into private.economy_grants (user_id, source, grant_key, server_day, event_key, amount, metadata)
    values (p_user, 'double_coins', 'double:' || p_reference_event_key::text, today, p_event_key, amount, meta);
  end if;

  insert into private.economy_reward_claims (user_id, source, server_day, claim_index, event_key)
  values (p_user, p_source, today, n + 1, p_event_key);
  insert into private.rewarded_ad_receipts (ad_transaction_id, user_id, event_key, source)
  values (p_ad_transaction_id, p_user, p_event_key, p_source);

  if amount > 0 then
    out := private.apply_economy_delta(p_user, p_event_key, p_source, amount, cfg.version, meta);
    return out || jsonb_build_object('granted', amount);
  end if;
  perform private.record_economy_event(p_user, p_event_key, p_source, cfg.version, meta);
  return jsonb_build_object('status','recorded','granted',0,'balance',e.confirmed_balance,'coinDebt',e.coin_debt);
exception when unique_violation then
  perform private.fail('already_claimed');
end $function$;

-- private.revoke_purchase(p_transaction_id text, p_revoked_at timestamp with time zone, p_product_id text, p_original_transaction_id text, p_environment text, p_user uuid): runtime of the account environment (mechanical change from the head definition)
CREATE OR REPLACE FUNCTION private.revoke_purchase(p_transaction_id text, p_revoked_at timestamp with time zone, p_product_id text DEFAULT NULL::text, p_original_transaction_id text DEFAULT NULL::text, p_environment text DEFAULT NULL::text, p_user uuid DEFAULT NULL::uuid)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
  perform private.economy_runtime_share_all();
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
end $function$;

-- private.process_app_store_notification(p_notification_uuid text, p_notification_type text, p_subtype text, p_signed_at timestamp with time zone, p_transaction_id text, p_original_transaction_id text, p_product_id text, p_environment text, p_user uuid, p_revoked_at timestamp with time zone): runtime of the account environment (mechanical change from the head definition)
CREATE OR REPLACE FUNCTION private.process_app_store_notification(p_notification_uuid text, p_notification_type text, p_subtype text, p_signed_at timestamp with time zone, p_transaction_id text, p_original_transaction_id text, p_product_id text, p_environment text, p_user uuid, p_revoked_at timestamp with time zone DEFAULT NULL::timestamp with time zone)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  inserted text;
  outcome text;
begin
  perform private.economy_runtime_share_all();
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
end $function$;

-- ---------------------------------------------------------------------------
-- F. StoreKit fulfilment with environment identity and per-transaction holds
-- ---------------------------------------------------------------------------
-- Returns 'granted' | 'already_granted' | 'revoked' | 'unknown_*' |
-- 'environment_mismatch' | 'fulfillment_held' (coins while the account's
-- economy is not authoritative: kept per transaction, credited later).
create or replace function private.fulfill_purchase(p_environment text, p_transaction_id text)
returns text
language plpgsql security definer set search_path = '' as $$
declare l private.purchase_ledger; prod private.iap_products; cfg text;
begin
  perform private.economy_runtime_share_all();
  select * into l from private.purchase_ledger
  where environment = p_environment and transaction_id = p_transaction_id for update;
  if not found then return 'unknown_transaction'; end if;
  if l.revoked_at is not null then return 'revoked'; end if;
  if l.fulfillment_status = 'fulfilled' then return 'already_granted'; end if;
  if l.user_id is null then return 'unknown_owner'; end if;
  if l.fulfillment_status = 'environment_mismatch' or private.env_of(l.user_id) <> l.environment then
    update private.purchase_ledger set fulfillment_status = 'environment_mismatch'
    where environment = p_environment and transaction_id = p_transaction_id
      and fulfillment_status <> 'environment_mismatch';
    return 'environment_mismatch';
  end if;
  select * into prod from private.iap_products where product_id = l.product_id;

  insert into private.economy (user_id) values (l.user_id) on conflict (user_id) do nothing;
  perform 1 from private.economy where user_id = l.user_id for update;
  if prod.kind = 'coins' then
    cfg := private.economy_ledger_config(l.user_id);
    if cfg is null then
      -- Not authoritative for this account yet: no aggregate counter, the
      -- transaction itself stays received_pending_fulfillment and is credited
      -- exactly once (iap_event_key) by its account's reconcile / hold release.
      if not exists (select 1 from private.economy_events ev
                     where ev.user_id = l.user_id and ev.kind = 'purchase_held_until_authoritative'
                       and ev.detail->>'transaction_id' = l.transaction_id
                       and ev.detail->>'environment' = l.environment) then
        insert into private.economy_events (user_id, kind, detail)
        values (l.user_id, 'purchase_held_until_authoritative',
                jsonb_build_object('transaction_id', l.transaction_id, 'environment', l.environment,
                                   'product_id', l.product_id));
      end if;
      return 'fulfillment_held';
    end if;
    -- Verified money: credited even while a legacy balance awaits review.
    perform private.apply_economy_delta(l.user_id, private.iap_event_key('iap_coins', l.environment, l.transaction_id),
      'iap_coins', prod.coins, cfg,
      jsonb_build_object('transaction_id', l.transaction_id, 'product_id', l.product_id,
                         'environment', l.environment));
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
  v_account_env text;
begin
  perform private.economy_runtime_share_all();
  if p_user is null or coalesce(p_transaction_id, '') = '' then perform private.fail('invalid_payload'); end if;
  -- Environment comes from the verified JWS only; Xcode / LocalTesting never reach the ledger.
  if p_environment is null or p_environment not in ('Production', 'Sandbox') then
    perform private.fail('invalid_environment');
  end if;
  v_account_env := private.env_of(p_user);                  -- fail closed when unassigned
  select * into prod from private.iap_products where product_id = p_product_id;
  if not found then perform private.fail('unknown_product'); end if;
  if not prod.enabled and not exists (
    select 1 from private.purchase_ledger where environment = p_environment and transaction_id = p_transaction_id
  ) then perform private.fail('disabled_product'); end if;
  insert into private.purchase_ledger
    (transaction_id, original_transaction_id, user_id, product_id, environment, purchased_at, fulfillment_status)
  values (p_transaction_id, coalesce(nullif(p_original_transaction_id, ''), p_transaction_id), p_user,
          p_product_id, p_environment, coalesce(p_purchased_at, now()),
          case when v_account_env = p_environment then 'received_pending_fulfillment' else 'environment_mismatch' end)
  on conflict (environment, transaction_id) do nothing
  returning transaction_id into inserted;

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
    if existing.fulfillment_status = 'environment_mismatch' then return 'environment_mismatch'; end if;
    rt := private.economy_runtime_share(v_account_env);
    if rt.fulfillment_hold then return 'fulfillment_held'; end if;
    return private.fulfill_purchase(p_environment, p_transaction_id);   -- hold lifted: credit once
  end if;

  if p_revoked_at is not null then
    -- Delivered already revoked: record, grant nothing.
    update private.purchase_ledger set revoked_at = p_revoked_at
    where environment = p_environment and transaction_id = p_transaction_id;
    return 'revoked';
  end if;
  if v_account_env <> p_environment then
    -- Verified obligation kept for support; no value in either environment,
    -- no change to the account, and the client keeps it unfinished.
    insert into private.economy_events (user_id, kind, detail)
    values (p_user, 'purchase_environment_mismatch',
            jsonb_build_object('transaction_id', p_transaction_id, 'environment', p_environment,
                               'account_environment', v_account_env, 'product_id', p_product_id));
    return 'environment_mismatch';
  end if;
  rt := private.economy_runtime_share(v_account_env);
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
  perform private.economy_runtime_share_all();
  l := private.find_purchase_for_update(p_transaction_id, p_environment);
  if l.transaction_id is null then return 'unknown_transaction'; end if;
  if l.revoked_at is null then return 'already_active'; end if;
  if l.user_id is null then return 'unknown_owner'; end if;
  select * into prod from private.iap_products where product_id = l.product_id;
  if not found then return 'unknown_product'; end if;
  rt := private.economy_runtime_share(l.environment);

  update private.purchase_ledger set revoked_at = null
  where environment = l.environment and transaction_id = l.transaction_id;
  if l.fulfillment_status <> 'fulfilled' then
    -- Never granted (held or mismatched): granted now, when the hold is
    -- lifted, or never (fulfill_purchase refuses a mismatch).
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
      -- Not authoritative: the transaction goes back to a per-transaction hold
      -- (no aggregate counter); it is credited once when the account is.
      update private.purchase_ledger set fulfillment_status = 'received_pending_fulfillment', fulfilled_at = null
      where environment = l.environment and transaction_id = l.transaction_id;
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
revoke all on function private.reinstate_purchase(text, text) from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- G. Historical aggregate → audited review (never a guessed credit)
-- ---------------------------------------------------------------------------
create or replace function private.convert_pending_iap_coins(p_user uuid, p_config_version text, p_tag text)
returns bigint
language plpgsql security definer set search_path = '' as $$
declare e private.economy;
begin
  select * into e from private.economy where user_id = p_user for update;
  if not found or e.pending_iap_coins <= 0 then return 0; end if;
  insert into private.unattributed_iap_review (user_id, environment, amount, source, tag)
  values (p_user, private.env_of(p_user), e.pending_iap_coins, 'pending_iap_coins', p_tag);
  update private.economy set pending_iap_coins = 0, updated_at = now() where user_id = p_user;
  insert into private.economy_events (user_id, kind, detail)
  values (p_user, 'pending_iap_coins_to_review',
          jsonb_build_object('amount', e.pending_iap_coins, 'tag', p_tag, 'config_version', p_config_version));
  return e.pending_iap_coins;
end $$;
revoke all on function private.convert_pending_iap_coins(uuid, text, text) from public, anon, authenticated, service_role;

-- Credits once with a key derived from the review row; or voids. Owner only.
create or replace function private.support_resolve_unattributed_iap(
  p_review_id bigint, p_decision text, p_operator text, p_ticket text, p_reason text)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare r private.unattributed_iap_review; cfg text;
begin
  perform private.support_require(p_operator, p_ticket, p_reason);
  if p_decision not in ('credit', 'void') then raise exception 'decision must be credit or void'; end if;
  select * into r from private.unattributed_iap_review where id = p_review_id for update;
  if not found then raise exception 'unknown review %', p_review_id; end if;
  if r.status <> 'open' then return jsonb_build_object('review_id', r.id, 'status', r.status, 'changed', false); end if;
  if p_decision = 'credit' then
    if r.user_id is null then raise exception 'account deleted: void instead'; end if;
    perform private.economy_runtime_share(private.env_of(r.user_id));
    cfg := private.economy_ledger_config(r.user_id);
    if cfg is null then raise exception 'credit needs the authoritative economy for this account'; end if;
    perform private.apply_economy_delta(r.user_id, private.deterministic_uuid('unattributed_iap:' || r.id::text),
      'iap_coins', r.amount, cfg, jsonb_build_object('review_id', r.id, 'from', 'unattributed_iap_review'));
  end if;
  update private.unattributed_iap_review
     set status = case when p_decision = 'credit' then 'credited' else 'voided' end,
         resolved_at = now(), resolved_by = left(p_operator, 64), ticket = p_ticket, reason = p_reason
   where id = r.id;
  insert into private.support_actions (operator, action, user_id, ticket, reason, details)
  values (left(p_operator, 64), 'unattributed_iap_resolve', r.user_id, p_ticket, p_reason,
          jsonb_build_object('review_id', r.id, 'decision', p_decision, 'amount', r.amount));
  return jsonb_build_object('review_id', r.id, 'status', case when p_decision = 'credit' then 'credited' else 'voided' end,
                            'changed', true);
end $$;
revoke all on function private.support_resolve_unattributed_iap(bigint, text, text, text, text)
  from public, anon, authenticated, service_role;

-- An environment mismatch is never credited across environments. Support can
-- only close it after checking with Apple (refund advised / voided).
create or replace function private.support_resolve_environment_mismatch(
  p_environment text, p_transaction_id text, p_decision text, p_operator text, p_ticket text, p_reason text)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare l private.purchase_ledger;
begin
  perform private.support_require(p_operator, p_ticket, p_reason);
  if p_decision not in ('refund_advised', 'void') then raise exception 'decision must be refund_advised or void'; end if;
  perform private.economy_runtime_share_all();
  select * into l from private.purchase_ledger
  where environment = p_environment and transaction_id = p_transaction_id for update;
  if not found or l.fulfillment_status <> 'environment_mismatch' then
    raise exception 'not an open environment mismatch';
  end if;
  update private.purchase_ledger set revoked_at = coalesce(revoked_at, now())
  where environment = p_environment and transaction_id = p_transaction_id;
  insert into private.support_actions (operator, action, user_id, ticket, reason, details)
  values (left(p_operator, 64), 'environment_mismatch_resolve', l.user_id, p_ticket, p_reason,
          jsonb_build_object('environment', p_environment, 'transaction_id', p_transaction_id,
                             'decision', p_decision, 'product_id', l.product_id));
  return jsonb_build_object('transaction_id', p_transaction_id, 'decision', p_decision);
end $$;
revoke all on function private.support_resolve_environment_mismatch(text, text, text, text, text, text)
  from public, anon, authenticated, service_role;

-- Pre-provisions a Sandbox identity: the email must not belong to any account
-- yet (an existing account is never converted).
create or replace function private.support_allow_sandbox_identity(
  p_email text, p_operator text, p_ticket text, p_reason text)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_email text := lower(trim(p_email));
begin
  perform private.support_require(p_operator, p_ticket, p_reason);
  if v_email is null or v_email !~ '^[^@[:space:]]+@[^@[:space:]]+$' then raise exception 'invalid email'; end if;
  if exists (select 1 from auth.users u where lower(u.email) = v_email) then
    raise exception 'an account with this email already exists; existing accounts are never converted to Sandbox';
  end if;
  insert into private.sandbox_identity_allowlist (email, ticket, reason, created_by)
  values (v_email, p_ticket, p_reason, left(p_operator, 64))
  on conflict (email) do nothing;
  insert into private.support_actions (operator, action, user_id, ticket, reason, details)
  values (left(p_operator, 64), 'sandbox_identity_allow', null, p_ticket, p_reason,
          jsonb_build_object('email_sha256', encode(extensions.digest(v_email, 'sha256'), 'hex')));
  return jsonb_build_object('allowed', true);
end $$;
revoke all on function private.support_allow_sandbox_identity(text, text, text, text)
  from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- H2. Triggers that read the active config: the account's own environment
-- ---------------------------------------------------------------------------
create or replace function private.prepare_new_economy_profile()
returns trigger
language plpgsql security definer set search_path = '' as $$
declare e private.economy;
begin
  select * into e from private.economy where user_id = new.id;
  if found and e.legacy_opening_balance is null
     and exists (select 1 from private.economy_runtime r
                 where r.environment = private.env_of(new.id) and r.mode in ('authoritative', 'contained')) then
    new.data := jsonb_set(new.data, '{coins}', to_jsonb(e.confirmed_balance));
    update private.economy
    set legacy_opening_balance = 0, legacy_status = 'accepted', updated_at = now()
    where user_id = new.id;
  end if;
  return new;
end $$;
revoke all on function private.prepare_new_economy_profile() from public, anon, authenticated, service_role;

create or replace function private.enforce_progress_daily_cap()
returns trigger
language plpgsql security definer set search_path = '' as $$
declare cap bigint; used bigint;
begin
  if new.source not in ('achievement', 'challenge') or coalesce(new.amount, 0) <= 0 then return new; end if;
  select (c.config->>'progress_daily_cap')::bigint into cap
  from private.economy_runtime r join private.economy_configs c on c.version = r.active_config_version
  where r.environment = private.env_of(new.user_id) and r.mode in ('authoritative', 'contained');
  if cap is null then return new; end if;
  select coalesce(sum(amount), 0) into used from private.economy_grants
  where user_id = new.user_id and source in ('achievement', 'challenge') and server_day = new.server_day;
  if used > 0 and used + new.amount > cap then perform private.fail('progress_daily_limit'); end if;
  return new;
end $$;
revoke all on function private.enforce_progress_daily_cap() from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- J. Reconciliation per environment
-- ---------------------------------------------------------------------------
create or replace function private.reconcile_legacy_account(p_user uuid, p_run_id uuid)
returns private.legacy_economy_snapshots
language plpgsql security definer set search_path = '' as $$
declare
  run private.economy_reconcile_runs;
  e private.economy;
  pd private.profile_data;
  snap private.legacy_economy_snapshots;
  v_candidate bigint; v_paid bigint; v_floor bigint; v_refunds int; v_age int; v_legacy boolean; v_games bigint;
  c record; v_opening bigint; h record;
begin
  select * into run from private.economy_reconcile_runs where run_id = p_run_id;
  if not found or run.status <> 'running' then raise exception 'reconcile run % is not running', p_run_id; end if;
  if private.env_of(p_user) <> run.environment then
    raise exception 'reconcile run % is for %, account is %', p_run_id, run.environment, private.env_of(p_user);
  end if;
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
    and pl.fulfillment_status = 'fulfilled' and pl.environment = run.environment;
  select count(*)::int into v_refunds
  from private.purchase_ledger pl join private.iap_products ip on ip.product_id = pl.product_id
  where pl.user_id = p_user and ip.kind = 'coins' and pl.revoked_at is not null
    and pl.environment = run.environment and pl.fulfillment_status <> 'environment_mismatch';
  select greatest(0, floor(extract(epoch from now() - least(u.created_at, coalesce(pr.created_at, u.created_at))) / 86400))::int
    into v_age
  from auth.users u left join public.profiles pr on pr.id = u.id where u.id = p_user;
  v_legacy := exists (select 1 from private.legacy_claims lc where lc.user_id = p_user);
  v_games := case when jsonb_typeof(pd.data->'stats'->'totalGames') = 'number'
                  then least(greatest((pd.data->'stats'->>'totalGames')::numeric, 0), 1000000)::bigint else 0 end;
  -- Historical pending coins are not in the profile balance: they go to the
  -- review queue below, so they are not part of the floor.
  v_floor := greatest(0, v_paid - e.pending_iap_coins);

  select * into c from private.classify_legacy_balance(v_candidate, v_floor, v_refunds, coalesce(v_age, 0),
                                                       v_legacy, v_games, run.params);
  v_opening := case when c.classification = 'accepted' then v_candidate else least(v_candidate, v_floor) end;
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
  -- Historical aggregate → review queue (no guessed attribution).
  perform private.convert_pending_iap_coins(p_user, run.config_version, 'reconcile:' || p_run_id::text);
  -- Coin purchases held per transaction while this account was not
  -- authoritative: credited now, once each (unless the hold is on).
  -- SKIP LOCKED: a row a concurrent verify-purchase holds is credited by that
  -- call itself (it waits for this account's economy row, then sees the
  -- snapshot); waiting here would invert the ledger -> economy lock order.
  if not (private.economy_runtime_share(run.environment)).fulfillment_hold then
    for h in select pl.environment, pl.transaction_id from private.purchase_ledger pl
             where pl.user_id = p_user and pl.environment = run.environment
               and pl.fulfillment_status = 'received_pending_fulfillment' and pl.revoked_at is null
             order by pl.created_at, pl.transaction_id
             for update of pl skip locked loop
      perform private.fulfill_purchase(h.environment, h.transaction_id);
    end loop;
  end if;
  return snap;
end $$;
revoke all on function private.reconcile_legacy_account(uuid, uuid) from public, anon, authenticated, service_role;

create or replace function private.economy_reconcile_batch(p_run_id uuid, p_limit int default 500)
returns setof private.legacy_economy_snapshots
language plpgsql security definer set search_path = '' as $$
declare run private.economy_reconcile_runs; rt private.economy_runtime; rec record;
        snap private.legacy_economy_snapshots; n int := 0;
begin
  select * into run from private.economy_reconcile_runs where run_id = p_run_id;
  if not found then raise exception 'economy: unknown reconcile run %', p_run_id; end if;
  rt := private.economy_runtime_share(run.environment);
  if rt.mode <> 'activating' or rt.reconcile_run_id is distinct from p_run_id then
    raise exception 'economy: no activation in progress for run %', p_run_id;
  end if;
  for rec in
    select e.user_id from private.economy e
    join private.account_environment ae on ae.user_id = e.user_id and ae.environment = run.environment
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
            jsonb_build_object('reconcile_run_id', p_run_id, 'accounts', n, 'environment', run.environment));
  end if;
end $$;
revoke all on function private.economy_reconcile_batch(uuid, int) from public, anon, authenticated, service_role;

drop function private.economy_resume_activation(int);
create function private.economy_resume_activation(p_limit int default 500, p_environment text default 'Production')
returns setof private.legacy_economy_snapshots
language plpgsql security definer set search_path = '' as $$
declare rt private.economy_runtime;
begin
  rt := private.economy_runtime_share(p_environment);
  if rt.mode <> 'activating' then raise exception 'economy: no activation in progress in % (mode %)', p_environment, rt.mode; end if;
  return query select * from private.economy_reconcile_batch(rt.reconcile_run_id, p_limit);
end $$;
revoke all on function private.economy_resume_activation(int, text) from public, anon, authenticated, service_role;

drop function private.economy_activation_progress();
create function private.economy_activation_progress(p_environment text default 'Production')
returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'environment', r.environment,
    'mode', r.mode, 'state_version', r.state_version, 'config_version', r.active_config_version,
    'reconcile_run_id', r.reconcile_run_id,
    'accounts', (select count(*) from private.economy e
                 join private.account_environment ae on ae.user_id = e.user_id and ae.environment = r.environment),
    'snapshotted', (select count(*) from private.legacy_economy_snapshots s where s.reconcile_run_id = r.reconcile_run_id),
    'unclassified', (select count(*) from private.economy e
                     join private.account_environment ae on ae.user_id = e.user_id and ae.environment = r.environment
                     where e.legacy_status = 'pending'
                        or (r.mode = 'activating' and not exists (
                              select 1 from private.legacy_economy_snapshots s
                              where s.reconcile_run_id = r.reconcile_run_id and s.user_id = e.user_id))),
    'by_class', coalesce((select jsonb_object_agg(classification, n) from (
        select classification, count(*) as n from private.legacy_economy_snapshots s
        where s.reconcile_run_id = r.reconcile_run_id group by classification) x), '{}'::jsonb),
    'pending_iap_coins', (select coalesce(sum(e.pending_iap_coins), 0) from private.economy e
                          join private.account_environment ae on ae.user_id = e.user_id and ae.environment = r.environment),
    'held_purchases', (select count(*) from private.purchase_ledger pl
                       where pl.environment = r.environment
                         and pl.fulfillment_status = 'received_pending_fulfillment' and pl.revoked_at is null),
    'environment_mismatches', (select count(*) from private.purchase_ledger pl
                               where pl.environment = r.environment and pl.fulfillment_status = 'environment_mismatch'
                                 and pl.revoked_at is null),
    'unattributed_review_open', (select count(*) from private.unattributed_iap_review u
                                 where u.environment = r.environment and u.status = 'open'))
  from private.economy_runtime r where r.environment = p_environment
$$;
revoke all on function private.economy_activation_progress(text) from public, anon, authenticated, service_role;

drop function private.reconcile_legacy_economy(boolean, bigint, bigint, bigint, numeric, text, text, text);
create function private.reconcile_legacy_economy(
  p_dry_run boolean default true, p_base_allowance bigint default 2000, p_daily_allowance bigint default 2500,
  p_per_game_allowance bigint default 120, p_review_factor numeric default 3,
  p_operator text default null, p_ticket text default null, p_reason text default null,
  p_environment text default 'Production')
returns table(user_id uuid, classification text, reason_code text, legacy_candidate bigint, verified_floor bigint,
              allowance bigint, account_age_days int, refunded_coin_purchases int, legacy_account boolean, applied boolean)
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
  if p_environment is null or p_environment not in ('Production', 'Sandbox') then
    raise exception 'economy: unknown environment %', coalesce(p_environment, 'null');
  end if;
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
                         and pl.fulfillment_status = 'fulfilled' and pl.environment = p_environment), 0)
                         - e.pending_iap_coins)::bigint as paid,
             (select count(*) from private.purchase_ledger pl
              join private.iap_products ip on ip.product_id = pl.product_id
              where pl.user_id = e.user_id and ip.kind = 'coins' and pl.revoked_at is not null
                and pl.environment = p_environment and pl.fulfillment_status <> 'environment_mismatch')::int as refunds,
             greatest(0, floor(extract(epoch from now() - least(u.created_at, coalesce(pr.created_at, u.created_at))) / 86400))::int as age_days,
             exists (select 1 from private.legacy_claims lc where lc.user_id = e.user_id) as is_legacy,
             case when jsonb_typeof(pd.data->'stats'->'totalGames') = 'number'
                  then least(greatest((pd.data->'stats'->>'totalGames')::numeric, 0), 1000000)::bigint else 0 end as games
      from private.economy e
      join private.account_environment ae on ae.user_id = e.user_id and ae.environment = p_environment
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
  rt := private.economy_runtime_share(p_environment);
  if rt.mode not in ('authoritative', 'contained') then
    raise exception 'economy: reconcile_legacy_economy(false) runs after the cutover only (mode %); use economy_reconcile_batch during an activation', rt.mode;
  end if;
  v_run := gen_random_uuid();
  insert into private.economy_reconcile_runs (run_id, kind, config_version, params, status, started_by, environment)
  values (v_run, 'post_activation', rt.active_config_version, params, 'running', left(session_user::text, 64), p_environment);
  for rec in
    select e.user_id as uid from private.economy e
    join private.account_environment ae on ae.user_id = e.user_id and ae.environment = p_environment
    where e.legacy_status = 'pending'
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
          jsonb_build_object('reconcile_run_id', v_run, 'kind', 'post_activation', 'params', params,
                             'environment', p_environment));
end $$;
revoke all on function private.reconcile_legacy_economy(boolean, bigint, bigint, bigint, numeric, text, text, text, text)
  from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- K. Transitions and commercial controls, per environment (owner only)
-- ---------------------------------------------------------------------------
drop function private.economy_abort_activation(bigint, text, text, text);
drop function private.economy_transition(text, bigint, text, text, jsonb, text, text);
create function private.economy_transition(
  p_target text, p_expected_state_version bigint, p_reason text, p_config_version text default null,
  p_params jsonb default null, p_operator text default null, p_ticket text default null,
  p_environment text default 'Production')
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
  v_to_review bigint := 0;
  v_details jsonb := '{}'::jsonb;
begin
  select * into rt from private.economy_runtime where environment = p_environment for update;
  if not found then raise exception 'economy_runtime row missing for environment %', coalesce(p_environment, 'null'); end if;
  if p_expected_state_version is distinct from rt.state_version then
    raise exception 'economy: stale state_version (expected %, current %)', p_expected_state_version, rt.state_version;
  end if;
  v_ticket := coalesce(nullif(trim(p_ticket), ''), 'economy-' || lower(p_environment) || '-sv' || (rt.state_version + 1)::text);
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
    insert into private.economy_reconcile_runs (run_id, kind, config_version, params, status, started_by, environment)
    values (v_run, 'activation', cfg.version, private.legacy_reconcile_params(p_params), 'running', v_operator, p_environment);
    -- Every profile of this environment is reconciled, including one that never got an economy row.
    insert into private.economy (user_id, confirmed_balance, legacy_opening_balance, legacy_status)
    select pd.id, coalesce(case when pd.data->>'coins' ~ '^[0-9]{1,15}$' then (pd.data->>'coins')::bigint end, 0),
           coalesce(case when pd.data->>'coins' ~ '^[0-9]{1,15}$' then (pd.data->>'coins')::bigint end, 0), 'pending'
    from private.profile_data pd
    join private.account_environment ae on ae.user_id = pd.id and ae.environment = p_environment
    where not exists (select 1 from private.economy e where e.user_id = pd.id)
    on conflict (user_id) do nothing;
    nxt.mode := 'activating'; nxt.active_config_version := cfg.version; nxt.reconcile_run_id := v_run;
    nxt.cosmetic_purchases_enabled := false;
    v_details := jsonb_build_object('reconcile_run_id', v_run,
                                    'params', private.legacy_reconcile_params(p_params));

  elsif rt.mode = 'activating' and p_target = 'authoritative' then
    -- Cutover: atomic, refused while any account of this environment is unclassified.
    select count(*) into v_unclassified from private.economy e
    join private.account_environment ae on ae.user_id = e.user_id and ae.environment = p_environment
    where e.legacy_status = 'pending'
       or not exists (select 1 from private.legacy_economy_snapshots s
                      where s.reconcile_run_id = rt.reconcile_run_id and s.user_id = e.user_id);
    if v_unclassified > 0 then
      raise exception 'economy: cutover refused, % account(s) unclassified; run economy_reconcile_batch', v_unclassified;
    end if;
    -- Any historical aggregate left goes to the review queue (never guessed).
    for rec in select e.user_id from private.economy e
               join private.account_environment ae on ae.user_id = e.user_id and ae.environment = p_environment
               where e.pending_iap_coins > 0 order by e.user_id loop
      v_to_review := v_to_review + private.convert_pending_iap_coins(rec.user_id, rt.active_config_version,
                                                                    'cutover:' || rt.reconcile_run_id::text);
    end loop;
    update private.economy_reconcile_runs set status = 'completed', finished_at = now()
    where run_id = rt.reconcile_run_id;
    nxt.mode := 'authoritative'; nxt.activated_at := now(); nxt.reconcile_run_id := null;
    v_details := jsonb_build_object('reconcile_run_id', rt.reconcile_run_id, 'pending_to_review', v_to_review);

  elsif rt.mode = 'activating' and p_target = 'legacy' then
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
  where environment = p_environment;
  -- economy_configs.active mirrors the Production runtime only (legacy readers).
  if p_environment = 'Production' then
    perform private.economy_set_active_config(case when nxt.mode in ('authoritative', 'contained')
                                                   then nxt.active_config_version end);
  end if;
  perform set_config('perfecttap.economy_runtime_writer', '', true);

  insert into private.support_actions (operator, action, user_id, ticket, reason, details)
  values (v_operator, 'economy_transition', null, v_ticket, p_reason,
          v_details || jsonb_build_object('environment', p_environment, 'from', rt.mode, 'to', nxt.mode,
                                          'state_version', nxt.state_version,
                                          'config_version', nxt.active_config_version));
  return jsonb_build_object('environment', p_environment, 'mode', nxt.mode, 'state_version', nxt.state_version,
                            'config_version', nxt.active_config_version) || v_details;
end $$;
revoke all on function private.economy_transition(text, bigint, text, text, jsonb, text, text, text)
  from public, anon, authenticated, service_role;

create function private.economy_abort_activation(
  p_expected_state_version bigint, p_reason text, p_operator text default null, p_ticket text default null,
  p_environment text default 'Production')
returns jsonb
language sql security definer set search_path = '' as $$
  select private.economy_transition('legacy', p_expected_state_version, p_reason, null, null, p_operator, p_ticket,
                                    p_environment)
$$;
revoke all on function private.economy_abort_activation(bigint, text, text, text, text)
  from public, anon, authenticated, service_role;

drop function private.set_economy_control(text, jsonb, bigint, text, text, text);
create function private.set_economy_control(
  p_control text, p_value jsonb, p_expected_state_version bigint, p_reason text,
  p_operator text default null, p_ticket text default null, p_environment text default 'Production')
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
  select * into rt from private.economy_runtime where environment = p_environment for update;
  if not found then raise exception 'economy_runtime row missing for environment %', coalesce(p_environment, 'null'); end if;
  if p_expected_state_version is distinct from rt.state_version then
    raise exception 'economy: stale state_version (expected %, current %)', p_expected_state_version, rt.state_version;
  end if;
  v_ticket := coalesce(nullif(trim(p_ticket), ''), 'economy-' || lower(p_environment) || '-sv' || (rt.state_version + 1)::text);
  perform private.support_require(v_operator, v_ticket, p_reason);
  nxt := rt;

  if p_control in ('cosmetic_purchases_enabled', 'fulfillment_hold', 'sales_enabled',
                   'sales_enabled_sandbox', 'sales_enabled_production') then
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
  when 'sales_enabled', 'sales_enabled_sandbox', 'sales_enabled_production' then
    v_env := case p_control when 'sales_enabled_sandbox' then 'Sandbox'
                            when 'sales_enabled_production' then 'Production' else p_environment end;
    if v_env <> p_environment then
      raise exception 'economy: % belongs to the % runtime; call with p_environment => %', p_control, v_env, v_env;
    end if;
    if v_bool and rt.mode <> 'authoritative' then
      raise exception 'economy: sales open only in authoritative mode (% mode %)', p_environment, rt.mode;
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
  where environment = p_environment;
  perform set_config('perfecttap.economy_runtime_writer', '', true);

  insert into private.support_actions (operator, action, user_id, ticket, reason, details)
  values (v_operator, 'economy_control', null, v_ticket, p_reason,
          jsonb_build_object('environment', p_environment, 'control', p_control, 'value', p_value,
                             'state_version', rt.state_version + 1, 'hold_lifted', v_lifted));
  return jsonb_build_object('environment', p_environment, 'control', p_control, 'value', p_value,
                            'state_version', rt.state_version + 1, 'hold_lifted', v_lifted,
                            'held_purchases', (select count(*) from private.purchase_ledger
                                               where environment = p_environment
                                                 and fulfillment_status = 'received_pending_fulfillment'
                                                 and revoked_at is null and user_id is not null));
end $$;
revoke all on function private.set_economy_control(text, jsonb, bigint, text, text, text, text)
  from public, anon, authenticated, service_role;

drop function private.fulfill_held_purchases(int, text, text);
create function private.fulfill_held_purchases(
  p_limit int default 500, p_operator text default null, p_ticket text default null,
  p_environment text default 'Production')
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare rt private.economy_runtime; rec record; v_ok int := 0; v_failed jsonb := '[]'::jsonb; v_left bigint;
        v_operator text := left(coalesce(nullif(trim(p_operator), ''), session_user::text), 64);
begin
  rt := private.economy_runtime_share(p_environment);
  if rt.fulfillment_hold then raise exception 'economy: lift the fulfilment hold first'; end if;
  for rec in select environment, transaction_id from private.purchase_ledger
             where environment = p_environment
               and fulfillment_status = 'received_pending_fulfillment' and revoked_at is null and user_id is not null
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
  where environment = p_environment
    and fulfillment_status = 'received_pending_fulfillment' and revoked_at is null and user_id is not null;
  if v_ok > 0 or jsonb_array_length(v_failed) > 0 then
    insert into private.support_actions (operator, action, user_id, ticket, reason, details)
    values (v_operator, 'economy_control', null,
            coalesce(nullif(trim(p_ticket), ''), 'fulfill-held-' || lower(p_environment) || '-sv' || rt.state_version::text),
            'credit purchases held by the fulfilment hold',
            jsonb_build_object('environment', p_environment, 'control', 'fulfill_held_purchases',
                               'fulfilled', v_ok, 'failed', v_failed, 'remaining', v_left));
  end if;
  return jsonb_build_object('environment', p_environment, 'fulfilled', v_ok, 'failed', v_failed, 'remaining', v_left);
end $$;
revoke all on function private.fulfill_held_purchases(int, text, text, text) from public, anon, authenticated, service_role;

-- Client policy of the caller's own environment (shape unchanged).
create or replace function private.get_client_policy()
returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := private.require_uid(); rt private.economy_runtime; st text;
begin
  select * into rt from private.economy_runtime where environment = private.env_of(uid);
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

-- ---------------------------------------------------------------------------
-- L. Removed: automatic conversion and its leaderboard deletion
-- ---------------------------------------------------------------------------
drop function private.mark_test_account(uuid);

-- ---------------------------------------------------------------------------
-- M. Guard: nothing client-callable in `public` is SECURITY DEFINER, and no
--    runtime-control or support function is reachable by a client or by the
--    Edge Function key.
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
    'private.economy_transition(text,bigint,text,text,jsonb,text,text,text)',
    'private.set_economy_control(text,jsonb,bigint,text,text,text,text)',
    'private.economy_reconcile_batch(uuid,integer)',
    'private.economy_resume_activation(integer,text)',
    'private.economy_abort_activation(bigint,text,text,text,text)',
    'private.fulfill_held_purchases(integer,text,text,text)',
    'private.reconcile_legacy_economy(boolean,bigint,bigint,bigint,numeric,text,text,text,text)',
    'private.economy_activation_progress(text)',
    'private.support_resolve_unattributed_iap(bigint,text,text,text,text)',
    'private.support_resolve_environment_mismatch(text,text,text,text,text,text)',
    'private.support_allow_sandbox_identity(text,text,text,text)',
    'private.env_of(uuid)', 'private.same_env(uuid,uuid)'] loop
    if has_function_privilege('authenticated', f, 'EXECUTE') or has_function_privilege('anon', f, 'EXECUTE')
       or has_function_privilege('service_role', f, 'EXECUTE') then
      raise exception '% must be owner-only', f;
    end if;
  end loop;
  if has_function_privilege('authenticated', 'public.edge_account_environment(uuid)', 'EXECUTE')
     or has_function_privilege('anon', 'public.edge_account_environment(uuid)', 'EXECUTE') then
    raise exception 'edge_account_environment must be service-role only';
  end if;
  if exists (select 1 from auth.users u where not exists (
               select 1 from private.account_environment ae where ae.user_id = u.id)) then
    raise exception 'account_environment backfill incomplete';
  end if;
end $check$;
