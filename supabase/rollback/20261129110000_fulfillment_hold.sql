-- C2 fulfilment hold. Run only against the confirmed PerfectTap project, as the
-- database owner: -v operator=… -v ticket=… -v reason='…(>= 10 chars)' -v hold=true|false
--
-- hold=true : verify-purchase still verifies and RECORDS every transaction
--             (purchase_ledger.fulfillment_status = received_pending_fulfillment)
--             but credits nothing and answers HTTP 503
--             {"status":"fulfillment_held","retryable":true}; the app keeps the
--             StoreKit transaction unfinished and retries. Refunds, revocations
--             and reversals are still processed.
-- hold=false: lifts the hold (commits on its own), then credits held,
--             non-refunded transactions in batches through
--             private.fulfill_held_purchases (idempotent; a failing row is
--             reported and skipped; re-run until remaining = 0). The client's
--             retry then answers already_granted.
begin;
select set_config('pt.operator', :'operator', true), set_config('pt.ticket', :'ticket', true),
       set_config('pt.reason', :'reason', true), set_config('pt.hold', :'hold', true);
do $$
declare sv bigint; env text;
begin
  -- Both environments (20261204100000: one runtime row per environment).
  foreach env in array array['Production', 'Sandbox'] loop
    select state_version into sv from private.economy_runtime where environment = env for update;
    perform private.set_economy_control('fulfillment_hold', to_jsonb(current_setting('pt.hold')::boolean), sv,
                                        current_setting('pt.reason'), current_setting('pt.operator'),
                                        current_setting('pt.ticket') || ':hold-' || current_setting('pt.hold') || '-' || lower(env),
                                        env);
  end loop;
end $$;
select environment, fulfillment_hold, state_version from private.economy_runtime order by environment;
commit;
-- Separate transaction: crediting can never roll back the lift.
select case when current_setting('pt.hold', true) = 'false' or :'hold' = 'false'
            then private.fulfill_held_purchases(10000, :'operator', :'ticket' || ':fulfill', 'Production') end as fulfilled_production;
select case when current_setting('pt.hold', true) = 'false' or :'hold' = 'false'
            then private.fulfill_held_purchases(10000, :'operator', :'ticket' || ':fulfill', 'Sandbox') end as fulfilled_sandbox;
select private.economy_activation_progress('Production')->'held_purchases' as held_production,
       private.economy_activation_progress('Sandbox')->'held_purchases' as held_sandbox;
