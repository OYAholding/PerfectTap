# Cosmetic Studio — Independent QA, Security & Performance Report (Agent E)

## Final regression (e3b7b15)

| | |
|---|---|
| Reviewed | `feature/modular-cosmetic-studio` @ **`e3b7b15`** (base `f0e2091`, older `release/1.2.0`; not merged, PR #15 not retargeted, as the owner decided) |
| QA branch | `qa/cosmetic-final` (from `e3b7b15`; QA artefacts only, not pushed) |
| Date | 2026-11-28, 20:18–21:50 |
| Environment | Same Mac (10-core, 16 GB), Xcode 26.2 SDK, **simulators only**: iPhone 17 Pro `818F031C…` (iOS 26.2), iPad Pro 13" M5 `7A03BDA1…`, iPhone 16e `7D23BDC5…`. Every xcodebuild / simulator / perf / docker step ran under `/tmp/pt-heavy.sh`, one at a time. |
| Backend | Every UI test used `-PTUITestOfflineBackend`. `ModeRuntimeQATests` ran with `TEST_RUNNER_PT_QA_OFFLINE=1`; the simulator unified log for its window (20:27–20:33, 299 198 lines from `PerfectTap`) has **no** `supabase` host (the only resolver entries are 2 × `www.google.com`, an SDK reachability probe, not app code). SQL only in throwaway `supabase/postgres:17.11.0.018` containers on `127.0.0.1:54419` (removed). `supabase_db_perfecttap` and the cloud project were not touched. |

### Verdict

> **Superseded 2026-11-29:** the owner reversed the 1.2.1 split. PR #14 and PR #15 ship together in **1.2.0** (merge commit `f90c141` on `integration/unified-1.2.0`). Current state, gates and decisions: `docs/RELEASE_LEDGER_1.2.0.md`. QA-22 is resolved by that merge: the release guards now require `PT_COSMETIC_STUDIO_ENABLED = YES` in Release and Release-IAP. The verdict below is the historical 2026-11-28 verdict.

**Mergeable dark (flag OFF) for 1.2.1. Not yet ready to turn `PT_COSMETIC_STUDIO_ENABLED` on.**

- Everything the engineering agents claimed and that can be checked on a simulator **reproduced**:
  257 unit tests green, the CI fix holds, QA-01 is fixed by release/1.2.0's hardening
  (10/10), proposal pgTAP 51/51 on the release/1.2.0 migration set, and the 15 perf runs all pass the gate. Release and Release-IAP builds
  have `PT_COSMETIC_STUDIO_ENABLED = NO`, and both release/1.2.0 guard scripts pass.
- No High finding is open. New findings are Medium/Low/Info (QA-21 to QA-26 below). The only Medium is
  **QA-22**: this branch's CI guards do not check the Studio flag. The guards from release/1.2.0 do,
  and they arrive with the planned merge of `main`.
- Flag-ON blockers (unchanged in kind): a **physical-device** Instruments pass for QA-02 (all
  numbers here are simulator), the proposal's review and migration by the economy session plus owner approval of prices, and owner
  decisions QA-12 / QA-06 (done) / prices.

### Test matrix (exact counts)

| # | Suite | Result | Notes |
|---|---|---|---|
| 1 | `PerfectTapTests` (branch as delivered, `e3b7b15`) | **257 executed: 255 passed, 2 skipped, 0 failed** | skips are opt-in renderers: `CosmeticEffectsTests.testRenderEffectFilmstrips`, `CosmeticGameplayIntegrationTests.testRenderTapButtonSheet`. Cosmetic suites: Audio 13, EconomyHardening 15, Effects 19 (1 skip), GameplayIntegration 15 (1 skip), Loadout 24, QA 8, Shop 35 |
| 2 | `PerfectTapStoreKitTests` | **26 / 26 passed** | local `.storekit`, offline |
| 3 | `ModeRuntimeQATests` (`TEST_RUNNER_PT_QA_OFFLINE=1`) | **1 test passed; 15/15 modes `QA_RESULT … PASS`** | Chaos, Classic, Combo Frenzy, Endless, Focus, Hardcore Combo, Invisible Zone, Mirror, Practice, Precision, Rush, Sudden Death, Timed, Tiny Window, Zen |
| 4 | `CosmeticStudioQAUITests` (all, iPhone 17 Pro) | **8 / 8 passed** | + `test_gameplay_boom_mode` on iPad Pro 13" **1/1**, `test_hud_rush_five_themed_lives_layout` on iPhone 16e **1/1** |
| 5 | `TrackingConsentUITests` | **3 / 3 passed** | |
| 6 | `IAPReviewScreenshotTests` | head: **1 pass, 1 fail** (2 runs); base `f0e2091`: **0 pass, 2 fail** (2 runs) | Same failure both sides: "StoreKit prices did not load". Schemes, test file and `.storekit` are identical between base and head (`git diff` empty), so it is **pre-existing and intermittent**, not a regression (QA-26) |
| 8 | Security suites + new QA tests: `CosmeticEconomyHardeningTests`, `CosmeticQATests`, `CosmeticShopTests` | **61 executed, 0 failures** (15 + 11 + 35) | `CosmeticQATests` now 11 (+3 adversarial). One of them records **QA-21 as an expected failure** (2 assertions inside `XCTExpectFailure`). It fails loudly once QA-21 is fixed |
| 7a | DB suites, **release/1.2.0 migration set** (13 migrations, `eb37310`) before the proposal | economy_hardening **31/31**, economy_ledger **20/20**, economy_sources **122/122**, perfecttap **70/70**, purchase_ledger **42/42**, sales_gate **30/30**, season_calendar **35/35**, support_operations **27/27** | run as `postgres` (CLI style); `auth.uid()`/`auth.role()` replaced with the claims-reading form |
| 7b | QA-01 regression `docs/cosmetics/qa/sql/purchase_item_duplicate_event_key.test.sql` (release set) | **10/10** before and after the proposal | QA-01 fixed by `20261127110000_economy_hardening.sql` (confirmed) |
| 7c | Proposal applied + `supabase/proposals/2026112800_cosmetic_studio_catalog.test.sql` (release set) | applies cleanly; **51/51** | every suite in 7a **identical counts again** with the proposal applied |
| 7d | New two-session concurrency checks `docs/cosmetics/qa/sql/bundle_concurrency.sh` (release set + proposal) | **11/11 ok** | same bundle × 2 keys concurrently ⇒ one debit, second `already_owned`; item + bundle concurrently ⇒ no deadlock, bundle pro-rated 3068, balance exact; disabled component ⇒ `item_unavailable`, no debit |
| 7e | Comparison: **this branch's own migration set** (`f0e2091`, 11 migrations) | economy_ledger 20/20, economy_sources 122/122, perfecttap 70/70, purchase_ledger 42/42, sales_gate 30/30, season_calendar 35/35 (before and after proposal); **QA-01 test 7/10** (not ok 4, 6, 7: the bug still exists there, as expected); **proposal applies but pgTAP 46/51** (not ok 30, 41, 47, 49, 51) | Expected: the proposal depends on the hardening migration (M3 containment filter, C1 replay check). Test 41 is QA-01 reached through a bundle key. **The proposal must only land after `20261127110000`**, as `RELEASE_INTEGRATION_NOTES.md` §5 says |
| 7f | `supabase/tests/integration/run.sh` | **not run** | It needs the Supabase CLI stack (`supabase start`, PostgREST/GoTrue on the project's ports). The only CLI stack on this Mac is the shared `supabase_db_perfecttap`, and the CLI cannot run a second stack of the same project ref there without stopping or reusing it. Running it would mean touching the shared stack, so it was not run |
| 9 | Release / Release-IAP builds (generic iOS Simulator, `CODE_SIGNING_ALLOWED=NO`) | **both BUILD SUCCEEDED** | see flag table |
| 10 | gitleaks 8.30.1 `--config .gitleaks.toml` | **`f0e2091..e3b7b15`: 26 commits, no leaks; working tree (5.9 MB): no leaks** | manual grep of the diff for JWT / `sb_secret` / `sk_live` / `AIza` / PEM / password literals: none. Diff touches no `supabase/migrations`, `supabase/functions` or `.storekit` |
| 14 | Owner review page `design/cosmetics/review/index.html` | **92 / 92 referenced files exist, 0 external URLs**; `scripts/audio/generate_sound_packs.py --check`: **"byte-identical", 33 files, 876 048 B** | |

QA artefacts added on `qa/cosmetic-final`: 3 tests in `ios/PerfectTap/PerfectTapTests/CosmeticQATests.swift`,
`docs/cosmetics/qa/sql/bundle_concurrency.sh`, `docs/cosmetics/qa/perf/final-*.json` (15) +
`final-host-load.txt`, `docs/cosmetics/qa/screenshots/final-*.png` (20). No product code changed. No `.xcodeproj` change
(`xcodegen generate` reproduces the committed pbxproj; schemes restored from `e3b7b15` afterwards).

### Built flags (PlistBuddy on the built `Info.plist`)

| Build | `PT_COSMETIC_STUDIO_ENABLED` | branch `scripts/qa/assert-built-flags.sh` | release/1.2.0 `scripts/qa/assert-built-flags.sh` | release/1.2.0 `check-monetization-flags.sh` (`--root` this checkout) |
|---|---|---|---|---|
| Debug (`Debug-iphonesimulator`) | **YES** | — | — | — |
| Release | **NO** | PASS (does not check the Studio flag) | **PASS** (`release` mode, incl. `PT_COSMETIC_STUDIO_ENABLED = NO`, `PT_EMAIL_OTP_ENABLED = NO`) | **PASS** (1 project.yml, 1 pbxproj, 2 xcconfig, 2 plist); `--self-test` PASS |
| Release-IAP | **NO** | **FAIL by design**: that version has no `--release-iap` mode and requires `PT_IAP_* = NO` | **PASS** (`--release-iap`: IAP ceilings YES, economy NO, Studio NO) | (same run) |

Also: `strings` on the Release and Release-IAP binaries finds 0 occurrences of `PTForceCosmeticCollection` and of
`PTUITestOfflineBackend` (both DEBUG-only); `audio_manifest.json` is in neither the Debug nor the Release bundle (QA-14);
the 33 CAF files are.

### Performance — **simulator only** (iPhone 17 Pro, iOS 26.2, `scripts/perf-run.sh`, `GameplayPerformanceTests` workload, offline)

15 runs, sequential, interleaved per round (base → default → Quack → Boom → Purrfect, ×3), each under the heavy lock.
Baseline = `f0e2091` built in a temporary detached worktree (removed afterwards). Themed runs use
`TEST_RUNNER_PT_PERF_COSMETIC=<collection>` (`-PTForceCosmeticCollection`); a themed run is confirmed by its
`audio.packPreload.offMain` span, which the default runs do not have.
**Host was not idle:** load averages at run start 5–21 (1-min), and Docker's Virtualization VM (another session's
containers, not mine) used **80–212 % CPU** throughout (`docs/cosmetics/qa/perf/final-host-load.txt`). Compare columns,
not absolute values.

| metric | base `f0e2091` (n=3) | integrated default (n=3) | Quack (n=3) | Boom (n=3) | Purrfect (n=3) |
|---|---|---|---|---|---|
| hitch ratio % (frames ≥25 ms) | 0.40 (0.33–0.46) | 0.25 (0.18–0.31) | 0.34 (0.30–0.38) | 0.38 (0.36–0.40) | 0.48 (0.38–0.54) |
| p99 frame ms | 16.67 (all runs) | 16.67 | 16.67 | 16.67 | 16.67 |
| frames ≥25 ms | 22.7 (20–25) | 14.3 (10–17) | 19.3 (17–22) | 21.3 (20–22) | 26.7 (21–30) |
| frames ≥100 ms / stalls ≥250 ms | 1.7 / 0 | 1.3 / 0 | 1.0 / 0 | 1.0 / 0 | 1.3 / 0 |
| worst frame ms | 146 (129–157) | 183 (157–203) | 181 (163–216) | 179 (172–188) | 187 (174–195) |
| tap handler (`game.tap`) avg / max ms | 0.10 / 0.65 | 0.12 / 0.48 | 0.11 / 0.52 | 0.12 / 1.24 | 0.13 / 0.75 |
| `audio.tapOutcome.main` avg / max ms | n/a | 0.02 / 0.08 | 0.02 / 0.04 | 0.02 / 0.13 | 0.02 / 0.07 |
| `game.viewBootstrap` max ms | 4.32 (3.83–5.19) | 9.85 (5.70–12.62) | 6.85 (5.98–8.51) | 7.12 (6.42–8.07) | 7.60 (7.06–8.33) |
| round end → Game Over avg / max ms | 87.2 / 177.4 | 70.0 / 143.1 | 53.4 / 129.1 | 73.0 / 151.3 | 69.9 / 150.9 |
| resident memory MB | 98.3 | 99.1 (+0.8) | 102.1 (+3.9) | 102.1 (+3.8) | 102.4 (+4.1) |
| taps measured | 179 | 181 | 181 | 178 | 177 |
| **`perf-gate.py` (all limits)** | **3/3 PASS** | **3/3 PASS** | **3/3 PASS** | **3/3 PASS** | **3/3 PASS** |
| hitch ≤ 0.6 % and p99 ≤ 25 ms | 3/3 | 3/3 | 3/3 | 3/3 | 3/3 |

Per-run hitch %: base 0.46 / 0.40 / 0.33; default 0.18 / 0.31 / 0.27; Quack 0.30 / 0.34 / 0.38; Boom 0.36 / 0.38 / 0.40;
Purrfect **0.54 / 0.54** / 0.38. Purrfect is the heaviest collection and has the least headroom (two runs within 0.06 pp of the
gate) on this loaded host. Watch it on device.

Reading: QA-02's simulator gate is met by every themed run (before the CA renderer: 0/6). The themed loadouts sit within the
base build's own range. **Simulator numbers do not prove device behaviour:** the Core Animation renderer moves work to the
render server / GPU, which the simulator models poorly. **Physical-device validation is mandatory** before the flag goes on
(`docs/perf/DEVICE_PROFILING_PROTOCOL.he.md`: Instruments Core Animation + Time Profiler + Hitches, oldest supported iPhone,
each collection, including a Purrfect-heavy session).

### App size (Release, generic iOS Simulator, unsigned, universal x86_64 + arm64)

| | base `f0e2091` | head `e3b7b15` | delta |
|---|---|---|---|
| `.app` on disk (`du -sk`) | 80 968 KB | 86 132 KB | **+5 164 KB** |
| `Assets.car` | 2 139 688 B | 2 681 752 B | **+542 064 B** (cosmetic art) |
| Sounds (33 CAF at bundle root) | 0 | 876 048 B | **+876 048 B** |
| `audio_manifest.json` | — | not bundled | 0 (QA-14 fixed; was +33 553 B) |
| executable (both slices) | 80 009 032 B | 83 816 168 B | +3 807 136 B (unstripped, simulator) |
| executable arm64 slice | 39 606 088 B | 41 479 912 B | **+1 873 824 B** (`__TEXT` +638 976 B, `__DATA` +32 768 B) |

Compared with the previous round (`3137a8c`: +4 588 KB app, +3.18 MB executable), code grew another ≈ 0.6 MB (CA renderer,
sprite rasteriser, layout). Expect roughly +1.4 MB resources and +0.6–0.7 MB code on an App Store device download (one slice, stripped,
thinned). Not measured on an archive.

### QA-02 … QA-20 on the head

| ID | Status | Evidence on `e3b7b15` |
|---|---|---|
| QA-02 | **Fixed on simulator; device pending** | 9/9 themed perf runs PASS (hitch 0.30–0.54 %, p99 16.7 ms); CA renderer, no per-frame main-thread work (`PERF_QA02.md`, code reviewed). Device Instruments still mandatory |
| QA-03 | Fixed (code + unit test) | `CosmeticPreviewStudioView.swift:53` → `HapticsEngine.previewTapOutcome`; `testPreviewTapButtonFiresGoodEffectSoundAndHaptic` passes. Haptics cannot be felt on a simulator |
| QA-04 | Fixed (new residual, QA-24) | `final-gameplay-boom_mode-lifelost-ipadpro13.png`: burst centred on the lives HUD (top-right), no longer 150 pt to the left |
| QA-05 | Fixed in the committed scheme; process caveat open | `PerfectTapUITests.xcscheme` has the StoreKit reference. `xcodegen generate` (2.46.0) **still drops it** (re-verified: 3 schemes change on regenerate), so restoring schemes stays a manual step after each regenerate |
| QA-06 | Fixed (code) | `GameViewModel.swift:339,355` `endedByQuit` skips the sting; not UI-verified this round |
| QA-07 | Fixed (code) | `SoundEngine.playGameOverCosmetic` → `enqueuePackEvent(…, fallback: .miss)` |
| QA-08 | Fixed | preview `.tap` maps to a GOOD outcome (`CosmeticPreviewStudioView.swift:121`); `testPreviewTapPlaysWhatAGoodTapPlaysForEveryPack` passes |
| QA-09 | Fixed (layout); art still provisional | emblem drawn inside the capsule, cut line on the bottom rim, no visible flat edge (`final-gameplay-{boom_mode,purrfect_tap}-*-iphone17pro.png`) |
| QA-10 | Fixed | Studio chips and grid: emblem and "TAP" never overlap (`final-preview-studio-boom-loadout-…`, `final-shop-studio-item-actionbar-…`) |
| QA-11 | Fixed | tap/miss/perfect bursts start above the TAP label (origin y 0.79): `final-gameplay-quack_attack-lifelost-…`, `final-effect-perfect-quack_attack-…` |
| QA-12 | **Open — owner decision** | `CosmeticGameplayViews.swift:285-287` still exposes "Lives, N of M lives" with the flag OFF (improvement, not identical) |
| QA-13 | Fixed for items; **gap for bundles → QA-21** | `EconomyManager.canonicalCosmetic` / `isCosmeticOwned(id:)`; hardening tests pass |
| QA-14 | Fixed | manifest absent from Debug and Release bundles |
| QA-15 | **Open** (Low, test infra) | `ModeRuntimeQATests.swift:47-52`: still cloud by default; offline only with `TEST_RUNNER_PT_QA_OFFLINE=1` |
| QA-16 | Improved, accepted | themed bootstrap max 6.9–7.6 ms (was 11–13), default 9.9 ms, base 4.3 ms; all far under the 50 ms gate |
| QA-17 | Fixed | indexed `ShopItem.itemsByID`, per-render state (`testIndexedLookupMatchesLinearScanForEveryItem`, `testRenderStateLooksUpEachItemOnceAndMatchesEconomy`) |
| QA-18 | Fixed (documented) | no-op flag removed, rationale in `purchaseCosmetics` doc comment; double-confirm tests charge once |
| QA-19 | Fixed (Studio) | gold "$" coin glyph in Studio prices, grouped "1,100" (`final-shop-studio-collections-…`); `testStudioSourcesUseTheShopCoinGlyphNotTheEmoji`. The 🪙 emoji is still used on other, pre-existing screens (Quests, Season Pass, Game Over…), out of scope |
| QA-20 | Fixed (Studio); minor residual | XXXL: DEBUG note capped, preview card stacked (wand no longer over text), buttons full width (`final-shop-studio-a11y-xxxl*-…`). Residual: the shop header's coin icon scales to ~60 pt while "229 coins" and the legacy tab row stay small (pre-existing header) |

### New findings

| ID | Sev | Area | Evidence | Repro | Expected / actual | Suggested fix |
|---|---|---|---|---|---|---|
| QA-21 | Low — **Fixed (lead, post-regression)** | Client economy API | `EconomyManager.buyCosmeticBundle` / `canPurchaseCosmeticBundle` (`EconomyManager.swift:208-216, 302-309`) + `ShopItem.cosmeticBundlePrice` (`ShopItem.swift:222-224`, fallback `bundle.proposedPrice`) | `CosmeticQATests.testForgedBundleCannotSetItsOwnPriceOrContents` | Expected: a caller-built `CosmeticBundle` is replaced by the catalog's or refused (as items are since QA-13). Actual: `CosmeticBundle(id: "bundle.quack_attack", …, proposedPrice: 1)` ⇒ **9 items for 1 coin**; `CosmeticBundle(id: "bundle.forged", itemIDs: all 27)` ⇒ **27 items for 1 coin**. Not reachable from the UI: `CosmeticPurchaseFlow.confirm` re-reads `CosmeticCatalog.bundles`. Legacy economy is local only; the server bundle RPC prices from `private.economy_bundles` and is unaffected | Resolve `CosmeticCatalog.bundles.first { $0.id == bundle.id }` at the top of `canPurchaseCosmeticBundle` / `buyCosmeticBundle` and use only that value; refuse unknown ids. Then drop the `XCTExpectFailure` wrapper | **Resolution:** `EconomyManager.canonicalCosmeticBundle` resolves the catalog copy by id and refuses a value with other contents; `buyCosmeticBundle`/`canPurchaseCosmeticBundle` use it. `testForgedBundleCannotSetItsOwnPriceOrContents` is now a plain assertion (no `XCTExpectFailure`) and also covers a known id with stuffed contents. |
| QA-22 | **Medium** (release safety, this branch only) | CI guards | `.github/workflows/ci.yml:29,32,177` run **this branch's** `scripts/security/check-monetization-flags.sh` and `scripts/qa/assert-built-flags.sh`; `grep -c COSMETIC` = 0 in both | Set `PT_COSMETIC_STUDIO_ENABLED: "YES"` under `Release` in `project.yml`, regenerate: the branch's guards would still pass (the key is in neither script; not executed) | Expected: CI on PR #15 fails if the Studio flag is on outside Debug. Actual: only release/1.2.0's versions check it (verified PASS here). `RELEASE_INTEGRATION_NOTES.md` §1 says "the release session's guards already cover the key", true only after `main` is merged | Keep the owner's no-merge rule and port only the two guard scripts from release/1.2.0 (or add the key to `FLAGS` / `OFF_IF_PRESENT`) in a small commit. Or accept until step 4 of the 1.2.1 plan, and treat a manual check of the built Info.plist as the gate | **Lead decision:** both scripts and `ci.yml` are owned by the release session, so they are not forked here. The release/1.2.0 versions already cover the key and arrive with the 1.2.1 merge of `main` (RELEASE_INTEGRATION_NOTES §5). Until then, the flag is verified manually: Release and Release-IAP builds show `PT_COSMETIC_STUDIO_ENABLED = NO` (this report, matrix row 9). |
| QA-23 | Info — **Fixed (lead)** | Docs / comments | `SoundEngine.swift:28` and `:360`, `docs/cosmetics/AUDIO_POLICY.md:65` still say packs decode on `synthQueue`; since `76849d2` they decode on `packDecodeQueue` (`SoundEngine.swift:563`) | read | Stale after the CI fix | Update the three lines |
| QA-24 | Low | Visual (iPad) | `final-gameplay-boom_mode-lifelost-ipadpro13.png` | Boom on iPad Pro 13", lose a life | Now correctly anchored on the lives (QA-04), but the ~200 pt burst ring is cut by the top and right screen edges and covers the status-bar clock for its lifetime | Clamp the burst origin inside the safe area by half the burst radius, or scale the life-lost burst to the HUD size |
| QA-25 | Info | Visual (Preview Studio) | `final-preview-studio-boom-loadout-iphone17pro.png` | Preview Studio → Boom → tap the preview button | In the compact preview, spark streaks from the tap burst reach the GREAT / PERFECT zone labels. Gameplay is clean (QA-11) | Use the gameplay origin rule relative to the preview card, or clip effects to the button area in the preview |
| QA-26 | Info (pre-existing, intermittent) | Test infra | `IAPReviewScreenshotTests`: head 1 pass / 1 fail, base 0 / 2; same message; no relevant diff | run it twice on each | Flaky StoreKit price load in the UI-test scheme on both base and head, not a regression | Release session: wait for `Product.products` with a retry, or run it in the `PerfectTap-StoreKit` scheme |

Visual check (every `final-*` image looked at): no clipping of HUD or button text, emblem never over "TAP!", coin glyph
consistent inside the Studio, lives depleted state clear on all three collections, Rush HUD on iPhone 16e (390 pt) fits five
lives + timer with no overlap (asserted; the screenshot is captured during the countdown dim, so it is dark). Contrast note:
white "TAP!" on the yellow Quack body is ≈ 1.6:1 for the fill alone (estimated from the rendered colours) and is legible only because of the dark
stroke/shadow. Acceptable for a large display label, but don't remove the stroke. Other finds: QA-24, QA-25, and the QA-20 residual.

### Security summary

- **Client:** ownership, price and availability come from the catalog for single items (QA-13 fixed). The gap is **bundles
  passed to `EconomyManager`** (QA-21; not reachable from the UI). New adversarial tests pass. **Tampered stored loadout JSON**
  (unowned ids, cross-slot ids, path-like strings, unknown slots, wrong JSON shapes, non-JSON) never renders an unowned or wrong-slot item, and flag OFF
  always gives defaults. **A confirmation prepared on the legacy economy and confirmed after a switch to authoritative**
  charges nothing, sends nothing to the server and grants nothing; the legacy `buyItem` is refused. Preview isolation and the
  authoritative preview-only mode: existing tests pass (`testPreviewModelNeverWritesLoadoutProfileOrCoins`,
  `testAuthoritativeModeOffersNoCosmeticPurchase`).
- **Proposal SQL (review):** RLS on `private.economy_bundles`, no policies, no client table grants. Core functions revoked from
  `public/anon/authenticated`; only the invoker wrapper and the `_for_caller` (uses `require_uid()`) reach `authenticated`,
  not `anon`; no client-callable SECURITY DEFINER in `public` (pgTAP). All functions `set search_path = ''`. Replay: same key +
  same bundle ⇒ `duplicate`, any other reuse ⇒ `invalid_payload`, checked before `already_owned` (F3). Grants happen only on `applied`.
  Lock order is `economy` → `profile_data` (F2), proven **by two live sessions** (7d), not only by source inspection: no deadlock against
  `purchase_economy_item`, a second concurrent bundle purchase is serialised and charged nothing. Observations, no defect:
  (a) `strip_unpaid_cosmetic_items` counts any `shop_purchase` event, without checking reversal (there is no coin-purchase reversal today);
  (b) the guard trigger checks `cosmetic_studio` only when a shop row is written, so later setting a config's `cosmetic_studio` to false
  leaves its rows enabled (ops procedure); (c) the proposal **must not** be applied without `20261127110000` (7e shows QA-01 via bundle keys).
- **Flags:** Release / Release-IAP `PT_COSMETIC_STUDIO_ENABLED = NO`, Debug YES; DEBUG-only overrides compiled out of
  Release binaries. This branch's own CI guards do not cover the Studio flag (QA-22).
- **Secrets:** gitleaks clean (26 commits + working tree), manual grep clean. **StoreKit:** product ids and `.storekit` unchanged.

### Remaining physical-device blockers (before `PT_COSMETIC_STUDIO_ENABLED` = YES in any shipping config)

1. **QA-02 device pass:** Instruments (Core Animation, Time Profiler, Hitches) on the oldest supported iPhone, all three
   collections plus default, 60 Hz and ProMotion. Purrfect has the least simulator headroom. Gate: hitch ≤ 0.6 %, p99 ≤ 25 ms.
2. **Audio on device:** themed packs through the speaker and Bluetooth (latency of the tap → sound path; pack decode time
   `audio.packPreload.offMain` on a slow device; interruption/route change); haptic styles felt on device (QA-03 can't be felt here).
3. **Memory / thermals:** +4 MB resident with a themed pack on the simulator; confirm on a 4 GB device over a long Endless session.
4. **Visual:** real-device screenshots (notch/Dynamic Island, iPad with Stage Manager) incl. QA-24.
5. Non-device but still blocking flag-ON: proposal → migration after `20261127120000` with economy-session review, owner price
   approval, QA-12 decision, and the QA-22 guard coverage.

---

## Earlier rounds (`3137a8c` review and lead follow-up)


| | |
|---|---|
| Reviewed | `feature/modular-cosmetic-studio` @ `3137a8c` vs base `f0e2091` (`origin/release/1.2.0`) |
| QA branch | `qa/cosmetic-studio` (this report, QA tests, one DEBUG-only perf hook) |
| Date | 2026-11-27 |
| Environment | 10-core Mac, 16 GB, Xcode 26.2 SDK, **simulators only** (iPhone 17 Pro iOS 26.2, iPhone 16e, iPad Pro 13" M5). No physical device. |
| Backend | Every UI test/launch used `-PTUITestOfflineBackend` (+ `TEST_RUNNER_PT_QA_OFFLINE=1` for the mode matrix). Unit-test hosts use `OfflineBackend` automatically. **No network writes**; SQL only in a throwaway Docker container (removed). |

## Verdict

**Ready for a draft PR with the flag OFF in Release** (verified: built Release `Info.plist` has
`PT_COSMETIC_STUDIO_ENABLED = NO`, Debug `YES`; Studio tab and themed resolve are gated). No
blocker for merging the branch dark.

**Not ready to turn the flag ON** until these are resolved:

1. **QA-01 (High, server, pre-existing):** `private.purchase_economy_item` grants an item for free
   when an old `event_key` is replayed with a different `item_id` — **proven** in a throwaway
   Postgres. Must be fixed (or confirmed fixed by `20261127110000_economy_hardening.sql`)
   before any cosmetic id is enabled in an authoritative config.
2. **QA-02 (High, perf, simulator):** with any themed collection equipped, gameplay hitches rise
   ~5–9× (frames ≥25 ms: 72–132 vs 15; p99 33.3 ms vs 16.7 ms; hitch ratio 1.25–2.37 % vs 0.26 %;
   `perf-gate` limit 0.6 %). Effects-Off isolation brings it back to 0.38 % ⇒ the
   `CosmeticEffectLayer` (TimelineView + Canvas overlays) is the cause. Needs a device
   Instruments capture and a fix before release.
3. QA-03 (Medium) haptic styles are sold but cannot be previewed; QA-04 (Medium) Life Lost burst
   misplaced on iPad/wide screens.

Everything else is Low / informational.

## Findings

| ID | Sev | Area | Evidence | Repro | Expected / Actual | Suggested fix |
|---|---|---|---|---|---|---|
| QA-01 | **High** (pre-existing; blocks enabling cosmetics server-side) | Security / economy (SQL) | `supabase/migrations/20261125130443_authoritative_economy_ledger.sql:302-321` (`purchase_economy_item`) + `apply_economy_delta` `:222-227` | `docs/cosmetics/qa/sql/purchase_item_duplicate_event_key.test.sql`: buy `theme_neon` (250) with key K, then `purchase_economy_item(K, 'theme_matrix')` | Expected: duplicate key grants nothing. Actual: status `duplicate`, balance unchanged (750), **`theme_matrix` (2500) owned** — pgTAP `not ok 6`. Same path will apply to every cosmetic id once enabled. The proposal's bundle RPC is safe (returns before granting) — its pgTAP 26/26. | In `purchase_economy_item`: `if out->>'status' = 'duplicate' then return out; end if;` before `set_profile_item`; better, store `item_id` in the event metadata and reject a duplicate key whose metadata differs. Check against `20261127110000_economy_hardening.sql` (release worktree; not read here). |
| QA-02 | **High** (simulator; confirm on device) | Performance | `Views/Game/Cosmetics/CosmeticEffectLayer.swift:38-58`, `GameView.swift` (two full-screen `cosmeticEffectLayers`) | `TEST_RUNNER_PT_PERF_COSMETIC=quack_attack scripts/perf-run.sh …` (table below) | Expected: themed loadout within perf gate (≤0.6 % hitches, p99 ≤25 ms). Actual: every themed run fails p99 (33.3 ms) and hitch ratio (1.25–2.46 %); default loadout passes. Effects Off with Quack equipped: 0.38 %, p99 16.7 ms. | Profile with Instruments (SwiftUI + Time Profiler) on device. Candidates: the TimelineView(.animation) driving a full-screen Canvas per layer (two layers mounted for the whole round), `onChange(of: queue.isExpired(at:))` evaluated per frame, re-rendering the whole GameView body on each trigger `@State` change. Size the Canvas to the burst rect, use one layer, or draw with `drawingGroup()`/CALayer. |
| QA-03 | Medium | UX / fairness | `Views/Profile/CosmeticStudio/CosmeticPreviewStudioView.swift:77-88` (`case .haptics: break`), `fire(_:)` `:104-111` plays only sound + effect | Preview Studio → Haptics → pick "Punchy Haptics" | Expected (shop copy "try it before you decide"): feel the style. Actual: nothing happens; 3 items × 100 coins are sold unseen/unfelt. | In `fire(_:)` call `HapticsEngine.shared` with `CosmeticHapticPolicy.pulses(for:styleID:)` of the draft haptics item (respecting the haptics setting). |
| QA-04 | Medium | Visual (iPad / wide) | `GameView.swift` `cosmeticEffectLayers`: life-lost origin `UnitPoint(x: 0.82, y: 0.08)` | Boom loadout on iPad Pro 13", lose a life — `screenshots/gameplay-boom_mode-lifelost-ipadpro13.png` | Expected: burst on the lives HUD. Actual: lives sit at the right edge (~0.97 × width), the explosion is ~150 pt to the left of them. On iPhone it roughly lines up. | Anchor the burst to the lives view (anchorPreference / GeometryReader of `livesView`) instead of a fixed unit point. |
| QA-05 | Low (test infra) | Build / tests | `PerfectTap.xcodeproj/xcshareddata/xcschemes/PerfectTapUITests.xcscheme` diff: `StoreKitConfigurationFileReference` removed (commit `0538aad`, regenerated with XcodeGen 2.46.0, which drops `test.storeKitConfiguration` from `project.yml:296`) | Diff the scheme vs `f0e2091` | Expected: regenerating the project keeps the scheme identical. Actual: StoreKit config reference dropped. **Not** the cause of the IAP test failure: `IAPReviewScreenshotTests` fails identically on the baseline `f0e2091` with its committed scheme, and on this branch with the reference restored ("StoreKit prices did not load") — a pre-existing failure. | Restore the reference (or pin the XcodeGen version that emits it); separately, fix/document how the IAP screenshot test is meant to run (probably the `PerfectTap-StoreKit` scheme / Debug-StoreKit config). |
| QA-06 | Low | Audio / UX | `GameViewModel.swift:336-339` (`quit()` → `finish()` → `playGameOverCosmetic()` `:351`), `GameOverView.prepareGameOverEffect` | Themed pack, Endless → QUIT → Quit | Quitting plays the themed "game over" sting and the Game Over effect. Debatable; the default pack is silent so it's new behaviour. | Owner decision; skip both when `endedByQuit`. |
| QA-07 | Low | Audio | `GameViewModel.swift:687-691` + `SoundEngine.playGameOverCosmetic` (fallback `nil`) | Round ends on a tap while the themed pack is still decoding (first ~0.5 s after setup; 560 ms measured off-main on the simulator) | The tap sound is suppressed *and* the sting has no fallback ⇒ silent final tap. Practically unreachable (3 s countdown), but the guard should check that the sting can actually play. | Suppress the tap sound only if the pack is cached, e.g. `activePackHasGameOverSound && packReady`. |
| QA-08 | Low | Audio / UX | `CosmeticAudioRouting.swift:49-55` (gameplay never emits `.tap`); `CosmeticPreviewStudioView.swift:113` `tap()` fires `.tap` | Preview Studio → tap the preview button | The preview plays `<pack>_tap.caf`, which gameplay never plays (a GOOD tap plays `good_v*`). Preview does not represent gameplay; 3 files (~35 KB) are preview-only. | Preview "tap" as `.good`, or route `.tap` in gameplay deliberately. |
| QA-09 | Low | Visual | Emblem art: `cos_boom_emblem`, `cos_paw_emblem` — bottom of the art is cut flat at the button's bottom edge (`screenshots/gameplay-boom_mode-*`, `preview-studio-boom-loadout-*`) | Equip Boom / Purrfect button | Emblem looks truncated (bomb body sliced horizontally). Provisional art. | Re-export emblems with transparent padding, or lower the `offset(y:)` / size in `ThemedTapButton`. |
| QA-10 | Low | Visual | `ThemedTapButton` at small heights: Preview Studio chips (`screenshots/preview-studio-boom-loadout-iphone17pro.png`, "Duck Button"/"Paw Button") | Open Preview Studio | Emblem covers the "T" of "TAP". | Scale the label padding with the emblem, or hide the emblem below ~50 pt height. |
| QA-11 | Low | Visual / readability | Tap/miss bursts originate at (0.5, 0.86) = centre of the TAP label (`screenshots/gameplay-quack_attack-lifelost-*`, `effect-tap-good-splash-*`) | Quack loadout, any tap | Ripple rings sit on top of "TAP!" for ~0.7 s; the timing zones stay clear (good). | Origin slightly above the button (y ≈ 0.80) or draw behind the label. |
| QA-12 | Low | Accessibility parity | `CosmeticGameplayViews.swift:188-193` | Flag OFF, VoiceOver on the lives dots | The **default** lives view now exposes "Lives, N of M lives" (pre-Studio: no element). An improvement, but the flag-OFF build is not byte-for-byte identical in the accessibility tree. | Accept (recommended) and note it in release notes, or gate on the flag. |
| QA-13 | Low | Security hygiene | `EconomyManager.isCosmeticOwned` (`EconomyManager.swift` ~`:209`) trusts `item.isDefault` from the caller's value | `CosmeticQATests.testForgedCosmeticItemCannotChangePriceOrBeEquippedUnowned` | A forged `CosmeticItem` with `collectionID: "default"` is reported "owned" (UI only). Equip, purchase and resolve still refuse — verified by test. | Look up `CosmeticCatalog.item(id:)` first (as the store does). |
| QA-14 | Low | Bundle size | `Resources/Sounds/audio_manifest.json` copied into the app (33.5 KB) | Inspect built `.app` | Dev metadata shipped to users. | Exclude from the target's resources (the QA test can read it from the repo path instead). |
| QA-15 | Low (pre-existing) | Test infra | `PerfectTapUITests/ModeRuntimeQATests.swift:47-52` | `xcodebuild test -only-testing:…ModeRuntimeQATests` | Defaults to the **cloud** backend (creates an anonymous user) unless `TEST_RUNNER_PT_QA_OFFLINE=1`. | Default to offline; opt in to cloud. |
| QA-16 | Low | Perf (not gameplay) | `GameView` bootstrap: `game.viewBootstrap` max 8–14 ms vs 3.5–4.6 ms base | perf table | `store.refresh()` + image/sprite preload on the first round. Under the 50 ms gate. | Optional: preload at app launch / Home appear. |
| QA-17 | Low | Perf (shop only) | `CosmeticStudioShopSection.isEquipped` → `EconomyManager.isCosmeticEquipped` → full 9-slot resolve, each `isOwned` → `ShopItem.item(id:)` linear scan over a freshly concatenated `allItems` (now +36 items) | Scroll the Studio grid | O(cards × 9 × items) per render. Not on the gameplay path. | Resolve once per render (use `loadoutStore.resolved`) and index `allItems` by id. |
| QA-18 | Info | Code | `EconomyManager.purchaseCosmetics` `cosmeticPurchaseInFlight` | — | The guard is a no-op (synchronous, main-actor); safety actually comes from synchronous execution + `expectedPrice` + ownership re-check. Single-item path is protected by `CosmeticPurchaseFlow.isPurchasing` and `legacyBuy`'s ownership check (double-confirm test: charged once). | None required; comment it. |
| QA-19 | Info | Visual consistency | Shop header uses a gold "$" coin; Studio prices use the 🪙 emoji (renders grey/silver) and mixed "1,100"/"1100" formatting (`screenshots/shop-studio-collections-iphone17pro.png`) | Open Studio | Cosmetic inconsistency. | Reuse the shop coin glyph and one number formatter. |
| QA-20 | Info | Dynamic Type | `screenshots/shop-studio-a11y-xxxl-*.png` | Accessibility XXXL | Studio text scales (good) and scrolls; the DEBUG price note and "Open Preview Studio" card take a full screen, the wand icon overlaps the card text, the legacy shop tabs above do not scale. Usable, not polished. | Cap the DEBUG note, use `ViewThatFits`/stacked layout for the preview card at accessibility sizes. |

### Verified OK (claims I tried to break and could not)

- **Scoring/timing isolation.** `TimingEngine.swift`, `TapBarView.swift`, `GameConfig.swift` untouched
  (`git diff --stat` empty). `GameViewModel` changes are limited to `setup` (pack/haptic selection),
  the post-scoring dispatch (`tapOutcome`), and the sting in `finish()`. The pure `tapOutcome`
  mapping reproduces the old if/else (`CosmeticAudioTests.testDefaultPackPolicyIsIdenticalToLegacyDispatch`,
  haptics equivalent).
- **Default parity.** Default skin = same RoundedRectangle r=20, mode gradient, 80 pt, "TAP!" 24 black tracking 4,
  same 0.94/0.85 press feedback, shadow radius 20; default lives = same 10 pt dots; `ParticleEffectView`
  unchanged while the Perfect Effect is the default; `CosmeticEffectLayer` not mounted; default pack plays the
  exact pre-Studio tones (`play(type)` path), no game-over sound; default haptics = `impactOccurred()` with
  the old styles. Only parity delta found: QA-12 (a11y element).
- **Hit area.** UI test asserts the `TAP!` button is 80.0 pt high and full width minus 2×24 pt for all
  three themed skins; accessibility label stays "TAP!"; skins only draw (emblem is a non-hit-testing overlay).
- **HUD.** Rush (5 themed lives + timer + score) on iPhone 16e (390 pt) and 17 Pro (402 pt): lives inside the
  window, no overlap with SCORE/TIME (UI test). Themed row is capped at 100 pt; arithmetic for 320–375 pt
  widths leaves ≥30 pt spare (score ≤5 digits).
- **SwiftUI invalidation.** `CosmeticLoadoutStore` publishes only on refresh/equip (bootstrap, shop), never per
  tap; GameView keeps `cosmetics` in `@State` resolved once per round; the 60 fps indicator still goes through
  `indicatorRelay`. Effect `TimelineView` exists only while a burst is alive; queue ≤2 bursts. (But see QA-02.)
- **Audio.** One engine, 8-node pool + 1 preview node; themed voices round-robin with priority protection,
  bounded. Pack decoding off-main (`audio.packPreload.offMain` 560 ms, simulator); `audio.tapOutcome.main`
  avg 0.02 ms / max 0.18 ms. `setActiveSoundPack` (round setup) calls `stopPreview()` and bumps the preview
  generation, so a preview cannot leak into a round; `perfecttap_sound` off ⇒ `playTapOutcome`,
  `playGameOverCosmetic`, `previewSound` all return early. Final-tap double sound: verified — themed pack plays
  only the sting when `phase == .finished` after scoring (QA test asserts which packs have a sting). Interruption /
  configuration-change restart unchanged and keeps buffers.
- **Flag OFF.** Release build: `PT_COSMETIC_STUDIO_ENABLED = NO` (PlistBuddy on the built app), Debug `YES`;
  `assert-built-flags.sh` PASS. Flag off ⇒ `resolved == .defaults` (unit test), Studio tab absent
  (`ShopTab.visible(premium:studio:)` test).
- **Ownership / tamper.** Editing `pt_cosmetic_loadout.<uid>` JSON grants nothing (unowned ⇒ default); forged
  `CosmeticItem` values cannot change price or equip unowned items; preview never writes loadout / profile /
  coins / analytics; per-account loadouts isolated; refund ⇒ default next round (existing tests + QA tests).
- **Purchases.** Bundle: one deduction, all missing items granted once, already-owned never charged,
  insufficient coins changes nothing, `expectedPrice` mismatch charges nothing, idempotent on repeat. Exhaustive
  property test over all 3×512 owned subsets: completion ∈ [1, missing value], owned value + completion ≥ bundle
  price (splitting never beats the bundle). Double-confirm of a single item: charged once. Authoritative mode:
  `buyItemForCurrentRollout` refuses cosmetics before calling the server (existing test).
- **StoreKit.** No new product ids in code or `.storekit`; the 9 ids unchanged
  (`com.perfecttap.coins.{500,1200,3000,8000}`, `removeads`, `skin.{neonpulse,liquidchrome,glitchmode,cosmicgold}`).
  `com.perfecttap.collection.*` appears only in `SHOP_CATALOG_PROPOSAL.md`.
- **Secrets.** `gitleaks git --log-opts=f0e2091..3137a8c --config .gitleaks.toml`: 13 commits, **no leaks**;
  manual grep of the diff for key/token patterns: none.

## Tests (exact counts, iPhone 17 Pro simulator unless noted)

| Suite | Result | Notes |
|---|---|---|
| `PerfectTapTests` (branch as delivered) | **215 run: 214 passed, 1 skipped, 0 failed** | skip = `CosmeticEffectsTests.testRenderEffectFilmstrips` (opt-in env) |
| `PerfectTapTests` + QA tests | **223 run: 222 passed, 1 skipped, 0 failed** | +8 `CosmeticQATests` (all pass) |
| `PerfectTapStoreKitTests` | **26 run, 26 passed** | local `.storekit`, offline backend |
| `CosmeticStudioQAUITests` (new, offline) | **9 runs, 9 passed** (8 tests on 17 Pro; PERFECT-frame test re-run after fixing its detector: pass) | 17 Pro; HUD test also on iPhone 16e (pass); Boom gameplay also on iPad Pro 13" (pass) |
| `ModeRuntimeQATests` (15-mode matrix, `TEST_RUNNER_PT_QA_OFFLINE=1`) | **1 test passed; 15/15 modes PASS (QA_RESULT lines, offline backend)** | |
| `TrackingConsentUITests` (offline) | **3/3 passed** | |
| `IAPReviewScreenshotTests` (offline) | **1 run, 1 failed** — "StoreKit prices did not load" | **Pre-existing:** fails identically on base `f0e2091` (committed scheme with StoreKit ref) and on this branch with the ref restored. Not a regression (QA-05). |
| `GameplayPerformanceTests` (offline) | **13 / 13 runs completed** | 3 base + 3 integrated + 2 × 3 themed + 1 Effects-Off isolation (gate results below) |
| Proposal pgTAP (`supabase/proposals/*.test.sql`) | **26/26** | throwaway `supabase/postgres:17.11.0.018`; all 11 migrations + proposal applied |
| Existing DB suites with proposal applied | economy_ledger 20/20, economy_sources 122/122, perfecttap 70/70, purchase_ledger 42/42, sales_gate 30/30, season_calendar 35/35 | no conflict with existing migrations |
| QA pgTAP `docs/cosmetics/qa/sql/purchase_item_duplicate_event_key.test.sql` | **6/7 — test 6 fails by design (proves QA-01)** | |

Not run / caveats: the proposal was not tested against `20261127110000_economy_hardening.sql` (release worktree,
not touched). Tests that set `role postgres` were run with `set_config('role', session_user, …)` because the
container applies migrations as `supabase_admin` (no SQL semantics changed).

### QA tests added (this branch)

- `ios/PerfectTap/PerfectTapTests/CosmeticQATests.swift` (8): DEBUG force-collection resolve; override only
  inside `#if DEBUG` (source check — plus `strings` on the Release binary: 0 hits, Debug: 1); audio manifest ⇔
  `SoundPackCatalog` ⇔ bundled CAF (ids, byte sizes, **SHA-256**, no orphans); asset catalog ⇔ cosmetic catalog
  (no orphan imagesets; the only missing names are the 6 intentionally-not-produced button backgrounds);
  double-confirm charges once; forged items; exhaustive bundle fairness; which packs have a game-over sting.
- `ios/PerfectTap/PerfectTapUITests/CosmeticStudioQAUITests.swift` (8): screenshots, hit-area and lives a11y
  assertions, Rush HUD layout, Dynamic Type XXXL, cold-launch metric.
- `GameplayPerformanceTests`: optional `TEST_RUNNER_PT_PERF_COSMETIC=<collection>` and
  `TEST_RUNNER_PT_PERF_EFFECTS=off|reduced|full` (launch arguments only; nothing persisted).
- `scripts/qa/perf-summary.py`: mean (min–max) table over several probe JSONs.
- Product code (the one allowed change): `CosmeticLoadoutStore` DEBUG-only `-PTForceCosmeticCollection <id>`
  (mirrors `-PTForceTheme`; ownership bypass and parsing exist only under `#if DEBUG`; not persisted).

## Performance (simulator, iPhone 17 Pro, same Mac, sequential, offline, `GameplayPerformanceTests` workload)

Raw probe JSONs: `docs/cosmetics/qa/perf/*.json` (summarise with `scripts/qa/perf-summary.py`).

**Simulator numbers only** — relative main-thread cost on this Mac, not a device result. Baseline runs were the
noisiest (two of three failed the absolute gate themselves: stalls in countdown / timed play); compare
within-column ranges, not single values.

| metric | base (n=3) | integrated (n=3) | quack (n=2) | purrfect (n=2) | boom (n=2) |
|---|---|---|---|---|---|
| frames (gameplay) | 5668.00 (5527.00–5928.00) | 5669.00 (5607.00–5790.00) | 5558.00 (5508.00–5608.00) | 5502.50 (5482.00–5523.00) | 5719.00 (5580.00–5858.00) |
| p99 frame ms | 22.22 (16.67–33.33) | 16.67 (16.67–16.67) | 33.33 (33.33–33.33) | 33.33 (33.33–33.33) | 33.33 (33.33–33.33) |
| worst frame ms | 258.13 (194.06–338.31) | 182.19 (130.73–261.21) | 179.19 (176.83–181.54) | 271.22 (160.26–382.17) | 182.58 (182.11–183.05) |
| frames >=25 ms | 45.33 (24.00–65.00) | 15.00 (10.00–22.00) | 132.00 (126.00–138.00) | 101.00 (100.00–102.00) | 72.00 (59.00–85.00) |
| frames >=100 ms | 3.00 (2.00–4.00) | 1.33 (1.00–2.00) | 2.50 (2.00–3.00) | 2.50 (2.00–3.00) | 2.50 (2.00–3.00) |
| hitch ratio % | 0.81 (0.40–1.17) | 0.26 (0.18–0.38) | 2.37 (2.29–2.46) | 1.84 (1.82–1.85) | 1.25 (1.06–1.45) |
| tap handler avg ms | 0.11 (0.09–0.13) | 0.11 (0.10–0.12) | 0.11 (0.11–0.12) | 0.11 (0.11–0.11) | 0.11 (0.11–0.11) |
| tap handler max ms | 1.50 (0.66–2.11) | 0.44 (0.38–0.49) | 0.54 (0.38–0.69) | 0.76 (0.39–1.14) | 0.64 (0.50–0.79) |
| audio.tapOutcome.main avg ms | n/a | 0.02 (0.01–0.02) | 0.02 (0.02–0.02) | 0.02 (0.02–0.02) | 0.02 (0.02–0.02) |
| audio.tapOutcome.main max ms | n/a | 0.08 (0.03–0.18) | 0.03 (0.03–0.04) | 0.04 (0.03–0.05) | 0.07 (0.04–0.09) |
| view bootstrap max ms | 4.19 (3.53–4.55) | 10.27 (8.16–11.33) | 12.05 (11.87–12.23) | 11.29 (11.22–11.36) | 13.10 (12.56–13.64) |
| round end -> Game Over avg ms | 108.74 (73.38–127.06) | 61.16 (54.43–71.45) | 52.19 (45.90–58.48) | 49.19 (41.73–56.65) | 47.50 (41.74–53.27) |
| round end -> Game Over max ms | 177.07 (112.00–222.10) | 147.18 (110.77–200.90) | 119.83 (110.42–129.25) | 110.54 (104.76–116.32) | 111.91 (108.81–115.01) |
| taps measured | 176.67 (167.00–186.00) | 181.67 (180.00–183.00) | 176.50 (175.00–178.00) | 177.00 (177.00–177.00) | 180.00 (177.00–183.00) |
| resident memory MB | 97.84 (97.48–98.49) | 99.46 (99.29–99.68) | 102.82 (102.35–103.29) | 102.87 (102.40–103.34) | 101.63 (101.15–102.12) |
| gameplay stalls >=250 ms | 0.33 (0.00–1.00) | 0.33 (0.00–1.00) | 0.00 (0.00–0.00) | 0.50 (0.00–1.00) | 0.00 (0.00–0.00) |

Effects-Off isolation (Quack equipped, `pt_effects_level=off`, 1 run): p99 16.67 ms, frames ≥25 ms 22,
hitch ratio 0.38 %, worst 144.6 ms, memory 100.8 MB ⇒ the themed hitches (QA-02) come from the effect layer,
not the button skin, lives art or sound pack.

`perf-gate.py` (absolute limits): integrated default 2/3 PASS (run 3: one 261 ms stall in Classic — baseline
run 1 had a 338 ms countdown stall too, i.e. simulator noise); **all 6 themed runs FAIL** p99 (33.3 > 25) and
hitch ratio (1.06–2.46 % > 0.6 %); baseline 0/3 PASS (noise).

- Main-thread per tap: `game.tap` avg 0.11 ms in every configuration (base 0.11); `audio.tapOutcome.main`
  avg 0.02 ms, max ≤0.18 ms.
- Round end → Game Over: integrated 61 ms avg (themed 47–52) vs base 109 ms — no regression (base noisier).
- Memory (resident at end of workload): base 97.8 MB, integrated 99.5 MB (+1.6), themed 101.6–102.9 MB (+4–5 MB:
  one decoded pack ≈ PCM float + art).
- Effect cleanup: no growth — memory flat across the 5 sessions; queue capped at 2 bursts (unit test);
  TimelineView removed when idle.
- Cold launch (`XCTApplicationLaunchMetric`, 5 iterations, fresh install, offline): base avg 1.805 s (values 2.84, 1.44, 1.59, 1.54, 1.62 — first iteration outlier, RSD 29 %), integrated avg 1.528 s (1.58, 1.41, 1.61, 1.52, 1.52; RSD 4.7 %); a second integrated run gave 1.463 s. Excluding the base outlier both are ≈1.5 s ⇒ no measurable cold-launch regression (simulator).

### App size (Release, generic iOS Simulator, universal arm64+x86_64, unsigned)

| | base `f0e2091` | integrated `3137a8c` | delta |
|---|---|---|---|
| `.app` on disk (`du -sk`) | 80 968 KB | 85 556 KB | **+4 588 KB** |
| `Assets.car` | 2 139 688 B | 2 681 752 B | **+542 064 B** (cosmetic art) |
| `Sounds` (33 CAF, bundle root) | 0 | 876 048 B | **+876 048 B** |
| `audio_manifest.json` | — | 33 553 B | +33 553 B (QA-14) |
| executable | 80 008 024 B | 83 187 048 B | +3 179 024 B (simulator, unstripped, two slices; `__TEXT` +0.52–0.57 MB per slice) |

Device App Store size will differ (thinning, one slice, stripped); expect roughly +1.5 MB of resources and
~+0.5 MB of code.

## Screenshots (`docs/cosmetics/qa/screenshots/`, offline backend, Debug)

| File | What | Notes |
|---|---|---|
| `shop-studio-collections-iphone17pro.png` | Shop → Studio → Collections | Readable; QA-19 coin glyph/format |
| `shop-studio-item-actionbar-iphone17pro.png` | Tap Buttons grid with Duck Button selected (action bar) | |
| `preview-studio-boom-loadout-iphone17pro.png` | Preview Studio, whole Boom collection tried, tap fired | QA-09, QA-10 |
| `gameplay-quack_attack-{start,lifelost,depleted}-iphone17pro.png` | Quack button + duck lives, one depleted; Life Lost (feathers) + Miss (panic splash) frame | QA-11 (rings over TAP!) |
| `gameplay-purrfect_tap-{start,lifelost,depleted}-iphone17pro.png` | Paw button + paw lives, one depleted | Good contrast; TAP readable |
| `gameplay-boom_mode-{start,lifelost,depleted}-iphone17pro.png` | Bomb button + bomb lives, one depleted | QA-09 (emblem cut) |
| `gameplay-boom_mode-{start,lifelost,depleted}-ipadpro13.png` | iPad Pro 13" Boom gameplay | QA-04 (life-lost burst misplaced) |
| `hud-rush-boom-5-lives-402pt-iphone17pro.png`, `hud-rush-boom-5-lives-390pt-iphone16e.png` | Rush: 5 themed lives + timer | No overlap (asserted) |
| `effect-tap-good-splash-quack_attack-iphone17pro.png` | Tap Effect (Water Splash) on a GOOD tap | First attempt's "Perfect" detection matched the static zone label; renamed honestly |
| `effect-perfect-quack_attack-iphone17pro.png` | Perfect Effect (Golden Stars) on a real PERFECT in Zen | QA-11 (ring over TAP!) |
| `shop-studio-a11y-xxxl-iphone17pro.png`, `…-scrolled-…` | Studio at Accessibility XXXL | QA-20 |

Visual check summary: no stretched art; TAP label readable on yellow, pink and steel bodies; timing zones stay
clear of every effect (bursts are low, at the button); lives icons crisp at 22 pt with a clear depleted state.
Defects: QA-04, QA-09, QA-10, QA-11, QA-19, QA-20.

## Accessibility

- Tap button: label "TAP!" (asserted by UI tests for all three skins); skin is `accessibilityHidden`.
- Lives: "Lives", value "N of M lives" — asserted ("3 of 3 lives", "5 of 5 lives"); drops on a lost life.
- Studio cards: collection card label "<name> collection", value "N of 9 owned" / "Free" (asserted
  `of 9 owned`); item cards "<name>, <collection>, <slot>" + value Equipped/Owned/Free/"<price> coins";
  buy buttons "Buy <item> for <price> coins"; Preview Studio chips locked/owned values; effect layers hidden.
- Reduce Motion: `CosmeticEffectLayer` uses `effects.effective(reduceMotion:)` ⇒ `.reduced` = one static fading
  primitive, no movement (unit test `testReducedModeHasNoMovement`). Themed button press scale (0.96, 80 ms) is
  not reduced — minor.
- Effects Off: no bursts (`testOffProducesNoBursts`), no Game Over overlay (`GameOverView` guard), themed glow
  radius × 0; perf isolation run confirms the layer is idle.
- Dynamic Type: see QA-20.

## Security review summary

- Client: ownership only from `PlayerProfile.ownedItems`; selection JSON is untrusted and validated against the
  catalog (slot + ownership) on every resolve; equip re-reads the profile and uses the catalog's copy of an item;
  previews resolve with `isOwned: true` but are never persisted; bundle ids never stored. Authoritative economy ON ⇒
  cosmetics are preview-only and never reach `purchase_economy_item`.
- Proposal SQL (`supabase/proposals/2026112800_cosmetic_studio_catalog.sql`): RLS on, no policies, no table
  grants; core function revoked from clients, only the invoker wrapper is callable by `authenticated`, not
  `anon`; `price > 0` checks; bundle requires every component enabled in the active config; profile row lock;
  one ledger delta; **duplicate key grants nothing** (verified). Applies cleanly on top of all 11 migrations
  and leaves every existing suite green. Concerns for the economy session: (a) the PK change to
  `(config_version, item_id)` makes `item_id` non-unique — every existing lookup filters by `config_version`
  (checked), but future code must too; (b) QA-01 still applies to single cosmetic items through
  `purchase_economy_item`; (c) the 23 copied rows are all `enabled = false`, so activating
  `cosmetic-studio-rc1` needs an explicit enable step for the existing catalog too.
- Secrets: none (gitleaks + grep). StoreKit: unchanged.

## Lead follow-up (after Agent E's review)

Fixed on `feature/modular-cosmetic-studio` after this report (commits after `b7e0be9`):

| ID | Status | Change |
|---|---|---|
| QA-02 | **Mitigated, still open** | Effect canvas cropped to the burst square and redrawn at 30 Hz (`CosmeticEffectLayer.swift`). Needs a physical-device check before the flag goes on. |
| QA-03 | Fixed | Preview Studio plays the previewed haptic style (`HapticsEngine.previewTapOutcome`); the gameplay style is untouched. |
| QA-04 | Fixed | Life-lost burst anchored to the real lives HUD (anchor preference) — correct on iPad. |
| QA-05 | Fixed | `xcschemes/` restored from release/1.2.0 (StoreKit config reference back in the UI-test scheme). |
| QA-06 | Fixed | QUIT no longer plays the themed game-over sting or effect (`GameResult.endedByQuit`). |
| QA-07 | Fixed | Themed game-over sting falls back to the classic miss tone while the pack is still decoding. |
| QA-11 | Fixed | Tap bursts start above the TAP label (origin y 0.79). |
| QA-14 | Fixed | `audio_manifest.json` excluded from the app target; the QA test reads it from the source tree and asserts it is not bundled. |
| QA-01 | Open — release session | Pre-existing server bug; see `RELEASE_INTEGRATION_NOTES.md` §2. |
| QA-08, 09, 10, 12, 13, 15–20 | Open (Low/Info) | Documented; QA-09 needs production art, QA-12 is an owner decision. |

### QA-02 measurements (simulator, iPhone 17 Pro, `scripts/perf-run.sh`, `-PTForceCosmeticCollection`)

| configuration | runs | hitch ratio % mean (range) | p99 ms mean | frames ≥25 ms |
|---|---|---|---|---|
| base `f0e2091` (default look) | 3 | 0.81 (0.40–1.17) | 22.2 | 45 |
| themed, before fix | 7 | 1.62 (0.38–2.46) | 31.0 | 90 |
| cropped canvas + `drawingGroup()` | 3 | 2.92 (2.17–3.32) | 33.4 | 162 — **rejected** |
| cropped canvas only (Quack) | 1 | 1.17 | 33.3 | 67 |
| cropped, normal blend instead of plusLighter (Quack) | 1 | 1.31 | 33.3 | 70 — rejected |
| cropped, no button outer shadow (Quack) | 1 | 1.42 | 33.3 | 76 — rejected (shadow is not the cause) |
| **cropped + 30 Hz bursts (shipped)** — Quack ×2, Boom, Purrfect | 4 | **0.89 (0.57–1.10)** | 20.8 | 48 |
| default loadout after fixes | 1 | 0.29 | 16.7 | 16 |

Reading: themed hitches roughly halved and now sit inside the base build's own run-to-run range
on this Mac, but the mean is still above the 0.6 % gate. Simulator Canvas rasterisation is CPU-bound
and not representative of a device GPU — a device Instruments capture decides whether this is closed.
Raw JSON: `docs/cosmetics/qa/perf/{fix,crop,noblend,noshadow,fps30}-*.json`.

Unit tests after the fixes: **223 executed, 222 passed, 1 skipped, 0 failures** (iPhone 17 Pro simulator).
UI suites were not re-run after these fixes.

## Items needing owner decisions

1. Fix QA-01 in the economy/hardening migration (economy session) before enabling any cosmetic server-side.
2. QA-02: accept a device Instruments pass as the gate for turning the flag on; until then keep Release `NO`.
3. Quit behaviour (QA-06): should quitting play the themed game-over sting/effect?
4. Default lives accessibility element with the flag off (QA-12): accept as an improvement?
5. Prices (proposed, unapproved) and the bundle pro-rating rule (fair, tested) — unchanged from the
   implementers' proposal.
6. Ship `audio_manifest.json` in the app or not (QA-14).
