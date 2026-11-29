# PerfectTap 1.2.0 — App Store submission plan (Agent E)

Prepared 2026-11-29 on `agent/e-apple` (base `integration/unified-1.2.0` @ `2bb6bc7`). Read-only against App Store Connect: no ASC write, upload or submission was made.
Legend: **Verified** = read from ASC by a read-only lane or quoted from a current Apple page on 2026-11-29. **Assumption** = not verified, labelled where used.

## 1. App Store Connect state (Verified, read-only lanes, 2026-11-29 21:11 local)

| Item | Value | Source |
|---|---|---|
| App | PerfectTap! · `com.perfecttap.app` · App ID 6760975737 | `asc_check` |
| Live version | **1.1.0, build 4**, `READY_FOR_SALE` (release type `SCHEDULED`) | `asc_check` |
| Older version | 1.0, build 1, `READY_FOR_SALE` (superseded) | `asc_check` |
| Editable version | **none**: no 1.2.0 and nothing in `PREPARE_FOR_SUBMISSION` / rejected states | `asc_check`, `validate_release` (⚠️ "create 1.2.0") |
| Builds uploaded | 1.1.0: 2, 3, 4 (valid, internal TestFlight); 1.0.0/1.0.1/1.0.2: 1 (expired). No 1.2.0 build | `asc_check` |
| Next CFBundleVersion | **6** is valid (highest uploaded = 4, `project.yml` = 6; Fastfile `pt_next_build_number` = max(4+1, 6) = 6). The ledger's "next upload ≥ 7" is stricter than needed; 6 is unused | `validate_release` |
| Review submissions | one, 2026-11-14, `COMPLETE` / item `APPROVED` (1.1.0) | `asc_check` |
| TestFlight groups | `PerfectTap Internal` | `asc_check` |
| IAPs | **0 in ASC; 9 × MISSING** (`iap_check`, `iap_reconcile` dry-run). All 9 USD prices exist on the app's price grid (preview); 175 territories, 658 USD grid points; no blockers | `iap_reconcile` → `build/fastlane/iap_reconcile_report.json` |
| `iap_submission_validate` | Local part passed (catalog vs `PerfectTap.storekit`, 5 PNG screenshots ≥ 640×960). **Failed as expected:** "App Store Connect is missing" all 9 | lane |
| `validate_release` | 0 blockers. Version 1.2.0 > live 1.1.0; ATT string present; privacy manifest OK; privacy/terms/support URLs → 200; no secrets in repo | lane |
| URLs | Privacy `https://oyaholding.github.io/PerfectTap/` → 200; Support (1.1.0, en-US) → 200 | `asc_check` |
| Metadata locales | **en-US only** (pulled for 1.1.0 by `metadata_pull`). The app binary has no `.lproj` / string catalog, so no Hebrew store locale was added | `metadata_pull` |
| Export compliance | `ITSAppUsesNonExemptEncryption = false` in `project.yml` / `Info.plist` → answered per build automatically | repo |
| Agreements, App Privacy, age rating | **Not visible** to the allowed lanes. The ASC API has no agreements or App Privacy endpoint; age rating is readable (`ageRatingDeclarations`) but no allowed lane reads it. Last recorded: 4+, UGC = Yes (`docs/AGE_RATING_UGC_AUDIT.he.md`, 14.11.2026); Paid Apps Agreement not signed (ledger) | — |

Lane logs: `/private/tmp/claude-501/-Users-ohavasus--claude-spares-spare-b6vPDj/b55295fd-083e-40f5-9980-bfd5ba768983/scratchpad/e-*.txt` (not committed).

## 2. Apple rules (Verified against current pages, 2026-11-29)

**(a) First IAP of each type ships with a version.** [Submit an In-App Purchase](https://developer.apple.com/help/app-store-connect/manage-submissions-to-app-review/submit-an-in-app-purchase): "The first consumable, non-consumable, auto-renewable subscription, and non-renewing subscription In-App Purchase of each type must be submitted with a new app version." The same page says: "The app version, subscription group, and every subscription or In-App Purchase you want reviewed together must all be added to the same draft submission before you click Submit for Review." It allows "up to 200 items per submission".

**(b) IAP state, screenshot and attaching to the version. The brief's premise is outdated.**
- Current ASC Help has **no "Ready to Submit" status**. [In-App Purchase statuses](https://developer.apple.com/help/app-store-connect/reference/in-app-purchases-and-subscriptions/in-app-purchase-statuses) defines *Prepare for Submission*: "Use Add for Review to add it to a submission. If your In-App Purchase is missing required metadata, complete it before adding for review." It then defines *Ready for Review*: "added to a submission, but you haven't sent the submission to App Review yet."
- The documented flow is per IAP: Monetization → In-App Purchases → **Add for Review**. Then "If your In-App Purchase … requires a new app version, select a platform and the app version to include in your submission." The page does not describe selecting IAPs from the version page.
- **Review screenshot:** [In-App Purchase information](https://developer.apple.com/help/app-store-connect/reference/in-app-purchases-and-subscriptions/in-app-purchase-information) says it is "used for review only and isn't displayed on the App Store". It must meet one of the app's screenshot specifications, and "Once you've uploaded a screenshot, you can update it but not remove it." The page does not literally call it mandatory. *Assumption:* ASC treats it as required metadata, as `iap_submission_validate` assumes.
- **Limits** (same page): Display Name 2–30 characters. **Description ≤ 45 characters.** Review notes ≤ 4000 characters.
- [Configure In-App Purchases for review in the sandbox](https://developer.apple.com/help/app-review/before-submitting-for-review/configure-in-app-purchases):
  - "App Review evaluates your In-App Purchases in the same sandbox environment you use for testing."
  - "Paid In-App Purchases won't function in review until this agreement is active." (This refers to the Paid Apps Agreement.)
  - "In-App Purchases do not need prior approval from App Review to function in review."

**(c) Guidelines** ([App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/)):
- **2.1(a):** "include demo account info (and turn on your back-end service!) if your app includes a login". Also: "placeholder text, empty websites, and other temporary content should be scrubbed before submission."
- **2.1(b):** "If you offer in-app purchases in your app, make sure they are complete, up-to-date, visible to the reviewer and functional. If any configured in-app purchase items cannot be found or reviewed in your app, explain the reason in your review notes."
- **2.3.1(a):** "All new features, functionality, and product changes must be described with specificity in the Notes for Review section … (generic descriptions will be rejected)". It also bars "promoting content or services that it does not actually offer".
- **2.5.19:** "Don't include any hidden, dormant, or undocumented features in your app; your app's functionality should be clear to end users and App Review."
- **3.1.1:** "If you want to unlock features or functionality within your app, (by way of example: subscriptions, in-game currencies, …) you must use in-app purchase." Also: "Any credits or in-game currencies purchased via in-app purchase may not expire, and you should make sure you have a restore mechanism for any restorable in-app purchases."

**(d) Availability / Remove from sale.** [Set availability for In-App Purchases](https://developer.apple.com/help/app-store-connect/manage-in-app-purchases/set-availability-for-in-app-purchases):
- "To submit your In-App Purchase for review without releasing it on the App Store, select 'Remove from sale.'"
- Availability edits "go into effect immediately".
- [Statuses](https://developer.apple.com/help/app-store-connect/reference/in-app-purchases-and-subscriptions/in-app-purchase-statuses), *Developer Removed from Sale*: "Customers who already purchased it retain access."
- Not documented: whether a removed-from-sale IAP is purchasable in the review sandbox.

**(e) Release options.**
- [Select an App Store version release option](https://developer.apple.com/help/app-store-connect/manage-your-apps-availability/select-an-app-store-version-release-option) lists three options: "Manually release this version", "Automatically release this version", and automatic "no earlier than" a date.
- It gives no hard deadline: "Apple will send you an email reminder if an app remains in Pending Developer Release status for more than 30 days."
- The page says nothing about when IAPs approved with a manually released version go on sale.
- [Release a version update in phases](https://developer.apple.com/help/app-store-connect/update-your-app/release-a-version-update-in-phases): 1%, 2%, 5%, 10%, 20%, 50%, 100% over 7 days, to users with automatic updates.
  - Updates "can be manually downloaded from the App Store by anyone at any time".
  - "you may pause the release for up to 30 days".

**(f) ASSN V2 URLs.**
- [Enter server URLs for App Store Server Notifications](https://developer.apple.com/help/app-store-connect/configure-in-app-purchase-settings/enter-server-urls-for-app-store-server-notifications):
  - Path: App Information → App Store Server Notifications, with separate "Production Server URL" and "Sandbox Server URL" fields.
  - "Choose either Version 1 (deprecated) or Version 2".
  - "If you do not provide a Sandbox URL … the App Store will automatically send notifications for both environments to the Production URL provided. If you only provide a Sandbox URL, no notifications will be sent in production."
- [Enabling App Store Server Notifications](https://developer.apple.com/documentation/appstoreservernotifications/enabling-app-store-server-notifications):
  - "your server must support the Transport Layer Security (TLS) 1.2 protocol or later"
  - "You may use the same URL for both the production and the sandbox environments."
  - It allows port 443 or ≥ 1024, and recommends allow-listing 17.0.0.0/8.

**(g) App Privacy — Purchases.** [App Privacy Details](https://developer.apple.com/app-store/app-privacy-details/):
- Purchase History is defined as "An account's or individual's purchases or purchase tendencies".
- App Functionality includes "authenticate the user, enable features, prevent fraud".
- "You are not responsible for disclosing data collected by Apple." However, our own server stores transaction ids, product ids and timestamps linked to the account, so **Purchases → Purchase History, Linked, not Tracking, purpose App Functionality** must be added. This matches `docs/APP_PRIVACY_DECLARATION.he.md`.
- Optional disclosure requires meeting *all* listed criteria, which this data does not.

**Also verified:**
- [Sign and update agreements](https://developer.apple.com/help/app-store-connect/manage-agreements/sign-and-update-agreements): "To sell your apps on the App Store or offer In-App Purchases, the Account Holder must sign the Paid Apps Agreement." The path is Business → Agreements → Paid Apps → View and Agree to Terms.
- [View agreements status](https://developer.apple.com/help/app-store-connect/manage-agreements/view-agreements-status) lists the statuses New, Pending User Info, Processing, and Active.
- [Testing In-App Purchases with sandbox](https://developer.apple.com/documentation/storekit/testing-in-app-purchases-with-sandbox): "Apps that you download from TestFlight always run in the sandbox environment."
- [Create a Sandbox Apple Account](https://developer.apple.com/help/app-store-connect/test-in-app-purchases/create-a-sandbox-apple-account): Users and Access → Sandbox → (+). The email "must not already be registered as an Apple Account".

**Sign in with Apple correction (Verified):**
- The app uses the native ID-token flow only (`SupabaseService.swift`: `linkIdentityWithIdToken` with `OpenIDConnectCredentials(provider: .apple, …)`; no web OAuth).
- [Supabase: Login with Apple](https://supabase.com/docs/guides/auth/social-login/auth-apple): "If you're building a native app only, you do not need to configure the OAuth settings."
- Required setup: add `com.perfecttap.app` to **Client IDs** in the Supabase Apple provider, and enable the Sign in with Apple capability on the App ID.
- The Services ID and `.p8` secret are needed only for a future web flow, and that secret expires every 6 months.
- The existing owner docs (`OWNER_CHECKLIST_1.2.0.he.md`, `RELEASE_1.2.0_RUNBOOK.he.md` §5) still ask for a Services ID and key. That step is optional.

## 3. Recommended submission configuration

| Setting | Recommendation | Why |
|---|---|---|
| Version | 1.2.0, build **6** or higher from the RC tag (`Release-IAP` configuration) | 6 is unused (§1) |
| Server mode during review | `economy_runtime.mode = authoritative` (G-ECON done) | 2.1(b): coins must be buyable **and spendable** |
| Server sales switches | `sales_enabled[Sandbox] = true`, `sales_enabled[Production] = false` until the owner presses Release | Review is sandbox-only (§2b). Production stays closed |
| Cosmetic purchases | Enabled (Studio items in `private.economy_shop_items`, server-priced) | No "Preview only — coming soon" may be visible to the reviewer (2.1(a) placeholder, 2.5.19) |
| IAPs | All 9 created with: en-US name and description (≤ 30 / ≤ 45), price, availability = all territories, review screenshot, shared review note. Each IAP then gets **Add for Review** into the **same draft submission as 1.2.0** | §2a/b |
| IAP availability | **Keep all territories** (do not use "Remove from sale"). Production selling stays gated by the server switch and by manual release | Sandbox behaviour for removed-from-sale IAPs is undocumented. Re-enabling at release adds a step that is easy to miss. The live 1.1.0 build (`cdcf55c`, "build 1.1.0 (4)") contains `PurchaseManager`, but `ShopView` hard-codes `private let iapEnabled = false`, so there is no purchase UI before 1.2.0 (Verified in git). *Assumption:* the IAPs are not set up for App Store promotion, so there is no store-side entry point either |
| Release option | **Manually release this version** | Lets the owner open `sales_enabled[Production]`, verify ASSN production, then release. No hard deadline; a reminder comes after 30 days |
| Phased release | **On** (7-day). Pause if the economy or ASSN misbehaves | First server-authoritative economy; it limits auto-update exposure. Manual updates and new downloads are not throttled |
| ASSN V2 | Production and Sandbox URL both → `https://pgvtaotdyspwnpqtxpju.supabase.co/functions/v1/app-store-notifications` (same URL allowed); Version 2; send a test notification | Environment is classified from the signed payload (ledger decision 6) |
| App Review notes | `fastlane/metadata/review_information/notes.txt` (version) and `fastlane/iap/review-notes.en-US.txt` (each IAP, 2,541 chars) | 2.3.1(a): new features described specifically |
| Demo account | None. SIWA is one tap with the reviewer's own Apple Account; the game itself needs no login | 2.1(a) applies to login-gated apps |

## 4. Catalog and screenshot gaps (fixed / open)

| # | Gap | Status |
|---|---|---|
| G1 | All 9 descriptions were 52–143 characters; **Apple's limit is 45**. ASC would reject them at creation | **Fixed** in `catalog.json` (34–39 chars) |
| G2 | Remove Ads description and review note said "interstitial **and banner** ads"; the app has no banner ads (only interstitial and rewarded in `AdManager`) → 2.3.1 accuracy | **Fixed** |
| G3 | `screenshots/en-US/coin-packs.png` is stale: it shows **Pro Pack $4.99** (catalog/StoreKit = $3.99) and **"Remove Ads Forever"** (app = "Remove Forced Ads") | **Open**: re-capture from the RC build (`IAPReviewScreenshotTests`) after Agent C's UI is final |
| G4 | Remove Ads reuses `coin-packs.png` (the row is visible there). Acceptable, but a dedicated `removeads.png` would be clearer | Open, optional |
| G5 | Only en-US localization for the IAPs; the app is English-only | Acceptable |
| G6 | Skin screenshots (Premium tab, $1.99) match catalog and app | OK |
| G7 | No screenshot shows the Studio tab (Studio items are coin-priced, not IAPs, so none is required) | OK |
| G8 | Store screenshots (marketing) are not in fastlane (`skip_screenshots`); the 1.1.0 set predates Cosmetic Studio | Owner/Lead: update them so the store page does not under-represent 1.2.0 (optional) |

## 5. Pre-submission checklist

- [ ] Paid Apps Agreement **Active**; banking and tax complete (Business). Without this, review purchases fail.
- [ ] G-ECON done: `authoritative`; Sandbox sales open; Production closed; Studio items purchasable server-side.
- [ ] Production migrations and Edge Functions deployed (G7/G8). `verify-purchase` accepts `Sandbox` (`APPLE_ENABLED_ENVIRONMENTS=Production,Sandbox`).
- [ ] Supabase Apple provider enabled with Client ID `com.perfecttap.app`. Manual identity linking enabled. Tested on device with a Sandbox account.
- [ ] ASSN V2 Production and Sandbox URLs set; test notification received and logged.
- [ ] 9 IAPs created (`iap_reconcile confirm_create:true` after owner approval, G4). `iap_check` shows 9 present. Fresh `coin-packs.png` uploaded (G3). `iap_submission_validate` passes.
- [ ] 1.2.0 version created in ASC. Build from the RC tag uploaded and processed. Export compliance auto-answered (`ITSAppUsesNonExemptEncryption=false`).
- [ ] Metadata pushed (`metadata_push`, owner-approved): What's New, description, promo text, review notes. Contact fields stay as in ASC.
- [ ] App Privacy: Purchases → Purchase History added and **published**. Age rating questionnaire reviewed (4+, UGC Yes, Advertising Yes; no change expected).
- [ ] Device run on the RC build via TestFlight with a Sandbox account:
  - buy 500 coins after SIWA, then buy a Studio item, then a bundle;
  - buy Remove Ads and a skin as a guest;
  - delete, reinstall, Restore;
  - open Preview Studio and confirm it never charges;
  - check that no "coming soon"/"Preview only" text appears.
- [ ] Each IAP → Add for Review into the 1.2.0 draft submission. The submission modal lists 1 version + 9 IAPs.
- [ ] Release option = Manual; Phased release = On. Then submit (owner).
- [ ] At release: open `sales_enabled[Production]`, verify one production purchase path end-to-end (owner device), press Release.

## 6. Requests to other agents

- **Lead (Fastfile; not edited here):**
  - Add a read-only lane (or extend `asc_check`) for `GET /v1/apps/{id}/appInfos?include=ageRatingDeclaration`, so the age rating is visible.
  - Add a local check in `pt_validate_local_iap_catalog!` that `displayName` is 2–30 and `description` ≤ 45 characters, so G1 cannot regress.
  - Optional: add `asc_check` output of `usesNonExemptEncryption` per build.
- **Lead (owner docs):** correct the SIWA step in `OWNER_CHECKLIST_1.2.0.he.md` / runbook §5. Services ID and key are optional for the native-only flow (§2).
- **Agent C:** when Studio sales are server-enabled, the reviewer must not see "Preview only — coming soon" / "Studio items are coming soon" (`CosmeticStudioComponents.swift:198`, `CosmeticStudioShopSection.swift:237`).
- **Agent C/F:** re-capture `fastlane/iap/screenshots/en-US/*.png` from the final UI. I own the files and will commit them if handed the PNGs.
- **Agent F:** verify the navigation paths in both review-note files against the RC build (SHOP > BUY COINS, Premium tab, Studio tab, Open Preview Studio, Settings > Restore Purchases, PRACTICE).
