-- ============================================================================
-- PerfectTap 1.2.1 — get_economy_event_status (plan V3 §9.3, D7; addendum §1.4
-- overrides §9.3: VOLATILE, output {status, granted, recorded_at}).
--
-- LOCAL ONLY. Deployment is owner gate O8. A client calling this against a
-- backend without it gets PGRST202 and must treat that as "unavailable".
--
-- Presentation only: tells the signed-in player whether one of THEIR economy
-- event keys (a rewarded-ad SSV event_key, a queued daily/wheel event) has been
-- recorded by the server, so the app can stop showing "Verifying reward…".
--
-- Contract:
--   public.get_economy_event_status(p_event_key uuid) returns jsonb
--     { "status": "applied" | "capped" | "not_found",
--       "granted": <bigint>, "recorded_at": <timestamptz | null> }
--   - auth required (private.require_uid); there is no caller-supplied user id.
--   - only rows with user_id = auth.uid(); a foreign key, an unknown key and a
--     null key all return the same not_found object (no distinction).
--   - `applied` means "recorded once, at some point" (historical). It never
--     means "credited just now"; the app gates celebrations on a live intent.
--   - `duplicate` and `rejected` are part of the app's status vocabulary but are
--     never produced here (C-23): a stateless lookup can only see a stored row.
--     Rolled-back claims (claim_limit, already_claimed, invalid_payload) leave
--     no row and therefore read as not_found (C-8).
--   - mapping, first match wins:
--       private.economy_grants  (user_id, event_key): amount = 0 and capped > 0
--                                → capped (granted 0); otherwise applied (amount)
--       private.economy_events  (user_id, event_key): applied (coalesce(amount,0));
--                                an ad claim stored as `recorded` (amount 0) is
--                                applied with granted 0
--       private.economy_reward_claims (user_id, event_key): applied (granted 0)
--       otherwise                → not_found (granted 0, recorded_at null)
--   - VOLATILE (addendum §1.4): private.check_rate upserts private.rate_limits,
--     60 calls per minute per user ('economy_event_status'). That is the ONLY
--     write. No economy table is written or locked, no private.economy row is
--     created, and require_active_economy / economy_runtime_share are not used.
--   - shape: SECURITY INVOKER wrapper in public → SECURITY DEFINER body in
--     private, both with search_path = '' (project pattern, 20261112100328).
--     EXECUTE: authenticated only (PUBLIC, anon and service_role revoked).
-- ============================================================================

create or replace function private.get_economy_event_status(p_event_key uuid)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  uid uuid := private.require_uid();
  g_amount bigint;
  g_capped bigint;
  g_at timestamptz;
  e_amount bigint;
  e_at timestamptz;
  c_at timestamptz;
begin
  perform private.check_rate(uid, 'economy_event_status', 60, interval '1 minute');

  if p_event_key is not null then
    select g.amount, g.capped, g.created_at into g_amount, g_capped, g_at
    from private.economy_grants g
    where g.user_id = uid and g.event_key = p_event_key;
    if found then
      if g_amount = 0 and g_capped > 0 then
        return jsonb_build_object('status', 'capped', 'granted', 0, 'recorded_at', g_at);
      end if;
      return jsonb_build_object('status', 'applied', 'granted', g_amount, 'recorded_at', g_at);
    end if;

    select coalesce(e.amount, 0), e.created_at into e_amount, e_at
    from private.economy_events e
    where e.user_id = uid and e.event_key = p_event_key
    order by e.id
    limit 1;
    if found then
      return jsonb_build_object('status', 'applied', 'granted', greatest(e_amount, 0), 'recorded_at', e_at);
    end if;

    select c.created_at into c_at
    from private.economy_reward_claims c
    where c.user_id = uid and c.event_key = p_event_key;
    if found then
      return jsonb_build_object('status', 'applied', 'granted', 0, 'recorded_at', c_at);
    end if;
  end if;

  return jsonb_build_object('status', 'not_found', 'granted', 0, 'recorded_at', null);
end $$;

create or replace function public.get_economy_event_status(p_event_key uuid)
returns jsonb
language sql
volatile
security invoker
set search_path = ''
as $$
  select private.get_economy_event_status(p_event_key)
$$;

revoke all on function private.get_economy_event_status(uuid) from public, anon, service_role;
grant execute on function private.get_economy_event_status(uuid) to authenticated;
revoke all on function public.get_economy_event_status(uuid) from public, anon, service_role;
grant execute on function public.get_economy_event_status(uuid) to authenticated;

comment on function public.get_economy_event_status(uuid) is
  '1.2.1 presentation-only status of the caller''s own economy event key: {status, granted, recorded_at}. Writes only private.rate_limits.';
