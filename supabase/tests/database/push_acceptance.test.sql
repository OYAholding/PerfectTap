-- 1.2.1 push: local acceptance gaps (docs/push/PUSH_LOCAL_ACCEPTANCE_1.2.1.he.md).
-- Complements push_notifications.test.sql (which covers registration, PoP,
-- reassignment, binding_id unregister guard, single-binding lock-screen names,
-- forced cross-environment row). Added here:
--   * lock-screen names are per binding (device), not per user: two devices of
--     one user, names on for one only;
--   * a binding created by an account switch on a shared device starts with
--     names off even when the previous owner had them on, and the previous
--     owner's deliveries are never re-pointed to the new owner;
--   * Sandbox/Production through the real triggers: Sandbox↔Sandbox is
--     delivered, a Sandbox→Production social row is refused, and the
--     dispatcher never receives a uid / email / environment.
begin;
create extension if not exists pgtap with schema extensions;
do $$
declare s text;
begin
  select n.nspname into s from pg_extension e join pg_namespace n on n.oid = e.extnamespace where e.extname = 'pgtap';
  perform set_config('search_path', 'public, ' || quote_ident(coalesce(s, 'extensions')), false);
end $$;
select plan(20);

-- ------------------------------------------------------------------ fixtures
insert into private.sandbox_identity_allowlist (email, ticket, reason, created_by) values
  ('sbx1@acc.local', 'T-PUSH-ACC', 'pgtap sandbox identity', 'pgtap'),
  ('sbx2@acc.local', 'T-PUSH-ACC', 'pgtap sandbox identity', 'pgtap');
insert into auth.users (id, email, aud, role) values
  ('d3000000-0000-0000-0000-00000000000a', 'rcpt@acc.local',  'authenticated', 'authenticated'),
  ('d3000000-0000-0000-0000-00000000000b', 'send@acc.local',  'authenticated', 'authenticated'),
  ('d3000000-0000-0000-0000-00000000000c', 'other@acc.local', 'authenticated', 'authenticated'),
  ('d3000000-0000-0000-0000-000000000051', 'sbx1@acc.local',  'authenticated', 'authenticated'),
  ('d3000000-0000-0000-0000-000000000052', 'sbx2@acc.local',  'authenticated', 'authenticated');

create function pg_temp.as_user(uid uuid) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', uid, 'role', 'authenticated')::text, true);
  select set_config('role', 'authenticated', true);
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
create function pg_temp.reg(uid uuid, tok text, env text default 'production', inst uuid default null, sec text default null)
returns jsonb language plpgsql as $$
declare r jsonb;
begin
  perform pg_temp.reset_rates();
  perform pg_temp.as_user(uid);
  r := public.register_push_device(tok, env, inst, sec);
  perform pg_temp.as_admin();
  return r;
end $$;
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
-- Registers a fresh device for uid and proves it; returns {binding_id, installation_id, installation_secret}.
create function pg_temp.device(uid uuid, tok text, env text default 'production') returns jsonb language plpgsql as $$
declare r jsonb;
begin
  r := pg_temp.reg(uid, tok, env);
  perform pg_temp.confirm(uid, (r ->> 'installation_id')::uuid, r ->> 'installation_secret', tok);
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
create function pg_temp.svc_complete(id bigint, gen bigint) returns void language plpgsql as $$
begin
  perform pg_temp.as_service();
  perform public.push_complete_delivery(id, gen, 200, '', 'apns-id-acc', null);
  perform pg_temp.as_admin();
end $$;
create function pg_temp.claim_one(did bigint) returns bigint language plpgsql as $$
declare g bigint;
begin
  perform pg_temp.as_admin();
  update private.push_deliveries set next_attempt_at = now() + interval '1 day'
   where id <> did and status in ('queued', 'failed_retry');
  update private.push_deliveries set next_attempt_at = now() - interval '1 second'
   where id = did and status in ('queued', 'failed_retry');
  perform pg_temp.as_service();
  select c.lease_gen into g from public.push_claim_deliveries('w-acc', 50) c where c.id = did;
  perform pg_temp.as_admin();
  return g;
end $$;
-- Claim + revalidate + complete one delivery; returns what the dispatcher was given.
create function pg_temp.send_one(did bigint) returns jsonb language plpgsql as $$
declare g bigint; r jsonb;
begin
  g := pg_temp.claim_one(did);
  r := pg_temp.svc_reval(did, g);
  if (r ->> 'send')::boolean then perform pg_temp.svc_complete(did, g); end if;
  return r;
end $$;
create function pg_temp.alert_for(kind text, src uuid, b uuid) returns bigint language sql as $$
  select d.id from private.push_deliveries d join private.push_outbox o on o.id = d.outbox_id
   where o.kind = kind and o.source_id = src and d.binding_id = b
$$;
create function pg_temp.invite(from_uid uuid, to_uid uuid) returns uuid language plpgsql as $$
declare did uuid; iid uuid;
begin
  update public.duel_invitations set status = 'expired' where status = 'pending';
  insert into public.duels (code, mode, status, host_id, host_name)
  values (upper(substr(md5(random()::text), 1, 6)), 'duel', 'waiting', from_uid, 'host')
  returning id into did;
  insert into public.duel_invitations (from_uid, to_uid, from_username, to_username, duel_id, duel_code, mode, expires_at)
  values (from_uid, to_uid, (select username from public.profiles where id = from_uid),
          (select username from public.profiles where id = to_uid), did, 'X', 'duel', now() + interval '10 minutes')
  returning id into iid;
  return iid;
end $$;

select pg_temp.as_user('d3000000-0000-0000-0000-00000000000a'); select save_profile('{"username":"acc_rcpt"}'::jsonb);
select pg_temp.as_user('d3000000-0000-0000-0000-00000000000b'); select save_profile('{"username":"acc_send"}'::jsonb);
select pg_temp.as_user('d3000000-0000-0000-0000-00000000000c'); select save_profile('{"username":"acc_other"}'::jsonb);
select pg_temp.as_user('d3000000-0000-0000-0000-000000000051'); select save_profile('{"username":"acc_sbx1"}'::jsonb);
select pg_temp.as_user('d3000000-0000-0000-0000-000000000052'); select save_profile('{"username":"acc_sbx2"}'::jsonb);
select pg_temp.as_admin();
insert into private.push_preferences (user_id, friend_requests, duel_invites, invite_accepted, rematch) values
  ('d3000000-0000-0000-0000-00000000000a', true, true, true, true),
  ('d3000000-0000-0000-0000-00000000000b', true, true, true, true),
  ('d3000000-0000-0000-0000-00000000000c', true, true, true, true),
  ('d3000000-0000-0000-0000-000000000051', true, true, true, true),
  ('d3000000-0000-0000-0000-000000000052', true, true, true, true);

select is((select environment from private.account_environment where user_id = 'd3000000-0000-0000-0000-000000000051'),
  'Sandbox', 'fixture: allow-listed identity is a Sandbox account');

-- =================================================================== lock-screen names are per device
select pg_temp.device('d3000000-0000-0000-0000-00000000000a', repeat('c1', 32)) as dev1 \gset
select pg_temp.device('d3000000-0000-0000-0000-00000000000a', repeat('c2', 32)) as dev2 \gset
select (:'dev1'::jsonb ->> 'binding_id') as b1, (:'dev1'::jsonb ->> 'installation_id') as inst1,
       (:'dev1'::jsonb ->> 'installation_secret') as sec1, (:'dev2'::jsonb ->> 'binding_id') as b2 \gset
select ok(pg_temp.state(:'b1'::uuid) = 'active' and pg_temp.state(:'b2'::uuid) = 'active',
  'one account, two devices: both bindings active');
select pg_temp.as_user('d3000000-0000-0000-0000-00000000000a');
select is(public.set_push_lock_screen_names(:'b1'::uuid, true), true, 'names turned on for device 1 only');
select is((public.get_push_preferences(:'b2'::uuid)) ->> 'lock_screen_names', 'false', 'device 2 still reports names off');
select pg_temp.as_admin();
select pg_temp.invite('d3000000-0000-0000-0000-00000000000b', 'd3000000-0000-0000-0000-00000000000a') as inv1 \gset
select ok(pg_temp.alert_for('invite', :'inv1'::uuid, :'b1'::uuid) is not null
          and pg_temp.alert_for('invite', :'inv1'::uuid, :'b2'::uuid) is not null,
  'one invite fans out to both devices');
select pg_temp.send_one(pg_temp.alert_for('invite', :'inv1'::uuid, :'b1'::uuid)) as s1 \gset
select pg_temp.send_one(pg_temp.alert_for('invite', :'inv1'::uuid, :'b2'::uuid)) as s2 \gset
select is(:'s1'::jsonb ->> 'sender_name', 'acc_send', 'device 1 (names on): the sender username is in the payload input');
select ok((:'s2'::jsonb ->> 'send')::boolean and not (:'s2'::jsonb ? 'sender_name'),
  'device 2 (names off): sent, generic (no sender name)');
select ok(not (:'s1'::jsonb ?| array['user_id', 'email', 'recipient', 'environment', 'account_environment'])
          and not (:'s2'::jsonb ?| array['user_id', 'email', 'recipient', 'environment', 'account_environment']),
  'the dispatcher is never given a uid, email or environment');
select is(:'s1'::jsonb ->> 'binding_id', :'b1', 'recipient_hint source is the binding id of that device');

-- =================================================================== shared device: account switch
select pg_temp.invite('d3000000-0000-0000-0000-00000000000b', 'd3000000-0000-0000-0000-00000000000a') as inv2 \gset
select pg_temp.alert_for('invite', :'inv2'::uuid, :'b1'::uuid) as d_old \gset
-- Another account signs in on device 1 (same installation, proof held) before d_old is sent.
select pg_temp.reg('d3000000-0000-0000-0000-00000000000c', repeat('c1', 32), 'production', :'inst1'::uuid, :'sec1') as sw \gset
select (:'sw'::jsonb ->> 'binding_id') as b_other \gset
select ok(:'sw'::jsonb ->> 'state' = 'active' and pg_temp.state(:'b1'::uuid) = 'revoked:reassigned',
  'shared device: the new account gets a new active binding, the old one is reassigned');
select pg_temp.as_user('d3000000-0000-0000-0000-00000000000c');
select is((public.get_push_preferences(:'b_other'::uuid)) ->> 'lock_screen_names', 'false',
  'the new owner''s binding starts with names off although the previous owner had them on');
select pg_temp.as_admin();
select is((pg_temp.send_one(:'d_old')) ->> 'send', 'false',
  'a delivery queued for the previous owner is not sent after the switch');
select ok(not exists (select 1 from private.push_deliveries where id = :'d_old' and binding_id = :'b_other'::uuid),
  'and it is never re-pointed to the new owner''s binding');
select pg_temp.invite('d3000000-0000-0000-0000-00000000000b', 'd3000000-0000-0000-0000-00000000000c') as inv3 \gset
select ok(not ((pg_temp.send_one(pg_temp.alert_for('invite', :'inv3'::uuid, :'b_other'::uuid))) ? 'sender_name'),
  'the new owner''s alerts on that device are generic');
select pg_temp.as_user('d3000000-0000-0000-0000-00000000000a');
select is(public.unregister_push_device(:'b1'::uuid), false,
  'the previous owner''s late (offline) unregister is a no-op');
select pg_temp.as_admin();
select is(pg_temp.state(:'b_other'::uuid), 'active', 'and never revokes the new owner''s binding');

-- =================================================================== Sandbox / Production
select pg_temp.device('d3000000-0000-0000-0000-000000000051', repeat('d1', 32), 'development') as sb1 \gset
select pg_temp.device('d3000000-0000-0000-0000-000000000052', repeat('d2', 32), 'production') as sb2 \gset
select (:'sb1'::jsonb ->> 'binding_id') as sb1_b, (:'sb2'::jsonb ->> 'binding_id') as sb2_b \gset
insert into public.friend_requests (from_uid, to_uid, from_username)
values ('d3000000-0000-0000-0000-000000000052', 'd3000000-0000-0000-0000-000000000051', 'acc_sbx2') returning id as fr_sb \gset
select is((pg_temp.send_one(pg_temp.alert_for('friend_request', :'fr_sb'::uuid, :'sb1_b'::uuid))) ->> 'send', 'true',
  'Sandbox → Sandbox friend request is delivered (apns_env is only a routing hint)');
select throws_ok($$ insert into public.friend_requests (from_uid, to_uid, from_username)
                    values ('d3000000-0000-0000-0000-000000000051', 'd3000000-0000-0000-0000-00000000000a', 'acc_sbx1') $$,
  'P0001', 'player_unavailable', 'Sandbox → Production friend request is refused at the source (pair guard)');
select ok(not exists (select 1 from private.push_outbox o
                       join private.account_environment r on r.user_id = o.recipient
                       join private.account_environment s on s.user_id = o.sender
                      where r.environment <> s.environment),
  'no cross-environment outbox row exists');
select ok(not exists (select 1 from private.push_deliveries d join private.push_bindings b using (binding_id)
                       join private.push_outbox o on o.id = d.outbox_id
                      where d.purpose = 'alert' and b.user_id <> o.recipient),
  'every alert delivery targets a binding of its recipient');

select * from finish();
rollback;
