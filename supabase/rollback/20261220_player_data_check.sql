-- Read-only: compares live player data with private.pre_upgrade_1_2_1
-- (20261220_pre_upgrade_snapshot.sql). Run it right after the 1.2.1 migrations and
-- again after any rollback:  psql … -v ON_ERROR_STOP=1 -f …
-- Expected: 0 accounts in every row. Anything else → stop and investigate.
-- Normal play does not trip it: new items, purchases, bests and duels only add, and
-- a balance counts only when it dropped without any economy event since the snapshot.
-- Old completed duels are cleaned after 180 days, so run it close to the snapshot.
begin transaction read only;
with s as (
  select s.*, p.best_scores as best_now, d.data as data_now, e.confirmed_balance as balance_now, e.no_ads as no_ads_now,
         e.premium_items as premium_now
  from private.pre_upgrade_1_2_1 s
  join public.profiles p on p.id = s.user_id
  left join private.profile_data d on d.id = s.user_id
  left join private.economy e on e.user_id = s.user_id
), c(n, what, accounts) as (
  select 1, 'owned item missing', count(*) from s
   where not coalesce(data_now->'owned_items', '[]'::jsonb) @> owned_items
  union all select 2, 'purchase missing', count(*) from s
   where exists (select 1 from unnest(purchases) t(id)
                 where not exists (select 1 from private.purchase_ledger l where l.transaction_id = t.id and l.user_id = s.user_id))
  union all select 3, 'ad removal or premium item missing', count(*) from s
   where (no_ads and no_ads_now is not true) or not coalesce(premium_now, '{}') @> coalesce(premium_items, '{}')
  union all select 4, 'balance lower without an economy event', count(*) from s
   where balance is not null and (balance_now is null or balance_now < balance)
     and not exists (select 1 from private.economy_events v where v.user_id = s.user_id and v.created_at >= s.captured_at)
  union all select 5, 'personal best lower or missing', count(*) from s
   where exists (select 1 from jsonb_each(best_scores) b
                 where jsonb_typeof(b.value) = 'number'
                   and coalesce(case when jsonb_typeof(best_now->b.key) = 'number' then (best_now->>b.key)::numeric end, -1) < (b.value #>> '{}')::numeric)
  union all select 6, 'leaderboard score lower or missing', count(*) from s
   where exists (select 1 from jsonb_each_text(board_scores) b
                 where not exists (select 1 from public.leaderboard_scores l
                                   where l.user_id = s.user_id and l.mode = b.key and l.score >= b.value::int))
  union all select 7, 'completed duel missing', count(*) from s
   where exists (select 1 from unnest(completed_duels) t(id)
                 where not exists (select 1 from public.duels u where u.id = t.id and u.status = 'completed'
                                                                  and s.user_id in (u.host_id, u.guest_id)))
)
select what, accounts from c order by n;
commit;
