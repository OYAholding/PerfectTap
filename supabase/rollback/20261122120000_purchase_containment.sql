-- Emergency purchase containment (C1 commerce freeze for StoreKit).
-- Run only against the confirmed PerfectTap project, as the database owner,
-- with psql variables: -v operator=… -v ticket=… -v reason='…(>= 10 chars)'
--
-- Effect: both sales switches closed (clients stop STARTING sales). Verified
-- Apple transactions, refunds, revocations, reversals and restores are STILL
-- recorded and processed: purchase recording is never revoked and products are
-- never disabled here (that would strand paid, unfinished transactions).
-- If paid transactions must not be credited, run 20261129110000_fulfillment_hold.sql (C2).
-- Every step goes through private.set_economy_control (audited, state_version checked).
begin;
select set_config('pt.operator', :'operator', true), set_config('pt.ticket', :'ticket', true),
       set_config('pt.reason', :'reason', true);
do $$
declare sv bigint; env text;
begin
  -- One runtime row per environment (20261204100000): each sales switch is
  -- closed through its own environment's runtime.
  foreach env in array array['Production', 'Sandbox'] loop
    select state_version into sv from private.economy_runtime where environment = env for update;
    perform private.set_economy_control('sales_enabled', 'false'::jsonb, sv, current_setting('pt.reason'),
                                        current_setting('pt.operator'), current_setting('pt.ticket') || ':sales-' || lower(env),
                                        env);
  end loop;
end $$;
select private.get_iap_sales_status();
commit;

-- Recovery (after the incident is understood): private.set_economy_control(
-- 'sales_enabled', 'true', <state_version>, '<reason>', p_environment => '<Production|Sandbox>')
-- — needs that environment's authoritative economy. Never delete ledger rows; corrections are ledger events.
