# PerfectTap 1.2.0 — provisional product decisions (release candidates)

Approved by the owner on **2026-11-27** as **release candidates for testing**,
not for production activation. Production activation and final live pricing
each still need a separate explicit approval (runbook gates G2/G3/G13).

| Area | RC decision | Where it lives |
|---|---|---|
| Economy model | Model B — `balanced-premium-rc1` | `private.economy_configs` (row stays `active = false`, status `candidate_not_approved`); `EconomyConfig.balancedPremiumRC1` |
| Daily gameplay coin cap | 1,500 coins / UTC day (gameplay + duels) | config `gameplay_daily_cap` |
| Achievement / challenge payout cap | 3,000 coins / UTC day, first claim of the day always passes (security hardening, follows from the RC economy) | config `progress_daily_cap` |
| Seasons | Quarterly, anchored 2026-03-01 UTC, ids `season_<n>`, 30 tiers, 15 tiers/day pacing, **72-hour grace** for claims queued at the boundary | config `season_calendar`; `SeasonSchedule` |
| Seasonal progression | **Resets between seasons**: season XP, tier, claimed tiers, ad progress, ad-unlocked premium | `PlayerProfile.applySeasonRollover` (client, forward-only); server premium = this season's verified ads |
| Preserved across seasons | coins, purchased cosmetics, all owned items incl. historical season rewards, achievements, challenges, lifetime statistics | rollover touches only the five seasonal fields (tests `SeasonRolloverTests`) |
| Refunds | Deduct the available coin balance down to zero; spent coins are not clawed back; **`coin_debt` disabled** | `revoke_purchase`; `docs/SUPPORT_OPERATIONS.md` |
| IAP catalog | The current 9 products and proposed prices, as testing candidates | `fastlane/iap/catalog.json` |

## IAP testing candidates

| Product | Type | USD |
|---|---|---|
| `com.perfecttap.coins.500` | consumable | 0.99 |
| `com.perfecttap.coins.1200` | consumable | 1.99 |
| `com.perfecttap.coins.3000` | consumable | 3.99 |
| `com.perfecttap.coins.8000` | consumable | 9.99 |
| `com.perfecttap.removeads` | non-consumable | 2.99 |
| `com.perfecttap.skin.neonpulse` | non-consumable | 1.99 |
| `com.perfecttap.skin.liquidchrome` | non-consumable | 1.99 |
| `com.perfecttap.skin.glitchmode` | non-consumable | 1.99 |
| `com.perfecttap.skin.cosmicgold` | non-consumable | 1.99 |

No product exists in App Store Connect yet (dry-run reconcile: 9 × `MISSING`).
Creating them is irreversible and stays behind G4.

## Release scope (owner decision 2026-11-28)

**Superseded 2026-11-29:** the owner reversed the 1.2.1 split. PR #14 and PR #15 ship together in **1.2.0** (merge commit `f90c141` on `integration/unified-1.2.0`). Current state, gates and decisions: `docs/RELEASE_LEDGER_1.2.0.md`.

All nine IAPs ship with 1.2.0 (first IAP of each type requires an app version), and the authoritative economy is activated (separate owner approval) before App Review so coin packs and Studio purchases are functional for the reviewer. Production sales open only at release, with owner approval.

Historical (2026-11-28): Cosmetic Studio (PR #15) ships in **1.2.1**, not 1.2.0. 1.2.0 keeps its QA-signed
scope. Path: `docs/INTEGRATION_PLAN_PR14_PR15.md` ("Recommended path").

## Principles kept

No pay-to-win (purchases are cosmetic, ad removal or coins for cosmetics),
no manipulative monetization (no timers/loot boxes/dark patterns), no
unsupported ADHD claims.
