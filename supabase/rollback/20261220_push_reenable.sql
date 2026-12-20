-- Re-enables push after 20261220_push_containment.sql. Owner approval required.
-- Run only against the confirmed PerfectTap project, as the database owner, with
--   -v ON_ERROR_STOP=1 -v operator=… -v ticket=… -v reason='…(>= 10 chars)'
-- Idempotent, one transaction, no secret in this file or in its output.
--
-- Only events created AFTER this commit are announced: whatever alert is still
-- undelivered is skipped first. The Vault URL comes back under its name if the
-- containment renamed it; if it was deleted, the last line shows dispatch_url_live = 0
-- and the owner creates it again (OWNER_PUSH_ENABLE_1.2.1.he.md, 3.6).
-- Also puts back the 1.2.1 send_rematch (the 'rematch' marker), which
-- 20261220_avatar_ownership_rollback.sql replaces; nothing else of that rollback
-- is undone here.
begin;
set local lock_timeout = '10s';
select set_config('pt.operator', :'operator', true), set_config('pt.ticket', :'ticket', true),
       set_config('pt.reason', :'reason', true) \g /dev/null
select private.support_require(current_setting('pt.operator'), current_setting('pt.ticket'), current_setting('pt.reason')) \g /dev/null

-- From 20261212100000 (1.2.1), unchanged.
create or replace function private.send_rematch(p_duel_id uuid)
returns public.duel_invitations
language plpgsql security definer set search_path = '' as $$
declare uid uuid := private.require_uid(); d public.duels; opp uuid; inv public.duel_invitations;
begin
  perform private.check_rate(uid, 'duel_invite', 10, interval '1 minute');
  select * into d from public.duels where id = p_duel_id;
  if not found or d.status <> 'completed' or (d.host_id is distinct from uid and d.guest_id is distinct from uid) then
    perform private.fail('duel_not_found');
  end if;
  if d.completed_at < now() - interval '30 days' then perform private.fail('rematch_expired'); end if;
  opp := case when d.host_id = uid then d.guest_id else d.host_id end;
  if opp is null then perform private.fail('player_unavailable'); end if;
  perform set_config('perfecttap.push_invite_kind', 'rematch', true);
  inv := private.invite_to_duel(uid, opp, d.mode);
  perform set_config('perfecttap.push_invite_kind', '', true);
  return inv;
end $$;

do $$
declare v_kept uuid;
begin
  if to_regclass('private.push_deliveries') is null then
    raise exception 'push re-enable: 20261212100000_push_notifications is not applied here';
  end if;
  -- Only when coming from containment: a re-run on live push must not drop fresh alerts.
  -- Recognised by the endless stop: a worker that was mid-send during the containment
  -- can overwrite breaker_reason, and a normal trip never exceeds an hour.
  if exists (select 1 from private.push_dispatch_state where id = 1 and breaker_open_until = 'infinity') then
    update private.push_deliveries
       set status = 'skipped', last_reason = 'skipped:contained', claimed_by = null, lease_until = null, updated_at = now()
     where status in ('queued', 'claimed', 'failed_retry') and purpose = 'alert';
    update private.push_dispatch_state set breaker_open_until = null, breaker_reason = null where id = 1;
  end if;

  alter table public.friend_requests enable trigger friend_requests_push;
  alter table public.duel_invitations enable trigger duel_invitations_push;

  if to_regclass('vault.secrets') is not null
     and not exists (select 1 from vault.secrets where name = 'perfecttap_push_dispatch_url') then
    select id into v_kept from vault.secrets where name = 'perfecttap_push_dispatch_url__contained';
    if v_kept is not null then
      perform vault.update_secret(v_kept, new_name => 'perfecttap_push_dispatch_url');
    end if;
  end if;
  perform private.push_schedule_cron();
  perform private.push_log(null, null, null, null, 'reenable:' || current_setting('pt.operator') || ':'
                           || current_setting('pt.ticket') || ':' || current_setting('pt.reason'));
end $$;

select (select count(*) from pg_trigger where tgname in ('duel_invitations_push', 'friend_requests_push') and tgenabled <> 'D') as triggers_on,
       (select count(*) from cron.job where jobname like 'perfecttap-push-%') as cron_jobs,
       (select count(*) from vault.secrets where name = 'perfecttap_push_dispatch_url') as dispatch_url_live,
       (select (private.push_breaker_state()->>'open')::boolean) as breaker_open;   -- expected: 2 2 1 f
commit;
