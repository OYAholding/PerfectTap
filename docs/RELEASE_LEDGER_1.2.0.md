# PerfectTap 1.2.0 — Release Ledger (single source of truth)

Owner decision 2026-11-29: PR #14 and PR #15 ship together in **1.2.0**. This supersedes the 1.2.1 split recorded on 2026-11-28.
The approved execution plan (V3, Hebrew) is summarised in "Architecture decisions" below. Every agent reads this file first and appends evidence here.

Status vocabulary: **Verified · Passed · Failed · Not run · Blocked · Awaiting owner · Awaiting Apple · Deployed · Live**.

## Current position

| Field | Value |
|---|---|
| Integration branch | `integration/unified-1.2.0` (worktree `Xcode/perfect-tap-unified`) |
| Integration HEAD | `aa7f2e0` (= release/1.2.0) |
| release/1.2.0 | `aa7f2e0` (fast-forward from `724d5f3`; PR #14 → main, unified scope) |
| feature/modular-cosmetic-studio | `9f3f0ea`; PR #15 auto-marked **MERGED** (contained in release/1.2.0) |
| main | `b69284e` (merge of PR #14 at `6de9a32`, owner G1 2026-12-03; CI 7/7 green) |
| Marketing version / build | 1.2.0 / 6 in `project.yml`; highest uploaded build is 4 (ASC, 2026-11-29), so 6 is valid |
| Production Supabase | `pgvtaotdyspwnpqtxpju`, head `20261204120000` (13 migrations of 1.2.0 + G7b deployed 2026-12-03/04); both environments `legacy`, 0 products enabled, sales closed |
| ASC | 0 / 9 IAPs; Paid Apps Agreement not signed; SIWA not configured; live version unconfirmed |
| Stage | Merged to main (`b69284e`). **Waiting on owner:** agreements/banking/tax, prices, final art/audio (blocks the RC tag), deploy approval, G-ECON |
| Next authorized action | Once final art/audio are approved: RC tag `v1.2.0-rc1` on main + `hotfix/1.2.x` from it, then a Release-IAP build from the tag. Meanwhile the owner handles agreements and approvals (`docs/OWNER_APPROVAL_PACKET_1.2.0.he.md`) |

## Architecture decisions (plan V3)

1. All nine IAPs are submitted with 1.2.0. Apple requires the first IAP **of each type** to ship with an app version.
2. **G-ECON happens before App Review submission.** Purchased coins must be functional and spendable for the reviewer, which needs the authoritative economy.
3. **No coin-priced Cosmetic Studio purchase on the legacy economy, ever.**
   - Server: Studio ids are protected even in `legacy` mode.
   - Client: the legacy Studio purchase path is removed.
4. **One canonical runtime state:** `private.economy_runtime`, single row.
   - Modes: `legacy → activating → authoritative ↔ contained`. `activating → legacy` (abort) is allowed only before cutover.
   - DB invariants; transitions go only through audited `SECURITY DEFINER` functions.
5. **Containment has two levels.**
   - C1 freezes commerce.
   - C2 holds fulfilment.
   - At either level, verified Apple transactions, refunds, revocations, reversals and restores are always recorded, and are either processed or safely persisted. Nothing is ever finished unfulfilled.
6. **Sandbox is classified only from signed JWS / ASSN `environment`.**
   - The ledger is keyed by `(environment, transaction_id)`.
   - Sandbox value only goes to `is_test_account` accounts, which are excluded from competitive surfaces.
   - Device QA runs against local Supabase (`Release-IAP-Staging`, never archivable).
7. **`min_supported_build`** compares against `CFBundleVersion`. It is UX only and never a security boundary.
8. **Art is hybrid.**
   - Original SVG fallbacks for dev/QA.
   - A pipeline for 1024² PNG masters.
   - **No temporary art in an RC tag without owner approval.**
9. **The RC tag is created only after the final art and audio are in.** Any later change means a new tag and a new build number.

### Compiled flag matrix (target)

| Flag | Debug | Debug-StoreKit | Release | Release-IAP | Release-IAP-Staging |
|---|---|---|---|---|---|
| `PT_COSMETIC_STUDIO_ENABLED` | YES | YES | YES | YES | YES |
| `PT_IAP_*` | NO | local StoreKit | NO | YES (ceiling) | YES |
| `PT_AUTHORITATIVE_ECONOMY_ENABLED` | NO | YES | NO | YES (capability) | YES |
| `PT_EMAIL_OTP_ENABLED` | NO | NO | NO | NO | NO |

## Agents and file ownership

| Agent | Owns | Worktree / branch |
|---|---|---|
| A: Git, Release, DevOps (Lead) | `project.yml`, pbxproj, guards, `ci.yml`, `Fastfile`, this ledger, owner docs | `perfect-tap-unified` / `integration/unified-1.2.0` |
| B: Supabase, Economy, Security | `supabase/**` | `wt-b-supabase` / `agent/b-economy-runtime` |
| C: iOS, Cosmetic Studio, Gameplay | `ios/PerfectTap/{Services,Models,ViewModels,Views}/**`, `PlayerProfile`, `BackendCodec`, iOS tests | `wt-c-ios` / `agent/c-client-failclosed` |
| D: Art and Audio | `design/cosmetics/**`, `scripts/{cosmetics,audio}/**`, `Assets.xcassets/Cosmetics/**`, `Resources/Sounds/**` | `wt-d-assets` / `agent/d-assets` |
| E: Apple and StoreKit | `fastlane/iap/*`, `fastlane/metadata/**` (read-only against ASC) | shares Lead worktree |
| F: Independent QA | `docs/QA_1.2.0_MATRIX.md`, review notes | no source edits |

## Gates

| Gate | Description | Status |
|---|---|---|
| Integration merge | PR #15 merged into integration branch | Passed (`f90c141`) |
| Baseline tests | unit / StoreKit on the merged tree | Passed (unit 275/0 failures, StoreKit 26/26). 15 modes are pending the QA-15 fix (C); pgTAP/Deno are with B |
| Engineering (B, C, D) | plan V3 §2–7 | Passed (merged) |
| F review | independent review of every security change | Passed (client 3 rounds, server 4 rounds, SIGN-OFF) |
| Full regression + perf 4×3 | on one SHA | Passed (`9d13c27`: 20/20 suites; perf 12/12) |
| release/1.2.0 merge | integration → release | Passed (`aa7f2e0`, fast-forward) |
| G1 | PR #14 → main | Passed (owner-authorized 2026-12-03; `b69284e`; CI on main 7/7) |
| Final art and audio | owner approval | Passed (owner 2026-12-03, chat: "do everything and approve everything"; art = original SVG fallbacks, imported; audio v2 as is) |
| RC tag | `v1.2.0-rcN` | Not run |
| G3/G4 | IAP prices and creation (9 products) | Prices approved (owner 2026-12-03, packet §2). Creation **blocked by Apple**: `POST /v2/inAppPurchases` → HTTP 409 "You cannot create new in-app purchase" (Paid Apps Agreement not active). Nothing created |
| Agreements | Paid Apps, tax, banking | Awaiting owner |
| G5 | SIWA, ASSN V2 | ASSN V2 set (2026-12-03, ASC API: Production + Sandbox → `…/functions/v1/app-store-notifications`). Test notification and the SIWA end-to-end check happen in device QA |
| G7/G8 | production migrations (10) and Edge Functions | **Passed** (owner 2026-12-03). Backup + verified local restore (45/45 tables) and upgrade rehearsal on the real data; `db push` 10/10; `verify-purchase`, `app-store-notifications`, `admob-ssv` v2 ACTIVE; mode `legacy`, sales closed |
| G-ECON | dry-run, approval, activating, reconcile, cutover | Awaiting owner |
| TestFlight | Release-IAP from the RC tag | **Passed**: 1.2.0 (6) from `v1.2.0-rc1`, internal group, IN_BETA_TESTING (2026-12-04) |
| Device QA | local staging and production Sandbox | Awaiting owner |
| Submission | version and 9 IAPs | Blocked |
| Production sales | `sales_enabled[Production]` at release | Awaiting owner |

## Evidence log

| Date | SHA | What | Result |
|---|---|---|---|
| 2026-11-29 | `f90c141` | `git merge-tree` preview + merge `--no-ff` | clean, 0 conflicts |
| 2026-11-29 | `f90c141` | `xcodegen generate` | pbxproj identical to the merged one; schemes restored from git (QA-05) |
| 2026-11-29 | `f90c141` | PerfectTapTests (iPhone 16e sim 911E86AC, iOS 26.2) | Passed: 275 executed, 2 opt-in render skips (documented), 0 failures |
| 2026-11-29 | `f90c141` | PerfectTapStoreKitTests | Passed: 26/26 |
| 2026-11-29 | `e61425c` | flag policy; `check-monetization-flags.sh` (+ self-test), `check-backend-target.sh`, `check-secret-files.sh` | all PASS |
| 2026-11-29 | `e61425c` | Release + Release-IAP simulator builds + `assert-built-flags.sh` | both PASS (Release: Off, economy NO, Studio YES; Release-IAP: AppStoreIAP, economy capability YES, Studio YES; https production URL) |
| 2026-11-29 | — | Agent E read-only ASC lanes | Verified: live 1.1.0 (4) Ready for Sale; no 1.2.0 version yet; highest uploaded build 4, so build 6 is valid; IAPs 9× MISSING; `validate_release` 0 blockers |
| 2026-11-29 | — | Agent D merged (`b2c7c3f`): import pipeline, 13 SVG fallbacks (NOT shipped), audio v2, loudness check, review page | `generate_sound_packs.py --check` byte-identical; loudness 0 failures |
| 2026-11-29 | `c491520` | Agent C (fail-closed client) — Agent F review rounds 1–3 | H1, M1–M3, L1–L4, N1–N4 closed; merged `c2a992f` |
| 2026-11-29 | `228488f` | Agent B (economy runtime) — Agent F review rounds 1–4 | H1, M1–M3, L1–L4, N1–N3 closed; **SIGN-OFF**; merged |
| 2026-11-29 | **`9d13c27`** | **Full integrated regression (one SHA, serialized, `caffeinate -i`)** | **20/20 PASS** — see below |
| 2026-12-03 | `5b1f870` | Owner approvals (chat, "do everything and approve everything"): Studio prices 5,500/3,750 (packet §3), Model B and refund policy (§4), reconcile defaults (§5, dry-run report before G-ECON), test-account policy (§6), art = original SVG fallbacks (§7), audio v2 (§8), production deploy (§10) | client prices aligned to `cosmetic-studio-rc1`; 13 SVG assets imported; PerfectTapTests 366, 0 failures |
| 2026-12-03 | — | ASC `iap_reconcile confirm_create:true` | **Refused by Apple:** HTTP 409 "You cannot create new in-app purchase" (Paid Apps Agreement not active). 0 products created |
| 2026-12-03 | — | D0 backup: `supabase db dump` roles, schema, data (local, outside git, mode 700) + local restore at prod head | 45/45 tables match; 10 migrations applied on the real data: 19 players / 5 profiles kept, 0 Studio strips, 0 loadout fixes, mode `legacy` |
| 2026-12-03 | — | D2: `deploy-supabase.sh --apply` (10 migrations, claim/delete functions, auth `enable_manual_linking=true`) | exit 0; advisors 11 WARN (anonymous access by design, leaked-password protection), 0 ERROR |
| 2026-12-03 | — | D3 production checks | `economy_runtime`: legacy, state_version 1, no active config; `iap_sales_control`: Sandbox false, Production false; 0 `economy_events` |
| 2026-12-03 | — | D5: `--apply-purchases` (Apple Root CA G3 from the macOS trust store, SHA-256 63:34:3A…91:79; app id 6760975737; Production,Sandbox) + `ADMOB_ALLOWED_AD_UNITS` | 3 functions ACTIVE; smoke: verify-purchase 401 without auth, ASSN 400 invalid_signature, admob-ssv 405 |
| 2026-12-03 | — | D6: ASSN V2 URL via ASC API | Production + Sandbox set, V2 |

### Full regression on `9d13c27` (2026-11-29 22:40–23:05 IST, iPhone 16e sim 911E86AC iOS 26.2, local Supabase)

| Suite | Result |
|---|---|
| Release guards (monetization flags + self-test, secret files + self-test, backend target) | PASS |
| `xcodegen generate` reproduces the committed pbxproj | PASS |
| gitleaks (history + tree) | PASS |
| PerfectTapTests | **366 executed, 0 failures, 2 opt-in render skips** |
| PerfectTapStoreKitTests | **28/28** |
| UI: ModeRuntimeQATests (all **15 modes**, offline), CosmeticStudioQAUITests (8), TrackingConsentUITests (3) | **12/12** |
| Release build + `assert-built-flags.sh` | PASS (Off, economy NO, Studio YES) |
| Release-IAP build + `assert-built-flags.sh --release-iap` | PASS (AppStoreIAP, economy capability YES, Studio YES, https production URL) |
| Release-IAP-Staging build; rejected as an upload binary | PASS / PASS |
| pgTAP (`supabase test db --local`) | **638/638** (11 files) |
| Integration (`supabase/tests/integration/run.sh`) | **10/10** |
| Concurrency drill (`economy_concurrency.sh`) | **ALL OK** |
| Deno / Edge Functions (`deno-functions.sh`) | **ALL PASS** |
| Production-head upgrade rehearsal (10 migrations on 20261114120000 + legacy fixture) | PASS: player data preserved; economy legacy; forged Studio id stripped and logged; 1.1.x client claim + save still works |

Not run in this pass: `IAPReviewScreenshotTests` (screenshots to be re-captured from the RC), device tests (owner), and the simulator perf gate, which ran separately (next row).
| 2026-11-29 | `9d13c27` | **Simulator perf gate 4 × 3** (`scripts/perf-run.sh` + `perf-gate.py`, baseline `after-1.2.0-default-run2.json`; iPhone 16e sim 911E86AC) | **12/12 PASS** — hitch 0.17–0.28 % (≤0.6), p99 16.67 ms (≤25), round-end→Game Over avg 44–98 ms (≤150), max 95–212 ms (≤250), memory 99–103 MB (≤150). Conditions in `docs/perf/unified-9d13c27-conditions.txt`: **battery power** (Low Power Mode off), load avg 4–16 (another project's Docker job running). Watch item: Quack Attack runs 1–2 and Purrfect run 2 had round-end→Game Over >50 % over baseline, still within limits; confirm on the physical device (QA-02). Simulator figures only; they do not measure touch-to-display or touch-to-audio latency. |
| 2026-11-29 | `aa7f2e0` | `release/1.2.0` fast-forwarded to the verified integration HEAD; PR #14 description updated to the unified scope; PR #15 auto-merged; PR #14 CI triggered | Done |
| 2026-11-29 | — | Cleanup: worktrees wt-b/c/d/e and perfect-tap-cosmetics removed with `git worktree remove` (no force) after checking they were clean and merged; ignored ASC review-contact files moved into the Lead worktree (still git-ignored); agent branches kept on origin as backups; scratch DerivedData removed | ~20 GB recovered (53 GB free) |
| 2026-11-29 | `ddf6a00` | GitHub CI on PR #14 (push + pull_request runs) | **7/7 jobs green**: release-guards, secret-scan, edge-functions, backend, ios-unit-tests, ios-storekit-tests, ios-release-build |
| 2026-12-03 | — | Read-only ASC check (`asc_check`, `iap_reconcile` dry run) | Unchanged: live 1.1.0 (4) Ready for Sale; no 1.2.0 version; 9/9 IAPs MISSING. Agreements are not readable via the API |
| 2026-12-03 | — | `docs/POST_LAUNCH_MONITORING_1.2.0.md` (thresholds, cadence, emergency controls; no automated monitor exists); device procedure §2א (Sandbox against local staging, build D) | Added |
| 2026-12-03 | `6de9a32` | PR #14 CI: `backend` failed in the pull_request run because the runner's port 55624 was already in use (Supabase did not start; no test ran). Reran the failed job | 7/7 green after the rerun |
| 2026-12-03 | `b69284e` | **G1: PR #14 merged into main** (merge commit, `--match-head-commit 6de9a32`); PRs #12, #13 and #15 show MERGED | CI on main **7/7 green** (run 47162538360) |

## Player data integrity, social system and environment isolation — mandatory 1.2.0 scope (owner 2026-12-03)

Branch `fix/player-data-social-1.2.0` (worktree `Xcode/perfect-tap-social`, from `3a740aa`). Not merged, not deployed. Plan (Hebrew, owner-approved with revisions 1–2): `~/.claude/plans/perfecttap-1-2-0-player-optimized-sunbeam-of-c434422e-*.md`.

| Gate / rule | Status |
|---|---|
| **X1 — no IAP product or sales switch may be enabled in any environment until G7b** (`mark_test_account` is live in Production, blocked only by `iap_products.enabled = false`) | **Lifted 2026-12-04**: G7b deployed. Products/sales still off (owner gates + Apple 409) |
| RC tag / Release-IAP TestFlight | Unblocked: merged into integration as `6b3af6d` (2026-12-04) |
| G7b — deploy migrations `20261204100000`, `20261204110000`, `20261204120000` + `verify-purchase` | **Deployed 2026-12-04** (owner blanket approval; backup → restore → rehearsal → `db push`) |
| Best-score repair (`scripts/ops/reconcile_best_scores.sql`, apply) | **Applied 2026-12-04**: 2 rows, re-dry-run 0 |
| App Review demo account (pre-provisioned Sandbox identity) | **Done 2026-12-05**: `perfecttap.review@oyaholding.com` allow-listed then created (Auth admin, confirmed); `account_environment = Sandbox`; password sign-in 200; credentials only in git-ignored `fastlane/metadata/review_information/` and ASC |

| Date | SHA | Evidence | Result |
|---|---|---|---|
| 2026-12-03 | — | Read-only Production audit (dump 22:16) of the deployed `20261129110000` | 0 test accounts, 27/27 leaderboard rows identical to the pre-deploy backup, 0 ledger rows: **no legitimate account or score affected** |
| 2026-12-03 | `46e6bd2` | Canonical environment identity, per-environment runtime, per-transaction IAP accounting | pgTAP 705/705 |
| 2026-12-03 | `5cbae41` | Score integrity (monotonic bests, verified / legacy / competitive layers, period bests, owner-gated repair) | pgTAP 745/745 |
| 2026-12-03 | `b0982dd` | Social (history, recent, head-to-head, add/remove/block/search, rematch, isolation, retention) | pgTAP 804/804 |
| 2026-12-03 | `0336111`, `1c70336` | iOS codec fix, Home best with provenance, social screens, environment guard | PerfectTapTests 390/390 |
| 2026-12-03 | `fc09b82`, `895f52f` | Independent security review (server + client), every finding fixed with a test | see `SECURITY_REVIEW_1.2.0.md` |
| 2026-12-04 | `895f52f` | **Integrated regression on one SHA** (local stack `perfecttap-social`, iPhone 16e sim 911E86AC) | pgTAP **814/814** (14 files); Deno **ALL PASS**; integration **10/10**; economy concurrency drill **ALL OK**; `concurrency_scores.sh` **PASS**; function drift check **PASS**; release guards + self-tests **PASS**; `xcodegen` reproduces pbxproj **PASS**; gitleaks **no leaks**; PerfectTapTests **395, 0 failures**; StoreKit **28/28**; UI **12/12**; Release / Release-IAP builds + flag assertions **PASS**; Release-IAP-Staging build **PASS** |
| 2026-12-04 | `895f52f` | Real-data rehearsal: Production backup (2026-12-03 21:33, head `20261114120000`) restored locally, 13 migrations applied | All player-data fingerprints identical before/after; all 16 accounts Production; owner: verified Classic 4070, Firebase Classic 455 / Combo 7210 as history, match with ethan visible to both, verified record 0–1 + Firebase 2–0 separate; repair dry run = 2 rows (owner Classic 455→4070; QA account) |

Not run in this pass: simulator perf gate, device QA, Release-IAP-Staging upload-rejection check.
| 2026-12-04 | `6b3af6d` | Merge of `fix/player-data-social-1.2.0` into integration (tree = tested `55d7780`) | regression evidence of `55d7780` applies |
| 2026-12-04 | — | G7b backup `backups/prod-20261204-1406` (roles, schema, data; local, mode 700) + local restore at prod head `20261129120000` | 65/65 tables match; 3 migrations applied on the real data: 19 players / 5 profiles kept, coins 4793 unchanged; only change: new Sandbox `economy_runtime` row (`legacy`) |
| 2026-12-04 | `6b3af6d` | **G7b deployed**: `db push --linked` (3 migrations) + `verify-purchase`, `app-store-notifications`, `admob-ssv` | head `20261204120000`; runtime Production+Sandbox `legacy` sv 1; 0 enabled products; sales false/false; verify-purchase 401 without auth |
| 2026-12-04 | — | Best-score repair: Production dry run, then apply (`operator=claude-launch-orchestrator`, ticket `G7b-2026-12-04`) | 2 applied (Classic 455→4070, QA Hardcore Combo 0→70); re-dry-run 0 rows |
| 2026-12-04 | `f32b46a` | PR #17 (integration → main) CI 7/7, merged with `--match-head-commit d27ce36`; CI on main 7/7 (run 47334805849) | Passed |
| 2026-12-04 | `f32b46a` | **RC tag `v1.2.0-rc1`** (annotated) + `hotfix/1.2.x` at the same commit | pushed |
| 2026-12-04 | `f32b46a` | `fastlane beta configuration:Release-IAP` (build 6) | IPA signed, uploaded, processed; 1.2.0 (6) IN_BETA_TESTING for **PerfectTap Internal** only; no external testers, no Beta App Review |
| 2026-12-04 | — | Owner reports Paid Apps Agreement, banking and tax completed | — |
| 2026-12-04 | — | `iap_reconcile` dry run, then `PT_CONFIRM=yes iap_reconcile confirm_create:true` | **9/9 IAPs created** (create, localization, price, availability, review screenshot); read back matches `catalog.json`; nothing submitted |
| 2026-12-04 | — | `iap_check`, `validate_release`, `iap_submission_validate` (read-only) | 9/9 READY_TO_SUBMIT (USD 0.99/1.99/3.99/9.99, 2.99, 4× 1.99); 0 automated blockers. IAP review screenshots are from `724d5f3` (2026-11-28); re-capture from the RC before submission if the shop UI differs |
| 2026-12-05 | — | Owner: "continue now, no email needed" (device QA not run by owner) | — |
| 2026-12-05 | — | Pre-G-ECON backup `backups/prod-20261205-1759-pre-gecon`; local G-ECON rehearsal on the 2026-12-04 Production copy | 5/5 accepted, 4793 coins, 0 disputed; cutover, Studio, Sandbox activation + sales all PASS |
| 2026-12-05 | — | **G-ECON on Production**: `cosmetic-studio-rc1` approved (owner chat 2026-12-03); legacy → activating → reconcile (5 accepted, opening 4793, disputed 0) → authoritative; 50 shop items + 3 bundles enabled; `cosmetic_purchases_enabled` | Production `authoritative` sv 4, sales **closed** |
| 2026-12-05 | — | **Sandbox runtime** activated → authoritative, Studio on, `sales_enabled_sandbox = true`; `iap_products.enabled` 9/9 | Sandbox `authoritative` sv 5, sales open (App Review / TestFlight) |
| 2026-12-05 | `c371026` | Native Sign in with Apple enabled on Production auth (`client_id = com.perfecttap.app`, no secret) via `push-auth-config.sh` | `/auth/v1/settings` apple=true; bogus id_token → 400 validation_failed |
| 2026-12-05 | `c371026` | Review notes (version + 9 IAPs) rewritten for the demo account; release notes add social + best-score lines; `iap_reconcile` update 9/9 | read back match |
| 2026-12-05 | — | ASC version **1.2.0** created (MANUAL release, build 6); `metadata_push` (text, review info) + precheck | all checks passed |
| 2026-12-05 | — | `inAppPurchaseSubmissions` for 9 IAPs | **Refused by Apple API**: FIRST_CONSUMABLE_MUST_BE_SUBMITTED_ON_VERSION. First IAPs must be ticked on the version page in the ASC web UI. Draft review submission `34fc4526…` holds the version (not submitted) |
| 2026-12-05 | — | App Privacy → Purchases (Purchase History, linked, App Functionality) | **Awaiting owner** (no API; ASC web sign-in required) |

### 2026-12-05 — App Privacy + submission (ASC web, owner signed in to pane)
- App Privacy: added Purchases → Purchase History (App Functionality, linked, not tracking). Published 2026-12-05.
- Review submission 34fc4526-61df-4b28-b2a4-5fe5050be0b0 was submitted 2026-12-05 23:04 by an accidental click on the Draft Submissions panel's submit button, **with the app version only (0 of 9 IAPs)**. Version 0b9f9b96… WAITING_FOR_REVIEW, release=MANUAL, build 6.
- Phased release created via API (state INACTIVE; it starts when the owner presses Release).
- The 9 IAPs are still READY_TO_SUBMIT and not in the submission. Cancelling the submission to attach them was blocked by the session's safety classifier, so it waits on the owner's decision.
- **Corrected (owner approved "withdraw and fix"):** submission 34fc4526 cancelled (state COMPLETE / DEVELOPER_REJECTED). New review submission **c8409bce-34e3-416a-90cc-9ea92966bef2** submitted 2026-12-05T21:24:47Z with **10 items**: version 1.2.0 (build 6) plus all 9 IAPs, added via each IAP page's "Add for Review" because the API returns 409 for first-time IAPs.
- Verified via API: version WAITING_FOR_REVIEW, release=MANUAL; phased release INACTIVE (7-day, starts on Release); all 9 IAPs WAITING_FOR_REVIEW.
- Still pending at release: owner opens `sales_enabled_production`, then presses Release. Device QA was not performed by the owner (none fabricated).

### 2026-12-07 — Post-approval readiness (read-only)
- 1.2.0 build 6 READY_FOR_SALE since 2026-12-06 20:07Z (release type SCHEDULED, not manual); phased ACTIVE, day 1. All 9 IAPs APPROVED.
- Production: authoritative, Studio open, hold off, **sales_enabled_production=false**. Sandbox sales on. 50/50 shop items and 3/3 bundles enabled.
- purchase_ledger 0 rows, app_store_notifications 0 rows; the demo account was not used by App Review. No live Apple-signed fulfillment evidence yet.
- Activation procedure: `docs/COMMERCIAL_ACTIVATION_1.2.0.md`. Nothing enabled; awaiting owner approval.
- **2026-12-07 17:49:36Z — Production sales OPEN** (owner approved "Open sales now"; Step 0 Sandbox check skipped by owner decision). `set_economy_control('sales_enabled_production', true)`, ticket LAUNCH-1.2.0-sales, audited in support_actions; Production state_version 4→5. `get_iap_sales_status()` → production.salesEnabled=true, 9 products. Clients refresh within ≤10 min. First live Production purchase not yet observed.

### 2026-12-07 — INCIDENT INC-1.2.0-invalid-signature
- 18:05Z: the owner made a real-money App Store purchase (signed in via SIWA, account a766e5c3…). verify-purchase answered 400 `invalid_signature`; the app treated it as definitive and called `finish()`. No ledger row.
- 18:1xZ: **Production sales closed again** (`sales_enabled_production=false`, ticket INC-1.2.0-invalid-signature).
- Root cause (reproduced in `edge-runtime:v1.77.1`): the Supabase Edge Runtime does not implement node:crypto `X509Certificate.prototype.verify/raw/toString/checkIssued/infoAccess`, and `KeyObject.asymmetricKeyDetails` is missing for jsonwebtoken. The App Store Server Library uses these for chain and JWS verification, so **every** Apple-signed JWS (Sandbox and Production, transactions and ASSN) has failed since deploy. That is why purchase_ledger and app_store_notifications were empty. Unit tests mock the verifier, and SIWA is unaffected (it signed in fine).
- Fix (committed, NOT deployed, awaiting owner approval): `_shared/x509_polyfill.ts` (an X509Certificate subclass via jsrsasign, active only when the native class lacks the members) plus `EdgeSignedDataVerifier` in `_shared/apple.ts`. It keeps the library's validator and chain checks (Apple OIDs, issuer/subject, CA flag, dates) and does the ES256 signature check with WebCrypto. Online OCSP checks are off because the runtime can't do them; dates are checked at signedDate. Verification failures are now logged with their status code.
- Evidence: `scripts/edge-verify-e2e/run.sh` → PASS in the Edge Runtime image (valid Sandbox/Production transactions and REFUND notifications accepted; tampered payload, wrong bundle, Xcode env, untrusted root and wrong appAppleId on a notification rejected). Deno unit tests 34/34; `deno check` clean.
- Owner's purchase: no server record. A consumable that was finished is not redelivered and needs a support credit. A non-consumable is recovered by Restore Purchases once the fix is deployed.
- **Fix deployed** (owner approved "Yes, deploy"), 2026-12-07: verify-purchase v4, app-store-notifications v4, from 9b39d2e (deno.lock updated for jsrsasign). No migrations. Smoke: POST app-store-notifications with a JWS chained to a non-Apple root → 400 invalid_signature (correctly rejected). A positive check against a real Apple-signed JWS is still pending (Sandbox purchase via TestFlight with the demo account, or Restore). Production sales remain CLOSED.
- **2026-12-07 18:36:43Z — Production sales REOPENED** (owner: "Open sales without testing"; the Sandbox check was skipped by owner decision). Ticket LAUNCH-1.2.0-sales-reopen, Production state_version 7, `get_iap_sales_status()` production=true. First real Apple-signed verification still unobserved; watch purchase_ledger. Owner's incident purchase not yet credited.
- **2026-12-07 18:37:27Z — FIRST LIVE PRODUCTION PURCHASE VERIFIED** (owner, real money, Coins 500): purchase_ledger row environment=Production, product com.perfecttap.coins.500, status `fulfilled` at 18:37:34Z. economy_events `iap_coins` +500. Server balance 1396 (opening) − 1000 (Studio, 2026-12-06) + 500 = **896**, which matches the app. This is the end-to-end evidence that the v4 fix works with a real Apple-signed JWS.
- Integrity (18:4xZ): 5 accounts, 0 negative balances, 0 unfulfilled ledger rows, 0 unattributed. `rate_limits` shows only the owner ever called verify-purchase (2 calls: 18:05 failure, 18:37 success), so **no customer was affected by the incident**.
- Open: credit for the owner's 18:05 incident purchase, pending confirmation of the product (`private.support_adjust_balance`, audited). ASSN/refund still has no live evidence (shows on the first real refund; `pt-support.sh refund-watch`).
- Follow-up for 1.2.1 (client): treat `invalid_signature` / server-config errors as retryable (do not `finish()`), so a server fault can't consume a paid transaction again.
- Owner declined a credit for the 18:05 incident purchase ("no need to credit"). Incident closed.

### 2026-12-08/09 — Close-out
- PR #18 (integration → main) merged; main 5288d1f, CI green including StoreKit tests. The earlier edge-functions failure was `deno fmt` only (53bd66a, no behavior change versus the live v4).
- `develop/1.2.1` created from main 5288d1f.
- 1.2.1 client follow-up done in PR #19 (fix/1.2.1-no-finish-on-server-dispute → develop/1.2.1). Server verification errors (`invalid_signature`, `wrong_bundle`, `invalid_transaction`, `missing_account_token`) are now retried with backoff and never `finish()` a paid transaction; only a server-reported revocation finishes without a grant. Local PerfectTapTests: 396 passed, 0 failures. It reaches customers only with a 1.2.1 build.
- Worktrees whose branches were merged and clean were removed without force (fastlane, release, research, social). Branches were kept. The `perfect-tap-121-*` worktrees belong to an active 1.2.1 session and were left untouched.
- Still open by nature: refund/ASSN live evidence (on the first real refund). The phased release continues automatically (7 days); "Release to All Users" is the owner's choice.
