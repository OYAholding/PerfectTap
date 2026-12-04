# PerfectTap 1.2.0 — Adversarial security & economy review (2026-11-27)

Two independent read-only reviewers (server: Supabase SQL + Edge Functions;
client: iOS economy / StoreKit / outbox) attacked the 1.2.0 candidate. Every
finding below was re-traced in code before a fix was written. Fixes are
minimal and each has a regression test.

- Server fixes: `supabase/migrations/20261127110000_economy_hardening.sql`
  (+ guarded casts edited in the undeployed `20261125130443`).
- Server tests: `supabase/tests/database/economy_hardening.test.sql` (28),
  updated `economy_ledger.test.sql`; Deno `_shared/admob.test.ts`.
- Client fixes: `EconomyEvent.swift`, `EconomyOutbox.swift`,
  `EconomyService.swift`, `AuthViewModel.swift`, `PurchaseManager.swift`,
  `EntitlementLedger.swift`. Client tests: `EconomyHardeningTests` in
  `PerfectTapTests/EconomyServiceTests.swift`.

Nothing here is deployed. Production is still at `20261114120000`.

## Server findings

| ID | Sev. | Finding | Status | Fix | Test |
|---|---|---|---|---|---|
| C1 | critical | `purchase_economy_item` granted the item even when `apply_economy_delta` answered `duplicate` → reusing any existing event key (e.g. a free wheel spin) bought every shop item for free | **Fixed** | Item granted only when the debit is `applied`; replay of the same purchase → `duplicate`; any other replay → `invalid_payload`. Lock order economy → profile_data (L1) | hardening 4–11 |
| C2 | critical | JIT legacy refresh accepted a Firestore document for any Firebase uid (incl. brand-new accounts whose owner can write the doc) → forged items / premium / auto-accepted coins | **Fixed (after activation) / mitigated (before)** | Import-snapshot uids recorded (`legacy_snapshot_uids`); JIT-only uids recorded. After any owner approval, a claim drops server-owned state (no_ads, season_premium, daily streak) for everyone, drops server-owned + unpaid premium items for JIT-only players, and sends JIT-only coins to `review` (never auto-accepted). **Owner action:** disable new Firebase sign-ups (closes the source) | hardening 25–26 |
| H1 | high | Claiming legacy data on an already-`accepted` account lost the legacy coins (next save pinned to confirmed balance) | **Fixed** | Claimed coins + current balance become the reviewed legacy candidate (`pending`) | hardening 22–24 |
| H2 | high | Reconciliation allowance grew without bound with account age (≈915k for a 1-year account) | **Fixed (policy bound)** | Age counted ≤180 days; Sandbox purchases are not evidence. Allowance parameters stay owner inputs; run dry-run first | hardening 28 |
| M1 | medium | Sandbox purchases credited real coins and counted as paid evidence | **Partly fixed** | Excluded from reconciliation evidence. Crediting Sandbox coins to the tester's own account remains (needed for App Review / TestFlight); documented risk | hardening 28 |
| M2 | medium | `season_premium` was sticky forever and could be client-set in the 1.1 era | **Fixed** | Active economy: premium = verified SSV season ads in the current season ≥ `season_ads_required` | hardening 12–15 |
| M3 | medium | During containment (config inactive) clients could add server-owned items, kept after re-activation | **Fixed** | Once any config was ever approved, the legacy path still filters server-owned items (stored ones kept). Inert before the first approval (1.1 unchanged) | hardening 1–2, 19–21 |
| M4 | medium | 1.1.x clients cannot earn once a config is active | **Open (activation prerequisite)** | Activation of the authoritative economy requires a forced minimum app version; listed as a gate in the runbook | — |
| M5 | medium | Client-reported achievements/challenges could pay >26k coins immediately | **Mitigated** | Server cap `progress_daily_cap` (3000/UTC day, first claim always passes) → `progress_daily_limit`; client keeps such events (never expire). Residual: still claimable over days; server-side evidence for big achievements is a later improvement | hardening 16–18 |
| L1 | low | Lock-order deadlock risk in shop purchase | **Fixed** | see C1 | — |
| L2 | low | Unguarded `::bigint` casts could abort the migration on odd stored coins | **Fixed** | Guarded regex parse (undeployed migration edited) | reset + all suites |
| L3 | low | Daily streak could be preset in the 1.1 era | **Mitigated** | Claim path drops streak after activation; profile path already pins it while active | — |
| L4 | low | Reconcile re-run collided on the deterministic ledger key | **Fixed** | Key includes the candidate | — |
| L5 | low | AdMob callbacks from any ad unit on the account were paid | **Fixed (opt-in)** | `ADMOB_ALLOWED_AD_UNITS` secret; when set, other units are rejected | Deno 2 tests |
| L6 | low | Refund for a deleted account failed forever (FK) | **Fixed** | Tombstone stored without the user | hardening 27 |

Verified sound by the server reviewer: payload validation, uniqueness,
per-user row locks and caps, gameplay plausibility + daily cap, AdMob SSV
signature/replay/timestamp, StoreKit ownership (`appAccountToken`), refund /
reversal symmetry, `coin_debt` never written, privileges (no client-callable
SECURITY DEFINER in `public`), RLS on all new tables, ASSN dedupe/staleness.

## Client findings

| ID | Sev. | Finding | Status | Fix | Test |
|---|---|---|---|---|---|
| H1 | high | `legacy_review_required` dropped earned events; once-per-account events expired after 7 days | **Fixed** | Kept, retried non-blocking every ≥6 h; achievements/challenges/starter never expire. `economy_disabled` fallback: flag must only be enabled with an active config (runbook gate) | `testLegacyReview…`, `testOncePerAccount…` |
| H2 | high | Events earned with no backend user (first launch offline) were dropped | **Fixed** | Kept in an `unattributed` outbox and adopted by the device's first account only; after any account existed they are never adopted (no cross-account credit) | `testEventsEarnedBefore…`, `testEventsWithoutAUser…` |
| M1 | medium | A failed outbox read silently wiped the outbox | **Fixed** | Unreadable file → never written, re-opened later; per-entry lossy decode; non-JSON moved aside | `testOneUndecodable…`, `testCorruptOutbox…` |
| M2 | medium | Guest → account merge unioned claim markers, suppressing the account's own claims | **Fixed (flag ON)** | Markers from the cloud copy when authoritative | (merge is private; covered by review) |
| M3 | medium | Purchases recorded by 1.1.x could never be restored | **Fixed** | Legacy non-consumable markers upgrade to full records (no second grant, server re-acknowledges); legacy refunds revoke; legacy coins untouched | `testLegacyNonConsumable…`, `testRefundOfLegacyRemoveAds…` |
| M4 | medium | Flag ON + on-device verification would finish coin transactions credited nowhere | **Fixed** | Fail-closed `UnavailableVerifier` | `testAuthoritativeBuildWithout…` |
| M5 | medium | Daily claim replaced the whole local profile with the server copy | **Fixed** | Only coins, streak, last claim, owned items | `testDailyClaimNever…` |
| L1 | low | Duel coin event blocked the queue until the score landed | **Fixed** | `duel_score_pending` non-blocking | policy test |
| L2 | low | Cancelled flushes pushed events into long backoff | **Fixed** | Cancellation is not an attempt | — |
| L3 | low | Account switch during verification could apply effects to the new account | **Fixed** | Account re-checked after every verification await → deferred | StoreKit suite |
| L4 | low | Refund delivered while another account is signed in can be missed (finished consumables) | **Open (low)** | Server ASSN revokes server side; client copy corrects on next refresh when flag ON | — |
| L5 | low | Home rewarded ad makes a day-verification call with flag OFF | **No change** | Present since 1.1 (baseline), not a 1.2 regression | — |
| L6 | low | Device clock forward can save a future season number | **Open (low)** | Rollover is forward-only by design; at most one season without reset for that player | — |
| L7 | low | Orphan outbox files of abandoned anonymous uids | **Open (low)** | Bounded, a few KB | — |

Verified sound by the client reviewer: event keys created once and persisted
before send, atomic writes, account binding across awaits, StoreKit pipeline
(finish only after server ack, idempotent ledger, restore never re-credits
coins, refund-before-purchase tombstone, Ask to Buy), Release can never sell,
flag OFF arithmetic identical to 1.1.1.

## Compatibility with the live 1.1.x app

- Before the first owner approval of an economy config, every server path the
  1.1.x app uses behaves as today (pgTAP `perfecttap.test.sql`, hardening 1–2).
- After activation 1.1.x clients cannot earn (M4) → forced minimum version is a
  hard gate for activating the authoritative economy.
- `season_progress_number` is an extra profile key: 1.1.x ignores it; a 1.2
  client adopts a profile without it as the current season (no wipe).

## Economy runtime review (2026-11-29, unified 1.2.0)

Server only. Code: `20261129100000_cosmetic_studio_catalog.sql`,
`20261129110000_economy_runtime_state.sql`, `20261129120000_loadout_validation.sql`.
Tests: `economy_runtime.test.sql`, `economy_adversarial.test.sql`,
`cosmetic_studio_catalog.test.sql`, `supabase/tests/concurrency/economy_concurrency.sh`.
Contract: `docs/ECONOMY_RUNTIME_CONTRACT.md`.

| ID | Sev. | Finding | Status | Fix |
|---|---|---|---|---|
| R1 | high | With no active config, `record_verified_purchase` only bumped `pending_iap_coins` and the client credited locally; `sanitize_economy_legacy` let coins grow ~30k/h and passed every coin-sold item, and **Studio ids** (protected only via `server_owned_items` once a config had been approved) | **Fixed for Studio ids / contained by policy for coins** | Studio + bundle ids are protected in every mode by a `profile_data` storage guard (ledger-backed only). Coin-priced purchases are impossible in `legacy` (`economy_disabled`); opening sales or cosmetics requires `authoritative`. The legacy coin budget is unchanged for 1.1.x compatibility (analysis below) |
| R2 | high | Economy mode was implicit (`economy_configs.active` + "ever approved"), containment flipped it back to the legacy path | **Fixed** | Single `private.economy_runtime` row, CHECK + constraint-trigger invariants, `contained` keeps the pinned path, never `legacy` after activation |
| R3 | high | Containment scripts revoked `record_verified_purchase` / disabled products → paid transactions stranded | **Fixed** | Scripts use the transition function and sales switches; C2 hold records and credits once later |
| R4 | medium | `purchase_ledger` unique on `transaction_id` only; Sandbox credited any account; Xcode accepted | **Fixed** | Key `(environment, transaction_id)`; Production/Sandbox only; first Sandbox transaction flags `is_test_account` (no leaderboard, no mixed duels); notifications scoped to their signed environment |
| R5 | medium | F1–F4 of the Cosmetic Studio proposal | **Verified** | F1 ids registered under every config + storage guard; F2 lock order economy → profile_data (source assertion + two-session drill); F3 grant only on `applied`, key reuse `invalid_payload` before `already_owned`; F4 PK `(config_version, item_id)` has no dependent FK / ON CONFLICT |
| R6 | low | Deleting a player with a support history failed (append-only trigger refused ON DELETE SET NULL) | **Fixed** | Trigger allows only the user_id → NULL update of a deleted account |
| R7 | info | A TestFlight purchase on a real account flags it as a test account (leaderboards) | **Accepted (owner decision 6)** | Documented |

### Legacy +30k/h coin budget (evaluated, not changed)

The 1.1 server allows `old + max(0, 30000 − hour_gain) + offline (20k/h of
real time since the last save, ≤ 500k) + pending IAP coins`. Tightening it now
would hit live 1.1.x players before G-ECON: the 1.1 client earns and spends
locally and has no notion of a server refusal, so a lower cap silently
truncates honest progress (big achievement/challenge rewards of 1000–5000
coins, offline sessions) and the next save loses it for good. Inflation in
this window is bounded and temporary: every legacy balance is classified at
G-ECON (implausible balances open at the verified floor, the rest goes to
review), and no coin-priced purchase exists in `legacy`, so inflated legacy
coins cannot buy Studio items or anything server-owned. Recommendation: keep
the cap; make G-ECON the fix (activate before App Review as planned) and
consider lowering `daily_allowance` / `review_factor` in the reconcile
thresholds instead, which is owner-approved data rather than a behaviour
change for live clients.

---

## Player data, social and environment isolation (branch `fix/player-data-social-1.2.0`, 2026-12-03)

Owner-mandated 1.2.0 scope. Two independent reviewers (server / client), each given the code and the owner rules, not the author's conclusions. Every finding below was verified against the code or by a rolled-back probe on a local database, then fixed with a regression test.

### Audit findings that started this work

| ID | Finding | Fix |
|---|---|---|
| RC-1 | Client codec copied base `best_*` keys into `bestScoresExtra` and encoded them over the typed best (owner's Classic shown as 455 instead of the verified 4,070) | Codec + on-load healing; server `get_my_profile` no longer repeats base keys |
| RC-2 | `save_profile_for` replaced `best_scores` | Per-key maximum inside the upsert (atomic); score history merged by id |
| RC-3 | Home showed the server copy, Classic only | Best of the last played mode, max of all layers, labelled with provenance |
| S1 | Sandbox isolation missing on friends / profiles / search / leaderboard fallback | Canonical `account_environment`, pair guard trigger, RLS, RPC filters |
| S2 | Self-reported bests readable by others | Column grants + verified/legacy-only profiles |
| S5 | Profile sync refusals swallowed | `ProfileSyncMonitor` + banner |
| S6 | First Sandbox purchase converted the account and deleted its leaderboard rows | Removed; pre-provisioned Sandbox identities only; mismatch recorded, never credited |
| S7 | `submit_score` first-insert race | `ON CONFLICT … WHERE` guard (defense in depth: per-user calls were already serialised by the rate-limit row lock) |
| Codex 1–8 | Global runtime, auto-conversion, shared value fields, leaderboard deletion, aggregate pending coins, newest-first attribution, Sandbox in legacy reconcile, random credit ids | Per-environment runtime; identity; per-transaction holds; review queue with deterministic keys; environment-scoped reconcile |

### Server review (all fixed)

| ID | Sev. | Finding | Fix | Test |
|---|---|---|---|---|
| H1 | high | A block or cross-environment Firebase friend made someone else's legacy claim fail permanently (pair trigger raised inside `on conflict do nothing`) | Claim restores only same-environment, non-blocked pairs | `social_history` H1 |
| M1 | medium | `verify_local_restore` returned before any environment check (Sandbox restore unlocked on a Production account) | `edge_account_environment` checked first; fail closed | Deno `purchases.test.ts` |
| M2 | medium | Blocker readable by the blocked player via direct select; self-reported `public_data` readable | Definer RLS helper; `public_data` column not granted | `social_history` M2 |
| L1 | low | Cross-environment blocks; block list leaked other-environment profiles | Same-environment only; list filtered | `social_history` L1 |
| L2 | low | Sandbox identities could read Production period boards | Empty for non-Production callers | `score_integrity` L2 |
| L3 | low | Error codes distinguished unknown / other environment / blocked-by-them | One `player_unavailable` | `social_history` L3 |
| P1 | low | Reconcile hold release could invert the ledger → economy lock order | `FOR UPDATE SKIP LOCKED` | concurrency drill |
| P5 | info | Name anonymisation only in the delete-account function | `BEFORE DELETE` trigger on `auth.users` | `social_history` P5 |
| — | info | `_` acted as a LIKE wildcard in search; out-of-range values in best merges | Escaped; ignored | `social_history`, `score_integrity` |

Accepted / noted: P2 (pre-1.2.0 fulfilled Sandbox rows on Production accounts: 0 in Production, audited); P3 (review queue rows are not linked to later refunds — operator sees both in `support_user_overview`); P4 (an allowlisted email can be squatted before the operator creates the account: denial of service only, the operator re-allowlists another address); unverified opponent scores are visible to the other participant in their own match history (by design: the match row is shared, labelled "unverified").

### Client review (all fixed)

| ID | Sev. | Finding | Fix |
|---|---|---|---|
| H1 | high | A provisional non-consumable unlock stayed after `environment_mismatch` and was re-applied | Withdrawn (`forgetProvisional`), unfinished, persisted mismatch set |
| H2 | high | Device-wide ledger re-applied owned items to an account of another environment | StoreKit transaction environment compared with the account's before any local grant |
| H3 | high | Unknown previous account defaulted to Production (fail open) | Unknown fails closed; 1.1.x data seeded once |
| M4 | medium | Mismatch alert repeated forever | Once per transaction/account, on disk |
| M5 | medium | Offline sign-in could shelve progress / push a placeholder | Retries; never overwrite an unread server copy; never send a profile to another account |
| M6 | medium | Duel Results offered actions for blocked/unavailable/deleted opponents | Server friendship state; unknown = no actions |
| L7/L8 | low | Avatar of unavailable opponents; stale sync banner | Fixed |

### Verification evidence

pgTAP 814/814 (14 files), Deno all pass, integration 10/10, economy concurrency drill ALL OK, `scripts/qa/concurrency_scores.sh` PASS (the concurrent-save case fails on the old head), function drift check PASS (no guard lost in 37 redefined + 8 re-signed functions), real-data rehearsal on the 2026-12-03 Production backup: all player-data fingerprints identical after the 13 migrations; best-score repair dry run = 2 rows (owner Classic 455 → 4070 verified; one QA account). PerfectTapTests 395, 0 failures.
