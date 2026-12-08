# PerfectTap 1.2.0: Commercial Activation Procedure (Production sales)

> **STATUS 2026-12-07: DONE.** Production sales opened 17:49Z, closed 18:1xZ (INC-1.2.0-invalid-signature), fixed (verify-purchase/app-store-notifications v4), reopened 18:36Z. First real purchase verified end to end at 18:37Z. See RELEASE_LEDGER_1.2.0.md.
> Lesson: Step 0 (a real Apple-signed JWS through the deployed function) is **mandatory** for any future change to the verification path. `scripts/edge-verify-e2e/run.sh` must pass before deploying.

Status snapshot (read-only, 2026-12-07):
- 1.2.0 (build 6) is `READY_FOR_SALE`, released 2026-12-06 20:07 UTC (22:07 Israel). The release type was changed to SCHEDULED, so it went out automatically and not through manual Release. Phased release is ACTIVE, day 1 of 7.
- All 9 IAPs are `APPROVED`, and all 9 are `enabled` in `private.iap_products`.
- Production economy: `authoritative`, config `cosmetic-studio-rc1`, `cosmetic_purchases_enabled=true`, `fulfillment_hold=false`, state_version 4.
- Studio catalog: 50/50 shop items and 3/3 bundles enabled.
- Sales: **Production `false`**, Sandbox `true`. `get_iap_sales_status()` returns production.salesEnabled=false, so 1.2.0 clients show IAPs as unavailable.
- `purchase_ledger`: 0 rows in every environment. `app_store_notifications`: 0 rows. The demo account was last signed in on 2026-12-05 15:57 UTC (the setup check). **No Apple-signed transaction has ever passed verify-purchase → fulfillment.**
- Edge functions ACTIVE: verify-purchase v3, app-store-notifications v3, admob-ssv v2. ASSN V2 URLs (Production and Sandbox) were set on 2026-12-03.

Nothing below runs without the owner's explicit approval.

## Step 0: Zero-money end-to-end check (recommended, ~15 min, owner on device)
1. Install build 6 from TestFlight (Sandbox purchases, no real charge).
2. In the app, sign in to the demo account (Settings → ACCOUNT → Cloud Backup → SIGN IN). That account is Sandbox-classified. A purchase from a regular account would be recorded as `environment_mismatch` and not credited.
3. Buy **Coins 500**, then buy one Studio item with coins, then Restore Purchases.
4. Operator verifies (read-only):
   ```sql
   select environment, product_id, fulfillment_status, fulfilled_at from private.purchase_ledger order by created_at desc limit 5;
   ```
   Expect one Sandbox row with status `fulfilled`, and coins credited in the ledger.
5. Optional: ASC → App → App Store Server Notifications → "Request a Test Notification" (Sandbox), then check that `private.app_store_notifications` gains a row.

## Step 1: Pre-flight (read-only)
```sql
select environment, mode, active_config_version, cosmetic_purchases_enabled, fulfillment_hold, state_version
from private.economy_runtime;                                   -- Production: authoritative / true / false
select environment, sales_enabled from private.iap_sales_control; -- Production: false
select count(*) filter (where enabled) from private.iap_products; -- 9
```

## Step 2: Open Production sales (one transaction, audited)
```sql
do $$ declare sv bigint; begin
  select state_version into sv from private.economy_runtime where environment = 'Production';
  perform private.set_economy_control('sales_enabled_production', 'true', sv,
    '1.2.0 commercial launch (owner-approved)', 'claude-launch-orchestrator',
    'LAUNCH-1.2.0-sales', 'Production');
end $$;
```
Run with `supabase db query --linked -f <file>`. The function checks state_version, refuses if the economy is not authoritative, and writes `private.support_actions`.

## Step 3: Verify
```sql
select public.get_iap_sales_status();  -- production.salesEnabled = true, 9 products
select action, at, ticket from private.support_actions order by at desc limit 1;  -- LAUNCH-1.2.0-sales
```
Clients pick up the change within ≤10 min (`ServerSalesStatus.maxAge`).

## Step 4: First real purchase (owner, real money, explicit approval)
The owner buys the smallest product (Coins 500) on the App Store build, signed in with a real account. Expect a `purchase_ledger` row with environment `Production`, status `fulfilled`, and the balance credited. Refund handling (ASSN `REFUND`) only shows when Apple processes a refund, which takes days. Until then it is covered by unit tests and the signature check, not by live evidence.

## Monitoring (first 72h, read-only)
```sql
select environment, fulfillment_status, count(*), count(revoked_at) from private.purchase_ledger group by 1,2;
select notification_type, count(*) from private.app_store_notifications group by 1;   -- adjust to column names
select count(*) from private.unattributed_iap_review;
```

## Rollback / containment (all instant, no code)
- Stop new sales: `set_economy_control('sales_enabled_production','false', …)`. Verified purchases already in flight are still recorded and fulfilled.
- C2 (fulfillment problem): `set_economy_control('fulfillment_hold','true', …)`. Transactions are kept as `received_pending_fulfillment` and the client does not `finish()`, so Apple redelivers them.
- C1 (exploit): `economy_transition('contained', …)`. Studio and coin purchases are frozen, while refunds and restores are still processed.
- There is never a transition back to `legacy`.

## Open gaps (not verified on a physical device)
Real-device purchase, Restore, Ask to Buy, refund/revocation, SIWA end to end, ads/SSV, on-device performance, and audio (AirPods/interruptions). None of these were performed, and none is claimed.
