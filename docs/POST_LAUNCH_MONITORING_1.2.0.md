# PerfectTap 1.2.0 — Post-launch monitoring and incident controls

Status: plan only (2026-12-03). It uses services that already exist; nothing here is paid or new.
**There is no automated, always-on monitor.** Every check below is run by a person, by the owner or by a Claude session when one is open. Nobody may claim continuous monitoring unless an authorized mechanism (for example a scheduled task approved by the owner) actually exists.

## Sources (existing)

| Signal | Where |
|---|---|
| Crashes, hangs, launch time, energy | Xcode → Organizer → Crashes / Hangs / Metrics (App Store + TestFlight builds); App Store Connect → App Analytics |
| Installs, sessions, retention, conversion | App Store Connect → App Analytics; Firebase Analytics (consent-gated) |
| Purchases, refunds, revenue | App Store Connect → Sales and Trends / Payments; `private.purchase_ledger` via `scripts/support/pt-support.sh` |
| Purchase verification, ASSN, AdMob SSV errors and latency | Supabase Dashboard → Edge Functions → `verify-purchase`, `app-store-notifications`, `admob-ssv` → Logs / Invocations |
| Database load, API errors, auth | Supabase Dashboard → Reports (Database, API, Auth) |
| Economy state and abuse | `pt-support.sh status`, `economy-watch`, `refund-watch`, `legacy-queue` |
| Rewarded-ad verification | AdMob → Rewarded ad units → SSV status; `admob-ssv` logs |

## Cadence

- **Release day and the 7-day phased rollout:** check twice a day. Run every row of the threshold table.
- **Days 8–30:** check once a day.
- **After day 30:** check weekly, plus a 30/60/90-day economy review: earned, spent, balance p50/p90/p99, time to first purchase, Studio purchases (`docs/ECONOMY_1_2_0_EXECUTION.he.md`).

## Thresholds and actions

| Signal | Watch | Act (incident) | First action |
|---|---|---|---|
| Crash-free sessions (1.2.0) | < 99.5 % | < 99 %, or any crash cluster on the tap / round-end path | Pause the phased release (ASC → Pause). Diagnose; fix on `hotfix/1.2.x` |
| Hangs | new hang signature ≥ 5 users | hang on launch or in gameplay | Same as above |
| `verify-purchase` 5xx or `retryable` ratio | > 2 % of calls in 1 h | > 10 %, or any 1 h with 0 successes while purchases are attempted | Check logs. If the fault is fulfilment logic: `pt-support.sh hold on` (C2). Paid transactions stay unfinished and are credited later |
| Duplicate or missing grants | any ledger row granted twice; any `received_pending_fulfillment` older than 24 h without a hold | any confirmed double credit | `pt-support.sh contain purchases` (C1), then `purchase <txid>`. Correct through `adjust` (audited) |
| Refund rate (coins) | > 5 % of coin-pack transactions in 7 days | > 10 %, or one account with ≥ 3 refunds | `refund-watch`. Per-account review; policy as approved (deduct to 0, no debt) |
| Restore failures | user reports, or Restore errors in logs | systematic failure | Restore never depends on the sales switch. Inspect `verify-purchase` / StoreKit errors; hotfix if client-side |
| Auth (Sign in with Apple / linking) | auth error rate > 2 % | > 10 %, or linking failures that block coin purchases | Supabase Auth logs; verify the Apple provider configuration |
| Economy abuse | `economy-watch`: accounts at the daily cap ≥ 3 days in a row | implausible balances growing after G-ECON | `contain economy` (contained mode), then review. **Never** go back to legacy |
| Legacy review queue | > 50 open, or any older than 7 days | — | `legacy-queue`, then `legacy-resolve` (audited) |
| Edge Function latency | `verify-purchase` p95 > 2 s | p95 > 5 s | Supabase Reports. Check the DB and lock contention (`economy_runtime` FOR UPDATE during transitions) |
| Database | CPU > 70 % sustained, or connections > 80 % of the plan limit | errors from saturation | Reduce load. Paid plan changes only with owner approval |
| AdMob SSV | verification failures > 5 % | SSV outage | Rewarded grants pause (server-verified). No client fallback |
| Cosmetic Studio | purchase errors by code (`cosmetic_purchases_disabled`, `account_under_review`, `insufficient_funds`) | unexpected spike in `item_unavailable` or `invalid_payload` | `set_economy_control('cosmetic_purchases_enabled','false', …)` (Studio purchases only) |

## Emergency controls (existing; all server-side, no app update)

| Need | Control | Effect |
|---|---|---|
| Stop new IAP sales | `pt-support.sh contain purchases` (sets `iap_sales_control.sales_enabled = false`) | No new purchases. Delivery, Restore and refunds continue |
| Stop one product | `iap_products.enabled = false` (audited) | That product disappears from the store UI |
| Freeze the economy | `pt-support.sh contain economy` (mode `contained`) | No new coin purchases or grants; balances are pinned; financial obligations are still honoured (C1) |
| Hold fulfilment | `pt-support.sh hold on|off` (C2) | Verified transactions are recorded but not credited. The client does not finish them. They are credited exactly once after `hold off` |
| Stop Studio purchases only | `set_economy_control('cosmetic_purchases_enabled', 'false', …)` | Studio stays browsable; owned items still work |
| Force an update (UX only) | `set_economy_control('min_supported_build', '<CFBundleVersion>', …)` | Update screen on 1.2.0+. It is not a security control |
| Pause rollout | App Store Connect → Phased Release → Pause | Up to 30 days total pause |

Every control is audited in `private.support_actions`. Production use of any control is an owner decision, except containment during an active incident, which the runbook allows; the owner is told at once.

## Incident record

For each incident, record in the ledger (`docs/RELEASE_LEDGER_1.2.0.md`, a new "Incidents" table): the start time, the signal, the control applied (with its `support_actions` id), the users affected, the resolution, and the follow-up for 1.2.1.
