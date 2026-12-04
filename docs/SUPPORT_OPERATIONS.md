# PerfectTap — internal support & operations (1.2.0)

No admin app. Support runs through owner-only Postgres functions
(`supabase/migrations/20261127120000_support_operations.sql`) and one
protected CLI (`scripts/support/pt-support.sh`).

## Security model

- Functions live in `private`, `SECURITY DEFINER`, empty `search_path`.
- Executable **only** by the database owner (connection string). Not by
  `anon`, `authenticated` or `service_role`: a leaked Edge Function key cannot
  adjust balances or read support data (pgTAP `support_operations.test.sql`).
- Every write needs operator + ticket + reason (≥10 chars), is idempotent per
  ticket, goes through the ledger (`apply_economy_delta`: never below zero,
  `coin_debt` untouched) and writes one row to the append-only
  `private.support_actions` (UPDATE/DELETE blocked by trigger).
- The CLI refuses Corelim connection strings, prints the target without the
  password, runs reads inside `READ ONLY` transactions, binds every argument
  as a psql variable (no SQL injection) and requires `PT_CONFIRM=yes` for
  writes.

```bash
export PT_SUPPORT_DB_URL='postgresql://…'   # owner only; never commit or paste in chat
export PT_SUPPORT_OPERATOR='oya'
```

## Workflows

| Need | Command | Notes |
|---|---|---|
| Find a player | `pt-support.sh find <uid|username|friend code|email>` | |
| Inspect everything for a player | `pt-support.sh user <uid> [ledger_limit]` | economy row, legacy review, purchases, today's grants, recent ledger, past support actions |
| Missing purchase | `pt-support.sh purchase <transaction_id or original_transaction_id>` | Ledger + ASSN notifications + credits. No ledger row → ask the player to *Restore Purchases* while signed in. Owned by another user → shared Apple ID / account switch; do not move without evidence |
| Legacy balance queue | `pt-support.sh legacy-queue [limit]` | `pending` / `review` / `rejected` (JIT-only claims arrive as `review`) |
| Resolve a legacy balance | `PT_CONFIRM=yes pt-support.sh legacy-resolve <uid> <balance> <ticket> "<reason>"` | Balance capped at what the player had (max of legacy candidate / balance); sets `accepted`; owned items untouched |
| Disputed balance / goodwill | `PT_CONFIRM=yes pt-support.sh adjust <uid> <±delta> <ticket> "<reason>"` | ±50,000 max, never below zero, requires an accepted legacy status, one adjustment per ticket |
| Refund abuse monitor | `pt-support.sh refund-watch [days]` | players with refunds in the window, coin refunds, purchases, balance |
| Economy abuse monitor | `pt-support.sh economy-watch [days] [limit]` | top earners, capped amounts, days at cap |
| Economy state | `pt-support.sh status` | runtime mode, state_version, switches, activation progress (unclassified accounts, pending IAP coins, held purchases), sales switches |
| Emergency containment (C1) | `PT_CONFIRM=yes pt-support.sh contain economy|purchases <ticket> "<reason>"` | `economy`: authoritative → **contained** (never legacy) + cosmetics and sales closed. `purchases`: both sales switches closed. Purchase recording is never revoked. Preserves every ledger row |
| Fulfilment hold (C2) | `PT_CONFIRM=yes pt-support.sh hold on|off <ticket> "<reason>"` | `on`: verified purchases are recorded (`received_pending_fulfillment`) but not credited; the app gets 503 retryable and does not finish the transaction (it may still unlock non-consumables from Apple's signed history; never coins). `off`: lifts the flag, then `private.fulfill_held_purchases` credits held rows exactly once, in batches; failing rows are reported and skipped. Re-run `select private.fulfill_held_purchases(10000)` until `remaining` is 0 |

Suggested review cadence after activation: `refund-watch 7` and
`economy-watch 1 50` daily for 14 days, then weekly (runbook §14).

## Containment levels (1.2.0 runtime, `docs/ECONOMY_RUNTIME_CONTRACT.md`)

| Level | What stops | What always continues |
|---|---|---|
| C1 `contained` | coin purchases and bundles, gameplay / quest / wheel / daily / achievement grants, rewarded-ad SSV grants (all answer `economy_contained`, retryable), cosmetic and sales switches closed | save_profile with pinned coins and protected items; StoreKit purchases credited through the ledger; refunds, revocations, reversals, restores |
| C2 `fulfillment_hold` | crediting of new verified StoreKit purchases (recorded, not credited; 503 retryable) | recording of every transaction; refunds, revocations, reversals |

Choose C1 for an economy bug (earning or spending), C2 for a purchase
crediting bug, both for a suspected StoreKit replay. Leave C2 as soon as the
cause is fixed: held players see "purchase pending" until then. Lifting C1:
`select private.economy_transition('authoritative', <state_version>, '<reason>')`
then reopen the switches with `private.set_economy_control`. The economy can
never be returned to `legacy` after activation.

## Legacy review queue (after G-ECON)

- Every account gets an immutable snapshot (`private.legacy_economy_snapshots`)
  and a class. `accepted` keeps its balance. `review` / `rejected` open at
  the verified floor (paid Production coins); the rest of their old balance
  stays visible (frozen) in the profile and as `disputed_balance`. Nothing is
  deleted. These players cannot buy (`account_under_review`) or earn
  (`legacy_review_required`) until resolved; `get_client_policy` reports
  `review` / `rejected`.
- Work the queue: `pt-support.sh legacy-queue 100` (highest plausibility
  score first) → `pt-support.sh user <uid>` (snapshot evidence: candidate,
  paid coins, account age, games, refunds) → `legacy-resolve <uid> <balance>`
  (capped at what the player had) for a justified balance.
- Accounts that claim a legacy Firebase profile after the cutover arrive as
  `pending` (or `review` for JIT-only documents). Reconcile them in bulk with
  `select * from private.reconcile_legacy_economy(true)` (dry run), then
  `select * from private.reconcile_legacy_economy(false, p_operator => 'oya',
  p_ticket => '…', p_reason => '…')`. The write path is owner-only and
  audited, and runs post-activation only. It never opens an account below its
  current ledger balance; the rest of the candidate becomes disputed.
- Resolutions made in `legacy` mode (before G-ECON) are re-evaluated by the
  activation batch. `adjust` and `legacy-resolve` are refused while the
  economy is `activating`, so resolve review cases after the cutover.
- A Studio item can only be granted through a ledger purchase; there is no
  support shortcut (the storage guard strips any unpaid Studio id).

## Environment identity, mismatches, unattributed coins, best-score repair (20261204100000 / 20261204110000)

Owner-only SQL functions (not anon / authenticated / service_role). Every call is audited in `private.support_actions`.

| Task | Function | Notes |
|---|---|---|
| Pre-provision a Sandbox identity (App Review demo, QA) | `private.support_allow_sandbox_identity(email, operator, ticket, reason)` | Refused if any account already uses the email: existing accounts are never converted. The account must then be created with that email. |
| Close an environment mismatch | `private.support_resolve_environment_mismatch(environment, transaction_id, 'refund_advised' \| 'void', operator, ticket, reason)` | Only after checking with Apple. Never credits either environment. |
| Resolve an unattributed historical coin amount | `private.support_resolve_unattributed_iap(review_id, 'credit' \| 'void', operator, ticket, reason)` | Credit needs the account's authoritative economy; deterministic key from the review id (idempotent). |
| Repair personal bests from verified records | `scripts/ops/reconcile_best_scores.sql` (dry run by default; `-v apply=true -v operator=… -v ticket=… -v reason=…`) | One-way: raises `profiles.best_scores` to the verified best; never lowers, never writes leaderboards, never promotes self-reported or Firebase values. Owner approval required for apply. |
| Status per environment | `scripts/support/pt-support.sh status` | Shows both runtime rows and `economy_activation_progress('Production' / 'Sandbox')`, incl. mismatches and open review items. |

Recovery procedure for an unresolved transaction (`received_pending_fulfillment`, `environment_mismatch`, unattributed review): 1) look it up (`support_purchase_lookup` / progress), 2) verify with Apple (App Store Server API / `iap_reconcile` dry run), 3) decide (fulfil to its owner in its own environment, advise refund, or void), 4) apply through the function above (idempotent), 5) the audit row is written by the function. Never credit another environment; never finish a transaction before its value is persisted.

## Refund policy (RC, owner-approved for testing 2026-11-27)

Refunded coin packs deduct the available balance down to zero; spent coins
are not clawed back and `coin_debt` stays disabled. Repeat refunders show up
in `refund-watch`; any action beyond that is a manual owner decision.

## Verified locally

pgTAP `support_operations.test.sql` 30/30 (incl. deleting a player with a
support history), `economy_runtime.test.sql` (C1/C2 drills, transitions,
audit), `sales_gate.test.sql` (containment script bodies) and a CLI smoke test
against the local stack (status, hold on/off, contain economy/purchases).
