# PerfectTap 1.2.0 — staging strategy & production deployment plan

Status 2026-11-29: **nothing deployed**. Production (`pgvtaotdyspwnpqtxpju`,
org OYA Games, eu-central-1) is at `20261114120000`; **10 migrations pending**
(the 7 of 2026-11-27 + `20261129100000_cosmetic_studio_catalog`,
`20261129110000_economy_runtime_state`, `20261129120000_loadout_validation`).
The runtime contract is `docs/ECONOMY_RUNTIME_CONTRACT.md`.

## 1. Staging decision (lowest cost, safe)

| Option | Cost | Status |
|---|---|---|
| 1. Local Supabase (Docker) for automated verification | free | **In use.** Full `db reset` of all 13 migrations + 8 pgTAP suites (374 tests) + Edge Functions served locally (`supabase functions serve`) and probed: `admob-ssv` → `invalid_signature`, `verify-purchase` → 401 without JWT, `app-store-notifications` → `verification_not_configured` without Apple secrets (fail closed) |
| 2. Separate free-tier Supabase project | free if a slot exists | **Not available today.** The free tier allows 2 active free projects counted across every org you own/admin; your account already has 3 active projects (Corelim, Corelim Test, PerfectTap). A free slot requires pausing a project — not done (Corelim is out of scope) |
| 3. Extra project in the paid org | ≈ $10/month compute (billed hourly; can be deleted after the rehearsal for a few dollars) | **Needs owner approval** (paid resource). Recommended only for one rehearsal with a restored production backup before G7 |

Recommendation: keep option 1 as the automated gate (it ran on every change
in this session). For the production migration, either approve option 3 for a
one-off rehearsal (restore yesterday's backup into it, run the migrations,
reconcile dry-run, delete it), or accept the local rehearsal + verified
production backup + containment scripts as the safety net. Production is never
used as an experimental staging environment.

## 2. What deploys (in this order)

| Step | Command (owner-gated) | What |
|---|---|---|
| D0 | Dashboard backup / PITR timestamp + `pg_dump` (schema + public/private/legacy) stored encrypted outside git | backup |
| D1 | `./scripts/deploy-supabase.sh` | dry run: CLI version, target guard (`verify_perfecttap_target`), plan |
| D2 | `./scripts/deploy-supabase.sh --apply` | `db push` of the 10 migrations, in this order: `20261122120000` purchase ledger + guard, `20261125130443` authoritative ledger, `20261125200000` economy sources, `20261126090000` sales gate, `20261126120000` season calendar, `20261127110000` economy hardening, `20261127120000` support operations, `20261129100000` Cosmetic Studio catalog + protected ids, `20261129110000` economy runtime state, `20261129120000` loadout validation; Firebase secrets; claim/delete functions; auth config |
| D2b | (part of D2) | **Data change on deploy:** `20261129100000` removes Studio / bundle ids that no ledger purchase paid for from existing `owned_items`. None can be legitimate before this migration, so these are ids forged by modified 1.1.x clients. Each removal is audited: `select user_id, detail from private.economy_events where kind = 'protected_items_stripped' and detail->>'reason' = 'deploy_cleanup'`. `20261129120000` also re-validates stored `equipped_cosmetics`: unknown slots and unowned ids are dropped, logged as `loadout_sanitized`. Nothing else in those rows changes. Both cleanups run inside explicit DO blocks, so the audit reason is set even if the runner does not wrap the file in a transaction |
| D3 | read-only checks | `select mode, state_version from private.economy_runtime` → `legacy`, 1; `select count(*) from private.economy_configs where active` → 0; `… iap_products where enabled` → 0; `select * from public.get_iap_sales_status()` → both `salesEnabled:false`; `select private.economy_activation_progress()`; live 1.1.x smoke (sign-in, save, leaderboard, duel) |
| D4 | `select * from private.reconcile_legacy_economy(true)` | **dry run only**; share the distribution with the owner |
| D5 | `PT_CONFIRM_PRODUCTION=yes APPLE_ROOT_CAS_B64=… APPLE_APP_APPLE_ID=6760975737 ./scripts/deploy-supabase.sh --apply-purchases` | `verify-purchase`, `app-store-notifications`, `admob-ssv` |
| D6 | ASC: ASSN V2 URL (Production + Sandbox) → `…/functions/v1/app-store-notifications`; *Request a Test Notification* | ASSN |
| D7 | AdMob console: SSV URL → `…/functions/v1/admob-ssv` per rewarded unit; verify-URL test returns `verified_no_claim` | SSV |

### Secrets (Supabase → Edge Functions → Secrets; never in git)

| Secret | Used by | Notes |
|---|---|---|
| `SUPABASE_URL`, `SUPABASE_SERVICE_ROLE_KEY` / `SUPABASE_SECRET_KEY` | all | provided by the platform |
| `FIREBASE_PROJECT_ID`, `FIREBASE_WEB_API_KEY`, `FIREBASE_IOS_BUNDLE_ID`, `FIREBASE_JWKS_URL`, `FIREBASE_IDENTITY_URL`, `FIRESTORE_URL` | claim-legacy-account | already deployed (v2) |
| `APPLE_APP_APPLE_ID` (`6760975737`), `APPLE_ROOT_CAS_B64`, `APPLE_ENABLED_ENVIRONMENTS` (`Production,Sandbox`) | verify-purchase, app-store-notifications | Sandbox needed for TestFlight + App Review |
| `ADMOB_ALLOWED_AD_UNITS` | admob-ssv | comma list of the app's rewarded unit ids (recommended) |

## 3. Rollback & containment

- No down-migrations. Containment preserves every ledger row and never
  revokes purchase recording:
  - `pt-support.sh contain purchases <ticket> "<reason>"` — C1 for StoreKit:
    both sales switches closed through `set_economy_control`
    (`supabase/rollback/20261122120000_purchase_containment.sql`);
  - `pt-support.sh contain economy <ticket> "<reason>"` — C1:
    `authoritative → contained` (never `legacy`), cosmetics and sales closed
    (`supabase/rollback/20261125200000_economy_containment.sql`);
  - `pt-support.sh hold on|off <ticket> "<reason>"` — C2 fulfilment hold
    (`supabase/rollback/20261129110000_fulfillment_hold.sql`). `off` lifts
    the flag in its own transaction, then credits held rows through
    `private.fulfill_held_purchases` (batched, idempotent, failing rows
    reported).
- Sales switches are audited (`economy_events.kind = 'iap_sales_control_changed'`).
  TRUNCATE is refused on the runtime row, the snapshots, `iap_sales_control`
  and `support_actions`.
  All three were drilled on the local stack (`sales_gate.test.sql`,
  `economy_runtime.test.sql`).
- Per-product stop: `update private.iap_products set enabled = false where product_id = …`
  **refuses new deliveries of that product** (`disabled_product`): use only for
  a product that must never be granted; prefer the sales switch.
- Full restore from PITR only by owner decision.

### Rollback limitations (read before G-ECON)

- Once `activating → authoritative` has run (`activated_at` set), the economy
  can **never** return to `legacy` — not through the functions, not through a
  raw UPDATE (CHECK + constraint trigger). The only stops are `contained`
  (C1) and the fulfilment hold (C2). A PITR restore is the only way back and
  loses every purchase recorded since.
- An abort (`activating → legacy`) is possible only before the cutover. It
  returns accounts to `pending`; snapshots, reviews and any ledger credits
  converted from `pending_iap_coins` stay (those coins are already in the
  players' profile balance, which the legacy path keeps).
- During `activating`, 1.1.x and 1.2 clients cannot save (`economy_transition`,
  the app keeps local data and retries) and legacy claims fail (retry). Keep
  the window short: run the batches right after the transition.

## 4. G-ECON — activation runbook (owner-gated, after G7/G8, before App Review)

Prerequisites (owner):
1. approval of the economy values and of the activation config
   (`cosmetic-studio-rc1` if Studio coin purchases ship with 1.2.0, else
   `balanced-premium-rc1`) and of the Studio prices;
2. approval of the reconcile thresholds (defaults in
   `docs/ECONOMY_RUNTIME_CONTRACT.md` §2, "Thresholds");
3. new Firebase sign-ups disabled (security review C2);
4. `min_supported_build` decision (UX only, never a security boundary);
5. a fresh backup / PITR timestamp (D0).

All statements run as the database owner (`psql "$PT_SUPPORT_DB_URL"`), one
at a time, reading `state_version` from the previous result.

**Step 0 — dry run (no write, any mode).** Share the distribution with the owner.

```sql
-- (owner only; the service role can no longer run reconcile)
select classification, count(*), sum(legacy_candidate) as coins, sum(verified_floor) as floor
from private.reconcile_legacy_economy(true) group by 1;            -- defaults
select * from private.reconcile_legacy_economy(true, 2000, 2500, 120, 4)
order by legacy_candidate desc limit 50;                             -- candidate thresholds
select private.economy_activation_progress();
```

**Step 1 — approve the config** (data only; nothing changes for players).

```sql
update private.economy_configs set approved_by = 'oya', approved_at = now()
where version = 'cosmetic-studio-rc1';
select state_version from private.economy_runtime;                   -- e.g. 1
```

**Step 2 — legacy → activating** (freezes legacy writes; opens the run).

```sql
select private.economy_transition('activating', 1, 'G-ECON activation per owner approval',
  'cosmetic-studio-rc1', '{"review_factor": 3}'::jsonb, 'oya', 'G-ECON-1');
```

**Step 3 — reconcile in batches** (idempotent; repeat until it returns 0 rows;
safe to re-run after a disconnect).

```sql
select count(*) from private.economy_resume_activation(500);
select private.economy_activation_progress();                        -- unclassified → 0
```

**Step 4 — review the outcome** (`by_class`, `pending_iap_coins` → 0):

```sql
select classification, count(*), sum(opening_balance), sum(disputed_balance)
from private.legacy_economy_snapshots s join private.economy_runtime r on r.reconcile_run_id = s.reconcile_run_id
group by 1;
```

If anything is wrong: **abort** (only now, before the cutover):

```sql
select private.economy_abort_activation(<state_version>, 'G-ECON abort: <why>', 'oya', 'G-ECON-ABORT');
```

**Step 5 — cutover** (atomic; refused while any account is unclassified).

```sql
select private.economy_transition('authoritative', <state_version>, 'G-ECON cutover', null, null, 'oya', 'G-ECON-2');
```

**Step 6 — enable the catalog and the switches** (each call audited).

```sql
update private.economy_shop_items set enabled = true where config_version = 'cosmetic-studio-rc1';
update private.economy_bundles   set enabled = true where config_version = 'cosmetic-studio-rc1';
select private.set_economy_control('cosmetic_purchases_enabled', 'true', <sv>, 'G-ECON open Studio purchases', 'oya', 'G-ECON-3');
select private.set_economy_control('min_supported_build', '7', <sv>, 'G-ECON min build', 'oya', 'G-ECON-4');   -- optional
select private.set_economy_control('sales_enabled_sandbox', 'true', <sv>, 'App Review / TestFlight', 'oya', 'G-ECON-5');
-- Production sales only at release (ledger gate "Production sales"):
select private.set_economy_control('sales_enabled_production', 'true', <sv>, 'release', 'oya', 'REL-1');
```

Support adjustments and legacy resolutions are refused during Steps 2–5
(`activating`). Work the review queue after the cutover.

**Step 7 — verify:** `select public.get_client_policy()` as a test user →
`authoritative` / `accepted`; `pt-support.sh status`; review queue
(`pt-support.sh legacy-queue`).

Dry run vs real: Step 0 and `economy_activation_progress()` never write.
Steps 2–6 write and are audited in `private.support_actions`; the local
rehearsal is `supabase/tests/database/economy_runtime.test.sql` (full path)
and `supabase/tests/concurrency/economy_concurrency.sh` (two sessions).
