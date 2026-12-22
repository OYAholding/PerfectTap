-- 1.2.1 D2 push hardening after independent QA (F_QA_W3 F-D2-3..6), migration
-- 20261212100000. F's adversarial probes (perfect-tap-121-b efd0627,
-- supabase/tests/qa/f_d2_probes.psql P1–P4) are inverted here: each one now
-- asserts the FIXED behaviour. One transaction, so now() is fixed: time passing
-- is simulated by moving stored timestamps into the past.
begin;
create extension if not exists pgtap with schema extensions;
do $$
declare s text;
begin
  select n.nspname into s from pg_extension e join pg_namespace n on n.oid = e.extnamespace where e.extname = 'pgtap';
  perform set_config('search_path', 'public, ' || quote_ident(coalesce(s, 'extensions')), false);
end $$;
select plan(33);

-- ------------------------------------------------------------------ fixtures
insert into auth.users (id, email, aud, role) values
  ('f3000000-0000-0000-0000-00000000000a', 'hvictim@push.local',   'authenticated', 'authenticated'),
  ('f3000000-0000-0000-0000-00000000000c', 'hattacker@push.local', 'authenticated', 'authenticated');
create function pg_temp.as_user(uid uuid) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', uid, 'role', 'authenticated')::text, true);
  select set_config('role', 'authenticated', true);
$$;
create function pg_temp.as_anon() returns void language sql as $$
  select set_config('request.jwt.claims', '{"role":"anon"}', true);
  select set_config('role', 'anon', true);
$$;
create function pg_temp.as_service() returns void language sql as $$
  select set_config('request.jwt.claims', '{"role":"service_role"}', true);
  select set_config('role', 'service_role', true);
$$;
create function pg_temp.as_admin() returns void language sql as $$
  select set_config('role', 'postgres', true);
  select set_config('request.jwt.claims', '', true);
$$;
-- Also retires the attacker's stale pending claims (each test claim uses a fresh
-- installation, and the per-user pending cap of 5 is not under test here).
create function pg_temp.reset_rates() returns void language sql as $$
  delete from private.rate_limits;
  delete from private.push_rate_limits;
  update private.push_installations set created_at = created_at - interval '2 hours';
  update private.push_bindings set state = 'revoked', revoked_at = now(), revoke_reason = 'pending_replaced'
   where state = 'pending' and user_id = 'f3000000-0000-0000-0000-00000000000c';
$$;
create function pg_temp.reg(uid uuid, tok text, env text, inst uuid default null, sec text default null) returns jsonb
language plpgsql as $$
declare r jsonb;
begin
  perform pg_temp.as_user(uid); r := public.register_push_device(tok, env, inst, sec); perform pg_temp.as_admin(); return r;
end $$;
create function pg_temp.confirm_live(uid uuid, inst uuid, sec text, tok text, env text) returns jsonb language plpgsql as $$
declare c record; r jsonb;
begin
  perform pg_temp.as_admin();
  select challenge_id, nonce_plain into c from private.push_challenges
   where token = tok and apns_env = env and consumed_at is null and invalidated_at is null;
  perform pg_temp.as_user(uid); r := public.confirm_push_challenge(c.challenge_id, c.nonce_plain, inst, sec, tok);
  perform pg_temp.as_admin(); return r;
end $$;
create function pg_temp.claim_one(did bigint) returns bigint language plpgsql as $$
declare g bigint;
begin
  perform pg_temp.as_admin();
  update private.push_deliveries set next_attempt_at = now() + interval '1 day' where id <> did and status in ('queued', 'failed_retry');
  update private.push_deliveries set next_attempt_at = now() - interval '1 second' where id = did and status in ('queued', 'failed_retry');
  perform pg_temp.as_service();
  select c.lease_gen into g from public.push_claim_deliveries('hqa', 50) c where c.id = did;
  perform pg_temp.as_admin(); return g;
end $$;
create function pg_temp.svc(sql text) returns jsonb language plpgsql as $$
declare r jsonb;
begin
  perform pg_temp.as_service(); execute sql into r; perform pg_temp.as_admin(); return r;
end $$;
-- Live challenge delivery of (token, env).
create function pg_temp.chal_delivery(tok text, env text) returns bigint language sql as $$
  select d.id from private.push_deliveries d join private.push_challenges c using (challenge_id)
   where c.token = tok and c.apns_env = env and c.consumed_at is null and c.invalidated_at is null
$$;
create function pg_temp.junk_confirm(caller uuid, inst uuid) returns jsonb language plpgsql as $$
declare r jsonb;
begin
  perform pg_temp.as_user(caller);
  r := public.confirm_push_challenge(gen_random_uuid(), repeat('0', 32), inst, repeat('0', 64), repeat('f1', 32));
  perform pg_temp.as_admin(); return r;
end $$;
create function pg_temp.real_confirm(caller uuid, inst uuid, sec text) returns jsonb language plpgsql as $$
declare r jsonb;
begin
  perform pg_temp.as_user(caller);
  r := public.confirm_push_challenge(gen_random_uuid(), repeat('0', 32), inst, sec, repeat('f1', 32));
  perform pg_temp.as_admin(); return r;
end $$;

select pg_temp.as_user('f3000000-0000-0000-0000-00000000000a'); select save_profile('{"username":"h_victim"}'::jsonb);
select pg_temp.as_user('f3000000-0000-0000-0000-00000000000c'); select save_profile('{"username":"h_attacker"}'::jsonb);
select pg_temp.as_admin();
update private.push_dispatch_state set breaker_open_until = null;

-- Victim device (installation Iv) holds token T = 'f1'*32, active in production by PoP.
select pg_temp.reg('f3000000-0000-0000-0000-00000000000a', repeat('f1', 32), 'production') as v \gset
select is((pg_temp.confirm_live('f3000000-0000-0000-0000-00000000000a', (:'v'::jsonb->>'installation_id')::uuid,
                                :'v'::jsonb->>'installation_secret', repeat('f1', 32), 'production'))->>'status',
  'active', 'setup: victim binding active by PoP');

-- =================================================================== F-D2-3 (P1) challenge per (token, env)
select pg_temp.reset_rates();
select pg_temp.reg('f3000000-0000-0000-0000-00000000000c', repeat('f1', 32), 'development') as m \gset
select pg_temp.chal_delivery(repeat('f1', 32), 'development') as mdc \gset
select pg_temp.claim_one(:'mdc') as mg \gset
select is(pg_temp.svc(format('select public.push_revalidate_delivery(%s, %s)', :'mdc', :'mg')) ->> 'apns_env', 'development',
  'F-D2-3: the attacker''s claim gets a challenge addressed to ITS environment');
select pg_temp.svc(format('select public.push_complete_delivery(%s, %s, 400, %L, null, null)', :'mdc', :'mg', 'BadDeviceToken'));
select ok((select invalidated_reason = 'delivery_failed' and nonce_plain is null and consumed_at is null
             from private.push_challenges c join private.push_deliveries d using (challenge_id) where d.id = :'mdc'),
  'F-D2-3 (P1 inverted): a challenge whose only delivery failed is invalidated (delivery_failed), plaintext gone');
-- Victim lost its Keychain (new installation) and re-registers T in the right environment.
select pg_temp.reset_rates();
select pg_temp.reg('f3000000-0000-0000-0000-00000000000a', repeat('f1', 32), 'production') as v2 \gset
select is((select count(*)::int from private.push_deliveries d join private.push_challenges c using (challenge_id)
            where c.token = repeat('f1', 32) and c.apns_env = 'production' and c.consumed_at is null and c.invalidated_at is null
              and d.status = 'queued'), 1,
  'F-D2-3 (P1 inverted): the victim''s fresh claim gets a NEW deliverable challenge, not the dead one');
select is((select event from private.push_binding_claims where binding_id = (:'v2'::jsonb->>'binding_id')::uuid
            order by id desc limit 1), 'challenge_issued', 'F-D2-3: logged as challenge_issued (not challenge_reused)');
select is((pg_temp.confirm_live('f3000000-0000-0000-0000-00000000000a', (:'v2'::jsonb->>'installation_id')::uuid,
                                :'v2'::jsonb->>'installation_secret', repeat('f1', 32), 'production'))->>'status',
  'active', 'F-D2-3: the real holder proves possession at once (no 10-minute blackout)');

-- Environment poisoning while the attacker's challenge is still in flight (token f5).
select pg_temp.reset_rates();
select pg_temp.reg('f3000000-0000-0000-0000-00000000000c', repeat('f5', 32), 'development') as m5 \gset
select pg_temp.reg('f3000000-0000-0000-0000-00000000000a', repeat('f5', 32), 'production') as v5 \gset
select ok((select count(*) = 2 and count(distinct apns_env) = 2 from private.push_challenges
            where token = repeat('f5', 32) and consumed_at is null and invalidated_at is null),
  'F-D2-3: a live challenge in the other environment is not reused: one in-flight challenge per (token, env)');
select pg_temp.chal_delivery(repeat('f5', 32), 'production') as v5d \gset
select pg_temp.claim_one(:'v5d') as v5g \gset
select is(pg_temp.svc(format('select public.push_revalidate_delivery(%s, %s)', :'v5d', :'v5g')) ->> 'apns_env', 'production',
  'F-D2-3: the victim''s challenge is sent in the victim''s environment');
select pg_temp.reg('f3000000-0000-0000-0000-00000000000c', repeat('f5', 32), 'production');
select ok((select count(*) = 1 from private.push_challenges where token = repeat('f5', 32) and apns_env = 'production'
            and consumed_at is null and invalidated_at is null)
          and (select event = 'challenge_reused' from private.push_binding_claims
                where user_id = 'f3000000-0000-0000-0000-00000000000c' order by id desc limit 1),
  'R9 kept: within one environment the in-flight challenge is still reused (no extra push)');
-- A live challenge without any deliverable delivery is never reused (defensive path, token f6).
select pg_temp.reset_rates();
insert into private.push_challenges (token, apns_env, nonce_hash, nonce_plain, expires_at)
values (repeat('f6', 32), 'production', extensions.digest('orphan', 'sha256'), repeat('ab', 16), now() + interval '5 minutes');
select pg_temp.reg('f3000000-0000-0000-0000-00000000000a', repeat('f6', 32), 'production');
select ok((select invalidated_reason = 'delivery_failed' and nonce_plain is null from private.push_challenges
            where token = repeat('f6', 32) and nonce_hash = extensions.digest('orphan', 'sha256'))
          and pg_temp.chal_delivery(repeat('f6', 32), 'production') is not null,
  'F-D2-3: a dead in-flight challenge (no live delivery) is invalidated and a new one issued');

-- =================================================================== F-D2-4 (P2) confirm limiter
select pg_temp.reset_rates();
select lives_ok(format($$ select pg_temp.junk_confirm('f3000000-0000-0000-0000-00000000000c', %L::uuid) from generate_series(1, 30) $$,
                       :'v2'::jsonb->>'installation_id'), 'F-D2-4: 30 junk confirms naming the victim''s installation id');
delete from private.rate_limits;   -- isolate the installation limiter from the attacker's own per-user budget
select lives_ok(format($$ select pg_temp.real_confirm('f3000000-0000-0000-0000-00000000000a', %L::uuid, %L) $$,
                       :'v2'::jsonb->>'installation_id', :'v2'::jsonb->>'installation_secret'),
  'F-D2-4 (P2 inverted): the real device (with its secret) is NOT rate limited by someone else''s junk');
select throws_ok(format($$ select pg_temp.junk_confirm('f3000000-0000-0000-0000-00000000000c', %L::uuid) $$,
                        :'v2'::jsonb->>'installation_id'), 'P0001', 'rate_limited',
  'F-D2-4: the junk sender is still limited on its own (caller, claimed id) key');
select pg_temp.reset_rates();
-- 15 + 15 verified calls from two accounts (the device signed in to either):
-- neither per-user nor per-(caller, claimed id) key reaches 30, only the
-- verified installation key does.
select pg_temp.real_confirm('f3000000-0000-0000-0000-00000000000a', (:'v2'::jsonb->>'installation_id')::uuid,
                            :'v2'::jsonb->>'installation_secret') from generate_series(1, 15);
select pg_temp.real_confirm('f3000000-0000-0000-0000-00000000000c', (:'v2'::jsonb->>'installation_id')::uuid,
                            :'v2'::jsonb->>'installation_secret') from generate_series(1, 15);
select throws_ok(format($$ select pg_temp.real_confirm('f3000000-0000-0000-0000-00000000000a', %L::uuid, %L) $$,
                        :'v2'::jsonb->>'installation_id', :'v2'::jsonb->>'installation_secret'), 'P0001', 'rate_limited',
  'R6 kept: 30 verified confirms per installation per hour');
select pg_temp.reset_rates();

-- =================================================================== F-D2-5 (P3) provider-token errors
update private.apns_provider_token set jwt = 'aaa.bbb.ccc', issued_at = now() - interval '5 minutes', generation = 7,
       refreshing_by = null, refresh_until = null;
select pg_temp.reg('f3000000-0000-0000-0000-00000000000c', repeat('f3', 32), 'production') as m3 \gset
select pg_temp.chal_delivery(repeat('f3', 32), 'production') as p3d \gset
select pg_temp.claim_one(:'p3d') as p3g \gset
select pg_temp.svc(format('select public.push_complete_delivery(%s, %s, 403, %L, null, null)', :'p3d', :'p3g',
                          'InvalidProviderToken')) as p3 \gset
select ok(:'p3'::jsonb->>'class' = 'provider' and :'p3'::jsonb->>'breaker' = 'true' and :'p3'::jsonb->>'released' = 'true'
          and :'p3'::jsonb->>'token_invalid' = 'true' and :'p3'::jsonb->>'revoked' = 'false',
  'F-D2-5: InvalidProviderToken → provider class, breaker, released, token_invalid, no revoke');
select ok((select status = 'queued' and attempts = 0 and last_reason like 'provider:InvalidProviderToken | released'
             from private.push_deliveries where id = :'p3d'),
  'F-D2-5: the delivery attempt is given back (a bad cached JWT is not the delivery''s fault)');
do $$
declare did bigint := (select pg_temp.chal_delivery(repeat('f3', 32), 'production')); g bigint;
begin
  for i in 1..5 loop
    g := pg_temp.claim_one(did);
    perform pg_temp.svc(format('select public.push_complete_delivery(%s, %s, 403, %L, null, null)', did, g, 'ExpiredProviderToken'));
  end loop;
end $$;
select ok((select status = 'queued' and attempts = 0 from private.push_deliveries where id = :'p3d'),
  'F-D2-5: five breaker cycles of token errors never push the delivery to failed_final');
select is(pg_temp.svc($$ select to_jsonb(public.apns_token_invalidate(6, 'InvalidProviderToken')) $$), 'false'::jsonb,
  'F-D2-5: invalidation is fenced on the generation that failed (a newer token is kept)');
select is(pg_temp.svc($$ select to_jsonb(public.apns_token_invalidate(7, 'TooManyProviderTokenUpdates')) $$), 'false'::jsonb,
  'F-D2-5: TooManyProviderTokenUpdates never invalidates (re-signing is what APNs refused)');
select is(pg_temp.svc($$ select to_jsonb(public.apns_token_invalidate(7, 'InvalidProviderToken')) $$), 'true'::jsonb,
  'F-D2-5: InvalidProviderToken drops the cached JWT of that generation');
select ok((select jwt is null and issued_at is not null and generation = 7 from private.apns_provider_token),
  'F-D2-5 (P3 inverted): the rejected JWT is no longer cached');
select ok(pg_temp.svc($$ select public.apns_token_acquire('w2') $$) ? 'wait',
  'F-D2-5: no re-sign within 20 min of the last update (TooManyProviderTokenUpdates floor): wait');
update private.apns_provider_token set issued_at = now() - interval '21 minutes';
select is(pg_temp.svc($$ select public.apns_token_acquire('w2') $$) ->> 'refresh', 'true',
  'F-D2-5: after the floor ONE worker refreshes');
select pg_temp.as_user('f3000000-0000-0000-0000-00000000000c');
select throws_ok($$ select public.apns_token_invalidate(1, 'InvalidProviderToken') $$, '42501', null,
  'R18: authenticated cannot invalidate the provider-token cache');
select pg_temp.as_anon();
select throws_ok($$ select public.apns_token_invalidate(1, 'InvalidProviderToken') $$, '42501', null,
  'R18: anon cannot invalidate the provider-token cache');
select pg_temp.as_admin();
update private.apns_provider_token set jwt = null, issued_at = null, generation = 0, refreshing_by = null, refresh_until = null;
update private.push_dispatch_state set breaker_open_until = null;

-- =================================================================== F-D2-6 (P4) plaintext nonce
select pg_temp.reset_rates();
select pg_temp.reg('f3000000-0000-0000-0000-00000000000c', repeat('f4', 32), 'production') as m4 \gset
select pg_temp.chal_delivery(repeat('f4', 32), 'production') as p4d \gset
update private.push_deliveries set status = 'claimed', attempts = 3, lease_gen = lease_gen + 1, lease_until = now() - interval '1 second'
 where id = :'p4d';
select pg_temp.svc($$ select to_jsonb(public.push_finalize_deliveries()) $$);
select ok((select status from private.push_deliveries where id = :'p4d') = 'failed_final'
          and (select nonce_plain is null and invalidated_reason = 'delivery_failed' from private.push_challenges c
                 join private.push_deliveries d using (challenge_id) where d.id = :'p4d'),
  'F-D2-6 (P4 inverted): the finalizer path clears the plaintext and kills the challenge');
-- Expiry with no other touch: the next dispatcher run (finalize) clears it.
select pg_temp.reset_rates();
select pg_temp.reg('f3000000-0000-0000-0000-00000000000c', repeat('f7', 32), 'production');
update private.push_challenges set expires_at = now() - interval '1 second' where token = repeat('f7', 32);
select pg_temp.svc($$ select to_jsonb(public.push_finalize_deliveries()) $$);
select ok((select bool_and(nonce_plain is null and invalidated_reason = 'expired') from private.push_challenges
            where token = repeat('f7', 32)),
  'F-D2-6: an expired challenge loses its plaintext at the next dispatcher run, not only at the daily sweep');
-- Expiry noticed at revalidation.
select pg_temp.reset_rates();
select pg_temp.reg('f3000000-0000-0000-0000-00000000000c', repeat('f8', 32), 'production');
select pg_temp.chal_delivery(repeat('f8', 32), 'production') as p8d \gset
select pg_temp.claim_one(:'p8d') as p8g \gset
update private.push_challenges set expires_at = now() + interval '10 seconds' where token = repeat('f8', 32);
select is(pg_temp.svc(format('select public.push_revalidate_delivery(%s, %s)', :'p8d', :'p8g')) ->> 'reason', 'challenge_not_live',
  'F-D2-6: a challenge too close to expiry is not sent');
select ok((select nonce_plain is null and invalidated_reason = 'expired' from private.push_challenges where token = repeat('f8', 32))
          and (select status = 'skipped' from private.push_deliveries where id = :'p8d'),
  'F-D2-6: ... its plaintext is cleared and the challenge invalidated in the same call');
-- Every terminal write path, now and in the future: trigger + CHECK.
select pg_temp.reset_rates();
select pg_temp.reg('f3000000-0000-0000-0000-00000000000c', repeat('f9', 32), 'production');
update private.push_challenges set consumed_at = now() where token = repeat('f9', 32);
select ok((select bool_and(nonce_plain is null) from private.push_challenges where token = repeat('f9', 32)),
  'F-D2-6: consuming or invalidating a challenge by ANY statement clears the plaintext (trigger)');
update private.push_challenges set nonce_plain = repeat('cd', 16) where token = repeat('f9', 32);
select ok((select bool_and(nonce_plain is null) from private.push_challenges where token = repeat('f9', 32)),
  'F-D2-6: plaintext cannot be written back onto a terminal challenge');
select ok(exists (select 1 from pg_constraint where conname = 'push_challenges_terminal_no_plain'
                   and conrelid = 'private.push_challenges'::regclass),
  'F-D2-6: CHECK backstop: no plaintext on a consumed or invalidated challenge');

-- Control (R12/R19): the victim's active binding was never touched by any of the above.
select is((select count(*)::int from private.push_bindings where token = repeat('f1', 32) and state = 'active'
             and user_id = 'f3000000-0000-0000-0000-00000000000a'), 1,
  'control: through F-D2-3..6 the victim keeps exactly one active binding for its token');

select * from finish();
rollback;
