-- 1.2.1 push: categories at the first opt-in (migration 20261220100000).
begin;
create extension if not exists pgtap with schema extensions;
do $$
declare s text;
begin
  select n.nspname into s from pg_extension e join pg_namespace n on n.oid = e.extnamespace where e.extname = 'pgtap';
  perform set_config('search_path', 'public, ' || quote_ident(coalesce(s, 'extensions')), false);
end $$;
select plan(15);
insert into auth.users (id, email, aud, role) values
  ('f5000000-0000-0000-0000-00000000000a', 'first@push.local', 'authenticated', 'authenticated'),
  ('f5000000-0000-0000-0000-00000000000b', 'alloff@push.local', 'authenticated', 'authenticated');
create function pg_temp.as_user(uid uuid) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', uid, 'role', 'authenticated')::text, true);
  select set_config('role', 'authenticated', true);
$$;
create function pg_temp.as_admin() returns void language sql as $$
  select set_config('role', 'postgres', true);
  select set_config('request.jwt.claims', '', true);
$$;
select pg_temp.as_user('f5000000-0000-0000-0000-00000000000a');
select is(public.get_push_preferences(null) ->> 'friend_requests', 'false', 'before the opt-in everything is off');
select is(public.init_push_preferences(),
  '{"friend_requests": true, "duel_invites": true, "invite_accepted": true, "rematch": true}'::jsonb,
  'first opt-in: the four categories are on');
select is(public.get_push_preferences(null) ->> 'lock_screen_names', 'false', 'names on the Lock Screen stay hidden');
select public.set_push_preferences(true, false, true, false);
select is(public.init_push_preferences(),
  '{"friend_requests": true, "duel_invites": false, "invite_accepted": true, "rematch": false}'::jsonb,
  'a later opt-in keeps each choice');
select pg_temp.as_user('f5000000-0000-0000-0000-00000000000b');
select public.set_push_preferences(false, false, false, false);
select is(public.init_push_preferences(),
  '{"friend_requests": false, "duel_invites": false, "invite_accepted": false, "rematch": false}'::jsonb,
  '"all off" is a choice and is kept');
select pg_temp.as_admin();
select is((select count(*)::int from private.push_preferences where user_id::text like 'f5000000%'), 2, 'one row per account');
select set_config('request.jwt.claims', '{"role":"authenticated"}', true);
select set_config('role', 'authenticated', true);
select throws_ok('select public.init_push_preferences()', null, null, 'no signed-in account: refused');
select pg_temp.as_admin();
select ok(not has_function_privilege('anon', 'public.init_push_preferences()', 'EXECUTE'), 'anon cannot call it');
select ok(not has_function_privilege('anon', 'private.init_push_preferences()', 'EXECUTE'), 'anon cannot call the body');
select ok(has_function_privilege('authenticated', 'public.init_push_preferences()', 'EXECUTE'), 'players can');
-- Marketing: none exists, and a column added later cannot slip into the first opt-in unnoticed.
select is((select string_agg(column_name, ',' order by column_name) from information_schema.columns
            where table_schema = 'private' and table_name = 'push_preferences' and data_type = 'boolean'),
  'duel_invites,friend_requests,invite_accepted,rematch', 'exactly the four game categories exist');
select is((select count(*)::int from information_schema.columns
            where table_schema = 'private' and table_name = 'push_preferences' and data_type = 'boolean'
              and column_default = 'false'), 4, 'table defaults stay off');
-- Account deletion leaves no account id in the push log.
select private.push_log(null, null, 'f5000000-0000-0000-0000-00000000000a', null, 'first_enable_test');
select is((select count(*)::int from private.push_binding_claims where user_id = 'f5000000-0000-0000-0000-00000000000a'), 1, 'logged with the account');
select lives_ok($$delete from auth.users where id = 'f5000000-0000-0000-0000-00000000000a'$$, 'the account can be deleted');
select ok((select count(*) = 1 and bool_and(user_id is null) from private.push_binding_claims where event = 'first_enable_test')
          and not exists (select 1 from private.push_preferences where user_id = 'f5000000-0000-0000-0000-00000000000a'),
  'the event stays without the account id; the preferences are gone');
select * from finish();
rollback;
