-- ============================================================================
-- PerfectTap 1.2.1 — APNs push: dispatcher wake-up over pg_net + pg_cron
-- schedules (owner gate O7 steps 9–10, docs/push/PUSH_1.2.1.md §6).
--
-- New migration: 20261212100000_push_notifications.sql is NOT edited.
--
-- Configuration lives ONLY in Supabase Vault and is set by the OWNER
-- (docs/push/OWNER_PUSH_ENABLE_1.2.1.he.md). This file contains no URL, key or
-- secret value. Vault entries, read by name from vault.decrypted_secrets:
--   perfecttap_push_dispatch_url     https://<ref>.supabase.co/functions/v1/push-dispatch
--   perfecttap_push_dispatch_secret  = the PUSH_DISPATCH_SECRET function secret (>= 32 chars)
--   perfecttap_push_dispatch_bearer  OPTIONAL: a JWT for the Functions gateway while
--                                    push-dispatch is deployed with verify_jwt = true
--                                    (sent as Authorization: Bearer)
--
-- Safety:
--   * Until the URL and secret are both present (and the URL is https, the secret
--     >= 32 chars), and pg_net is installed, nothing calls the network:
--     push_wake() falls back to pg_notify exactly as before, and the per-minute
--     tick does nothing. Local stacks and pre-configuration Production stay inert.
--   * pg_net queues the request in net.http_request_queue inside the caller's
--     transaction; its worker sends only committed rows, so a rolled-back
--     friend request / invite never wakes the dispatcher.
--   * A failure to read Vault or queue the request never fails the caller's
--     transaction (client RPCs and triggers): it falls back to pg_notify.
--   * One wake per transaction (transaction-local GUC), however many deliveries
--     the transaction enqueued.
--   * The pg_cron backup tick calls the function only when there is due work,
--     so an idle system makes no invocations.
--   * The daily sweep runs even without Vault ON PURPOSE. It is local SQL, makes
--     no network call and touches only push tables (empty before the first
--     registration) plus pg_cron's own run history. Tying it to Vault would let
--     the kill switch (deleting the URL entry) also stop the clearing of expired
--     plaintext nonces and the 180-day retention (R4, R17).
--   * Queued requests hold the dispatch secret in net.http_request_queue until
--     pg_net's worker sends them (normally at once). See "pg_net table access"
--     below for who can read that table.
--
-- Privileges (R18, same pattern as 20261212100000): the new private.push_*
-- helpers are SECURITY INVOKER, pin search_path = '', and are executable by no
-- client role (nor service_role). They run inside the SECURITY DEFINER trigger
-- and RPC bodies (owner postgres) and inside pg_cron jobs (owner postgres).
-- ============================================================================

-- pg_net (Supabase: preinstalled package, creates schema `net`). Guarded so a
-- Postgres without the package still applies this migration (wake = pg_notify).
do $ext$
begin
  if exists (select 1 from pg_available_extensions where name = 'pg_net')
     and not exists (select 1 from pg_extension where extname = 'pg_net') then
    create extension pg_net with schema extensions;
  end if;
end $ext$;

-- pg_net table access. pg_net grants its tables to PUBLIC. Closing that needs
-- the owner of the tables; on Supabase they belong to supabase_admin, so for the
-- migration role (postgres) a REVOKE is a no-op that only prints warnings. This
-- block therefore revokes where it can, and otherwise leaves a NOTICE and goes
-- on: what then keeps clients out is that anon / authenticated cannot log in to
-- Postgres and `net` is not an exposed API schema (config.toml [api] schemas;
-- checked over REST in tests/upgrade/f_upgrade_1_2_0_to_1_2_1.sh, owner check in
-- the runbook). The secret only wakes the dispatcher; it reads no data.
do $net_acl$
declare t regclass; v_owner oid;
begin
  foreach t in array array[to_regclass('net.http_request_queue'), to_regclass('net._http_response')] loop
    if t is null then continue; end if;
    select relowner into v_owner from pg_class where oid = t;
    if pg_has_role(current_user, v_owner, 'USAGE') then
      execute format('revoke all on table %s from public, anon, authenticated', t);
    else
      raise notice '% belongs to %: client grants cannot be revoked here; keep schema net out of the API',
        t, v_owner::regrole;
    end if;
  end loop;
end $net_acl$;

-- Reads one Vault secret by name; NULL when Vault is absent or the name is not set.
create or replace function private.push_vault_secret(p_name text)
returns text language plpgsql stable set search_path = '' as $$
declare v text;
begin
  if to_regclass('vault.decrypted_secrets') is null then return null; end if;
  execute 'select decrypted_secret from vault.decrypted_secrets where name = $1 order by created_at desc limit 1'
     into v using p_name;
  return nullif(btrim(v), '');
end $$;

-- Queues one POST to push-dispatch ({"task": p_task}) through pg_net and
-- returns its request id, or NULL (nothing queued) when not configured.
-- Raises only on an invalid task; every other failure is the caller's to catch.
create or replace function private.push_dispatch_request(p_task text)
returns bigint language plpgsql volatile set search_path = '' as $$
declare
  v_url text; v_secret text; v_bearer text; v_headers jsonb; v_id bigint;
begin
  if p_task is null or p_task not in ('dispatch', 'sweep') then
    raise exception 'push_dispatch_request: invalid task' using errcode = '22023';
  end if;
  if to_regprocedure('net.http_post(text,jsonb,jsonb,jsonb,integer)') is null then return null; end if;
  v_url := private.push_vault_secret('perfecttap_push_dispatch_url');
  v_secret := private.push_vault_secret('perfecttap_push_dispatch_secret');
  -- Same floor as the function (index.ts answers 503 below 32 chars); https only.
  if v_url is null or v_url !~ '^https://[^/[:space:]]+/' or v_secret is null or char_length(v_secret) < 32 then
    return null;
  end if;
  v_bearer := private.push_vault_secret('perfecttap_push_dispatch_bearer');
  v_headers := jsonb_build_object('Content-Type', 'application/json', 'x-push-dispatch-secret', v_secret);
  if v_bearer is not null then
    v_headers := v_headers || jsonb_build_object('Authorization', 'Bearer ' || v_bearer);
  end if;
  execute 'select net.http_post(url := $1, body := $2, params := $3, headers := $4, timeout_milliseconds := $5)'
     into v_id
    using v_url, jsonb_build_object('task', p_task), '{}'::jsonb, v_headers, 10000;
  return v_id;
end $$;

-- Wake the dispatcher (called by push_issue_challenge and push_enqueue). Replaces
-- the pg_notify-only body of 20261212100000. Never raises.
create or replace function private.push_wake()
returns void language plpgsql volatile set search_path = '' as $$
declare v_id bigint;
begin
  -- One wake per transaction.
  if coalesce(current_setting('perfecttap.push_woken', true), '') = 'on' then return; end if;
  perform set_config('perfecttap.push_woken', 'on', true);
  begin
    v_id := private.push_dispatch_request('dispatch');
  exception when others then
    v_id := null;   -- the wake is best-effort; the minute tick is the backstop
  end;
  if v_id is null then
    perform pg_notify('perfecttap_push', 'wake');
  end if;
end $$;

-- pg_cron backup (every minute): wake the dispatcher only when work is due,
-- i.e. a delivery is ready, a lease expired (the finalizer must run), or an
-- expired challenge still holds its plaintext nonce (R4: cleared at every run).
create or replace function private.push_dispatch_tick()
returns bigint language plpgsql volatile set search_path = '' as $$
begin
  if not exists (select 1 from private.push_deliveries d
                  where (d.status in ('queued', 'failed_retry') and d.next_attempt_at <= now())
                     or (d.status = 'claimed' and d.lease_until <= now()))
     and not exists (select 1 from private.push_challenges c
                      where c.nonce_plain is not null and c.expires_at <= now()) then
    return null;
  end if;
  return private.push_dispatch_request('dispatch');
end $$;

-- pg_cron daily job: push hygiene, then the run history of the two push jobs
-- older than 7 days (the minute tick adds 1440 rows a day and pg_cron never
-- deletes them). Other jobs' history is not touched; a failure there must not
-- undo the sweep.
create or replace function private.push_daily_sweep()
returns jsonb language plpgsql volatile set search_path = '' as $$
declare v jsonb;
begin
  v := private.sweep_push();
  begin
    execute $c$delete from cron.job_run_details d using cron.job j
                where j.jobid = d.jobid and j.jobname in ('perfecttap-push-dispatch', 'perfecttap-push-sweep')
                  and d.end_time < now() - interval '7 days'$c$;
  exception when others then
    raise warning 'push_daily_sweep: cron history not purged (%)', sqlstate;
  end;
  return v;
end $$;

-- Idempotent: cron.schedule(name, …) upserts the job of that name.
create or replace function private.push_schedule_cron()
returns int language plpgsql volatile set search_path = '' as $$
begin
  if not exists (select 1 from pg_extension where extname = 'pg_cron') then return 0; end if;
  execute $c$select cron.schedule('perfecttap-push-dispatch', '* * * * *', 'select private.push_dispatch_tick()')$c$;
  execute $c$select cron.schedule('perfecttap-push-sweep', '41 4 * * *', 'select private.push_daily_sweep()')$c$;
  return 2;
end $$;

do $grants$
declare f text;
begin
  foreach f in array array['push_vault_secret(text)', 'push_dispatch_request(text)', 'push_wake()',
                           'push_dispatch_tick()', 'push_daily_sweep()', 'push_schedule_cron()'] loop
    execute format('revoke all on function private.%s from public, anon, authenticated, service_role', f);
  end loop;
end $grants$;

select private.push_schedule_cron();
