-- Alert flood guard (private.push_flooded, migration 20261212100000): cancelling and
-- re-sending a friend request or an invitation must not ring the recipient's phone
-- each time. One transaction, so now() is fixed: time passing is simulated by moving
-- stored timestamps into the past. push_enqueue is called as the triggers call it.
begin;
create extension if not exists pgtap with schema extensions;
do $$
declare s text;
begin
  select n.nspname into s from pg_extension e join pg_namespace n on n.oid = e.extnamespace where e.extname = 'pgtap';
  perform set_config('search_path', 'public, ' || quote_ident(coalesce(s, 'extensions')), false);
end $$;
select plan(12);

insert into auth.users (id, email, aud, role)
select ('f5000000-0000-0000-0000-0000000000' || lpad(to_hex(n), 2, '0'))::uuid, 'flood' || n || '@push.local', 'authenticated', 'authenticated'
from generate_series(0, 20) n;
insert into private.push_preferences (user_id, friend_requests, duel_invites, invite_accepted, rematch)
values ('f5000000-0000-0000-0000-000000000000', true, true, true, true);
insert into private.push_installations (installation_id, secret_hash, created_by)
values ('f5000000-0000-0000-0000-0000000000f0', decode(repeat('ab', 32), 'hex'), 'f5000000-0000-0000-0000-000000000000');
insert into private.push_bindings (installation_id, token, user_id, apns_env, state, activated_at)
values ('f5000000-0000-0000-0000-0000000000f0', repeat('f5', 32), 'f5000000-0000-0000-0000-000000000000', 'production', 'active', now());

-- 1 when the event produced an alert, 0 when it was only recorded.
create function pg_temp.alerts(k text, sender int) returns int language plpgsql as $$
declare v bigint;
begin
  v := private.push_enqueue(k, gen_random_uuid(), 'f5000000-0000-0000-0000-000000000000',
         ('f5000000-0000-0000-0000-0000000000' || lpad(to_hex(sender), 2, '0'))::uuid, now() + interval '1 day');
  return (select count(*)::int from private.push_deliveries where outbox_id = v);
end $$;
create function pg_temp.age(i interval) returns void language sql as $$
  update private.push_outbox set created_at = created_at - i where recipient = 'f5000000-0000-0000-0000-000000000000';
$$;

select is(pg_temp.alerts('friend_request', 1), 1, 'the first friend request alerts');
select is(pg_temp.alerts('friend_request', 1), 0, 'cancel and re-send within the hour: no second alert');
select is((select count(*)::int from private.push_outbox where recipient = 'f5000000-0000-0000-0000-000000000000'), 2,
  'the suppressed event is still recorded');
select is(pg_temp.alerts('friend_request', 2), 1, 'another player is not affected');
select is((select sum(pg_temp.alerts('friend_request', n))::int from generate_series(3, 15) n), 8,
  'one recipient gets at most 10 friend-request alerts an hour, from any number of accounts');
select is(pg_temp.alerts('invite', 1), 1, 'a friend-request flood does not silence duel invites');
select is((select sum(pg_temp.alerts(case when n % 2 = 0 then 'invite' else 'rematch' end, 1))::int from generate_series(1, 8) n), 4,
  'invites and rematches from one friend: at most 5 in 10 minutes together');
select is(pg_temp.alerts('invite', 2), 1, 'invites from another friend still alert');
select is((select sum(pg_temp.alerts('invite_accepted', 1))::int from generate_series(1, 7) n), 7,
  'answers to the player''s own invites are never limited');
select pg_temp.age(interval '11 minutes');
select is(pg_temp.alerts('invite', 1), 1, 'invites alert again after 10 minutes');
select is(pg_temp.alerts('friend_request', 1), 0, 'friend requests stay quiet until the hour is over');
select pg_temp.age(interval '50 minutes');
select is(pg_temp.alerts('friend_request', 1), 1, 'friend requests alert again after an hour');
select * from finish();
rollback;
