-- Push containment (1.2.1): stops every push notification. Run only against the
-- confirmed PerfectTap project, as the database owner, with psql variables:
--   -v ON_ERROR_STOP=1 -v operator=… -v ticket=… -v reason='…(>= 10 chars)'
-- Undo: 20261220_push_reenable.sql. Idempotent, one transaction, no row deleted,
-- no secret in this file or in its output.
--
-- Effect, in this order (the order closes the races with live transactions):
--   1. the triggers on public.duel_invitations and public.friend_requests are
--      disabled: invites, requests and rematches work, nothing is queued;
--   2. the circuit breaker is opened without an end: even a direct call of the
--      push-dispatch function claims nothing;
--   3. undelivered rows become 'skipped' (kept for audit), so nothing stale can be
--      sent later; unsent device challenges end and their one-time code is cleared;
--   4. the Vault entry perfecttap_push_dispatch_url is RENAMED to
--      perfecttap_push_dispatch_url__contained: no more network calls;
--   5. the minute job perfecttap-push-dispatch is removed. The daily perfecttap-push-sweep
--      keeps running on purpose: local cleanup (180-day retention), no network call.
-- An alert already handed to Apple cannot be recalled.
--
-- Not touched: devices, preferences, history, the other Vault entries, the function
-- secrets, the push RPCs (a 1.2.1 app can still register or change settings; a new
-- device stays 'pending' until push is re-enabled).
--
-- Fastest stop without psql (Supabase SQL Editor); run this file afterwards:
--   delete from vault.secrets where name = 'perfecttap_push_dispatch_url';
begin;
set local lock_timeout = '10s';
select set_config('pt.operator', :'operator', true), set_config('pt.ticket', :'ticket', true),
       set_config('pt.reason', :'reason', true) \g /dev/null
select private.support_require(current_setting('pt.operator'), current_setting('pt.ticket'), current_setting('pt.reason')) \g /dev/null

do $$
declare v_live uuid; v_old uuid; v_job text; n int;
begin
  if to_regclass('private.push_deliveries') is null then
    raise exception 'push containment: 20261212100000_push_notifications is not applied here; nothing to contain';
  end if;

  -- 1. Waits for writers in flight, so step 3 sees everything they queued.
  alter table public.friend_requests disable trigger friend_requests_push;
  alter table public.duel_invitations disable trigger duel_invitations_push;

  -- 2.
  update private.push_dispatch_state set breaker_open_until = 'infinity', breaker_reason = 'contained' where id = 1;

  -- 3. push_deliveries_challenge_end invalidates the challenge and clears its nonce.
  update private.push_deliveries
     set status = 'skipped', last_reason = 'skipped:contained', claimed_by = null, lease_until = null, updated_at = now()
   where status in ('queued', 'claimed', 'failed_retry');
  get diagnostics n = row_count;
  raise notice 'push containment: % undelivered rows neutralised', n;

  -- 4. Renamed, not deleted, so re-enabling needs no value from the owner.
  if to_regclass('vault.secrets') is not null then
    select id into v_live from vault.secrets where name = 'perfecttap_push_dispatch_url';
    if v_live is not null then
      select id into v_old from vault.secrets where name = 'perfecttap_push_dispatch_url__contained';
      if v_old is not null then   -- a copy of an earlier containment: keep it under its own name
        perform vault.update_secret(v_old, new_name => 'perfecttap_push_dispatch_url__contained_' || v_old);
      end if;
      perform vault.update_secret(v_live, new_name => 'perfecttap_push_dispatch_url__contained');
    end if;
  end if;

  -- 5.
  if to_regclass('cron.job') is not null then
    for v_job in select jobname from cron.job where jobname = 'perfecttap-push-dispatch' loop
      perform cron.unschedule(v_job);
    end loop;
  end if;

  if private.push_dispatch_request('dispatch') is not null then
    raise exception 'push containment: the dispatcher can still be called';
  end if;
  perform private.push_log(null, null, null, null, 'containment:' || current_setting('pt.operator') || ':'
                           || current_setting('pt.ticket') || ':' || current_setting('pt.reason'));
end $$;

select (select count(*) from pg_trigger where tgname in ('duel_invitations_push', 'friend_requests_push') and tgenabled <> 'D') as triggers_on,
       (select count(*) from cron.job where jobname = 'perfecttap-push-dispatch') as dispatch_jobs,
       (select count(*) from vault.secrets where name = 'perfecttap_push_dispatch_url') as dispatch_url_live,
       (select count(*) from private.push_deliveries where status in ('queued', 'claimed', 'failed_retry')) as undelivered,
       (select (private.push_breaker_state()->>'open')::boolean) as breaker_open;   -- expected: 0 0 0 0 t
commit;
