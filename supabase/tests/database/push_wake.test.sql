-- 1.2.1 push: dispatcher wake-up over pg_net + pg_cron schedules
-- (migration 20261213100000_push_wake_pg_net.sql, O7 steps 9–10).
-- One transaction, rolled back: the Vault entries created here are dummies
-- (no real URL or secret) and every pg_net request queued here is discarded with
-- the transaction, so nothing is ever sent (pg_net sends committed rows only).
-- Without pg_net (or Vault) in the local image, the queue assertions SKIP with a
-- note; the no-op, privilege and cron assertions still run.
begin;
create extension if not exists pgtap with schema extensions;
do $$
declare s text;
begin
  select n.nspname into s from pg_extension e join pg_namespace n on n.oid = e.extnamespace where e.extname = 'pgtap';
  perform set_config('search_path', 'public, ' || quote_ident(coalesce(s, 'extensions')), false);
end $$;
select plan(45);

-- ------------------------------------------------------------------ helpers
create function pg_temp.has_net() returns boolean language sql as $$
  select to_regclass('net.http_request_queue') is not null
     and to_regprocedure('net.http_post(text,jsonb,jsonb,jsonb,integer)') is not null $$;
create function pg_temp.has_vault() returns boolean language sql as $$
  select to_regclass('vault.decrypted_secrets') is not null
     and exists (select 1 from pg_proc p where p.proname = 'create_secret' and p.pronamespace = to_regnamespace('vault')) $$;
create function pg_temp.queue_count() returns bigint language plpgsql as $$
declare n bigint;
begin
  if not pg_temp.has_net() then return -1; end if;
  execute 'select count(*) from net.http_request_queue' into n;
  return n;
end $$;
-- The request with the given id: {method, url, headers, body}.
create function pg_temp.req(p_id bigint) returns jsonb language plpgsql as $$
declare r jsonb;
begin
  if not pg_temp.has_net() or p_id is null then return null; end if;
  execute 'select jsonb_build_object(''method'', method, ''url'', url, ''headers'', headers,
                                     ''body'', convert_from(body, ''utf8'')::jsonb, ''timeout'', timeout_milliseconds)
             from net.http_request_queue where id = $1' into r using p_id;
  return r;
end $$;
create function pg_temp.last_req() returns jsonb language plpgsql as $$
declare v bigint;
begin
  if not pg_temp.has_net() then return null; end if;
  execute 'select max(id) from net.http_request_queue' into v;
  return pg_temp.req(v);
end $$;
create function pg_temp.vault_set(p_name text, p_value text) returns void language plpgsql as $$
declare v uuid;
begin
  if not pg_temp.has_vault() then return; end if;
  execute 'select id from vault.secrets where name = $1' into v using p_name;
  if v is null then
    execute 'select vault.create_secret($1, $2)' using p_value, p_name;
  else
    execute 'select vault.update_secret($1, $2)' using v, p_value;
  end if;
end $$;
create function pg_temp.vault_del(p_name text) returns void language plpgsql as $$
begin
  if pg_temp.has_vault() then execute 'delete from vault.secrets where name = $1' using p_name; end if;
end $$;
create function pg_temp.rewake() returns void language sql as $$
  select set_config('perfecttap.push_woken', '', true); $$;

-- Dummies only: an unresolvable .invalid host and a non-secret 40-char marker.
\set dummy_url 'https://push-dispatch.invalid/functions/v1/push-dispatch'
\set dummy_secret 'pgtap-dummy-dispatch-secret-not-real-0000'
\set dummy_bearer 'pgtap.dummy.bearer'

-- Start from a clean slate inside this transaction.
select pg_temp.vault_del('perfecttap_push_dispatch_url');
select pg_temp.vault_del('perfecttap_push_dispatch_secret');
select pg_temp.vault_del('perfecttap_push_dispatch_bearer');
delete from private.push_deliveries;
delete from private.push_challenges;

-- ------------------------------------------------------------------ 1. extensions + privileges
select ok(true, 'environment: pg_net ' || case when pg_temp.has_net() then 'present' else 'ABSENT (queue asserts skip)' end
                || ', vault ' || case when pg_temp.has_vault() then 'present' else 'ABSENT (configured asserts skip)' end);
select ok((select bool_and(not p.prosecdef and p.proconfig @> array['search_path=""'])
           from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'private' and p.proname in
             ('push_vault_secret', 'push_dispatch_request', 'push_wake', 'push_dispatch_tick', 'push_daily_sweep', 'push_schedule_cron')),
  'wake helpers are SECURITY INVOKER with search_path=''''');
select is((select count(*)::int from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'private' and p.proname in
             ('push_vault_secret', 'push_dispatch_request', 'push_wake', 'push_dispatch_tick', 'push_daily_sweep', 'push_schedule_cron')),
  6, 'all six wake helpers exist');
select ok(not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace,
                        unnest(array['anon', 'authenticated', 'service_role']) r(role)
                      where n.nspname = 'private' and p.proname in
                        ('push_vault_secret', 'push_dispatch_request', 'push_wake', 'push_dispatch_tick', 'push_daily_sweep', 'push_schedule_cron')
                        and (has_function_privilege(r.role, p.oid, 'EXECUTE') or array_to_string(p.proacl, ',') ~ '(^|,)=X')),
  'wake helpers are executable by no client role (and not by PUBLIC)');
select ok(not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                      where n.nspname = 'private' and p.proname in
                        ('push_vault_secret', 'push_dispatch_request', 'push_wake', 'push_dispatch_tick', 'push_daily_sweep', 'push_schedule_cron')
                        and p.prosrc ~* '(supabase\.co|https?://[a-z0-9])'),
  'no URL literal in any wake helper (configuration comes from Vault only)');

-- ------------------------------------------------------------------ 2. absent configuration = no-op
select is(private.push_vault_secret('perfecttap_push_dispatch_url'), null::text, 'absent: Vault has no dispatch URL');
select pg_temp.queue_count() as q0 \gset
select is(private.push_dispatch_request('dispatch'), null::bigint, 'absent: push_dispatch_request queues nothing (NULL)');
select lives_ok($$ select private.push_wake() $$, 'absent: push_wake does not raise (pg_notify fallback)');
select pg_temp.rewake();
select lives_ok($$ select private.push_wake() $$, 'absent: a second wake does not raise either');
select is(pg_temp.queue_count(), :q0::bigint, 'absent: no http request queued (or pg_net absent: -1 = -1)');
select throws_ok($$ select private.push_dispatch_request('drop table') $$, '22023', null, 'invalid task is refused');
select throws_ok($$ select private.push_dispatch_request(null) $$, '22023', null, 'NULL task is refused');

-- ------------------------------------------------------------------ 3. partial / invalid configuration = still a no-op
select pg_temp.vault_set('perfecttap_push_dispatch_secret', :'dummy_secret');
select is(private.push_dispatch_request('dispatch'), null::bigint, 'secret without URL: nothing queued');
select pg_temp.vault_set('perfecttap_push_dispatch_url', 'http://push-dispatch.invalid/functions/v1/push-dispatch');
select is(private.push_dispatch_request('dispatch'), null::bigint, 'plain-http URL: refused (https only), nothing queued');
select pg_temp.vault_set('perfecttap_push_dispatch_url', :'dummy_url');
select pg_temp.vault_set('perfecttap_push_dispatch_secret', 'short-secret-31-chars-xxxxxxxxx');
select is(private.push_dispatch_request('dispatch'), null::bigint, 'secret under 32 chars: refused like the function, nothing queued');
select pg_temp.vault_del('perfecttap_push_dispatch_url');
select pg_temp.vault_set('perfecttap_push_dispatch_secret', :'dummy_secret');
select is(pg_temp.queue_count(), :q0::bigint, 'partial configuration queued no request');

-- ------------------------------------------------------------------ 4. configured: push_wake enqueues one request
select pg_temp.vault_set('perfecttap_push_dispatch_url', :'dummy_url');
select pg_temp.rewake();
select private.push_wake();
select case when pg_temp.has_net() and pg_temp.has_vault()
  then is(pg_temp.queue_count(), :q0::bigint + 1, 'configured: push_wake queues exactly one pg_net request')
  else skip('pg_net or Vault not installed in this local image: http_request_queue assertion skipped', 1) end;
select case when pg_temp.has_net() and pg_temp.has_vault()
  then is(pg_temp.last_req() - 'headers' - 'timeout',
          jsonb_build_object('method', 'POST', 'url', :'dummy_url', 'body', '{"task": "dispatch"}'::jsonb),
          'configured: POST {"task":"dispatch"} to the Vault URL')
  else skip('pg_net or Vault absent', 1) end;
select case when pg_temp.has_net() and pg_temp.has_vault()
  then is(pg_temp.last_req() -> 'headers',
          jsonb_build_object('Content-Type', 'application/json', 'x-push-dispatch-secret', :'dummy_secret'),
          'configured: x-push-dispatch-secret from Vault, no Authorization without a bearer entry')
  else skip('pg_net or Vault absent', 1) end;
select private.push_wake();
select case when pg_temp.has_net() and pg_temp.has_vault()
  then is(pg_temp.queue_count(), :q0::bigint + 1, 'one wake per transaction: a second push_wake queues nothing more')
  else skip('pg_net or Vault absent', 1) end;

-- Optional gateway bearer + the sweep task.
select pg_temp.vault_set('perfecttap_push_dispatch_bearer', :'dummy_bearer');
select case when pg_temp.has_net() and pg_temp.has_vault()
  then is(pg_temp.req(private.push_dispatch_request('sweep')) #>> '{headers,Authorization}', 'Bearer ' || :'dummy_bearer',
          'bearer entry present: Authorization: Bearer <vault value>')
  else skip('pg_net or Vault absent', 1) end;
select case when pg_temp.has_net() and pg_temp.has_vault()
  then is(pg_temp.last_req() -> 'body', '{"task": "sweep"}'::jsonb, 'sweep task body')
  else skip('pg_net or Vault absent', 1) end;
select pg_temp.vault_del('perfecttap_push_dispatch_bearer');

-- ------------------------------------------------------------------ 5. trigger path: a friend request wakes the dispatcher
insert into auth.users (id, email, aud, role) values
  ('f4000000-0000-0000-0000-00000000000a', 'wake_to@push.local',   'authenticated', 'authenticated'),
  ('f4000000-0000-0000-0000-00000000000b', 'wake_from@push.local', 'authenticated', 'authenticated');
do $$
declare u record;
begin
  for u in select * from (values ('f4000000-0000-0000-0000-00000000000a'::uuid, 'wake_to'),
                                 ('f4000000-0000-0000-0000-00000000000b'::uuid, 'wake_from')) v(id, name) loop
    perform set_config('request.jwt.claims', json_build_object('sub', u.id, 'role', 'authenticated')::text, true);
    perform set_config('role', 'authenticated', true);
    perform public.save_profile(jsonb_build_object('username', u.name));
    perform set_config('role', 'postgres', true);
  end loop;
  perform set_config('request.jwt.claims', '', true);
end $$;
insert into private.push_preferences (user_id, friend_requests) values ('f4000000-0000-0000-0000-00000000000a', true);
insert into private.push_installations (installation_id, secret_hash, created_by)
values ('f4100000-0000-0000-0000-00000000000a', extensions.digest('pgtap-wake', 'sha256'), 'f4000000-0000-0000-0000-00000000000a');
insert into private.push_bindings (binding_id, installation_id, user_id, token, apns_env, state, activated_at)
values ('f4200000-0000-0000-0000-00000000000a', 'f4100000-0000-0000-0000-00000000000a',
        'f4000000-0000-0000-0000-00000000000a', repeat('4a', 32), 'production', 'active', now());
select pg_temp.queue_count() as q1 \gset
select pg_temp.rewake();
select lives_ok($$ insert into public.friend_requests (from_uid, to_uid, from_username)
                  values ('f4000000-0000-0000-0000-00000000000b', 'f4000000-0000-0000-0000-00000000000a', 'wake_from') $$,
  'friend request to a recipient with an active, opted-in binding');
select ok(exists (select 1 from private.push_deliveries where binding_id = 'f4200000-0000-0000-0000-00000000000a'
                   and purpose = 'alert' and status = 'queued'),
  'trigger path: the alert delivery is queued');
select case when pg_temp.has_net() and pg_temp.has_vault()
  then is(pg_temp.queue_count(), :q1::bigint + 1, 'trigger path: the enqueue woke the dispatcher once over pg_net')
  else skip('pg_net or Vault absent', 1) end;

-- ------------------------------------------------------------------ 6. per-minute tick only with due work
select pg_temp.queue_count() as q2 \gset
select case when pg_temp.has_net() and pg_temp.has_vault()
  then isnt(private.push_dispatch_tick(), null::bigint, 'tick: a due queued delivery → one dispatch request')
  else skip('pg_net or Vault absent', 1) end;
update private.push_deliveries set status = 'sent', attempts = 1 where binding_id = 'f4200000-0000-0000-0000-00000000000a';
select is(private.push_dispatch_tick(), null::bigint, 'tick: no due work → nothing queued');
update private.push_deliveries set status = 'failed_retry', next_attempt_at = now() + interval '5 minutes'
 where binding_id = 'f4200000-0000-0000-0000-00000000000a';
select is(private.push_dispatch_tick(), null::bigint, 'tick: a retry that is not yet due → nothing queued');
select pg_temp.vault_del('perfecttap_push_dispatch_url');
update private.push_deliveries set next_attempt_at = now() where binding_id = 'f4200000-0000-0000-0000-00000000000a';
select is(private.push_dispatch_tick(), null::bigint, 'tick: due work but no Vault URL → nothing queued (inert)');
select case when pg_temp.has_net()
  then is(pg_temp.queue_count(), :q2::bigint + case when pg_temp.has_vault() then 1 else 0 end,
          'tick queued exactly the one request with due work and configuration')
  else skip('pg_net absent', 1) end;

-- ------------------------------------------------------------------ 7. pg_cron jobs, idempotent
select case when exists (select 1 from pg_extension where extname = 'pg_cron')
  then is((select array_agg(jobname || ' ' || schedule || ' ' || command order by jobname)::text
             from cron.job where jobname like 'perfecttap-push-%'),
          array['perfecttap-push-dispatch * * * * * select private.push_dispatch_tick()',
                'perfecttap-push-sweep 41 4 * * * select private.push_daily_sweep()']::text,
          'cron: dispatch every minute (tick) and a daily sweep, one job each')
  else skip('pg_cron absent: schedules not registered', 1) end;
select is(private.push_schedule_cron(), case when exists (select 1 from pg_extension where extname = 'pg_cron') then 2 else 0 end,
  're-running the schedule helper succeeds');
select case when exists (select 1 from pg_extension where extname = 'pg_cron')
  then is((select count(*)::int from cron.job where jobname like 'perfecttap-push-%'), 2,
          'cron: re-scheduling is idempotent (still exactly two push jobs)')
  else skip('pg_cron absent', 1) end;

-- ------------------------------------------------------------------ 8. daily sweep: runs without Vault, local only
-- The Vault URL was deleted above (= kill switch): the tick is inert, but the
-- sweep must still clear an expired plaintext nonce.
insert into private.push_challenges (challenge_id, token, apns_env, nonce_hash, nonce_plain, expires_at)
values ('f4300000-0000-0000-0000-00000000000a', repeat('4a', 32), 'production',
        extensions.digest('pgtap-nonce', 'sha256'), repeat('0f', 16), now() - interval '1 minute');
select pg_temp.queue_count() as q3 \gset
select is(private.push_dispatch_tick(), null::bigint, 'kill switch: the tick queues nothing for an expired nonce');
do $$
begin
  if not exists (select 1 from pg_extension where extname = 'pg_cron') then return; end if;
  execute $i$insert into cron.job_run_details (jobid, runid, username, status, end_time)
    select j.jobid, 900000000 + row_number() over (), current_user, 'succeeded', now() - v.age
      from cron.job j, (values (interval '8 days'), (interval '1 day')) v(age)
     where j.jobname in ('perfecttap-push-dispatch', 'perfecttap-daily-cleanup')$i$;
end $$;
select lives_ok($$ select private.push_daily_sweep() $$, 'daily sweep runs without any Vault entry');
select is((select nonce_plain from private.push_challenges where challenge_id = 'f4300000-0000-0000-0000-00000000000a'), null,
  'kill switch: the sweep still clears an expired plaintext nonce (why it is not tied to Vault)');
select is(pg_temp.queue_count(), :q3::bigint, 'the sweep queues no network request');
select case when exists (select 1 from pg_extension where extname = 'pg_cron')
  then is((select array_agg(j.jobname || ' ' || date_part('day', now() - d.end_time) order by j.jobname, d.end_time desc)::text
             from cron.job_run_details d join cron.job j using (jobid) where d.runid >= 900000000),
          array['perfecttap-daily-cleanup 1', 'perfecttap-daily-cleanup 8', 'perfecttap-push-dispatch 1']::text,
          'the sweep purges push job history older than 7 days, and no other job''s')
  else skip('pg_cron absent', 1) end;

-- ------------------------------------------------------------------ 9. who can read the pg_net tables (they hold the secret)
-- Really reads as the role. 'denied' only on insufficient_privilege.
create function pg_temp.read_as(p_role text, p_table text) returns text language plpgsql as $$
declare v text := 'readable';
begin
  perform set_config('role', p_role, true);
  begin
    execute format('select 1 from %s limit 1', p_table);
  exception when insufficient_privilege then v := 'denied';
  end;
  perform set_config('role', 'postgres', true);
  return v;
end $$;
create function pg_temp.can_restrict(p_table text) returns boolean language sql as $$
  select pg_has_role('postgres', relowner, 'USAGE') from pg_class where oid = to_regclass(p_table) $$;
-- On Supabase the owner is supabase_admin and pg_net grants PUBLIC, so the real
-- result is 'readable' and postgres cannot change it. The description carries
-- the result; the assertion fails if the migration could have revoked and did not.
select case when pg_temp.has_net()
  then ok(pg_temp.read_as(r, t) = 'denied' or not pg_temp.can_restrict(t),
          r || ' on ' || t || ': ' || pg_temp.read_as(r, t) || ' at SQL level'
            || case when pg_temp.can_restrict(t) then '' else ' (owner is not postgres: not revocable here)' end)
  else skip('pg_net absent', 1) end
  from unnest(array['anon', 'authenticated']) r, unnest(array['net.http_request_queue', 'net._http_response']) t;
-- So the boundary is reachability: no login, and nothing in an exposed schema leads there.
select is((select count(*)::int from pg_roles where rolname in ('anon', 'authenticated') and not rolcanlogin), 2,
  'anon and authenticated cannot log in to Postgres (API only)');
select is((select string_agg(p.oid::regprocedure::text, ', ') from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname in ('public', 'graphql_public') and p.prosrc ~* '\m(net|vault)\.'
              and (has_function_privilege('anon', p.oid, 'EXECUTE') or has_function_privilege('authenticated', p.oid, 'EXECUTE'))), null,
  'no client-callable function in an exposed schema mentions net. or vault.');
select is((select string_agg(c.oid::regclass::text, ', ') from pg_class c join pg_namespace n on n.oid = c.relnamespace
            where n.nspname in ('public', 'graphql_public') and c.relkind in ('v', 'm')
              and pg_get_viewdef(c.oid) ~* '\m(net|vault)\.'), null,
  'no view in an exposed schema reads net or vault');

select * from finish();
rollback;
