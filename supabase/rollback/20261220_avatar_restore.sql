-- Puts back the avatars that the 1.2.1 guard replaced with 'avatar_default', from
-- private.pre_upgrade_1_2_1. Run it AFTER 20261220_avatar_ownership_rollback.sql,
-- as the database owner (it refuses while the guards are on, which would only
-- replace the values again):
--   psql … -v ON_ERROR_STOP=1 -v operator=… -v ticket=… -v reason='…(>= 10 chars)'
--
-- Changes a field only when it holds 'avatar_default' now, held another id in the
-- snapshot, and the account is not entitled to that id. The guard never replaces an
-- entitled avatar, so there 'avatar_default' is the player's own choice and stays.
-- A player who chose the default after owning nothing else cannot be told apart and
-- gets the old avatar back; they can pick again. Not restored: accounts created after
-- the snapshot, and names/avatars copied into duels and invitations meanwhile.
-- Touches avatar fields only. Idempotent, one transaction.
begin;
set local lock_timeout = '10s';
select set_config('pt.operator', :'operator', true), set_config('pt.ticket', :'ticket', true),
       set_config('pt.reason', :'reason', true) \g /dev/null
select private.support_require(current_setting('pt.operator'), current_setting('pt.ticket'), current_setting('pt.reason')) \g /dev/null

do $$
begin
  if to_regclass('private.pre_upgrade_1_2_1') is null then
    raise exception 'avatar restore: there is no pre-upgrade snapshot here; only a full backup has the original values';
  end if;
  if exists (select 1 from pg_trigger where tgname in ('profiles_avatar_guard', 'profile_data_avatar_guard') and tgenabled <> 'D') then
    raise exception 'avatar restore: the avatar guards are on; run 20261220_avatar_ownership_rollback.sql first';
  end if;
end $$;

-- One row per field to put back.
create temp table restore_field on commit drop as
select s.user_id, f.field, f.value
from private.pre_upgrade_1_2_1 s
join public.profiles p on p.id = s.user_id
left join private.profile_data d on d.id = s.user_id
cross join lateral (values
  ('avatar',          to_jsonb(s.avatar), to_jsonb(p.avatar)),
  ('public_equipped', s.public_equipped,  p.public_data->'equipped_avatar'),
  ('data_avatar',     s.data_avatar,      d.data->'avatar'),
  ('data_equipped',   s.data_equipped,    d.data->'equipped_avatar')) f(field, value, live)
where f.live = '"avatar_default"'::jsonb and f.value <> '"avatar_default"'::jsonb and jsonb_typeof(f.value) = 'string'
  and not private.avatar_entitled(s.user_id, f.value #>> '{}');

update public.profiles p set avatar = r.value #>> '{}'
  from restore_field r where r.user_id = p.id and r.field = 'avatar';
update public.profiles p set public_data = jsonb_set(p.public_data, '{equipped_avatar}', r.value)
  from restore_field r where r.user_id = p.id and r.field = 'public_equipped';
update private.profile_data d set data = jsonb_set(d.data, '{avatar}', r.value)
  from restore_field r where r.user_id = d.id and r.field = 'data_avatar';
update private.profile_data d set data = jsonb_set(d.data, '{equipped_avatar}', r.value)
  from restore_field r where r.user_id = d.id and r.field = 'data_equipped';

select count(distinct user_id) as accounts_restored, count(*) as fields_restored from restore_field;
commit;
