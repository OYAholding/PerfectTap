-- Emergency economy containment (C1). Run only against the confirmed PerfectTap
-- project, as the database owner, with psql variables:
--   -v operator=… -v ticket=… -v reason='…(>= 10 chars)'
--
-- Effect: authoritative → contained (NEVER legacy: once activated, the economy
-- cannot return to the legacy client-trusted path). Coin purchases, bundles,
-- gameplay / quest / wheel / daily rewards and rewarded-ad SSV grants answer
-- `economy_contained` (retryable); save_profile keeps coins pinned and
-- server-owned items protected; cosmetic purchases and both sales switches are
-- closed. StoreKit purchases, refunds, revocations, reversals and restores are
-- still processed (record_verified_purchase is never revoked). Combine with
-- 20261129110000_fulfillment_hold.sql (C2) when paid credits must stop too.
-- Preserves every ledger, claim, review and balance row.
begin;
select set_config('pt.operator', :'operator', true), set_config('pt.ticket', :'ticket', true),
       set_config('pt.reason', :'reason', true);
do $$
declare rt private.economy_runtime; ctl text; env text; n int := 0;
begin
  -- Every activated environment (20261204100000: one runtime row per environment).
  foreach env in array array['Production', 'Sandbox'] loop
    select * into rt from private.economy_runtime where environment = env for update;
    continue when rt.mode not in ('authoritative', 'contained');
    n := n + 1;
    if rt.mode = 'authoritative' then
      perform private.economy_transition('contained', rt.state_version, current_setting('pt.reason'), null, null,
                                         current_setting('pt.operator'),
                                         current_setting('pt.ticket') || ':contain-' || lower(env), env);
    end if;
    foreach ctl in array array['cosmetic_purchases_enabled', 'sales_enabled'] loop
      select * into rt from private.economy_runtime where environment = env for update;
      perform private.set_economy_control(ctl, 'false'::jsonb, rt.state_version, current_setting('pt.reason'),
                                          current_setting('pt.operator'),
                                          current_setting('pt.ticket') || ':' || ctl || '-' || lower(env), env);
    end loop;
  end loop;
  if n = 0 then
    raise exception 'economy containment applies to an activated economy (no environment is activated); use the purchase containment';
  end if;
end $$;
select environment, mode, state_version, cosmetic_purchases_enabled, fulfillment_hold from private.economy_runtime order by environment;
commit;

-- Recovery: private.economy_transition('authoritative', <state_version>, '<reason>', p_environment => '<env>')
-- (optionally p_config_version => '<another approved config>'), then reopen the
-- switches with private.set_economy_control. Never delete ledger rows or edit
-- balances here; corrections are new ledger events.
