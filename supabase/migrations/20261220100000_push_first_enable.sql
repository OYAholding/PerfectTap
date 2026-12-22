-- ============================================================================
-- PerfectTap 1.2.1 — push: categories on at the FIRST opt-in (owner decision
-- 2026-12-20). New migration: 20261212100000_push_notifications.sql is NOT edited.
--
-- init_push_preferences(): called by the app right after the player turned the
-- main switch on and iOS allowed notifications. It creates the caller's row with
-- the four game categories ON, only when the account has no row yet. An existing
-- row (any choice the player ever made, on any device, including "all off") is
-- never changed, so turning the main switch off and on again resets nothing.
--
-- The table defaults stay false: without this explicit call nothing is on.
-- Marketing: there is no marketing category. A future one must be a new column,
-- default false, with its own consent; it must NOT be added to this function.
-- ============================================================================
create or replace function private.init_push_preferences()
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare uid uuid := private.require_uid(); p private.push_preferences;
begin
  perform private.check_rate(uid, 'push_preferences', 30, interval '1 minute');
  insert into private.push_preferences (user_id, friend_requests, duel_invites, invite_accepted, rematch)
  values (uid, true, true, true, true)
  on conflict (user_id) do nothing;
  select * into strict p from private.push_preferences where user_id = uid;
  return jsonb_build_object('friend_requests', p.friend_requests, 'duel_invites', p.duel_invites,
                            'invite_accepted', p.invite_accepted, 'rematch', p.rematch);
end $$;

create or replace function public.init_push_preferences()
returns jsonb language sql volatile security invoker set search_path = '' as $$
  select private.init_push_preferences() $$;

revoke all on function private.init_push_preferences() from public, anon, authenticated, service_role;
revoke all on function public.init_push_preferences() from public, anon, authenticated, service_role;
grant execute on function private.init_push_preferences() to authenticated;
grant execute on function public.init_push_preferences() to authenticated;

-- The push claim log (180-day abuse history) kept the account id after the account
-- was deleted; every other push table already clears or drops it.
alter table private.push_binding_claims
  add constraint push_binding_claims_user_id_fkey foreign key (user_id)
  references auth.users (id) on delete set null;
create index push_binding_claims_user_idx on private.push_binding_claims (user_id) where user_id is not null;
