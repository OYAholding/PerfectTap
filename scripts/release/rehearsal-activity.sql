-- LOCAL REHEARSAL ONLY (scripts/release/rehearse-1.2.1.sh). What players do after the
-- backup and the migrations: a new account, a friend, a duel, a score, a purchase, a
-- daily reward and a saved profile. The rollback must keep all of it.
do $$ begin
  if inet_server_addr() is not null and host(inet_server_addr()) <> '127.0.0.1' then raise exception 'local rehearsal only'; end if;
end $$;
begin;
create function pg_temp.act(uid uuid) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', uid, 'role', 'authenticated')::text, true) $$;
create temp table who on commit drop as
  select 'fe000000-0000-4000-8000-000000000001'::uuid as fresh,
         -- An existing player, first of all one whose avatar the guard replaces on save.
         (select p.id from public.profiles p join private.profile_data d on d.id = p.id
           where private.env_of(p.id) = 'Production' and p.username <> ''
             -- Not one whose next save drops an unpaid Studio item in 1.2.0 too.
             and not exists (select 1 from jsonb_array_elements_text(case when jsonb_typeof(d.data->'owned_items') = 'array' then d.data->'owned_items' else '[]' end) t(x)
                              where private.is_protected_item_id(t.x) and not coalesce(t.x = any(private.backed_protected_items(p.id)), false))
           order by private.avatar_entitled(p.id, p.avatar), p.id limit 1) as old;
insert into auth.users (id, email, aud, role, created_at, updated_at)
  select fresh, 'rehearsal@local.invalid', 'authenticated', 'authenticated', now(), now() from who;
select pg_temp.act(fresh) from who \g /dev/null
select public.save_profile('{"username":"rehearsal_new","avatar":"avatar_default","equipped_avatar":"avatar_default","stats":{"gamesPlayed":1}}') \g /dev/null
select public.send_friend_request_to(old) as fr from who \gset
select pg_temp.act(old) from who \g /dev/null
select public.respond_friend_request(:'fr', true) \g /dev/null
select public.save_profile(private.get_my_profile() || jsonb_build_object('avatar', (select p.avatar from public.profiles p, who where p.id = who.old),
       'equipped_avatar', (select p.avatar from public.profiles p, who where p.id = who.old))) \g /dev/null
select pg_temp.act(fresh) from who \g /dev/null
select public.claim_daily_economy_reward('fe000000-0000-4000-8000-0000000000e1') \g /dev/null
select (public.send_duel_invitation(old, 'duel')).id as inv from who \gset
select pg_temp.act(old) from who \g /dev/null
select public.accept_duel_invitation(:'inv') as duel \gset
update public.duels set status = 'completed', host_score = 120, host_combo = 3, host_verified = true, host_submitted_at = now(),
       guest_score = 90, guest_combo = 2, guest_verified = true, guest_submitted_at = now(), completed_at = now() where id = :'duel';
insert into public.leaderboard_scores (mode, user_id, username, score, max_combo, session_id)
  select 'classic', fresh, 'rehearsal_new', 77, 2, gen_random_uuid() from who;
update private.iap_products set enabled = true where product_id = 'com.perfecttap.coins.8000' and not enabled;
select public.record_verified_purchase(fresh, 'rehearsal-tx-1', 'rehearsal-tx-1', 'com.perfecttap.coins.8000', 'Production', now()) from who \g /dev/null
commit;
