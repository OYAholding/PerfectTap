# PerfectTap 1.2.0 — economy runtime contract (server ↔ client, final)

Source of truth for the server side as implemented on `agent/b-economy-runtime`:
`supabase/migrations/20261129100000_cosmetic_studio_catalog.sql`,
`20261129110000_economy_runtime_state.sql`, `20261129120000_loadout_validation.sql`.
Tests: `supabase/tests/database/economy_runtime.test.sql`,
`economy_adversarial.test.sql`, `cosmetic_studio_catalog.test.sql`,
`supabase/tests/concurrency/economy_concurrency.sh`.
Deviations from the Lead's draft (`CONTRACT_B_C.md`) are marked **Δ**.

Nothing here is deployed. Production is at `20261114120000`.

## 1. Policy RPC

`public.get_client_policy()`: a security-invoker wrapper over
`private.get_client_policy()` (security definer, stable, `search_path = ''`).
EXECUTE is granted to `authenticated` only. It is revoked from `public`, `anon`
and `service_role`.

```json
{
  "schemaVersion": 1,
  "economyMode": "legacy" | "activating" | "authoritative" | "contained",
  "cosmeticPurchasesEnabled": false,
  "fulfillmentHold": false,
  "minSupportedBuild": null,
  "minSupportedVersionLabel": null,
  "accountStatus": "accepted" | "review" | "rejected" | "unreconciled",
  "serverTime": "2026-11-29T21:00:00Z"
}
```

- All eight keys are always present. `null` values are JSON `null`.
- `accountStatus` is the caller's `private.economy.legacy_status`. `pending`, or
  no economy row yet (an account before its first save), is reported as
  `unreconciled`.
- `cosmeticPurchasesEnabled` is the raw switch. The switch can only be opened
  in `authoritative` mode on a config with `cosmetic_studio: true`. The server
  refuses a purchase in every other mode anyway.
- Client rule (unchanged): any decode failure, a `schemaVersion` other than 1,
  an unknown enum value, a missing key or any error means purchases are
  closed. A cosmetic purchase needs every one of these:
  - both compiled flags are on;
  - the policy is fresh (fetched for the current uid less than 10 minutes ago,
    and fetched again right before the purchase);
  - `economyMode == "authoritative"`;
  - `cosmeticPurchasesEnabled == true`;
  - `accountStatus == "accepted"`.

## 2. Canonical runtime state

`private.economy_runtime` has a single row (`id boolean primary key default true check (id)`).

Columns:
- `mode`
- `active_config_version`
- `activated_at`
- `cosmetic_purchases_enabled`
- `fulfillment_hold`
- `min_supported_build`
- `min_supported_version_label`
- `reconcile_run_id` **Δ** (added)
- `state_version`
- `updated_at`, `updated_by`, `note`

### Invariants (database-enforced)

| Rule | Enforced by |
|---|---|
| `legacy` ⇒ `activated_at`, `active_config_version` and `reconcile_run_id` are null, and cosmetics are closed | CHECK |
| `activating` ⇒ a target config and a reconcile run are set, `activated_at` is null, and cosmetics are closed | CHECK |
| `authoritative` / `contained` ⇒ `activated_at` and a config are set | CHECK |
| Any mode other than `legacy` ⇒ its config exists and is approved (`approved_by` and `approved_at`) | constraint trigger |
| Only these transitions are allowed: `legacy→activating`, `activating→authoritative`, `activating→legacy` (abort), `authoritative↔contained` | constraint trigger |
| `activated_at` is immutable once set, so the economy never returns to `legacy` after activation | constraint trigger + CHECK |
| The config can change only on `contained→authoritative` | constraint trigger |
| Writes only through the functions below; `state_version` advances by exactly 1; the row cannot be deleted or truncated | writer guard trigger, TRUNCATE trigger |
| `economy_configs.active` is derived: it is true only for the runtime config in `authoritative` / `contained`. A direct change is refused, and the runtime config cannot be un-approved | trigger on `economy_configs` |

### Lock order

Every economy writer takes the runtime row `FOR SHARE` first. That covers:
- every client economy RPC, `save_profile` and legacy claims;
- `record_verified_purchase`, `revoke_purchase` and `reinstate_purchase`;
- notifications and reconcile batches.

Transitions take the row `FOR UPDATE`, so they wait for writes already in
flight and block new ones. The lock order is runtime → purchase_ledger →
economy → profiles → profile_data.

### Functions

All are SECURITY DEFINER with `search_path = ''`. They are executable only by
the database owner: no grant to `anon`, `authenticated` or `service_role`.
Every successful call writes one row to `private.support_actions`.

- `private.economy_transition(p_target text, p_expected_state_version bigint,
  p_reason text, p_config_version text default null, p_params jsonb default null,
  p_operator text default null, p_ticket text default null) → jsonb` **Δ** (adds
  `p_params`, `p_operator` and `p_ticket`)
- `private.set_economy_control(p_control text, p_value jsonb,
  p_expected_state_version bigint, p_reason text, p_operator text default null,
  p_ticket text default null) → jsonb` **Δ** (key/value form). The controls are:
  - `cosmetic_purchases_enabled`
  - `fulfillment_hold`
  - `min_supported_build`
  - `min_supported_version_label`
  - `sales_enabled_sandbox` and `sales_enabled_production` (these write
    `private.iap_sales_control`)

  Opening cosmetics or a sales switch requires `authoritative` mode. Closing
  is always allowed.
- `private.economy_reconcile_batch(run_id, limit)`
- `private.economy_resume_activation(limit)`
- `private.economy_abort_activation(sv, reason)`
- `private.economy_activation_progress()` (read only)
- `private.fulfill_held_purchases(limit, operator, ticket)`: credits C2-held rows
  after the hold is lifted (§4)
- `private.reconcile_legacy_economy(dry_run, …, p_operator, p_ticket, p_reason)`:
  post-activation reconcile. **Owner-only** (the `service_role` grant was
  removed). The write path requires operator, ticket and reason and is audited.

The session setting `perfecttap.economy_runtime_writer` lets the owner bypass
the writer guard. It is an owner-level bypass only: clients cannot set it
through PostgREST and hold no table grant. The CHECK constraints and the
constraint trigger still apply to any write.

`support_adjust_balance` and `support_set_legacy_opening` are refused while
the mode is `activating`. Resolve review cases after the cutover.

A stale `p_expected_state_version` raises `economy: stale state_version
(expected X, current Y)`. Two concurrent transitions with the same version:
the second waits for the row lock, then fails. This is verified in
`economy_concurrency.sh` (T1).

### Activation (`legacy → activating → authoritative`)

1. **`legacy → activating`** takes an approved `p_config_version` and optional
   threshold overrides in `p_params`. It:
   - opens a reconcile run (`private.economy_reconcile_runs`);
   - creates an economy row for every profile that lacks one.

   From then on, legacy economic writes are frozen:
   - `save_profile` raises `economy_transition` and applies **nothing** (no
     coins, items, loadout or any other field). **Δ**: the whole payload is
     rejected, not just the economic keys.
   - `claim_legacy_profile_fresh` (the claim-legacy-account Edge Function)
     raises `economy_transition`. The function answers 500 `claim_failed` and
     the app retries.
   - Every client economy RPC raises `economy_transition`.
   - StoreKit is still recorded. An account not yet reconciled keeps the
     credit in `pending_iap_coins`; an account already reconciled is credited
     through the ledger.
2. **Reconcile batches**: `economy_reconcile_batch(run_id, limit)` is
   idempotent and resumable (`economy_resume_activation(limit)`). Each account
   without a snapshot in the run gets:
   - one immutable `private.legacy_economy_snapshots` row (append-only trigger);
   - a classification using the 20261127 rules (`private.classify_legacy_balance`).

   The batch also writes `economy.confirmed_balance`, `legacy_status`, a
   `legacy_reconciled` ledger event and a `legacy_economy_reviews` row.

   | Class | Opening balance | Profile coins |
   |---|---|---|
   | accepted | the current legacy balance (never reduced) | unchanged |
   | review / rejected | `verified_floor`: paid Production coins already in the balance (= paid − still pending) | **unchanged**. The gap is kept in `disputed_balance` and in the frozen profile balance; it is never deleted |

   Then `pending_iap_coins` become `iap_coins` ledger credits:
   - each credit is linked to its transaction (`metadata.transaction_id`, key
     `iap_event_key('iap_coins', env, tx)`), so a replay after the cutover
     answers `already_granted`;
   - credits are allocated newest pack first;
   - any remainder that cannot be attributed is credited with
     `unattributed: true`.
3. **Cutover `activating → authoritative`** is atomic. It is refused while any
   economy row has `legacy_status = 'pending'` or no snapshot in the run. It
   converts the pending coins that arrived during the activation, sets
   `activated_at` and derives `economy_configs.active`.
4. **Abort `activating → legacy`** is possible only before the cutover. It
   returns the run's accounts to `pending`, marks the run `aborted`, and keeps
   snapshots, reviews and ledger rows.

Accounts that become `pending` after the cutover (a legacy claim) are
reconciled with `private.reconcile_legacy_economy(false, p_operator => …,
p_ticket => …, p_reason => …)`. In these post-activation runs:
- The opening is never set below `private.ledger_balance(user)`, the balance
  derived from the ledger. That is the last opening written by a reconcile or
  a support resolution, plus every paid, earned or spent delta since. The
  floor is never `confirmed_balance`, which can hold a client-supplied number.
  The rest of the candidate becomes `disputed_balance`.
- On every claim path, the candidate = the legacy coins read from the legacy
  source (`legacy.players`, refreshed from the signed-in Firestore document)
  plus `ledger_balance(user)`. `profile_data` is never read after the insert
  triggers. Paid and earned coins are counted exactly once, including a coin
  pack bought before the first profile save. A client-supplied number never
  counts. `confirmed_balance` is set to the ledger balance, and the reconcile
  classifies the sum; any excess becomes disputed.

**Thresholds** (awaiting owner approval; these are the defaults from
`private.legacy_reconcile_default_params()`):

| Parameter | Default |
|---|---|
| `base_allowance` | 2000 |
| `daily_allowance` | 2500 |
| `per_game_allowance` | 120 |
| `review_factor` | 3 (rejected above `allowance × review_factor` unless legacy play history supports `review`) |
| `max_age_days` | 180 |

Override them per activation with
`p_params => '{"review_factor":4}'`. The parameters are stored on the run and
on every snapshot.

## 3. Error codes (shape unchanged: `P0001` with the code as the message)

| Code | When |
|---|---|
| `economy_disabled` | mode `legacy`, on every client economy RPC (never fall back to a legacy purchase) |
| `economy_transition` | mode `activating`: economy RPCs, `save_profile`, legacy claims. Retryable; nothing changed |
| `economy_contained` | mode `contained`: purchases, bundles, `submit_economy_event`, daily reward, SSV grants. Retryable |
| `cosmetic_purchases_disabled` | the switch is off, for a protected Studio item or a bundle (checked after the item lookup) |
| `account_under_review` | **Δ** any account whose `legacy_status` is not `accepted` (including `pending`) calling `purchase_economy_item` / `purchase_economy_bundle` |
| `item_unavailable` | the item or bundle is unknown or disabled in the active config |
| `legacy_review_required` | (existing, kept) non-accepted accounts on the earning RPCs (`submit_economy_event`, daily reward) |
| existing | `invalid_payload`, `duplicate` (status), `insufficient_coins`, `already_owned` (status), `rate_limited`, `already_claimed`, `claim_limit`, `profile_required` |
| `invalid_environment` | **Δ** new: `record_verified_purchase` / notifications with an environment other than Production or Sandbox |

## 4. verify-purchase under the fulfilment hold (C2)

- When `fulfillment_hold = true`, `record_verified_purchase` still inserts the
  ledger row (`fulfillment_status = 'received_pending_fulfillment'`), credits
  nothing and returns `fulfillment_held`. The Edge Function answers HTTP 503
  `{"status":"fulfillment_held","retryable":true}`.
- A retry while the hold is on gets the same answer. A retry after the hold is
  lifted fulfils the purchase once and returns `granted`.
- Lifting the hold (`set_economy_control('fulfillment_hold', 'false', …)`)
  also fulfils every held, non-refunded row server-side, exactly once. The
  client's later retry answers `already_granted`.
- **Δ** Lifting the hold only flips the flag. The owner then runs
  `private.fulfill_held_purchases(limit)` (also run by
  `pt-support.sh hold off`). It works in idempotent batches; each row runs in
  its own subtransaction, so a failing row is reported and skipped and never
  rolls back the lift or the other credits. Re-run it until `remaining = 0`.
- **Lead amendment:** while the hold is on, the client may still unlock
  **non-consumable** entitlements (Remove Ads, premium skins) from Apple's
  verified signed transaction history. The transaction stays unfinished
  until the server acknowledges it. **Coins are never credited while held.**
- A refund of a held row marks it revoked and debits nothing. A reversal
  re-queues it, or fulfils it if the hold is off.
- Refunds, revocations, reversals and restores are never blocked by C1 or C2.

## 5. Environment

- The environment comes only from the verified JWS (`environment`). For App
  Store Server Notifications V2, `data.environment` and the signed
  transaction's `environment` must agree (`notificationEnvironment` in
  `_shared/purchases.ts`).
- Only `Production` and `Sandbox` are accepted. `Xcode` and `LocalTesting`
  get `invalid_environment` (400 in the Edge Function).
- `purchase_ledger` primary key: `(environment, transaction_id)`.
- Ledger keys for Production are unchanged; Sandbox keys are namespaced
  (`iap_event_key`).
- `revoke_purchase` / `reinstate_purchase` with `p_environment = null`
  (operator calls) match a transaction only if it is unambiguous. Otherwise
  they raise `ambiguous_transaction`. Notifications always pass their signed
  environment, so a Sandbox notification can only touch Sandbox rows.
- **Account environment (owner decision 2026-12-03, migration 20261204100000;
  supersedes the earlier "first Sandbox transaction flags the account" rule):**
  - Every account has exactly one environment in `private.account_environment`,
    assigned when the auth user is created and immutable afterwards.
    Production is the default. Sandbox is assigned only when the account's
    email was put on `private.sandbox_identity_allowlist` by an operator
    (`private.support_allow_sandbox_identity`, audited) **before** the account
    existed. No account is ever converted, not even an empty one.
  - `private.env_of(uid)` fails closed (`environment_unassigned`).
    `private.is_test_account(uid)` is now `env_of(uid) = 'Sandbox'`;
    `economy.is_test_account` is deprecated and never written.
  - `mark_test_account` and its `leaderboard_scores` deletion are removed. A
    Sandbox transaction never changes or deletes Production scores,
    leaderboards, friendships, history, balances or entitlements.
  - A verified transaction whose signed environment differs from the account
    environment is recorded with `fulfillment_status = environment_mismatch`,
    credits nothing in either environment and is answered HTTP 409
    `environment_mismatch`; the app keeps it unfinished (never a provisional
    unlock). Support closes it only via
    `private.support_resolve_environment_mismatch` (refund advised / void).
  - The App Review account is a dedicated, pre-provisioned Sandbox identity.
- **Runtime per environment:** `private.economy_runtime` has one row per
  environment (primary key `environment`). Transitions, controls, holds,
  reconcile runs and the client policy are environment-scoped
  (`p_environment`, default `Production`). Sandbox can run the authoritative
  economy while Production stays legacy. `economy_configs.active` mirrors the
  Production runtime only.
- **Transaction-level accounting:** `pending_iap_coins` is frozen (a trigger
  refuses any increase). A coin pack that arrives while its account is not
  authoritative stays `received_pending_fulfillment` and is credited once
  (`iap_event_key`) when that account is reconciled or StoreKit redelivers it.
  A historical aggregate that cannot be attributed goes to
  `private.unattributed_iap_review` and is only credited or voided by
  `private.support_resolve_unattributed_iap` (deterministic key from the
  review id). Legacy reconciliation counts paid coins and refunds in the
  run's own environment only.

## 6. Loadout (`equipped_cosmetics`)

The rules are applied by the `profile_data` storage guard, on every write and
in every mode, after protected ids were filtered:

- unknown slot → dropped;
- value not `^[a-z0-9_]+\.<slot>$` → dropped;
- not owned → dropped;
- `default.<slot>` → always kept;
- more than 32 keys, a non-object or JSON `null` → ignored (the stored value
  is kept);
- **Δ** key absent → the stored value is kept (re-validated).

It never adds anything to `owned_items`. Dropped entries are logged
(`economy_events.kind = 'loadout_sanitized'`) only when the stored loadout
actually changes, so re-sending already stripped entries logs nothing. Migration `20261129120000`
re-validates every stored loadout once at deploy, with
`reason = 'deploy_cleanup'`.

## 7. Protected Studio ids

`private.protected_item_ids` registers the 27 Studio items and 3 bundles.
`private.is_protected_item_id()` also protects, fail-closed:
- any future `<collection>.<slot>` Studio id;
- any `bundle.*` id.

`default.<slot>` is never protected.

The `profile_data_ownership_guard` trigger (BEFORE INSERT/UPDATE) removes a
protected id from `owned_items` unless a `shop_purchase` ledger delta of that
player paid for it (`metadata.item_id` / `metadata.item_ids`). This holds:
- in every mode (`legacy` included);
- on every path: `save_profile`, legacy claim / link, `set_profile_item`,
  direct SQL.

Every removal is audited (`economy_events.kind = 'protected_items_stripped'`,
`detail.reason`). The guard also replaces a non-array `owned_items` with `[]`.

**Deploy-time cleanup:** migration `20261129100000` touches the existing rows
that already hold protected ids. Before this migration no ledger purchase of a
Studio id can exist, so every such id is unpaid. The guard strips them during
the deploy, and each strip is audited with `reason = 'deploy_cleanup'`.
Nothing else in those rows changes.
Coin-shop themes, starter / season items and IAP skins are not protected.

**Note:** the server has no account merge or link RPC. Linking a legacy
Firebase account goes through `claim_legacy_profile_fresh`, which the trigger
covers. Granting a Studio item for goodwill needs a ledger event; there is no
support shortcut.
