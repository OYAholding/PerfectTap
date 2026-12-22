-- Snapshot of the player data that 1.2.1 could affect. Run it on the confirmed
-- PerfectTap project as the database owner, right BEFORE the five 1.2.1 migrations:
--   psql … -v ON_ERROR_STOP=1 -v operator=… -v ticket=… -v reason='…(>= 10 chars)'
-- It complements a full backup and does not replace it.
--
-- Why: the avatar guard (20261210100000) stores 'avatar_default' in place of an
-- avatar the account does not own, on the account's next save, and keeps no copy of
-- the original. This table is that copy. The other columns are only compared, by
-- 20261220_player_data_check.sql; the migrations do not write them.
--
-- Effect: creates one table in schema private, readable by the owner only. No
-- existing row or object changes. A second run before the migrations takes a fresh
-- snapshot; after them it is refused, so the originals cannot be overwritten.
-- Privacy: a row goes away with its account. Drop the table when the rollback window
-- is closed (owner decision):  drop table private.pre_upgrade_1_2_1;
begin;
set local lock_timeout = '10s';
select set_config('pt.operator', :'operator', true), set_config('pt.ticket', :'ticket', true),
       set_config('pt.reason', :'reason', true) \g /dev/null
select private.support_require(current_setting('pt.operator'), current_setting('pt.ticket'), current_setting('pt.reason')) \g /dev/null

do $$
begin
  if to_regclass('private.avatar_catalog') is not null then
    raise exception 'snapshot: 20261210100000_avatar_ownership is already applied; too late for a pre-upgrade snapshot';
  end if;
end $$;

create table if not exists private.pre_upgrade_1_2_1 (
  user_id         uuid primary key references auth.users(id) on delete cascade,
  captured_at     timestamptz not null default now(),
  avatar          text,    -- profiles.avatar
  public_equipped jsonb,   -- profiles.public_data.equipped_avatar
  data_avatar     jsonb,   -- profile_data.data.avatar
  data_equipped   jsonb,   -- profile_data.data.equipped_avatar
  owned_items     jsonb not null,
  best_scores     jsonb not null,  -- profiles.best_scores
  board_scores    jsonb not null,  -- leaderboard_scores: {mode: score}
  balance         bigint,
  no_ads          boolean,
  premium_items   text[],
  purchases       text[] not null, -- transaction ids
  completed_duels uuid[] not null
);
alter table private.pre_upgrade_1_2_1 enable row level security;
revoke all on table private.pre_upgrade_1_2_1 from public, anon, authenticated, service_role;

delete from private.pre_upgrade_1_2_1;
insert into private.pre_upgrade_1_2_1 (user_id, avatar, public_equipped, data_avatar, data_equipped, owned_items,
  best_scores, board_scores, balance, no_ads, premium_items, purchases, completed_duels)
select p.id, p.avatar, p.public_data->'equipped_avatar', d.data->'avatar', d.data->'equipped_avatar',
       case when jsonb_typeof(d.data->'owned_items') = 'array' then d.data->'owned_items' else '[]'::jsonb end,
       p.best_scores,
       coalesce((select jsonb_object_agg(l.mode, l.score) from public.leaderboard_scores l where l.user_id = p.id), '{}'::jsonb),
       e.confirmed_balance, e.no_ads, e.premium_items,
       coalesce((select array_agg(distinct l.transaction_id) from private.purchase_ledger l where l.user_id = p.id), '{}'),
       coalesce((select array_agg(u.id) from public.duels u where u.status = 'completed' and p.id in (u.host_id, u.guest_id)), '{}')
from public.profiles p
left join private.profile_data d on d.id = p.id
left join private.economy e on e.user_id = p.id;

select (select count(*) from public.profiles) as profiles, count(*) as snapshot_rows,
       coalesce(sum(cardinality(purchases)), 0) as purchases, coalesce(sum(balance), 0) as coins, min(captured_at) as captured_at
from private.pre_upgrade_1_2_1;
commit;
