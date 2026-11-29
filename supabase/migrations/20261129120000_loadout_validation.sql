-- ============================================================================
-- 1.2.0 — server validation of the Cosmetic Studio loadout (contract §6,
-- docs/cosmetics/LOADOUT_SYNC_CONTRACT.md §4).
-- ============================================================================
-- `equipped_cosmetics` lives in profile_data.data as {"<slot>": "<item id>"}.
-- Extends the storage-level guard from 20261129100000 (runs on every write to
-- profile_data, in every economy mode), after protected ids were filtered, so
-- it sees the final, server-side ownership:
--   * not an object, or more than 32 keys → the key is ignored (stored value kept)
--   * key absent from the write            → stored value kept (re-validated)
--   * unknown slot                          → entry dropped
--   * value not "<collection>.<slot>"       → entry dropped (id of another slot)
--   * value not owned                       → entry dropped
--   * "default.<slot>"                      → always allowed (Classic defaults)
-- It never adds anything to owned_items. No balance or ownership is changed.
-- Every dropped entry is logged (economy_events kind loadout_sanitized).
-- Deploy: stored loadouts are re-validated once at the end of this file.
-- ============================================================================

create or replace function private.cosmetic_slots()
returns text[] language sql immutable set search_path = '' as $$
  select array['tapButton','tapSound','lifeIcon','tapEffect','perfectEffect','missEffect',
               'lifeLostEffect','gameOverEffect','haptics']
$$;
revoke all on function private.cosmetic_slots() from public, anon, authenticated;

create or replace function private.sanitize_loadout(p_loadout jsonb, p_owned jsonb)
returns jsonb language sql immutable set search_path = '' as $$
  select coalesce(jsonb_object_agg(l.key, l.value), '{}'::jsonb)
  from jsonb_each(p_loadout) l
  where l.key = any(private.cosmetic_slots())
    and jsonb_typeof(l.value) = 'string'
    and (l.value #>> '{}') ~ ('^[a-z0-9_]+\.' || l.key || '$')
    and ((l.value #>> '{}') = 'default.' || l.key
         or (jsonb_typeof(p_owned) = 'array' and p_owned ? (l.value #>> '{}')))
$$;
revoke all on function private.sanitize_loadout(jsonb, jsonb) from public, anon, authenticated;

create or replace function private.profile_data_ownership_guard()
returns trigger
language plpgsql security definer set search_path = '' as $$
declare backed text[]; kept jsonb; removed jsonb;
        prev_loadout jsonb; ec jsonb;
begin
  -- 0. A non-array owned_items is never stored.
  if new.data ? 'owned_items' and jsonb_typeof(new.data->'owned_items') <> 'array' then
    new.data := jsonb_set(new.data, '{owned_items}', '[]'::jsonb);
  end if;
  -- 1. Protected Studio ids (contract §7): only ledger-backed ones survive.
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

  -- 2. Loadout (contract §6), against the ownership decided above.
  if new.data ? 'equipped_cosmetics' or (tg_op = 'UPDATE' and old.data ? 'equipped_cosmetics') then
    ec := new.data->'equipped_cosmetics';
    if ec is null or jsonb_typeof(ec) <> 'object'
       or (select count(*) from jsonb_object_keys(ec)) > 32 then
      ec := case when tg_op = 'UPDATE' then old.data->'equipped_cosmetics' end;
    end if;
    if ec is not null and jsonb_typeof(ec) = 'object' and (select count(*) from jsonb_object_keys(ec)) <= 32 then
      kept := private.sanitize_loadout(ec, new.data->'owned_items');
      -- Logged only when the STORED loadout changes, so re-sending entries that
      -- were already stripped cannot create one event per save.
      -- INSERT ... ON CONFLICT DO UPDATE sanitizes in the INSERT phase (the UPDATE
      -- phase then sees clean data), so compare against the row actually stored.
      prev_loadout := case when tg_op = 'UPDATE' then old.data->'equipped_cosmetics'
                           else (select p.data->'equipped_cosmetics' from private.profile_data p where p.id = new.id) end;
      if kept <> ec and kept is distinct from prev_loadout then
        insert into private.economy_events (user_id, kind, detail)
        values (new.id, 'loadout_sanitized', jsonb_build_object('sent', ec, 'kept', kept, 'op', tg_op,
                'reason', coalesce(nullif(current_setting('perfecttap.strip_reason', true), ''), 'write')));
      end if;
      new.data := jsonb_set(new.data, '{equipped_cosmetics}', kept);
    else
      new.data := new.data - 'equipped_cosmetics';
    end if;
  end if;
  return new;
end $$;
revoke all on function private.profile_data_ownership_guard() from public, anon, authenticated;

-- Deploy-time re-validation of stored loadouts (audited, reason deploy_cleanup).
do $cleanup$
begin
  perform set_config('perfecttap.strip_reason', 'deploy_cleanup', true);
  update private.profile_data pd set data = pd.data where pd.data ? 'equipped_cosmetics';
  perform set_config('perfecttap.strip_reason', '', true);
end $cleanup$;
