-- ============================================================================
-- 1.2.0 — Cosmetic Studio server catalog + atomic bundle purchase + protected
-- Studio ids. Promoted from supabase/proposals/2026112800_cosmetic_studio_catalog.sql
-- (reviewed by the economy session, findings F1–F4 verified, see
-- docs/ECONOMY_RUNTIME_CONTRACT.md §7).
-- ============================================================================
-- Everything is INACTIVE / disabled: no config is activated, no row is enabled,
-- no balance is changed. Activation is an owner action through
-- private.economy_transition (20261129110000_economy_runtime_state.sql).
--
--   1. economy_shop_items primary key (item_id) -> (config_version, item_id) (F4).
--      Verified: no FK references the table, no ON CONFLICT targets (item_id),
--      every reader (purchase_economy_item, server_owned_items, the bundle
--      function, strip_unpaid_cosmetic_items) filters by config_version.
--   2. Inactive config `cosmetic-studio-rc1` (copy of balanced-premium-rc1 +
--      cosmetic_studio: true).
--   3. Catalog rows for the new version (23 copied + 27 Studio items, disabled).
--   4. F1: the 27 Studio ids registered (disabled) under every config, a guard
--      keeps them disabled outside a cosmetic config, strip_unpaid_cosmetic_items.
--   5. private.economy_bundles + 3 bundles (disabled).
--   6. private.purchase_economy_bundle (F2 lock order economy -> profile_data,
--      F3 replay/grant rules). Mode / switch / account gates are added by
--      20261129110000.
--   7. NEW (contract §7): private.protected_item_ids (27 Studio ids + 3 bundle
--      ids) and a BEFORE INSERT/UPDATE trigger on private.profile_data that, in
--      EVERY economy mode and on EVERY write path (save_profile, legacy claim,
--      set_profile_item, direct SQL), removes a protected id from owned_items
--      unless a shop_purchase ledger entry of that player paid for it.
--      Existing ownership of non-Studio items (coin-shop themes, IAP skins) is
--      untouched: those ids never match the protected rule.
-- ============================================================================

-- 1. Per-version catalog key -------------------------------------------------
alter table private.economy_shop_items drop constraint economy_shop_items_pkey;
alter table private.economy_shop_items add primary key (config_version, item_id);

-- Cosmetic Studio item ids: "<collection>.<slot>" (CosmeticItem.makeID).
create or replace function private.is_cosmetic_item_id(p_item_id text)
returns boolean language sql immutable set search_path = '' as $$
  select coalesce(p_item_id ~ '^[a-z0-9_]+\.(tapButton|tapSound|lifeIcon|tapEffect|perfectEffect|missEffect|lifeLostEffect|gameOverEffect|haptics)$', false)
$$;
revoke all on function private.is_cosmetic_item_id(text) from public, anon, authenticated;

-- 2. Inactive config version ---------------------------------------------------
insert into private.economy_configs (version, config, active)
select 'cosmetic-studio-rc1',
       c.config || jsonb_build_object('status', 'candidate_not_approved',
                                      'based_on', 'balanced-premium-rc1',
                                      'cosmetic_studio', true),
       false
from private.economy_configs c
where c.version = 'balanced-premium-rc1'
on conflict (version) do nothing;

-- 4a. Guard: cosmetic rows can be enabled only in a cosmetic config ------------
-- (created before the inserts below so it also covers them). Coerces instead of
-- raising so a blanket `update ... set enabled = true` (ops activation scripts,
-- existing pgTAP suites) keeps working and simply does not sell cosmetics.
create or replace function private.guard_cosmetic_shop_rows()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.enabled and private.is_cosmetic_item_id(new.item_id) and not coalesce((
       select (c.config->>'cosmetic_studio')::boolean from private.economy_configs c
       where c.version = new.config_version), false) then
    new.enabled := false;
  end if;
  return new;
end $$;
revoke all on function private.guard_cosmetic_shop_rows() from public, anon, authenticated;
create trigger economy_shop_items_cosmetic_guard
  before insert or update on private.economy_shop_items
  for each row execute function private.guard_cosmetic_shop_rows();

-- 3. Catalog rows (all disabled) ---------------------------------------------
insert into private.economy_shop_items (item_id, price, config_version, enabled)
select s.item_id, s.price, 'cosmetic-studio-rc1', false
from private.economy_shop_items s
where s.config_version = 'balanced-premium-rc1'
on conflict (config_version, item_id) do nothing;

insert into private.economy_shop_items (item_id, price, config_version, enabled)
select v.item_id, v.price, 'cosmetic-studio-rc1', false
from (values
  ('quack_attack.tapButton', 1000), ('quack_attack.tapSound', 850), ('quack_attack.lifeIcon', 700),
  ('quack_attack.tapEffect', 500),  ('quack_attack.perfectEffect', 700), ('quack_attack.missEffect', 400),
  ('quack_attack.lifeLostEffect', 500), ('quack_attack.gameOverEffect', 500), ('quack_attack.haptics', 350),
  ('purrfect_tap.tapButton', 1000), ('purrfect_tap.tapSound', 850), ('purrfect_tap.lifeIcon', 700),
  ('purrfect_tap.tapEffect', 500),  ('purrfect_tap.perfectEffect', 700), ('purrfect_tap.missEffect', 400),
  ('purrfect_tap.lifeLostEffect', 500), ('purrfect_tap.gameOverEffect', 500), ('purrfect_tap.haptics', 350),
  ('boom_mode.tapButton', 1000), ('boom_mode.tapSound', 850), ('boom_mode.lifeIcon', 700),
  ('boom_mode.tapEffect', 500),  ('boom_mode.perfectEffect', 700), ('boom_mode.missEffect', 400),
  ('boom_mode.lifeLostEffect', 500), ('boom_mode.gameOverEffect', 500), ('boom_mode.haptics', 350)
) as v(item_id, price)
on conflict (config_version, item_id) do nothing;

-- 4b. F1: register the cosmetic ids (disabled) under every other config ------
insert into private.economy_shop_items (item_id, price, config_version, enabled)
select s.item_id, s.price, c.version, false
from private.economy_shop_items s
cross join private.economy_configs c
where s.config_version = 'cosmetic-studio-rc1' and private.is_cosmetic_item_id(s.item_id)
  and c.version <> 'cosmetic-studio-rc1'
on conflict (config_version, item_id) do nothing;

-- ... and under every config version created later (disabled; the guard keeps
-- them disabled unless that config is a cosmetic config).
create or replace function private.register_cosmetic_ids_for_config()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  insert into private.economy_shop_items (item_id, price, config_version, enabled)
  select distinct on (s.item_id) s.item_id, s.price, new.version, false
  from private.economy_shop_items s
  where private.is_cosmetic_item_id(s.item_id)
  order by s.item_id, s.created_at
  on conflict (config_version, item_id) do nothing;
  return new;
end $$;
revoke all on function private.register_cosmetic_ids_for_config() from public, anon, authenticated;
create trigger economy_configs_register_cosmetic_ids
  after insert on private.economy_configs
  for each row execute function private.register_cosmetic_ids_for_config();

-- 4c. Audit / repair helper for unpaid cosmetic ids ------------------------------
-- Lists (dry run, default) or removes cosmetic ids that no shop_purchase ledger
-- entry of the player paid for. Contract §7: a Studio id is legitimately owned
-- ONLY when a shop_purchase ledger delta paid for it, in every economy mode —
-- there is no legitimate "legacy" (pre-activation) Studio ownership, because no
-- coin-priced Studio purchase exists outside the authoritative economy. The
-- profile_data_ownership_guard (section 7) already enforces this on every write;
-- this helper is for audits and should normally find nothing.
-- Lock order per player: economy -> profile_data (L1). Each removal is audited.
create or replace function private.strip_unpaid_cosmetic_items(p_dry_run boolean default true)
returns table (user_id uuid, item_id text, applied boolean)
language plpgsql security definer set search_path = '' as $$
#variable_conflict use_column
declare rec record; x text;
begin
  for rec in
    select pd.id as uid from private.profile_data pd
    where jsonb_typeof(pd.data->'owned_items') = 'array'
      and exists (select 1 from jsonb_array_elements_text(pd.data->'owned_items') t(v)
                  where private.is_cosmetic_item_id(t.v))
    order by pd.id
  loop
    if not p_dry_run then
      insert into private.economy (user_id) values (rec.uid) on conflict (user_id) do nothing;
      perform 1 from private.economy e where e.user_id = rec.uid for update;
      perform 1 from private.profile_data pd where pd.id = rec.uid for update;
    end if;
    for x in
      select t.v from private.profile_data pd, jsonb_array_elements_text(pd.data->'owned_items') t(v)
      where pd.id = rec.uid and private.is_cosmetic_item_id(t.v)
        and not exists (
          select 1 from private.economy_events ev
          where ev.user_id = rec.uid and ev.source = 'shop_purchase'
            and (ev.metadata->>'item_id' = t.v
                 or (jsonb_typeof(ev.metadata->'item_ids') = 'array' and ev.metadata->'item_ids' ? t.v)))
    loop
      if not p_dry_run then
        perform private.set_profile_item(rec.uid, x, false);
        insert into private.economy_events (user_id, kind, detail)
        values (rec.uid, 'cosmetic_unpaid_stripped', jsonb_build_object('item_id', x));
      end if;
      user_id := rec.uid; item_id := x; applied := not p_dry_run;
      return next;
    end loop;
  end loop;
end $$;
revoke all on function private.strip_unpaid_cosmetic_items(boolean) from public, anon, authenticated;
grant execute on function private.strip_unpaid_cosmetic_items(boolean) to service_role;

-- 5. Bundles -----------------------------------------------------------------
create table private.economy_bundles (
  bundle_id      text not null check (bundle_id ~ '^bundle\.[a-z0-9_]+$'),
  config_version text not null references private.economy_configs(version),
  item_ids       text[] not null check (cardinality(item_ids) between 1 and 32),
  price          int not null check (price > 0),
  enabled        boolean not null default false,
  created_at     timestamptz not null default now(),
  primary key (config_version, bundle_id)
);
alter table private.economy_bundles enable row level security;
-- No policies: clients never read or write this table directly.

insert into private.economy_bundles (bundle_id, config_version, item_ids, price, enabled)
select 'bundle.' || c, 'cosmetic-studio-rc1',
       array(select c || '.' || s from unnest(array['tapButton','tapSound','lifeIcon','tapEffect',
             'perfectEffect','missEffect','lifeLostEffect','gameOverEffect','haptics']) s),
       3750, false
from unnest(array['quack_attack','purrfect_tap','boom_mode']) c
on conflict (config_version, bundle_id) do nothing;

-- 6. Atomic bundle purchase --------------------------------------------------
-- Price to complete = round(bundle.price × missing_list_value / total_list_value),
-- clamped to [1, missing_list_value]. Same rule as the client
-- (CosmeticBundlePricing, ios/PerfectTap/Models/ShopItem.swift).
create or replace function private.purchase_economy_bundle(p_user uuid, p_event_key uuid, p_bundle_id text)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare cfg private.economy_configs; b private.economy_bundles; pd private.profile_data;
        e private.economy; prior private.economy_events;
        owned jsonb; n_items int; total bigint; missing text[]; missing_value bigint;
        charge bigint; out jsonb; item text;
begin
  cfg := private.require_active_economy();
  perform private.check_rate(p_user, 'economy_shop_purchase', 30, interval '1 minute');
  if p_event_key is null or coalesce(p_bundle_id, '') = '' then perform private.fail('invalid_payload'); end if;

  select * into b from private.economy_bundles
  where bundle_id = p_bundle_id and enabled and config_version = cfg.version;
  if not found then perform private.fail('item_unavailable'); end if;

  -- Every component must be an enabled shop item of the same config: the
  -- list values come from there, and server_owned_items() then protects them.
  select count(distinct s.item_id), coalesce(sum(s.price), 0) into n_items, total
  from private.economy_shop_items s
  where s.config_version = cfg.version and s.enabled and s.item_id = any(b.item_ids);
  if n_items <> cardinality(b.item_ids) or total <= 0 then perform private.fail('item_unavailable'); end if;

  -- F2 / L1: lock order economy -> profile_data, same as purchase_economy_item.
  insert into private.economy (user_id) values (p_user) on conflict (user_id) do nothing;
  select * into e from private.economy where user_id = p_user for update;
  select * into pd from private.profile_data where id = p_user for update;
  if not found then perform private.fail('profile_required'); end if;

  -- F3 / C1: a replay of the SAME bundle purchase is a duplicate; any other reuse
  -- of the key (another bundle, a single item, a reward) is refused. Checked
  -- before `already_owned`, so a reused key never answers with ownership state.
  select * into prior from private.economy_events where user_id = p_user and event_key = p_event_key;
  if found then
    if prior.source = 'shop_purchase' and prior.metadata->>'bundle_id' = p_bundle_id then
      return jsonb_build_object('status', 'duplicate', 'balance', e.confirmed_balance,
                                'coinDebt', e.coin_debt, 'bundleID', p_bundle_id);
    end if;
    perform private.fail('invalid_payload');
  end if;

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
  -- F3: grant only what was actually paid for.
  if out->>'status' is distinct from 'applied' then perform private.fail('invalid_payload'); end if;

  foreach item in array missing loop
    perform private.set_profile_item(p_user, item, true);
  end loop;
  return out || jsonb_build_object('bundleID', p_bundle_id, 'itemIDs', to_jsonb(missing), 'charged', charge);
end $$;
revoke all on function private.purchase_economy_bundle(uuid, uuid, text) from public, anon, authenticated;

create or replace function private.purchase_economy_bundle_for_caller(p_event_key uuid, p_bundle_id text)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare uid uuid := private.require_uid();
begin
  return private.purchase_economy_bundle(uid, p_event_key, p_bundle_id);
end $$;
revoke all on function private.purchase_economy_bundle_for_caller(uuid, text) from public, anon;

create or replace function public.purchase_economy_bundle(p_event_key uuid, p_bundle_id text)
returns jsonb
language sql volatile security invoker set search_path = '' as $$
  select private.purchase_economy_bundle_for_caller(p_event_key, p_bundle_id)
$$;
revoke all on function public.purchase_economy_bundle(uuid, text) from public, anon;
grant execute on function private.purchase_economy_bundle_for_caller(uuid, text),
  public.purchase_economy_bundle(uuid, text) to authenticated;

-- Explicit grants only. Private tables have RLS and no client table grants.
revoke all on table private.economy_bundles from public, anon, authenticated;

-- 7. Protected Studio ids (contract §7) ---------------------------------------
-- Registered explicitly; the rule below also protects any future
-- "<collection>.<slot>" Studio id and any "bundle.*" id (fail closed), and never
-- the Classic defaults ("default.<slot>").
create table private.protected_item_ids (
  item_id    text primary key,
  kind       text not null check (kind in ('studio_item', 'studio_bundle')),
  created_at timestamptz not null default now()
);
alter table private.protected_item_ids enable row level security;
revoke all on table private.protected_item_ids from public, anon, authenticated;

insert into private.protected_item_ids (item_id, kind)
select item_id, 'studio_item' from private.economy_shop_items
where config_version = 'cosmetic-studio-rc1' and private.is_cosmetic_item_id(item_id)
on conflict (item_id) do nothing;
insert into private.protected_item_ids (item_id, kind)
select bundle_id, 'studio_bundle' from private.economy_bundles where config_version = 'cosmetic-studio-rc1'
on conflict (item_id) do nothing;

do $check$
begin
  if (select count(*) from private.protected_item_ids where kind = 'studio_item') <> 27
     or (select count(*) from private.protected_item_ids where kind = 'studio_bundle') <> 3 then
    raise exception 'protected_item_ids: expected 27 Studio items and 3 bundles';
  end if;
end $check$;

create or replace function private.is_protected_item_id(p_item_id text)
returns boolean language sql stable security definer set search_path = '' as $$
  select coalesce(p_item_id ~ '\.' and p_item_id !~ '^default\.'
    and (private.is_cosmetic_item_id(p_item_id) or p_item_id ~ '^bundle\.'
         or exists (select 1 from private.protected_item_ids where item_id = p_item_id)), false)
$$;
revoke all on function private.is_protected_item_id(text) from public, anon, authenticated;

-- Protected ids a player actually paid for: every coin purchase writes a
-- shop_purchase ledger delta (purchase_economy_item: metadata.item_id,
-- purchase_economy_bundle: metadata.item_ids). Clients cannot write ledger rows.
create index if not exists economy_events_shop_purchase_idx
  on private.economy_events (user_id) where source = 'shop_purchase';

create or replace function private.backed_protected_items(p_user uuid)
returns text[] language sql stable security definer set search_path = '' as $$
  select coalesce(array_agg(distinct x), '{}') from (
    select ev.metadata->>'item_id' as x
    from private.economy_events ev
    where ev.user_id = p_user and ev.source = 'shop_purchase' and ev.kind = 'ledger_delta'
    union all
    select jsonb_array_elements_text(ev.metadata->'item_ids')
    from private.economy_events ev
    where ev.user_id = p_user and ev.source = 'shop_purchase' and ev.kind = 'ledger_delta'
      and jsonb_typeof(ev.metadata->'item_ids') = 'array'
  ) s where x is not null
$$;
revoke all on function private.backed_protected_items(uuid) from public, anon, authenticated;

-- Storage-level guard: runs for every write to profile_data, whatever the
-- economy mode or caller. 20261129120000 extends it with loadout validation.
create or replace function private.profile_data_ownership_guard()
returns trigger
language plpgsql security definer set search_path = '' as $$
declare backed text[]; kept jsonb; removed jsonb;
        prev_loadout jsonb;
begin
  -- A non-array owned_items is never stored (it would hide ids from this guard).
  if new.data ? 'owned_items' and jsonb_typeof(new.data->'owned_items') <> 'array' then
    new.data := jsonb_set(new.data, '{owned_items}', '[]'::jsonb);
  end if;
  if jsonb_typeof(new.data->'owned_items') = 'array' and exists (
       select 1 from jsonb_array_elements_text(new.data->'owned_items') t(x)
       where private.is_protected_item_id(t.x)) then
    backed := private.backed_protected_items(new.id);
    select coalesce(jsonb_agg(t.v order by t.ord) filter (where not private.is_protected_item_id(t.v #>> '{}')
                                                            or (t.v #>> '{}') = any(backed)), '[]'::jsonb),
           coalesce(jsonb_agg(t.v order by t.ord) filter (where private.is_protected_item_id(t.v #>> '{}')
                                                            and not ((t.v #>> '{}') = any(backed))), '[]'::jsonb)
      into kept, removed
    from jsonb_array_elements(new.data->'owned_items') with ordinality t(v, ord);
    if jsonb_array_length(removed) > 0 then
      new.data := jsonb_set(new.data, '{owned_items}', kept);
      insert into private.economy_events (user_id, kind, detail)
      values (new.id, 'protected_items_stripped', jsonb_build_object('removed', removed, 'op', tg_op,
              'reason', coalesce(nullif(current_setting('perfecttap.strip_reason', true), ''), 'write')));
    end if;
  end if;
  return new;
end $$;
revoke all on function private.profile_data_ownership_guard() from public, anon, authenticated;

create trigger profile_data_ownership_guard
  before insert or update on private.profile_data
  for each row execute function private.profile_data_ownership_guard();

-- Deploy-time cleanup (contract §7): existing rows that already hold protected
-- ids are touched with a no-op update so the guard strips them now. Before this
-- migration no ledger purchase of a Studio id can exist, so every such id is
-- unpaid (forged by a modified 1.1.x client). Each strip is audited in
-- private.economy_events (kind protected_items_stripped, reason deploy_cleanup).
-- No other field changes (coins, other items, progress untouched).
-- One DO block = one transaction even when the runner does not wrap the file,
-- so the transaction-local reason is always set for the update.
do $cleanup$
begin
  perform set_config('perfecttap.strip_reason', 'deploy_cleanup', true);
  update private.profile_data pd set data = pd.data
  where jsonb_typeof(pd.data->'owned_items') = 'array'
    and exists (select 1 from jsonb_array_elements_text(pd.data->'owned_items') t(x)
                where private.is_protected_item_id(t.x));
  perform set_config('perfecttap.strip_reason', '', true);
end $cleanup$;
