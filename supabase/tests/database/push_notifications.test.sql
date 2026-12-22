-- 1.2.1 D2 APNs push (20261212100000). Requirements D0_RECHECK R1–R19, R23
-- (F_TEST_MATRIX D2-01..15 reinterpreted for the pending/PoP model).
-- One transaction, so now() is fixed: time passing is simulated by moving
-- stored timestamps into the past. Two-session SKIP LOCKED concurrency is
-- covered by the push-dispatch Deno integration test; here lease fencing is
-- tested deterministically (expired lease → re-claim → stale completion).
begin;
create extension if not exists pgtap with schema extensions;
do $$
declare s text;
begin
  select n.nspname into s from pg_extension e join pg_namespace n on n.oid = e.extnamespace where e.extname = 'pgtap';
  perform set_config('search_path', 'public, ' || quote_ident(coalesce(s, 'extensions')), false);
end $$;
select plan(157);

-- ------------------------------------------------------------------ fixtures
insert into private.sandbox_identity_allowlist (email, ticket, reason, created_by)
values ('sbx@push.local', 'T-PUSH', 'pgtap sandbox identity', 'pgtap');
insert into auth.users (id, email, aud, role) values
  ('d2000000-0000-0000-0000-00000000000a', 'victim@push.local',   'authenticated', 'authenticated'),
  ('d2000000-0000-0000-0000-00000000000b', 'sender@push.local',   'authenticated', 'authenticated'),
  ('d2000000-0000-0000-0000-00000000000c', 'attacker@push.local', 'authenticated', 'authenticated'),
  ('d2000000-0000-0000-0000-00000000000d', 'second@push.local',   'authenticated', 'authenticated'),
  ('d2000000-0000-0000-0000-00000000000e', 'sbx@push.local',      'authenticated', 'authenticated'),
  ('d2000000-0000-0000-0000-00000000000f', 'newdev@push.local',   'authenticated', 'authenticated'),
  ('d2000000-0000-0000-0000-000000000010', 'cap@push.local',      'authenticated', 'authenticated');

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
create function pg_temp.reset_rates() returns void language sql as $$
  delete from private.rate_limits;
  delete from private.push_rate_limits;
  update private.push_installations set created_at = created_at - interval '2 hours';
$$;
create function pg_temp.reg(uid uuid, tok text, inst uuid default null, sec text default null) returns jsonb
language plpgsql as $$
declare r jsonb;
begin
  perform pg_temp.as_user(uid);
  r := public.register_push_device(tok, 'production', inst, sec);
  perform pg_temp.as_admin();
  return r;
end $$;
-- The device holding `tok` received the live challenge push and reports it.
create function pg_temp.confirm(uid uuid, inst uuid, sec text, tok text) returns jsonb language plpgsql as $$
declare c record; r jsonb;
begin
  perform pg_temp.as_admin();
  select challenge_id, nonce_plain into c from private.push_challenges
   where token = tok and consumed_at is null and invalidated_at is null;
  perform pg_temp.as_user(uid);
  r := public.confirm_push_challenge(c.challenge_id, c.nonce_plain, inst, sec, tok);
  perform pg_temp.as_admin();
  return r;
end $$;
create function pg_temp.state(b uuid) returns text language sql as $$
  select state || coalesce(':' || revoke_reason, '') from private.push_bindings where binding_id = b
$$;
create function pg_temp.svc_reval(id bigint, gen bigint) returns jsonb language plpgsql as $$
declare r jsonb;
begin
  perform pg_temp.as_service(); r := public.push_revalidate_delivery(id, gen); perform pg_temp.as_admin(); return r;
end $$;
create function pg_temp.svc_complete(id bigint, gen bigint, http int, reason text, ts_ms bigint default null) returns jsonb
language plpgsql as $$
declare r jsonb;
begin
  perform pg_temp.as_service();
  r := public.push_complete_delivery(id, gen, http, reason, case when http = 200 then 'apns-id-1' end, ts_ms);
  perform pg_temp.as_admin();
  return r;
end $$;
-- Claim exactly the given delivery (everything else is pushed into the future).
create function pg_temp.claim_one(did bigint, worker text) returns bigint language plpgsql as $$
declare g bigint;
begin
  perform pg_temp.as_admin();
  update private.push_deliveries set next_attempt_at = now() + interval '1 day'
   where id <> did and status in ('queued', 'failed_retry');
  update private.push_deliveries set next_attempt_at = now() - interval '1 second'
   where id = did and status in ('queued', 'failed_retry');
  perform pg_temp.as_service();
  select c.lease_gen into g from public.push_claim_deliveries(worker, 50) c where c.id = did;
  perform pg_temp.as_admin();
  return g;
end $$;
create function pg_temp.alert_for(kind text, src uuid, b uuid) returns bigint language sql as $$
  select d.id from private.push_deliveries d join private.push_outbox o on o.id = d.outbox_id
   where o.kind = kind and o.source_id = src and d.binding_id = b
$$;

-- Profiles, a friendship pair (victim <-> sender), duels for invites.
select pg_temp.as_user('d2000000-0000-0000-0000-00000000000a'); select save_profile('{"username":"victim_v"}'::jsonb);
select pg_temp.as_user('d2000000-0000-0000-0000-00000000000b'); select save_profile('{"username":"sender_b"}'::jsonb);
select pg_temp.as_user('d2000000-0000-0000-0000-00000000000c'); select save_profile('{"username":"attacker_m"}'::jsonb);
select pg_temp.as_user('d2000000-0000-0000-0000-00000000000e'); select save_profile('{"username":"sbx_user"}'::jsonb);
select pg_temp.as_admin();
insert into public.friendships (user_a, user_b) values ('d2000000-0000-0000-0000-00000000000a', 'd2000000-0000-0000-0000-00000000000b');
insert into private.push_preferences (user_id, friend_requests, duel_invites, invite_accepted, rematch) values
  ('d2000000-0000-0000-0000-00000000000a', true, true, true, true),
  ('d2000000-0000-0000-0000-00000000000b', true, true, true, true),
  ('d2000000-0000-0000-0000-00000000000c', true, true, true, true),
  ('d2000000-0000-0000-0000-00000000000d', true, true, true, true);
create function pg_temp.invite(from_uid uuid, to_uid uuid, expires interval default interval '10 minutes') returns uuid
language plpgsql as $$
declare did uuid; iid uuid;
begin
  -- Earlier invitations lie in the past: the flood guard has its own test (push_flood).
  update private.push_outbox set created_at = created_at - interval '1 hour' where kind in ('invite', 'rematch');
  update public.duel_invitations set status = 'expired'
   where status = 'pending' and least(duel_invitations.from_uid, duel_invitations.to_uid) = least(invite.from_uid, invite.to_uid)
     and greatest(duel_invitations.from_uid, duel_invitations.to_uid) = greatest(invite.from_uid, invite.to_uid);
  insert into public.duels (code, mode, status, host_id, host_name)
  values (upper(substr(md5(random()::text), 1, 6)), 'duel', 'waiting', from_uid, 'host')
  returning id into did;
  insert into public.duel_invitations (from_uid, to_uid, from_username, to_username, duel_id, duel_code, mode, expires_at)
  values (from_uid, to_uid, (select username from public.profiles where id = from_uid),
          (select username from public.profiles where id = to_uid), did, 'X', 'duel', now() + expires)
  returning id into iid;
  return iid;
end $$;

-- =================================================================== R18 catalog / privileges
select is((select count(*)::int from pg_class c join pg_namespace n on n.oid = c.relnamespace
           where n.nspname = 'private' and c.relkind = 'r' and c.relname in
             ('push_installations', 'push_bindings', 'push_token_proofs', 'push_challenges', 'push_preferences',
              'push_outbox', 'push_deliveries', 'apns_provider_token', 'push_dispatch_state',
              'push_binding_claims', 'push_rate_limits')), 11, 'R1/R18: the 11 push tables exist in private');
select ok((select bool_and(c.relrowsecurity) from pg_class c join pg_namespace n on n.oid = c.relnamespace
           where n.nspname = 'private' and c.relkind = 'r' and (c.relname like 'push\_%' or c.relname like 'apns\_%')),
  'R18: RLS on every push table');
select ok(not exists (select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace,
                        unnest(array['anon', 'authenticated', 'service_role']) r(role),
                        unnest(array['SELECT', 'INSERT', 'UPDATE', 'DELETE']) p(priv)
                      where n.nspname = 'private' and c.relkind = 'r'
                        and (c.relname like 'push\_%' or c.relname like 'apns\_%')
                        and has_table_privilege(r.role, c.oid, p.priv)),
  'R18 (relacl): no table privilege for anon, authenticated or service_role on any push table');
select ok(not exists (select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace
                      where n.nspname = 'private' and (c.relname like 'push\_%' or c.relname like 'apns\_%')
                        and c.relacl is not null and array_to_string(c.relacl, ',') ~ '(^|,)=|anon=|authenticated=|service_role='),
  'R18 (relacl): no ACL entry for PUBLIC or a client role, sequences included');
select ok((select bool_and(p.prosecdef and p.proconfig @> array['search_path=""'])
           from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'private' and p.proname in
             ('register_push_device', 'confirm_push_challenge', 'unregister_push_device', 'set_push_preferences',
              'get_push_preferences', 'init_push_preferences', 'set_push_lock_screen_names', 'claim_push_deliveries', 'revalidate_push_delivery',
              'complete_push_delivery', 'release_push_delivery', 'finalize_push_deliveries', 'sweep_push',
              'apns_token_acquire', 'apns_token_store', 'apns_token_invalidate', 'push_breaker_trip', 'push_breaker_state',
              'push_pop_stats', 'push_on_duel_invitation', 'push_on_friend_request')),
  'R18: every push entry point is SECURITY DEFINER with search_path=''''');
select ok((select bool_and(p.proconfig @> array['search_path=""'])
           from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'private' and (p.proname like 'push\_%' or p.proname like 'apns\_%')),
  'R18: every private push helper pins search_path=''''');
select ok((select bool_and(not p.prosecdef and p.proconfig @> array['search_path=""'])
           from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname in
             ('register_push_device', 'confirm_push_challenge', 'unregister_push_device', 'set_push_preferences',
              'get_push_preferences', 'init_push_preferences', 'set_push_lock_screen_names', 'push_claim_deliveries', 'push_revalidate_delivery',
              'push_complete_delivery', 'push_release_delivery', 'push_finalize_deliveries', 'push_sweep',
              'apns_token_acquire', 'apns_token_store', 'apns_token_invalidate', 'push_breaker_trip', 'push_breaker_state',
              'push_pop_stats')),
  'R18: public wrappers are SECURITY INVOKER with search_path=''''');
select ok((select bool_and(has_function_privilege('authenticated', p.oid, 'EXECUTE')
                           and not has_function_privilege('anon', p.oid, 'EXECUTE')
                           and not has_function_privilege('service_role', p.oid, 'EXECUTE')
                           and array_to_string(p.proacl, ',') !~ '(^|,)=X')
           from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname in ('public', 'private') and p.proname in
             ('register_push_device', 'confirm_push_challenge', 'unregister_push_device', 'set_push_preferences',
              'get_push_preferences', 'init_push_preferences', 'set_push_lock_screen_names')),
  'R18 (proacl): client RPCs (wrapper and body) are executable by authenticated only');
select ok((select bool_and(has_function_privilege('service_role', p.oid, 'EXECUTE')
                           and not has_function_privilege('authenticated', p.oid, 'EXECUTE')
                           and not has_function_privilege('anon', p.oid, 'EXECUTE')
                           and array_to_string(p.proacl, ',') !~ '(^|,)=X')
           from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where (n.nspname = 'public' and p.proname in ('push_claim_deliveries', 'push_revalidate_delivery',
                    'push_complete_delivery', 'push_release_delivery', 'push_finalize_deliveries', 'push_sweep',
                    'apns_token_acquire', 'apns_token_store', 'apns_token_invalidate', 'push_breaker_trip',
                    'push_breaker_state', 'push_pop_stats'))
              or (n.nspname = 'private' and p.proname in ('claim_push_deliveries', 'revalidate_push_delivery',
                    'complete_push_delivery', 'release_push_delivery', 'finalize_push_deliveries', 'sweep_push',
                    'apns_token_acquire', 'apns_token_store', 'apns_token_invalidate', 'push_breaker_trip',
                    'push_breaker_state', 'push_pop_stats'))),
  'R18/R15 (proacl): dispatcher RPCs, provider-token cache included, are service_role only');
select ok(not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace,
                        unnest(array['anon', 'authenticated', 'service_role']) r(role)
                      where n.nspname = 'private' and p.proname in
                        ('push_ct_equal', 'push_log', 'push_check_rate', 'push_verify_installation', 'push_lock_token',
                         'push_wake', 'push_category_enabled', 'push_same_env', 'push_binding_eligible',
                         'push_enforce_device_cap', 'push_issue_challenge', 'push_enqueue', 'push_flooded', 'push_skip',
                         'push_token_hash_prefix', 'push_on_duel_invitation', 'push_on_friend_request',
                         'push_challenge_scrub_nonce', 'push_on_challenge_delivery_end')
                        and has_function_privilege(r.role, p.oid, 'EXECUTE')),
  'R18 (proacl): internal helpers and trigger functions are executable by no client role');
select ok(not exists (select 1 from pg_publication_tables where schemaname = 'private'
                        and (tablename like 'push%' or tablename like 'apns%')),
  'R18: no push table in a Realtime publication');
select pg_temp.as_anon();
select throws_ok($$ select public.register_push_device(repeat('ab', 32), 'production') $$, '42501', null,
  'R18: anon cannot register');
select pg_temp.as_user('d2000000-0000-0000-0000-00000000000a');
select throws_ok($$ select * from public.push_claim_deliveries('w', 1) $$, '42501', null,
  'R18: authenticated cannot claim deliveries');
select throws_ok($$ select public.apns_token_acquire('w') $$, '42501', null,
  'R15: authenticated cannot read the provider-token cache through the RPC');
select throws_ok($$ select jwt from private.apns_provider_token $$, '42501', null,
  'R15: authenticated cannot select the provider-token table');
select throws_ok($$ select nonce_plain from private.push_challenges $$, '42501', null,
  'R4: authenticated cannot read challenge nonces');
select pg_temp.as_service();
select throws_ok($$ select jwt from private.apns_provider_token $$, '42501', null,
  'R15: even service_role reads the provider token only through apns_token_acquire');
select pg_temp.as_admin();

-- =================================================================== R1/R2/R10 registration
select pg_temp.reg('d2000000-0000-0000-0000-00000000000a', repeat('a1', 32)) as r1 \gset
select (:'r1'::jsonb ->> 'installation_id') as a_inst, (:'r1'::jsonb ->> 'installation_secret') as a_sec,
       (:'r1'::jsonb ->> 'binding_id') as a_b1 \gset
select ok(:'a_sec' ~ '^[0-9a-f]{64}$' and :'r1'::jsonb ->> 'state' = 'pending',
  'R2/R3: first registration returns a 256-bit secret once and a PENDING binding');
select ok((select secret_hash = extensions.digest(decode(:'a_sec', 'hex'), 'sha256') from private.push_installations
           where installation_id = :'a_inst'::uuid)
          and not exists (select 1 from private.push_installations where encode(secret_hash, 'hex') = :'a_sec'),
  'R2: only sha256(secret) is stored');
select ok(not (:'r1'::jsonb ?| array['nonce', 'challenge_id', 'token']), 'R4: register never returns a nonce or challenge id');
select throws_ok($$ select pg_temp.reg('d2000000-0000-0000-0000-00000000000a', 'zz' || repeat('0', 62)) $$,
  'P0001', 'invalid_push_token', 'R10: non-hex token rejected');
select throws_ok($$ select pg_temp.reg('d2000000-0000-0000-0000-00000000000a', repeat('a', 63)) $$,
  'P0001', 'invalid_push_token', 'R10: odd-length token rejected');
select throws_ok($$ select pg_temp.reg('d2000000-0000-0000-0000-00000000000a', repeat('a', 32)) $$,
  'P0001', 'invalid_push_token', 'R10: short token rejected');
select pg_temp.as_user('d2000000-0000-0000-0000-00000000000a');
select throws_ok($$ select public.register_push_device(repeat('ab', 32), 'staging') $$,
  'P0001', 'invalid_apns_env', 'apns_env must be development or production');
select pg_temp.as_admin();
select isnt((pg_temp.reg('d2000000-0000-0000-0000-00000000000a', repeat('f9', 32), :'a_inst'::uuid, repeat('0', 64)))->>'installation_id',
  null::text, 'R2: installation_id with a wrong secret is treated as a first registration (new installation)');
select ok((select count(*) = 1 from private.push_challenges where token = repeat('a1', 32))
          and (select count(*) = 1 from private.push_deliveries d join private.push_challenges c using (challenge_id)
               where c.token = repeat('a1', 32) and d.purpose = 'challenge'),
  'R4: a pending claim enqueues one challenge delivery');
select pg_temp.invite('d2000000-0000-0000-0000-00000000000b', 'd2000000-0000-0000-0000-00000000000a') as inv0 \gset
select ok(exists (select 1 from private.push_outbox where kind = 'invite' and source_id = :'inv0'::uuid)
          and not exists (select 1 from private.push_deliveries where binding_id = :'a_b1'::uuid and purpose = 'alert'),
  'R3: no alert delivery for a pending binding');
select is((pg_temp.confirm('d2000000-0000-0000-0000-00000000000a', :'a_inst'::uuid, :'a_sec', repeat('a1', 32)))->>'status',
  'active', 'R5: the device that holds the token echoes the nonce and its own pending binding becomes active');
select ok(pg_temp.state(:'a_b1'::uuid) = 'active'
          and (select installation_id from private.push_token_proofs where token = repeat('a1', 32)) = :'a_inst'::uuid,
  'R5/R7: binding active, proof recorded for the reporting installation');
select is((select nonce_plain from private.push_challenges where token = repeat('a1', 32) and consumed_at is not null),
  null, 'R4: the plaintext nonce is cleared once the challenge is consumed');
select ok((pg_temp.reg('d2000000-0000-0000-0000-00000000000a', repeat('a1', 32), :'a_inst'::uuid, :'a_sec'))
          = jsonb_build_object('binding_id', :'a_b1', 'state', 'active'),
  'R2: re-registration with id+secret returns the same active binding and never the secret again');
select pg_temp.reset_rates();
select lives_ok(format($$ select pg_temp.reg('d2000000-0000-0000-0000-00000000000a', repeat('a1', 32), %L::uuid, %L)
                  from generate_series(1, 10) $$, :'a_inst', :'a_sec'), 'R10: 10 registrations per hour are allowed');
select throws_ok(format($$ select pg_temp.reg('d2000000-0000-0000-0000-00000000000a', repeat('a1', 32), %L::uuid, %L) $$,
                        :'a_inst', :'a_sec'),
  'P0001', 'rate_limited', 'R10: the 11th registration in an hour is rate limited');
select pg_temp.reset_rates();

-- =================================================================== D2-03 attacker claim (R3, R5, R6)
select pg_temp.reg('d2000000-0000-0000-0000-00000000000c', repeat('a1', 32)) as m1 \gset
select (:'m1'::jsonb ->> 'installation_id') as m_inst, (:'m1'::jsonb ->> 'installation_secret') as m_sec,
       (:'m1'::jsonb ->> 'binding_id') as m_b1 \gset
select ok(:'m1'::jsonb ->> 'state' = 'pending' and pg_temp.state(:'a_b1'::uuid) = 'active',
  'D2-03: attacker claim of the victim token is pending; the victim binding stays active (no contested state)');
select is((select count(*)::int from private.push_bindings where state not in ('pending', 'active', 'revoked')), 0,
  'D2-03: no other binding state exists (no suspension)');
select pg_temp.invite('d2000000-0000-0000-0000-00000000000b', 'd2000000-0000-0000-0000-00000000000a') as inv1 \gset
select ok(pg_temp.alert_for('invite', :'inv1'::uuid, :'a_b1'::uuid) is not null
          and not exists (select 1 from private.push_deliveries where binding_id = :'m_b1'::uuid and purpose = 'alert'),
  'D2-03: the victim keeps receiving; the attacker''s pending claim receives nothing');
select is((pg_temp.confirm('d2000000-0000-0000-0000-00000000000a', :'a_inst'::uuid, :'a_sec', repeat('a1', 32)))->>'status',
  'active', 'R5: the attacker-triggered challenge lands on the victim device, which reports it');
select ok(pg_temp.state(:'m_b1'::uuid) = 'revoked:rejected_pop' and pg_temp.state(:'a_b1'::uuid) = 'active',
  'R5: the claim resolves only by PoP: the attacker is rejected, the victim stays active');
-- Wrong-nonce attempts (R6): the attacker would need the challenge id; even with it, 5 failures invalidate.
select pg_temp.reg('d2000000-0000-0000-0000-00000000000c', repeat('a1', 32), :'m_inst'::uuid, :'m_sec') as m2 \gset
select challenge_id as live_c from private.push_challenges where token = repeat('a1', 32) and consumed_at is null and invalidated_at is null \gset
create function pg_temp.bad_confirm(c uuid, inst uuid, sec text) returns jsonb language plpgsql as $$
declare r jsonb;
begin
  perform pg_temp.as_user('d2000000-0000-0000-0000-00000000000c');
  r := public.confirm_push_challenge(c, repeat('0', 32), inst, sec, repeat('a1', 32));
  perform pg_temp.as_admin();
  return r;
end $$;
select is((pg_temp.bad_confirm(:'live_c'::uuid, :'m_inst'::uuid, :'m_sec'))->>'status', 'rejected', 'R6: a wrong nonce is rejected');
select is((select failed_attempts from private.push_challenges where challenge_id = :'live_c'::uuid), 1,
  'R6: the failed attempt is counted (committed, not rolled back)');
select pg_temp.bad_confirm(:'live_c'::uuid, :'m_inst'::uuid, :'m_sec') from generate_series(1, 4);
select ok((select invalidated_reason = 'too_many_failures' and nonce_plain is null from private.push_challenges
           where challenge_id = :'live_c'::uuid), 'R6: the challenge is invalidated after 5 failures');
select ok(exists (select 1 from private.push_binding_claims where event = 'confirm_bad_nonce'
                   and token_hash_prefix = private.push_token_hash_prefix(repeat('a1', 32)))
          and not exists (select 1 from private.push_binding_claims where token_hash_prefix ~ repeat('a1', 4)),
  'R6/R17: failures are logged with a token hash prefix only');
select pg_temp.reset_rates();
select lives_ok(format($$ select pg_temp.bad_confirm(%L::uuid, %L::uuid, %L) from generate_series(1, 30) $$,
                       :'live_c', :'m_inst', :'m_sec'), 'R6: 30 confirm calls per hour are allowed');
select throws_ok(format($$ select pg_temp.bad_confirm(%L::uuid, %L::uuid, %L) $$, :'live_c', :'m_inst', :'m_sec'),
  'P0001', 'rate_limited', 'R6: confirm calls are rate limited per user and installation');
select pg_temp.reset_rates();
select is((pg_temp.confirm('d2000000-0000-0000-0000-00000000000c', :'m_inst'::uuid, repeat('1', 64), repeat('a1', 32)))->>'status',
  'rejected', 'R5: a confirm without the reporter''s installation secret is rejected');
select pg_temp.as_user('d2000000-0000-0000-0000-00000000000c');
select is(public.unregister_push_device(:'a_b1'::uuid), false, 'R19: the attacker cannot unregister the victim binding');
select pg_temp.as_admin();
select is(pg_temp.state(:'a_b1'::uuid), 'active', 'D2-03: suppression attempts leave the victim active');

-- =================================================================== R9 challenge budgets
select pg_temp.reset_rates();
delete from private.push_challenges where token = repeat('77', 32);
insert into private.push_challenges (token, nonce_hash, triggered_by_user, created_at, expires_at, consumed_at)
select repeat('77', 32), extensions.digest(g::text, 'sha256'), 'd2000000-0000-0000-0000-00000000000b',
       now() - interval '1 hour', now() - interval '50 minutes', now() - interval '55 minutes'
from generate_series(1, 12) g;
select pg_temp.reg('d2000000-0000-0000-0000-00000000000c', repeat('77', 32)) as cap1 \gset
select is((select count(*)::int from private.push_challenges where token = repeat('77', 32)), 12,
  'D2-04/R9: hard per-token cap, 12 challenge pushes per 24 h: no 13th');
select is(:'cap1'::jsonb ->> 'state', 'pending', 'R9: the claim itself stays pending (it can retry after the window)');
update private.push_challenges set created_at = now() - interval '25 hours' where token = repeat('77', 32);
select pg_temp.reg('d2000000-0000-0000-0000-00000000000c', repeat('77', 32),
                   (:'cap1'::jsonb ->> 'installation_id')::uuid, :'cap1'::jsonb ->> 'installation_secret');
select is((select count(*)::int from private.push_challenges where token = repeat('77', 32) and created_at = now()), 1,
  'R9: after the window a new challenge is issued');
select pg_temp.reg('d2000000-0000-0000-0000-00000000000c', repeat('77', 32),
                   (:'cap1'::jsonb ->> 'installation_id')::uuid, :'cap1'::jsonb ->> 'installation_secret');
select is((select count(*)::int from private.push_challenges where token = repeat('77', 32) and created_at = now()), 1,
  'R9: one in-flight challenge per token is reused (no second push in the window)');
-- per (installation, token): 3 per 24 h
update private.push_challenges set invalidated_at = now(), consumed_at = null where token = repeat('77', 32);
insert into private.push_challenges (token, nonce_hash, triggered_by_installation, created_at, expires_at, invalidated_at)
select repeat('77', 32), extensions.digest('i' || g::text, 'sha256'), (:'cap1'::jsonb ->> 'installation_id')::uuid,
       now() - interval '2 hours', now() - interval '110 minutes', now() - interval '110 minutes'
from generate_series(1, 2) g;
select pg_temp.reg('d2000000-0000-0000-0000-00000000000c', repeat('77', 32),
                   (:'cap1'::jsonb ->> 'installation_id')::uuid, :'cap1'::jsonb ->> 'installation_secret');
select is((select count(*)::int from private.push_challenges where token = repeat('77', 32)
            and consumed_at is null and invalidated_at is null), 0,
  'R9: per-(installation, token) re-issue budget of 3 per 24 h');
select ok(exists (select 1 from private.push_binding_claims where event = 'challenge_throttled'),
  'R9: throttled challenges are logged');
-- per user: 10 per 24 h
insert into private.push_challenges (token, nonce_hash, triggered_by_user, created_at, expires_at, invalidated_at)
select repeat('78', 32), extensions.digest('u' || g::text, 'sha256'), 'd2000000-0000-0000-0000-00000000000d',
       now() - interval '3 hours', now() - interval '170 minutes', now() - interval '170 minutes'
from generate_series(1, 10) g;
select pg_temp.reg('d2000000-0000-0000-0000-00000000000d', repeat('79', 32));
select is((select count(*)::int from private.push_challenges where token = repeat('79', 32)), 0,
  'R9: per-user challenge budget of 10 per 24 h');
-- pending caps and new installations per user per hour
select pg_temp.reset_rates();
select lives_ok($$ select pg_temp.reg('d2000000-0000-0000-0000-00000000000c', repeat('5' || g::text, 32)) from generate_series(1, 3) g $$,
  'R9: 3 new installations per user per hour');
select throws_ok($$ select pg_temp.reg('d2000000-0000-0000-0000-00000000000c', repeat('59', 32)) $$, 'P0001', 'rate_limited',
  'R9: the 4th new installation in an hour is refused');
select pg_temp.reset_rates();
select throws_ok($$ select pg_temp.reg('d2000000-0000-0000-0000-00000000000c', repeat('69', 32)) $$, 'P0001', 'rate_limited',
  'R9: per-user pending binding cap (5)');
update private.push_bindings set state = 'revoked', revoked_at = now(), revoke_reason = 'test'
 where user_id = 'd2000000-0000-0000-0000-00000000000c' and state = 'pending';
select pg_temp.reset_rates();

-- =================================================================== R7 account switch on the same device
select pg_temp.reg('d2000000-0000-0000-0000-00000000000d', repeat('a1', 32), :'a_inst'::uuid, :'a_sec') as sw1 \gset
select ok(:'sw1'::jsonb ->> 'state' = 'active' and pg_temp.state(:'a_b1'::uuid) = 'revoked:reassigned',
  'R7: account switch on the device that holds the proof: new active binding, the old one reassigned');
select pg_temp.invite('d2000000-0000-0000-0000-00000000000b', 'd2000000-0000-0000-0000-00000000000a') as inv_sw \gset
select ok(not exists (select 1 from private.push_deliveries d join private.push_outbox o on o.id = d.outbox_id
                      where o.source_id = :'inv_sw'::uuid and d.purpose = 'alert'),
  'account isolation: after the switch the device receives nothing for the previous account');
select isnt(:'sw1'::jsonb ->> 'binding_id', :'a_b1', 'R7/addendum 1.2: reassignment creates a new binding_id');
select pg_temp.reg('d2000000-0000-0000-0000-00000000000a', repeat('a1', 32), :'a_inst'::uuid, :'a_sec') as sw2 \gset
select (:'sw2'::jsonb ->> 'binding_id') as a_b2 \gset
select ok(:'sw2'::jsonb ->> 'state' = 'active' and pg_temp.state((:'sw1'::jsonb ->> 'binding_id')::uuid) = 'revoked:reassigned',
  'R7: switching back is immediate too');
-- Token proven by another installation since then → a fresh challenge is required.
select pg_temp.reg('d2000000-0000-0000-0000-00000000000f', repeat('a1', 32)) as nd \gset
select (:'nd'::jsonb ->> 'installation_id') as n_inst, (:'nd'::jsonb ->> 'installation_secret') as n_sec,
       (:'nd'::jsonb ->> 'binding_id') as n_b1 \gset
select is((pg_temp.confirm('d2000000-0000-0000-0000-00000000000f', :'n_inst'::uuid, :'n_sec', repeat('a1', 32)))->>'status',
  'active', 'Keychain loss / new installation: a fresh claim is activated by PoP');
select ok(pg_temp.state(:'a_b2'::uuid) = 'revoked:superseded_pop' and pg_temp.state(:'n_b1'::uuid) = 'active',
  'R5: the other active binding for the token is revoked superseded_pop in the same transaction');
select is((pg_temp.reg('d2000000-0000-0000-0000-00000000000d', repeat('a1', 32), :'a_inst'::uuid, :'a_sec'))->>'state',
  'pending', 'R7: once superseded, the old installation needs a new challenge even for an account switch');
-- Token rotation: a new token is pending; the old active binding keeps receiving until verified.
select pg_temp.reg('d2000000-0000-0000-0000-00000000000f', repeat('c3', 32), :'n_inst'::uuid, :'n_sec') as rot \gset
select ok(:'rot'::jsonb ->> 'state' = 'pending' and pg_temp.state(:'n_b1'::uuid) = 'active',
  'R7: token rotation creates a pending binding; the old active binding stays until the new one is verified');
select is((pg_temp.confirm('d2000000-0000-0000-0000-00000000000f', :'n_inst'::uuid, :'n_sec', repeat('c3', 32)))->>'status',
  'active', 'R7: the rotated token is activated by its challenge');
select ok(pg_temp.state(:'n_b1'::uuid) = 'revoked:rotated'
          and pg_temp.state((:'rot'::jsonb ->> 'binding_id')::uuid) = 'active',
  'R7: the previous token binding is revoked (rotated) at activation');

-- =================================================================== R8 / D2-06 no promotion on expiry
select pg_temp.reset_rates();
select pg_temp.reg('d2000000-0000-0000-0000-00000000000a', repeat('b2', 32)) as k1 \gset
select (:'k1'::jsonb ->> 'installation_id') as k_inst, (:'k1'::jsonb ->> 'installation_secret') as k_sec,
       (:'k1'::jsonb ->> 'binding_id') as k_b \gset
select pg_temp.confirm('d2000000-0000-0000-0000-00000000000a', :'k_inst'::uuid, :'k_sec', repeat('b2', 32));
update private.push_bindings set last_seen_at = now() - interval '31 days' where binding_id = :'k_b'::uuid;
select pg_temp.reg('d2000000-0000-0000-0000-00000000000c', repeat('b2', 32)) as km \gset
update private.push_bindings set last_seen_at = now() - interval '91 days' where binding_id = :'k_b'::uuid;
update private.push_bindings set created_at = now() - interval '6 days' where binding_id = (:'km'::jsonb ->> 'binding_id')::uuid;
select private.sweep_push();
select ok(pg_temp.state(:'k_b'::uuid) = 'revoked:expired'
          and pg_temp.state((:'km'::jsonb ->> 'binding_id')::uuid) = 'pending'
          and not exists (select 1 from private.push_bindings where token = repeat('b2', 32) and state = 'active'),
  'D2-06/R8: a dormant binding expires; the claimant is NOT promoted (still pending, needs PoP)');
select pg_temp.reg('d2000000-0000-0000-0000-00000000000a', repeat('b2', 32), :'k_inst'::uuid, :'k_sec') as kback \gset
select is(:'kback'::jsonb ->> 'state', 'active',
  'R7/R8: the original installation (unsuperseded proof) returns and is active again');
select is(pg_temp.state((:'km'::jsonb ->> 'binding_id')::uuid), 'pending',
  'R3: the original''s return does not activate the claimant');

-- =================================================================== addendum 1.1 / R19 unregister
select (:'kback'::jsonb ->> 'binding_id') as k_b2 \gset
select pg_temp.as_user('d2000000-0000-0000-0000-00000000000a');
select is(public.unregister_push_device(:'k_b2'::uuid), true, 'R19: online logout unregisters the own active binding');
select pg_temp.as_admin();
select is(pg_temp.state(:'k_b2'::uuid), 'revoked:unregistered', 'R19: revoked with reason unregistered');
select pg_temp.reg('d2000000-0000-0000-0000-00000000000d', repeat('b2', 32), :'k_inst'::uuid, :'k_sec') as kd \gset
select pg_temp.as_user('d2000000-0000-0000-0000-00000000000a');
select is(public.unregister_push_device(:'k_b2'::uuid), false,
  'R19: a deferred (pendingUnregister) call for a binding already gone is a no-op');
select pg_temp.as_admin();
select is(pg_temp.state((:'kd'::jsonb ->> 'binding_id')::uuid), 'active',
  'R19: the deferred unregister never cancels the token''s new owner');
select pg_temp.as_user('d2000000-0000-0000-0000-00000000000a');
select is(public.unregister_push_device((:'kd'::jsonb ->> 'binding_id')::uuid), false,
  'R19: unregister of another user''s binding is a no-op');
select is(public.unregister_push_device((:'km'::jsonb ->> 'binding_id')::uuid), false,
  'R19: unregister only acts on active bindings');
select pg_temp.as_admin();
-- Offline logout: A's binding stays active on the server (the client keeps pendingUnregister) until
-- A unregisters on a later launch, the 30-day eligibility lapses, or the installation registers for B.
select pg_temp.reg('d2000000-0000-0000-0000-00000000000a', repeat('b2', 32), :'k_inst'::uuid, :'k_sec') as koff \gset
select ok(:'koff'::jsonb ->> 'state' = 'active', 'offline logout: binding still active server-side');
select pg_temp.reg('d2000000-0000-0000-0000-00000000000d', repeat('b2', 32), :'k_inst'::uuid, :'k_sec');
select is(pg_temp.state((:'koff'::jsonb ->> 'binding_id')::uuid), 'revoked:reassigned',
  'offline logout: the next registration for the new account on this installation ends the old binding');
select pg_temp.as_user('d2000000-0000-0000-0000-00000000000a');
select is(public.unregister_push_device((:'koff'::jsonb ->> 'binding_id')::uuid), false,
  'offline logout: the late pendingUnregister afterwards is a no-op');
select pg_temp.as_admin();

-- =================================================================== preferences, lock-screen names
select pg_temp.as_user('d2000000-0000-0000-0000-00000000000f');
select is(public.get_push_preferences(null) - 'binding_state',
  '{"rematch": false, "duel_invites": false, "invite_accepted": false, "friend_requests": false, "lock_screen_names": false}'::jsonb,
  'consent: preferences are all off until the player opts in');
select is(public.set_push_preferences(true, true, false, true),
  '{"rematch": true, "duel_invites": true, "invite_accepted": false, "friend_requests": true}'::jsonb,
  'set_push_preferences stores the 4 categories');
select is((public.get_push_preferences((:'rot'::jsonb ->> 'binding_id')::uuid))->>'lock_screen_names', 'false',
  'addendum 1.1: lock_screen_names defaults to false per binding');
select is(public.set_push_lock_screen_names((:'rot'::jsonb ->> 'binding_id')::uuid, true), true,
  'the owner can enable lock-screen names for their binding');
select pg_temp.as_user('d2000000-0000-0000-0000-00000000000c');
select is(public.set_push_lock_screen_names((:'rot'::jsonb ->> 'binding_id')::uuid, false), false,
  'another user cannot change that binding');
select is((public.get_push_preferences((:'rot'::jsonb ->> 'binding_id')::uuid))->>'binding_state', null,
  'another user learns nothing about that binding');
select pg_temp.as_admin();

-- =================================================================== outbox triggers and fan-out
select pg_temp.reset_rates();
-- Fresh devices: victim on token 'aa..' (active), sender on 'bb..' (active).
select pg_temp.reg('d2000000-0000-0000-0000-00000000000a', repeat('aa', 32)) as va \gset
select (:'va'::jsonb ->> 'installation_id') as va_inst, (:'va'::jsonb ->> 'installation_secret') as va_sec,
       (:'va'::jsonb ->> 'binding_id') as va_b \gset
select pg_temp.confirm('d2000000-0000-0000-0000-00000000000a', :'va_inst'::uuid, :'va_sec', repeat('aa', 32));
select pg_temp.reg('d2000000-0000-0000-0000-00000000000b', repeat('bb', 32)) as sb \gset
select (:'sb'::jsonb ->> 'installation_id') as sb_inst, (:'sb'::jsonb ->> 'installation_secret') as sb_sec,
       (:'sb'::jsonb ->> 'binding_id') as sb_b \gset
select pg_temp.confirm('d2000000-0000-0000-0000-00000000000b', :'sb_inst'::uuid, :'sb_sec', repeat('bb', 32));
update public.duel_invitations set status = 'expired' where status = 'pending';
select pg_temp.invite('d2000000-0000-0000-0000-00000000000b', 'd2000000-0000-0000-0000-00000000000a') as inv2 \gset
select ok((select count(*) = 1 from private.push_outbox where kind = 'invite' and source_id = :'inv2'::uuid
            and recipient = 'd2000000-0000-0000-0000-00000000000a' and sender = 'd2000000-0000-0000-0000-00000000000b')
          and pg_temp.alert_for('invite', :'inv2'::uuid, :'va_b'::uuid) is not null,
  'trigger: pending invitation → outbox invite + delivery to the recipient''s active binding');
select ok(not exists (select 1 from private.push_deliveries d join private.push_outbox o on o.id = d.outbox_id
                      join private.push_bindings b on b.binding_id = d.binding_id
                      where o.source_id = :'inv2'::uuid and b.user_id <> 'd2000000-0000-0000-0000-00000000000a'),
  'fan-out targets only the recipient''s bindings');
select is(private.push_enqueue('invite', :'inv2'::uuid, 'd2000000-0000-0000-0000-00000000000a',
                               'd2000000-0000-0000-0000-00000000000b', now() + interval '5 minutes'), null::bigint,
  'outbox ON CONFLICT DO NOTHING: the same (kind, source_id, recipient) is enqueued once');
select pg_temp.as_user('d2000000-0000-0000-0000-00000000000a');
select lives_ok(format($$ select public.accept_duel_invitation(%L) $$, :'inv2'), 'the victim accepts the invite');
select pg_temp.as_admin();
select ok(pg_temp.alert_for('invite_accepted', :'inv2'::uuid, :'sb_b'::uuid) is not null,
  'trigger: accepted → invite_accepted to the sender');
select lives_ok($$ insert into public.friend_requests (from_uid, to_uid, from_username)
                  values ('d2000000-0000-0000-0000-00000000000b', 'd2000000-0000-0000-0000-00000000000c', 'sender_b') $$,
  'friend request sent');
select ok(exists (select 1 from private.push_outbox where kind = 'friend_request'
                   and recipient = 'd2000000-0000-0000-0000-00000000000c'
                   and expires_at = created_at + interval '24 hours'),
  'trigger: pending friend request → outbox friend_request, expiry +24 h');
insert into public.duels (code, mode, status, host_id, host_name, host_score, host_combo, host_submitted_at, guest_id, guest_name,
                          guest_score, guest_combo, guest_submitted_at, completed_at, joined_at)
values ('REM001', 'duel', 'completed', 'd2000000-0000-0000-0000-00000000000b', 'h', 1, 1, now(),
        'd2000000-0000-0000-0000-00000000000a', 'g', 2, 1, now(), now(), now())
returning id as rem_duel \gset
update public.duel_invitations set status = 'expired' where status = 'pending';
select pg_temp.as_user('d2000000-0000-0000-0000-00000000000b');
select (public.send_rematch(:'rem_duel'::uuid)).id as rem_inv \gset
select pg_temp.as_admin();
select ok(exists (select 1 from private.push_outbox where kind = 'rematch' and source_id = :'rem_inv'::uuid),
  'trigger: a rematch invitation is enqueued with kind rematch');
select is(coalesce(current_setting('perfecttap.push_invite_kind', true), ''), '', 'the rematch marker is reset after the call');
-- Category off → no fan-out.
update private.push_preferences set friend_requests = false where user_id = 'd2000000-0000-0000-0000-00000000000a';
insert into public.friend_requests (from_uid, to_uid, from_username)
values ('d2000000-0000-0000-0000-00000000000b', 'd2000000-0000-0000-0000-00000000000a', 'sender_b') returning id as fr_off \gset
select ok(exists (select 1 from private.push_outbox where kind = 'friend_request' and source_id = :'fr_off'::uuid)
          and not exists (select 1 from private.push_deliveries d join private.push_outbox o on o.id = d.outbox_id
                           where o.source_id = :'fr_off'::uuid),
  'category off: outbox row, no delivery');
update private.push_preferences set friend_requests = true where user_id = 'd2000000-0000-0000-0000-00000000000a';
update public.friend_requests set status = 'rejected' where id = :'fr_off'::uuid;
-- 30-day eligibility: a dormant binding is not fanned out to.
update private.push_bindings set last_seen_at = now() - interval '31 days' where binding_id = :'va_b'::uuid;
update public.duel_invitations set status = 'expired' where status = 'pending';
select pg_temp.invite('d2000000-0000-0000-0000-00000000000b', 'd2000000-0000-0000-0000-00000000000a') as inv_dorm \gset
select is(pg_temp.alert_for('invite', :'inv_dorm'::uuid, :'va_b'::uuid), null::bigint,
  'addendum 1.1/R8: no fan-out to a binding not re-registered within 30 days');
update private.push_bindings set last_seen_at = now() where binding_id = :'va_b'::uuid;

-- =================================================================== send-time revalidation (V3 11.4)
update public.duel_invitations set status = 'expired' where status = 'pending';
select pg_temp.invite('d2000000-0000-0000-0000-00000000000b', 'd2000000-0000-0000-0000-00000000000a') as inv3 \gset
select pg_temp.alert_for('invite', :'inv3'::uuid, :'va_b'::uuid) as d3 \gset
select pg_temp.claim_one(:'d3', 'w1') as g3 \gset
select pg_temp.svc_reval(:'d3', :'g3') as rv3 \gset
select ok(:'rv3'::jsonb @> jsonb_build_object('send', true, 'purpose', 'alert', 'kind', 'invite', 'token', repeat('aa', 32),
                                             'source_id', :'inv3', 'binding_id', :'va_b'),
  'revalidate: a live invite is sent; binding_id is returned for recipient_hint (R16)');
select ok(not (:'rv3'::jsonb ? 'sender_name') and not (:'rv3'::jsonb ?| array['user_id', 'email', 'recipient']),
  'R16: no sender name (lock_screen_names off) and no uid/email in what the dispatcher gets');
select pg_temp.svc_complete(:'d3', :'g3', 200, '');
select pg_temp.as_user('d2000000-0000-0000-0000-00000000000a');
select public.set_push_lock_screen_names(:'va_b'::uuid, true);
select pg_temp.as_admin();
update public.duel_invitations set status = 'expired' where status = 'pending';
select pg_temp.invite('d2000000-0000-0000-0000-00000000000b', 'd2000000-0000-0000-0000-00000000000a') as inv4 \gset
select pg_temp.alert_for('invite', :'inv4'::uuid, :'va_b'::uuid) as d4 \gset
select pg_temp.claim_one(:'d4', 'w1') as g4 \gset
select is((pg_temp.svc_reval(:'d4', :'g4'))->>'sender_name', 'sender_b',
  'R16: the username is included only when that binding has lock_screen_names=true');
select pg_temp.svc_complete(:'d4', :'g4', 200, '');
select pg_temp.as_user('d2000000-0000-0000-0000-00000000000a');
select public.set_push_lock_screen_names(:'va_b'::uuid, false);
select pg_temp.as_admin();
-- Expired invite → skipped.
update public.duel_invitations set status = 'expired' where status = 'pending';
select pg_temp.invite('d2000000-0000-0000-0000-00000000000b', 'd2000000-0000-0000-0000-00000000000a') as inv5 \gset
select pg_temp.alert_for('invite', :'inv5'::uuid, :'va_b'::uuid) as d5 \gset
update public.duel_invitations set expires_at = now() + interval '10 seconds' where id = :'inv5'::uuid;
select pg_temp.claim_one(:'d5', 'w1') as g5 \gset
select is((pg_temp.svc_reval(:'d5', :'g5'))->>'reason', 'source_not_pending', 'expired invite (expires_at <= now()+30 s) → not sent');
select is((select status from private.push_deliveries where id = :'d5'), 'skipped', 'expired invite → delivery skipped');
-- Declined between enqueue and send → skipped.
update public.duel_invitations set status = 'expired' where status = 'pending';
select pg_temp.invite('d2000000-0000-0000-0000-00000000000b', 'd2000000-0000-0000-0000-00000000000a') as inv6 \gset
select pg_temp.alert_for('invite', :'inv6'::uuid, :'va_b'::uuid) as d6 \gset
update public.duel_invitations set status = 'rejected' where id = :'inv6'::uuid;
select pg_temp.claim_one(:'d6', 'w1') as g6 \gset
select is((pg_temp.svc_reval(:'d6', :'g6'))->>'reason', 'source_not_pending', 'declined invite → skipped');
-- Blocked after enqueue → skipped.
select pg_temp.invite('d2000000-0000-0000-0000-00000000000b', 'd2000000-0000-0000-0000-00000000000a') as inv7 \gset
select pg_temp.alert_for('invite', :'inv7'::uuid, :'va_b'::uuid) as d7 \gset
insert into public.blocks (blocker, blocked) values ('d2000000-0000-0000-0000-00000000000a', 'd2000000-0000-0000-0000-00000000000b');
select pg_temp.claim_one(:'d7', 'w1') as g7 \gset
select is((pg_temp.svc_reval(:'d7', :'g7'))->>'reason', 'blocked', 'block in either direction → skipped');
delete from public.blocks where blocker = 'd2000000-0000-0000-0000-00000000000a';
-- Category turned off after enqueue → skipped.
update public.duel_invitations set status = 'expired' where status = 'pending';
select pg_temp.invite('d2000000-0000-0000-0000-00000000000b', 'd2000000-0000-0000-0000-00000000000a') as inv8 \gset
select pg_temp.alert_for('invite', :'inv8'::uuid, :'va_b'::uuid) as d8 \gset
update private.push_preferences set duel_invites = false where user_id = 'd2000000-0000-0000-0000-00000000000a';
select pg_temp.claim_one(:'d8', 'w1') as g8 \gset
select is((pg_temp.svc_reval(:'d8', :'g8'))->>'reason', 'category_off', 'category turned off → skipped');
update private.push_preferences set duel_invites = true where user_id = 'd2000000-0000-0000-0000-00000000000a';
-- Environment isolation: a cross-environment outbox row (forced; the social pair guard forbids it) is skipped.
insert into private.push_outbox (kind, source_id, recipient, sender, expires_at)
values ('friend_request', gen_random_uuid(), 'd2000000-0000-0000-0000-00000000000a', 'd2000000-0000-0000-0000-00000000000e',
        now() + interval '1 day') returning id as ob_env \gset
insert into private.push_deliveries (purpose, outbox_id, binding_id) values ('alert', :'ob_env', :'va_b'::uuid) returning id as d9 \gset
select pg_temp.claim_one(:'d9', 'w1') as g9 \gset
select is((pg_temp.svc_reval(:'d9', :'g9'))->>'reason', 'environment_mismatch', 'Sandbox sender → Production recipient is skipped');
-- Binding revoked between enqueue and send → skipped, never re-pointed.
update public.duel_invitations set status = 'expired' where status = 'pending';
select pg_temp.invite('d2000000-0000-0000-0000-00000000000b', 'd2000000-0000-0000-0000-00000000000a') as inv10 \gset
select pg_temp.alert_for('invite', :'inv10'::uuid, :'va_b'::uuid) as d10 \gset
update private.push_bindings set last_seen_at = now() - interval '31 days' where binding_id = :'va_b'::uuid;
select pg_temp.claim_one(:'d10', 'w1') as g10 \gset
select is((pg_temp.svc_reval(:'d10', :'g10'))->>'reason', 'binding_not_eligible', 'dormant (>30 d) binding at send time → skipped');
update private.push_bindings set last_seen_at = now() where binding_id = :'va_b'::uuid;
-- invite_accepted validity follows the duel.
select pg_temp.alert_for('invite_accepted', :'inv2'::uuid, :'sb_b'::uuid) as d11 \gset
select pg_temp.claim_one(:'d11', 'w1') as g11 \gset
select ok((pg_temp.svc_reval(:'d11', :'g11')) @> '{"send": true, "kind": "invite_accepted"}', 'invite_accepted is sent while the duel is live');
select pg_temp.svc_complete(:'d11', :'g11', 200, '');
update private.push_deliveries set status = 'queued', attempts = 0 where id = :'d11';
update public.duel_invitations set expires_at = now() - interval '1 second' where id = :'inv2'::uuid;
select pg_temp.claim_one(:'d11', 'w1') as g11 \gset
select is((pg_temp.svc_reval(:'d11', :'g11'))->>'reason', 'source_not_accepted', 'invite_accepted after the invite expired → skipped');

-- =================================================================== R11/R12 claim, lease fencing
update public.duel_invitations set status = 'expired' where status = 'pending';
select pg_temp.invite('d2000000-0000-0000-0000-00000000000b', 'd2000000-0000-0000-0000-00000000000a') as inv12 \gset
select pg_temp.alert_for('invite', :'inv12'::uuid, :'va_b'::uuid) as d12 \gset
select pg_temp.claim_one(:'d12', 'w1') as g12a \gset
select ok(:'g12a'::bigint = 1 and (select attempts from private.push_deliveries where id = :'d12') = 1,
  'R11: claim increments lease_gen and attempts and returns lease_gen');
select pg_temp.as_service();
select is((select count(*)::int from public.push_claim_deliveries('w2', 50) c where c.id = :'d12'), 0,
  'R11: a second worker cannot claim a row inside its lease');
select pg_temp.as_admin();
update private.push_deliveries set lease_until = now() - interval '1 second' where id = :'d12';
select pg_temp.as_service();
select c.lease_gen as g12b from public.push_claim_deliveries('w2', 50) c where c.id = :'d12' \gset
select pg_temp.as_admin();
select is(:'g12b'::bigint, 2::bigint, 'R11: an expired lease is re-claimed with lease_gen + 1');
select is((pg_temp.svc_complete(:'d12', :'g12a', 400, 'BadDeviceToken'))->>'applied', 'false',
  'R12: the stale worker''s completion changes 0 rows');
select ok((select status = 'claimed' and lease_gen = 2 from private.push_deliveries where id = :'d12')
          and pg_temp.state(:'va_b'::uuid) = 'active',
  'R12: ... neither the delivery nor the binding (no revocation from a stale worker)');
select is((pg_temp.svc_reval(:'d12', :'g12a'))->>'reason', 'stale_lease', 'R12: revalidation is fenced too');
select is((pg_temp.svc_complete(:'d12', :'g12b', 200, ''))->>'status', 'sent', 'R12: the current worker completes');
select is((select apns_id from private.push_deliveries where id = :'d12'), 'apns-id-1', 'apns-id recorded on success');

-- =================================================================== R13 retry cap and finalizer
update public.duel_invitations set status = 'expired' where status = 'pending';
select pg_temp.invite('d2000000-0000-0000-0000-00000000000b', 'd2000000-0000-0000-0000-00000000000a') as inv13 \gset
select pg_temp.alert_for('invite', :'inv13'::uuid, :'va_b'::uuid) as d13 \gset
select pg_temp.claim_one(:'d13', 'w1') as g13 \gset
select pg_temp.svc_complete(:'d13', :'g13', 503, 'ServiceUnavailable');
select ok((select status = 'failed_retry' and next_attempt_at = now() + interval '1 minute' from private.push_deliveries where id = :'d13'),
  'R13: 5xx → failed_retry with a 1 min backoff');
select pg_temp.claim_one(:'d13', 'w1') as g13 \gset
select pg_temp.svc_complete(:'d13', :'g13', 429, 'TooManyRequests');
select ok((select status = 'failed_retry' and attempts = 2 and next_attempt_at = now() + interval '5 minutes'
           from private.push_deliveries where id = :'d13'), 'R13: 429 → failed_retry, 5 min backoff');
select pg_temp.claim_one(:'d13', 'w1') as g13 \gset
select pg_temp.svc_complete(:'d13', :'g13', 0, 'timeout');
select ok((select status = 'failed_final' and attempts = 3 and last_reason like '%max_attempts%' from private.push_deliveries where id = :'d13'),
  'R13: the 3rd failure (timeout) is final: at most 3 attempts');
select is(pg_temp.claim_one(:'d13', 'w1'), null::bigint, 'R13: a failed_final row is never claimed again');
-- Crash on the last attempt: claimed with attempts=3 and an expired lease is not re-claimed; the finalizer closes it.
update public.duel_invitations set status = 'expired' where status = 'pending';
select pg_temp.invite('d2000000-0000-0000-0000-00000000000b', 'd2000000-0000-0000-0000-00000000000a') as inv14 \gset
select pg_temp.alert_for('invite', :'inv14'::uuid, :'va_b'::uuid) as d14 \gset
select pg_temp.claim_one(:'d14', 'w1');
update private.push_deliveries set attempts = 3, lease_until = now() - interval '1 second' where id = :'d14';
select pg_temp.as_service();
select is((select count(*)::int from public.push_claim_deliveries('w3', 50) c where c.id = :'d14'), 0,
  'R11: attempts < 3 also on the expired-lease branch');
select pg_temp.as_admin();
-- failed_retry at the cap (e.g. written by an older worker) is finalized too.
insert into private.push_deliveries (purpose, outbox_id, binding_id, status, attempts)
values ('alert', (select id from private.push_outbox where source_id = :'inv13'::uuid), :'sb_b'::uuid, 'failed_retry', 3)
returning id as d15 \gset
select pg_temp.as_service();
select ok(public.push_finalize_deliveries() >= 2, 'R13: finalizer runs');
select pg_temp.as_admin();
select ok((select bool_and(status = 'failed_final') from private.push_deliveries where id in (:'d14', :'d15')),
  'R13: finalizer closes failed_retry at the cap and a claimed row whose last lease expired');

-- =================================================================== R14 APNs error handling
-- 410 timestamp rule.
update public.duel_invitations set status = 'expired' where status = 'pending';
select pg_temp.invite('d2000000-0000-0000-0000-00000000000b', 'd2000000-0000-0000-0000-00000000000a') as inv16 \gset
select pg_temp.alert_for('invite', :'inv16'::uuid, :'va_b'::uuid) as d16 \gset
update private.push_bindings set last_seen_at = now() - interval '1 hour' where binding_id = :'va_b'::uuid;
select pg_temp.claim_one(:'d16', 'w1') as g16 \gset
select is((pg_temp.svc_complete(:'d16', :'g16', 410, 'Unregistered',
                                (extract(epoch from now() - interval '2 hours') * 1000)::bigint))->>'revoked', 'false',
  'R14: 410 with a timestamp BEFORE the last registration does not revoke');
select is(pg_temp.state(:'va_b'::uuid), 'active', 'R14: ... the binding stays active');
update public.duel_invitations set status = 'expired' where status = 'pending';
select pg_temp.invite('d2000000-0000-0000-0000-00000000000b', 'd2000000-0000-0000-0000-00000000000a') as inv17 \gset
select pg_temp.alert_for('invite', :'inv17'::uuid, :'va_b'::uuid) as d17 \gset
select pg_temp.claim_one(:'d17', 'w1') as g17 \gset
select is((pg_temp.svc_complete(:'d17', :'g17', 410, 'Unregistered', null))->>'revoked', 'false',
  'R14: 410 without a timestamp does not revoke');
-- Re-open the delivery path for the next case.
update public.duel_invitations set status = 'expired' where status = 'pending';
select pg_temp.invite('d2000000-0000-0000-0000-00000000000b', 'd2000000-0000-0000-0000-00000000000a') as inv18 \gset
select pg_temp.alert_for('invite', :'inv18'::uuid, :'va_b'::uuid) as d18 \gset
select pg_temp.claim_one(:'d18', 'w1') as g18 \gset
select is((pg_temp.svc_complete(:'d18', :'g18', 410, 'Unregistered',
                                (extract(epoch from now() - interval '30 minutes') * 1000)::bigint))->>'revoked', 'true',
  'R14: 410 with a timestamp AFTER the last registration (ms converted) revokes');
select is(pg_temp.state(:'va_b'::uuid), 'revoked:apns_unregistered', 'R14: ... that binding only');
-- Provider errors never revoke; they trip the breaker.
select pg_temp.reset_rates();
select pg_temp.reg('d2000000-0000-0000-0000-00000000000a', repeat('aa', 32), :'va_inst'::uuid, :'va_sec') as va2 \gset
select (:'va2'::jsonb ->> 'binding_id') as va_b2 \gset
update public.duel_invitations set status = 'expired' where status = 'pending';
create temp table prov (reason text, http int);
insert into prov values ('InvalidProviderToken', 403), ('ExpiredProviderToken', 403), ('MissingProviderToken', 403),
                        ('TooManyProviderTokenUpdates', 429), ('BadTopic', 400), ('TopicDisallowed', 400);
create temp table prov_out (reason text, out jsonb);
do $$
declare p record; iid uuid; did bigint; g bigint;
begin
  for p in select * from prov loop
    update public.duel_invitations set status = 'expired' where status = 'pending';
    iid := pg_temp.invite('d2000000-0000-0000-0000-00000000000b', 'd2000000-0000-0000-0000-00000000000a');
    did := pg_temp.alert_for('invite', iid, (select binding_id from private.push_bindings
                                              where token = repeat('aa', 32) and state = 'active'));
    g := pg_temp.claim_one(did, 'w1');
    insert into prov_out values (p.reason, pg_temp.svc_complete(did, g, p.http, p.reason));
  end loop;
end $$;
select ok((select bool_and(out->>'revoked' = 'false' and out->>'breaker' = 'true') from prov_out)
          and (select count(*) = 6 from prov_out),
  'R14: InvalidProviderToken/ExpiredProviderToken/MissingProviderToken/TooManyProviderTokenUpdates/BadTopic/TopicDisallowed → breaker, never revoke');
select ok((select bool_and(out->>'status' = 'queued' and out->>'released' = 'true') from prov_out
            where reason in ('InvalidProviderToken', 'ExpiredProviderToken', 'MissingProviderToken', 'TooManyProviderTokenUpdates'))
          and (select bool_and(out->>'status' = 'failed_retry' and out->>'released' = 'false') from prov_out
                where reason in ('BadTopic', 'TopicDisallowed')),
  'F-D2-5: provider-TOKEN errors give the attempt back (queued); other provider errors count it (failed_retry)');
select is(pg_temp.state(:'va_b2'::uuid), 'active', 'R14: a broken key does not revoke devices');
-- The token-fault decision is derived in SQL from (status, reason), never from a caller flag.
update public.duel_invitations set status = 'expired' where status = 'pending';
select pg_temp.invite('d2000000-0000-0000-0000-00000000000b', 'd2000000-0000-0000-0000-00000000000a') as inv19 \gset
select pg_temp.alert_for('invite', :'inv19'::uuid, :'va_b2'::uuid) as d19 \gset
select pg_temp.claim_one(:'d19', 'w1') as g19 \gset
select ok((pg_temp.svc_complete(:'d19', :'g19', 403, 'BadDeviceToken')) @> '{"revoked": false, "status": "failed_final"}',
  'R14: BadDeviceToken with a non-400 status is not a token fault (whitelist on status+reason)');
-- BadDeviceToken revokes the delivery's own binding only, never by token.
select pg_temp.reg('d2000000-0000-0000-0000-00000000000d', repeat('aa', 32), :'va_inst'::uuid, :'va_sec') as va3 \gset
select (:'va3'::jsonb ->> 'binding_id') as d_on_aa \gset
select ok(pg_temp.state(:'va_b2'::uuid) = 'revoked:reassigned' and pg_temp.state(:'d_on_aa'::uuid) = 'active',
  'setup: token aa re-bound to another account (new binding_id)');
insert into private.push_deliveries (purpose, outbox_id, binding_id, status)
values ('alert', (select id from private.push_outbox where source_id = :'inv19'::uuid), :'va_b2'::uuid, 'queued')
on conflict do nothing;
update private.push_deliveries set status = 'queued', attempts = 0 where outbox_id = (select id from private.push_outbox where source_id = :'inv19'::uuid)
  and binding_id = :'va_b2'::uuid;
select pg_temp.alert_for('invite', :'inv19'::uuid, :'va_b2'::uuid) as d20 \gset
select pg_temp.claim_one(:'d20', 'w9') as g20 \gset
select pg_temp.svc_complete(:'d20', :'g20', 400, 'BadDeviceToken');
select is(pg_temp.state(:'d_on_aa'::uuid), 'active',
  'R12/R14: a delayed BadDeviceToken for the old binding never revokes the token''s new binding');
select pg_temp.reset_rates();
select pg_temp.reg('d2000000-0000-0000-0000-00000000000b', repeat('bb', 32), :'sb_inst'::uuid, :'sb_sec');
insert into public.friend_requests (from_uid, to_uid, from_username)
values ('d2000000-0000-0000-0000-00000000000a', 'd2000000-0000-0000-0000-00000000000b', 'victim_v') returning id as fr_bad \gset
select pg_temp.alert_for('friend_request', :'fr_bad'::uuid, :'sb_b'::uuid) as d21 \gset
select pg_temp.claim_one(:'d21', 'w1') as g21 \gset
select ok((pg_temp.svc_complete(:'d21', :'g21', 400, 'BadDeviceToken')) @> '{"revoked": true, "status": "failed_final"}'
          and pg_temp.state(:'sb_b'::uuid) = 'revoked:apns_bad_token',
  'R14: 400 BadDeviceToken revokes that binding');

-- =================================================================== breaker and release
select pg_temp.reg('d2000000-0000-0000-0000-00000000000b', repeat('bb', 32), :'sb_inst'::uuid, :'sb_sec') as sb2 \gset
select (:'sb2'::jsonb ->> 'binding_id') as sb_b2 \gset
insert into public.friend_requests (from_uid, to_uid, from_username)
values ('d2000000-0000-0000-0000-00000000000a', 'd2000000-0000-0000-0000-00000000000f', 'victim_v') returning id as fr_rel \gset
select pg_temp.alert_for('friend_request', :'fr_rel'::uuid,
                         (select binding_id from private.push_bindings where token = repeat('c3', 32) and state = 'active')) as d22 \gset
select pg_temp.claim_one(:'d22', 'w1') as g22 \gset
select pg_temp.as_service();
select ok(public.push_release_delivery(:'d22', :'g22', 'breaker_open'), 'release: an unsent claimed row is given back');
select pg_temp.as_admin();
select ok((select status = 'queued' and attempts = 0 from private.push_deliveries where id = :'d22'),
  'release does not consume an attempt (nothing was sent)');
select pg_temp.as_service();
select ok(public.push_breaker_trip('InvalidProviderToken', 300) > now(), 'breaker trip stores open_until');
select is((select count(*)::int from public.push_claim_deliveries('w1', 50)), 0, 'R14: nothing is claimed while the breaker is open');
select is((public.push_breaker_state())->>'open', 'true', 'breaker state is readable by the dispatcher');
select pg_temp.as_admin();
update private.push_dispatch_state set breaker_open_until = now() - interval '1 second';

-- =================================================================== challenge deliveries
select pg_temp.reset_rates();
select pg_temp.reg('d2000000-0000-0000-0000-000000000010', repeat('ce', 32)) as ch \gset
select d.id as dc from private.push_deliveries d join private.push_challenges c using (challenge_id)
 where c.token = repeat('ce', 32) and d.purpose = 'challenge' \gset
select pg_temp.claim_one(:'dc', 'w1') as gc \gset
select pg_temp.svc_reval(:'dc', :'gc') as rvc \gset
select ok(:'rvc'::jsonb ->> 'nonce' ~ '^[0-9a-f]{32}$' and :'rvc'::jsonb ->> 'purpose' = 'challenge'
          and (:'rvc'::jsonb ->> 'challenge_id') is not null
          and not (:'rvc'::jsonb ?| array['user_id', 'binding_id', 'kind', 'sender_name']),
  'R4: the dispatcher gets challenge_id + 128-bit nonce and nothing about the claimant');
select pg_temp.svc_complete(:'dc', :'gc', 400, 'BadDeviceToken');
select ok(pg_temp.state((:'ch'::jsonb ->> 'binding_id')::uuid) = 'pending'
          and (select nonce_plain is null from private.push_challenges where token = repeat('ce', 32)),
  'R14: a failed challenge leaves the binding pending (never activated, never revoked) and clears the nonce');

-- =================================================================== R10 five active devices
insert into private.push_installations (installation_id, secret_hash, created_by)
select ('d2e00000-0000-0000-0000-00000000000' || g)::uuid, extensions.digest(g::text, 'sha256'), 'd2000000-0000-0000-0000-000000000010'
from generate_series(1, 5) g;
insert into private.push_bindings (installation_id, user_id, token, apns_env, state, activated_at, last_seen_at)
select ('d2e00000-0000-0000-0000-00000000000' || g)::uuid, 'd2000000-0000-0000-0000-000000000010', repeat('1' || g::text, 32),
       'production', 'active', now(), now() - make_interval(hours => g)
from generate_series(1, 5) g;
create temp table cap_sec as select :'ch'::jsonb ->> 'installation_id' as inst, :'ch'::jsonb ->> 'installation_secret' as sec;
update private.push_challenges set invalidated_at = now() where token = repeat('ce', 32);
select pg_temp.reg('d2000000-0000-0000-0000-000000000010', repeat('ce', 32), (select inst::uuid from cap_sec), (select sec from cap_sec));
select is((pg_temp.confirm('d2000000-0000-0000-0000-000000000010', (select inst::uuid from cap_sec), (select sec from cap_sec),
                           repeat('ce', 32)))->>'status', 'active', 'a 6th device is activated by PoP');
select ok((select count(*) = 5 from private.push_bindings where user_id = 'd2000000-0000-0000-0000-000000000010' and state = 'active')
          and pg_temp.state((select binding_id from private.push_bindings where token = repeat('15', 32))) = 'revoked:device_limit',
  'R10: at most 5 active devices; the least recently seen is revoked');

-- =================================================================== R15 provider-token cache
select pg_temp.as_service();
select is(public.apns_token_acquire('wA') ->> 'refresh', 'true', 'R15: empty cache → this worker refreshes');
select is(public.apns_token_acquire('wB') ->> 'wait', 'true', 'R15: a second worker waits (no token, refresh lease held)');
select is(public.apns_token_store('wB', 'aaa.bbb.ccc'), false, 'R15: only the lease holder may store');
select is(public.apns_token_store('wA', 'not a jwt'), false, 'R15: malformed JWT refused');
select is(public.apns_token_store('wA', 'aaa.bbb.ccc'), true, 'R15: the lease holder stores the signed JWT');
select is(public.apns_token_acquire('wB') ->> 'jwt', 'aaa.bbb.ccc', 'R15: other workers reuse the cached JWT');
select pg_temp.as_admin();
update private.apns_provider_token set issued_at = now() - interval '41 minutes';
select pg_temp.as_service();
select ok((public.apns_token_acquire('wC') ->> 'refresh') = 'true' and (public.apns_token_acquire('wD') ->> 'jwt') = 'aaa.bbb.ccc',
  'R15: at ~40 min ONE worker refreshes under the row lock; others keep the <60 min token');
select pg_temp.as_admin();
update private.apns_provider_token set issued_at = now() - interval '61 minutes';
select pg_temp.as_service();
select ok(public.apns_token_acquire('wD') ? 'wait', 'R15: never older than 60 min: wait instead of using it');
select pg_temp.as_admin();

-- =================================================================== R17 retention / sweep
update private.push_bindings set revoked_at = now() - interval '181 days' where binding_id = :'m_b1'::uuid;
update private.push_deliveries set status = 'skipped', created_at = now() - interval '181 days' where binding_id = :'m_b1'::uuid;
update private.push_binding_claims set created_at = now() - interval '181 days' where event = 'confirm_bad_nonce';
update private.push_challenges set expires_at = now() - interval '1 minute', nonce_plain = repeat('a', 32)
 where token = repeat('77', 32) and created_at = now();
select pg_temp.as_service();
select public.push_sweep() as sw \gset
select pg_temp.as_admin();
select ok(not exists (select 1 from private.push_bindings where binding_id = :'m_b1'::uuid)
          and not exists (select 1 from private.push_binding_claims where event = 'confirm_bad_nonce'),
  'R17: revoked bindings and claim logs older than 180 days are purged');
select ok(not exists (select 1 from private.push_challenges where nonce_plain is not null and expires_at <= now()),
  'R4: the sweeper clears plaintext nonces at expiry');
select ok(:'sw'::jsonb ? 'pending_expired' and :'sw'::jsonb ? 'dormant_expired', 'sweep reports its hygiene counts');
select pg_temp.as_service();
select ok((public.push_pop_stats()) ?& array['pending', 'active', 'activated_pop_7d', 'median_activation_seconds_7d'],
  'PoP telemetry: aggregate counts only');
select pg_temp.as_admin();

-- =================================================================== deletion
delete from auth.users where id = 'd2000000-0000-0000-0000-00000000000f';
select ok(not exists (select 1 from private.push_bindings where user_id = 'd2000000-0000-0000-0000-00000000000f')
          and not exists (select 1 from private.push_preferences where user_id = 'd2000000-0000-0000-0000-00000000000f'),
  'account deletion removes the player''s bindings and preferences');

select * from finish();
rollback;
