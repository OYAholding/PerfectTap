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
declare sv bigint;
begin
  select state_version into sv from private.economy_runtime where id for update;
  perform private.set_economy_control('fulfillment_hold', to_jsonb(current_setting('pt.hold')::boolean), sv,
                                      current_setting('pt.reason'), current_setting('pt.operator'),
                                      current_setting('pt.ticket') || ':hold-' || current_setting('pt.hold'));
end $$;
select fulfillment_hold, state_version from private.economy_runtime;
commit;
-- Separate transaction: crediting can never roll back the lift.
select case when current_setting('pt.hold', true) = 'false' or :'hold' = 'false'
            then private.fulfill_held_purchases(10000, :'operator', :'ticket' || ':fulfill') end as fulfilled;
select private.economy_activation_progress()->'held_purchases' as held_purchases;
