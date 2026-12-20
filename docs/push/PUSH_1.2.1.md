# PerfectTap 1.2.1: APNs push (D2), LOCAL implementation

Status (2026-12-18: merged into the local branch `g/integration`, last closures on `g/push-final`; nothing pushed or deployed): **owner decision: push ships ON in 1.2.1. Flag ON in Release / Release-IAP, entitlements, background mode, guards and the pg_net wake-up are prepared; nothing is deployed.** Nothing in this branch reaches Production, Apple Developer, or a real APNs key. Enabling = owner steps of gate **O7** (see §6) + a reviewed merge of `g/integration`; owner runbook: `docs/push/OWNER_PUSH_ENABLE_1.2.1.he.md`.

Previous status (2026-12-09, D2): implemented locally, not deployed, flag OFF.

Governing documents:
- `wave3-1.2.1/D0_RECHECK.md`, requirements R1–R23 (verdict `D2 LOCAL GO`).
- D0 report §9–§10 (`docs/push/APNS_FEASIBILITY_1.2.1.md` at 35789ba).
- Plan addendum §1.1 and §1.2; V3 §8, §10, §11.2–11.8, §16.8.

**Recorded decision:** D0 report §10 (the pending / proof-of-possession model) **replaces addendum §1.2 steps 1–5**. Under §10 there is no `contested` state, no suspension of an existing owner, and no promotion on expiry.

**Delivery guarantee.** This system **never** claims exactly-once delivery. It is at-least-once *towards APNs*, with at most 3 attempts per delivery. APNs itself is best-effort. Collapse-ids reduce visible duplicates but do not remove them.

## 1. What was built

| Part | Path |
|---|---|
| Migration (tables, RPCs, triggers, dispatcher SQL) | `supabase/migrations/20261212100000_push_notifications.sql` |
| Migration (O7 steps 9–10: pg_net wake-up from Vault, pg_cron schedules) | `supabase/migrations/20261213100000_push_wake_pg_net.sql` |
| pgTAP | `supabase/tests/database/push_notifications.test.sql` (157), `push_hardening.test.sql` (33), `push_wake.test.sql` (45), `push_acceptance.test.sql` (20) |
| Edge function, **not deployed** | `supabase/functions/push-dispatch/` (`index.ts`, `dispatcher.ts`, `apns.ts`, `apns_jwt.ts`, `store.ts`, `token_cache.ts`) |
| Deno tests | `apns.test.ts`, `apns_jwt.test.ts`, `dispatcher.test.ts`, `integration.test.ts` (runs only when env-gated) |
| iOS | `ios/PerfectTap/Services/Push/` (`PushModels`, `PushCredentialStore`, `PushBackend`, `PushRegistrar`, `NotificationRouter`), `Views/Settings/PushSettingsSection.swift` |
| iOS hooks | `PerfectTapApp.swift` (AppDelegate callbacks, delegate install, coordinator wiring), `AuthViewModel` (sign-out / delete), `SocialInbox` (push opens, notification cleanup) |
| iOS tests | `PushRegistrarTests`, `NotificationRoutingTests` (includes `SocialInboxPushOpenTests`) |
| Flag | `PT_PUSH_ENABLED: "YES"` in Release and Release-IAP; `"NO"` in Debug, Debug-StoreKit, Release-IAP-Staging (`project.yml`). DEBUG builds only: launch argument `-PTPushEnabled` turns it on for local / Stage 2 device QA. `assert-built-flags.sh` requires the build to agree with the flag (YES: remote-notification + `aps-environment = development` in the entitlements file of the configuration under test, and `production` if the app is signed; NO: neither). `fastlane build` checks the signed IPA (flag YES, background mode, `aps-environment = production`) |
| Entitlements | One `PerfectTap.entitlements` for every configuration with `aps-environment = development` (standard automatic signing: builds and archives are development-signed; the App Store export rewrites it to `production` from the distribution profile, asserted by `fastlane build`). `UIBackgroundModes: [remote-notification]` in `project.yml` info |

### Flow

1. **Registration.** In Settings the user turns push on, which shows the iOS permission prompt (the only place it is shown). The token goes to `register_push_device(token, env, installation_id?, secret?)`.
   - The first call creates a server installation and returns the secret **once**. The secret is stored in the Keychain with `AfterFirstUnlockThisDeviceOnly`.
   - A new (installation, token) pair is **pending**, and the server queues a silent challenge.
2. **Proof.** The challenge push carries only `challenge_id` + `nonce`. The app calls `confirm_push_challenge` with the installation credentials and the token. The reporter's own pending binding becomes **active**.
3. **Sending.** Triggers on `duel_invitations` and `friend_requests` write `push_outbox` and fan out deliveries **to active, eligible bindings only**. `push-dispatch` is woken by `private.push_wake()` (pg_net POST, once per transaction, only when the Vault entries exist; otherwise `pg_notify`) and by the per-minute pg_cron tick when work is due (§6 steps 9–10):
   - claims deliveries;
   - revalidates in SQL at send time;
   - sends with a 10 s timeout;
   - completes through one fenced SQL function that classifies the APNs answer and revokes only by `binding_id`.
4. **Opening.** The payload names only a row: `{route, source_id, kind, recipient_hint=binding_id}`.
   - `NotificationRouter` shows nothing unless `recipient_hint` is this device's binding **for the current account**.
   - Otherwise `SocialInbox` re-fetches the row through RLS. It shows the same card, with the same dedupe key, as the Realtime path.
   - In the foreground, a push never shows a system banner (`willPresent` → `[]`). The event goes to the PresentationCenter, which queues it while a round is protected.
5. **Sign-out.** All three steps are best-effort:
   - `unregister_push_device(binding_id)` with a 5 s timeout, otherwise kept as `pendingUnregister`;
   - local `unregisterForRemoteNotifications()`;
   - `removeDeliveredNotifications`.

   The installation credentials stay: they belong to the device, and R7 depends on them.

## 2. R1–R23 mapping

| R | Requirement (short) | Implementation | Evidence |
|---|---|---|---|
| R1 | installations + bindings, states, 3 partial unique indexes | `private.push_installations`, `private.push_bindings` (`state` pending/active/revoked, `revoke_reason`); indexes active-token, active-installation, pending-installation | pgTAP "R1/R2/R10 registration", catalog checks |
| R2 | 256-bit secret, once, sha256 only; id without secret = first registration | `register_push_device` returns `installation_secret` only when `v_new`; `push_verify_installation` uses constant-time compare; no secret in errors, logs or results | pgTAP R2 cases; iOS `testFirstRegistrationStoresInstallationAndPendingBinding`; Keychain test |
| R3 | new pair starts pending; alerts only to active; pending never alters active | case (3) of `register_push_device`; `push_enqueue` fans out to `state='active'` + eligible; revalidation rechecks | pgTAP "D2-03 attacker claim", "outbox triggers and fan-out" |
| R4 | 128-bit nonce, hashed, 10 min, single use, background/priority 5, payload only id+nonce; plaintext never readable by clients, cleared | `push_issue_challenge`; `nonce_plain` held in a private table (service-role dispatcher only), cleared on consume, expiry (at every dispatcher run via `finalize_push_deliveries`, at revalidation, at issue and in the sweep), 5 failures, `sent`, `failed_final`, `skipped` and the finalizer; a BEFORE trigger (`push_challenge_scrub_nonce`) and the CHECK `push_challenges_terminal_no_plain` make plaintext on a consumed or invalidated challenge impossible (F-D2-6); `buildChallengeRequest` | pgTAP challenge deliveries; `push_hardening` F-D2-6 block; Deno `R4: challenge is background…` |
| R5 | confirm in one transaction: hash, expiry, single use, token, secret, uid; activates only own pending; supersedes others | `private.confirm_push_challenge` (`FOR UPDATE`, `superseded_pop`, `rejected_pop`, current-holder refresh) | pgTAP D2-03, R5 cases; iOS `testSilentChallengeConfirmsWithInstallationAndActivates` |
| R6 | wrong-nonce cap, per-installation/user confirm limits, hash-prefix logs | 5 failures invalidate; 30/h per user, per (caller, claimed installation id) before verification, and per **verified** installation after it (an installation id alone cannot lock the device out, F-D2-4); `push_log` stores `sha256(token)` prefix | pgTAP "Wrong-nonce attempts (R6)"; `push_hardening` F-D2-4 block |
| R7 | switch without challenge only with this installation's unsuperseded proof of this exact token | case (2) of `register_push_device` (`push_token_proofs.installation_id = v_inst`, no other active holder) | pgTAP "R7 account switch" (incl. superseded proof and rotation) |
| R8 | no promotion on expiry; eligible = active and seen ≤ 30 d; sweeper hygiene only | `push_binding_eligible`; `sweep_push` (pending 7 d, dormant 90 d) never activates anything | pgTAP "R8 / D2-06" |
| R9 | one in-flight challenge per token; per (installation, token) and per user; hard 12/token/24 h; pending and new-installation caps | `push_issue_challenge`: one in-flight challenge per **(token, apns_env)**, sent in the challenge's own environment; a challenge whose delivery ended without a send (`failed_final`, `skipped`) is invalidated (`delivery_failed`, trigger `push_on_challenge_delivery_end`) and never reused (F-D2-3); 12/token, 3/(inst, token), 10/user per 24 h; 5 pending per token and per user; 3 new installations per user per hour | pgTAP "R9 challenge budgets"; `push_hardening` F-D2-3 block |
| R10 | 10 registrations/h, 5 active devices, token format | `check_rate(…,'push_register',10,1h)`; `push_enforce_device_cap` (least recently seen evicted); hex 64–200, even length | pgTAP "R10 five active devices" |
| R11 | CTE claim, SKIP LOCKED, attempts<3 on both branches, lease_gen+1 | `private.claim_push_deliveries` | pgTAP R11/R12; Deno integration (two concurrent workers) |
| R12 | single fenced completion; revoke in the same statement by binding_id while active; stale completion 0 rows | `private.complete_push_delivery` (CTE update + revoke) | pgTAP fencing; Deno integration "stale worker" |
| R13 | finalizer; 10 s timeout; no send with < 15 s lease | `finalize_push_deliveries`; `dispatcher.ts` `SEND_TIMEOUT_MS=10000`, `MIN_LEASE_LEFT_MS=15000` | pgTAP "R13"; Deno `R13:` tests |
| R14 | 410 timestamp rule; BadDeviceToken/DeviceTokenNotForTopic revoke own binding; provider errors never revoke, retry + breaker; whitelist in SQL | classification in `complete_push_delivery`; `push_dispatch_state` breaker; dispatcher releases the rest of the batch. Provider-**token** errors (Invalid/Expired/MissingProviderToken, TooManyProviderTokenUpdates) give the attempt back instead of counting it, so a bad cached JWT cannot push deliveries to `failed_final` over breaker cycles; other provider errors still count (bounded) (F-D2-5) | pgTAP "R14"; `push_hardening` F-D2-5 block; Deno `R14:`/`F-D2-5:` tests; integration "provider error" and "F-D2-5" |
| R15 | WebCrypto ES256; central cache (40 min refresh lease, never > 60 min); bearer credential, service role only | `apns_jwt.ts`; `private.apns_provider_token`; `apns_token_acquire` / `apns_token_store` / `apns_token_invalidate` (on Invalid/Expired/MissingProviderToken the dispatcher drops the JWT of the generation it used; no re-sign within 20 min of the last update, the APNs TooManyProviderTokenUpdates floor; F-D2-5); `CentralTokenSource` | pgTAP "R15 provider-token cache" (incl. role privileges); Deno R15 tests + integration |
| R16 | recipient_hint = binding_id; generic text unless binding lock_screen_names; no uid/email/score; residual in settings copy | `revalidate_push_delivery` returns `sender_name` only when the binding opted in; `apns.ts` sanitizes and caps it; iOS settings copy states the residual | Deno `R16:`; iOS `NotificationRoutingTests` |
| R17 | retention of revoked/rejected/pending rows and challenges; hash-prefix logs | `sweep_push` purges after **180 days** | pgTAP "R17 retention / sweep" |
| R18 | explicit revokes; grants only to the intended role; definer + `search_path=''`; nothing else exposed | grants DO block + final guard DO block; private tables with RLS on and no client grants. Pattern (F-D2-9): entry points (client and dispatcher bodies, trigger functions) are `SECURITY DEFINER`; the 17+1 public wrappers are `SECURITY INVOKER` by design (the guard forbids a client-executable public definer); internal helpers are `SECURITY INVOKER` with EXECUTE for no role and run only inside definer bodies; every push function pins `search_path=''` | pgTAP "R18 catalog / privileges" (proacl, relacl); Deno integration "anon cannot call dispatcher RPCs" |
| R19 | deferred unregister no-op unless active and owned by caller | `unregister_push_device(binding_id)`; iOS `PendingPushUnregister` sent only for its own account | pgTAP "addendum 1.1 / R19"; iOS `testOfflineSignOutDefersUnregisterAndFlushesForSameAccountOnly` |
| R20 | second ES256 implementation; runtime keys; tamper test; no node:crypto | `apns_jwt.test.ts`: from-scratch BigInt P-256 verifier (20 keys), OpenSSL DER cross-check, tamper rejection, import scan | `deno test` |
| R21 | transport behind an interface; mock APNs; never contacts Apple in tests; default fetch | `ApnsTransport` / `FetchApnsTransport` (origin allowlist); mock server on 127.0.0.1; fetch guard fails any `push.apple.com` URL; scan for `createHttpClient` | `deno test` |
| R22 | relabel inferred items; unauthenticated-only throughput; Stage 2 additions | §5 below | this document |
| R23 | D2-01..15 for the pending model; extra tests for R6, R7, R15, R18; D2-15 residuals | pgTAP sections (D2-03 victim stays active, D2-04 per-token cap, D2-06 no promotion); residuals in §4 | pgTAP + this document |

## 3. iOS behaviour (flag ON only)

- **Never at launch:** no permission prompt and no registration until the user turns push on in Settings → NOTIFICATIONS. At launch the app re-registers only if the user opted in and iOS still allows notifications, which keeps the binding inside its 30-day window.
- **Categories:** friend requests, duel invitations, invitation accepted, rematch. They are stored per account on the server. Everything is **off** until the player turns the main switch on; a missing row means off. The first opt-in of an account turns the four on together (`init_push_preferences`, migration `20261220100000`, owner decision 2026-12-20). It never changes an existing row, so the main switch, a relaunch or another device cannot reset a choice. There is no marketing category; one would need its own explicit consent and must not join this set.
- **Show names on Lock Screen:** per device (per binding), default **off**. The app remembers the choice per account and applies it to the new binding after the main switch is turned off and on; sign-out and account deletion forget it.
- **Account change without a sign-out** (a guest signs in to an existing account): push turns off and the new account decides for itself. Linking keeps the same account id and changes nothing. The Settings copy states that other players choose their usernames, and that names may keep appearing after an offline sign-out until the app is next opened online with that account signed in (at most 30 days; the deferred unregister runs at launch and on sign-in whatever the push opt-in state, F-D2-1).
- **Silent challenge:** handled in `application(_:didReceiveRemoteNotification:fetchCompletionHandler:)`. Strict parsing: a payload that contains `kind` or `route`, or a malformed id or nonce, is ignored. The nonce is never logged.
- **Opening rules (V3 §11.5):**
  - no session, another account, or a foreign `recipient_hint` → nothing is shown and the notification is removed;
  - expired or no longer pending → an info toast;
  - a cold-launch tap is replayed once the inbox exists, and the account checks run at replay time.
- **Cleanup:** when an invite or request disappears from the live lists, or an outgoing invite leaves `accepted`, the inbox removes the matching delivered notifications by identifier `<kind>:<source_id>`.
- **Entitlements (g/push-on):** one entitlements file, `aps-environment = development` (production after App Store export), and `UIBackgroundModes: [remote-notification]`. Signed builds need the Push Notifications capability on `com.perfecttap.app` first (owner, runbook §2.1). Debug keeps the flag NO: unit / UI tests stay prompt-free and a development build never registers with the production backend unless `-PTPushEnabled` is passed.

## 4. Residual risks (documented, accepted for local)

1. **No exactly-once delivery.** Delivery is at-least-once to APNs with at most 3 attempts. A worker crash after APNs accepted a request but before completion can cause one duplicate; the collapse-id hides it on the device in most cases. APNs gives no delivery receipt and no ordering guarantee. iOS may throttle, group or hide notifications (Focus, Scheduled Summary).
2. **Silent push reliability.** iOS throttles background pushes and drops them after a force-quit, in Low Power Mode, or on a budget. A device can stay **pending** (receiving nothing) until a later launch re-issues the challenge, which happens at most within the R9 budgets. Activation latency is unknown until measured (O7 Stage 2: pending → active conversion rate).
3. **Keychain-loss recovery delay (R9).** A device that lost its installation secret registers as a new installation. If the token's per-token challenge cap (12/24 h) is already used up, for example by an attacker spamming claims, recovery can be delayed **up to 24 hours**. During that time the legitimate active binding (if any) keeps receiving.
4. **Offline sign-out window (addendum §1.1).** If sign-out happens offline, the server binding stays active until one of these happens:
   - the app is opened online with that account signed in (launch or sign-in), and the deferred unregister runs. This does not depend on push being turned on again (F-D2-1);
   - 30 days pass without a refresh (eligibility lapses);
   - this installation registers for another account (reassignment, R7).

   Meanwhile alerts can still reach the device. They are generic unless names were on, and opening them shows nothing for another account. A notification already accepted by APNs or already on the device cannot be recalled.
5. **Attacker-chosen usernames on the Lock Screen (R16).** These appear only when the recipient turned names on for that device. Names are sanitized (bidi and control characters removed) and capped at 24 characters. The residual is stated in the Settings copy.
6. **Wake budgets.** The per-token cap is 12 challenge pushes per 24 h, with 3 per (installation, token) and 10 per user. These limit abuse but also legitimate retries; an attacker who knows a victim's token (they cannot normally get one) could use up the victim's daily challenge budget.
7. **`apns_env` is a routing hint.** A false claim only hurts the claimant: its challenge is addressed to its own environment, fails, and dies (F-D2-3); the claim stays pending and lapses. It no longer blocks a claim in the right environment. There is no retry in the other environment. Both environments still share the per-token budget (residual 6).
10. **Provider-token cache invalidation is done by the dispatcher.** SQL gives the attempt back on a provider-token error; the dispatcher then calls `apns_token_invalidate` with the generation it used. If the worker dies between the two calls, the next run sends once more with the same JWT, gets the same error (attempt again not counted) and invalidates then. After an invalidation nothing is sent for up to 20 minutes (APNs token-update floor).
8. **Push-open after an in-app "Later".** The PresentationCenter does not show a key twice in one session epoch. Tapping a notification for a card already dismissed with "Later" shows nothing new. The row stays in the Friends lists.
9. **`log_statement`.** RPC parameters (installation secret, nonce) would appear in Postgres statement logs if `log_statement=all` were enabled. O7 must keep the hosted default (`none`/`ddl`).

11. **pg_net tables are readable by PUBLIC at SQL level.** A queued wake holds the dispatch secret in `net.http_request_queue` until the worker sends it. pg_net grants its tables to PUBLIC and, in the local Supabase image, `supabase_admin` owns them, so the migration role cannot revoke that (tested: `anon` and `authenticated` really can `select` there; a REVOKE by `postgres` is a no-op). The migration revokes only where its role owns the tables. The boundary is reachability: both roles are NOLOGIN, nothing client-callable in an exposed schema refers to `net` or `vault` (pgTAP `push_wake`), and the API answers 406 `PGRST106` for schema `net` (upgrade test; owner check in runbook §3.5). Impact if leaked: the secret can only trigger a dispatch or sweep run. Not putting the secret in the queue at all would need a signed, expiring header; that protocol change was not made.

## 5. R22: D0 relabels and measurement gaps

- **Inferred, not observed (relabelled):**
  - RPT:112: the absence of `apns-unique-id` on rejected responses is *expected* behaviour, not verified against an accepted request.
  - RPT:224 / :226: connection reuse is **inferred from timing only**, and the "one RTT apart" serialization is observed, with `SETTINGS_MAX_CONCURRENT_STREAMS=1` as an **unverified inference**.
  - RPT:253: the TooManyProviderTokenUpdates constraint comes from Apple guidance and was not reproduced.
- **Throughput was measured unauthenticated only** (403 `MissingProviderToken` responses). Authenticated serialization and throughput are unknown.
- **Added to O7 Stage 2:**
  - an authenticated serialization and throughput measurement (N sequential and N parallel sends with a real provider token);
  - the **pending → active conversion rate** (share of registrations whose silent challenge is confirmed within 10 min / 24 h), with an owner threshold before release.

## 6. O7 checklist (owner-gated)

Each step is a separate owner decision. Steps marked **[prepared]** are implemented in `g/integration` (local, needs a reviewed merge); everything else is an owner action, with exact commands in `docs/push/OWNER_PUSH_ENABLE_1.2.1.he.md`. Nothing was deployed and no Apple or Supabase cloud action was taken by an agent.

**Stage 1 (no Apple key)**
1. Deploy a temporary probe function (D0 `probe.ts`, sandbox host only), record hosted h2 + WebCrypto + `hasCreateHttpClient`, then delete it.

**Apple Developer**

2. Enable the Push Notifications capability for `com.perfecttap.app`.
3. Create an APNs auth key (`.p8`). Record the Key ID and Team ID. The key never enters the repository.
4. **[prepared]** `aps-environment = development` in the single `PerfectTap.entitlements` (all configurations). The App Store export (`fastlane build`, `export_method: app-store`, automatic signing) re-signs with the distribution profile, which sets `production`; `fastlane build` fails unless the exported IPA embeds `production`. First real confirmation: the first signed `fastlane build` after the capability is enabled.
5. **[prepared]** `UIBackgroundModes: [remote-notification]` in `project.yml` info properties (needed for the silent challenge).

**Supabase (Production, after review)**

6. Apply migrations `20261212100000_push_notifications.sql`, `20261213100000_push_wake_pg_net.sql` and `20261220100000_push_first_enable.sql` (`supabase db push --linked`, dry run first).
7. Set function secrets: `APNS_KEY_P8` (the .p8 contents, armor optional), `APNS_KEY_ID`, `APNS_TEAM_ID`, `APNS_TOPIC=com.perfecttap.app`, `PUSH_DISPATCH_SECRET` (≥ 32 random characters).
8. Deploy `push-dispatch`.
9. **[prepared]** `20261213100000_push_wake_pg_net.sql` enables `pg_net` and wires `private.push_wake()` to `net.http_post` (function URL, `x-push-dispatch-secret`, optional gateway bearer), reading everything from Supabase Vault by name (`perfecttap_push_dispatch_url`, `perfecttap_push_dispatch_secret`, `perfecttap_push_dispatch_bearer`). Without the URL + secret it stays on `pg_notify`. **Owner:** create the Vault entries (the actual switch) and verify through `net._http_response` (runbook §3.6–3.7), after the REST exposure check (§3.5). Kill switch: delete the URL entry.
10. **[prepared]** pg_cron jobs `perfecttap-push-dispatch` (every minute, calls the function only when a delivery is due, a lease expired or an expired nonce is still held) and `perfecttap-push-sweep` (daily 04:41 UTC, plain SQL `private.push_daily_sweep()`: `sweep_push()` plus this feature's own pg_cron run history older than 7 days), registered idempotently by `private.push_schedule_cron()`.
    The sweep is deliberately **not** tied to Vault: it is local cleanup with no network call, works on empty tables before the first registration, and must keep clearing expired plaintext nonces (R4) and applying the 180-day retention (R17) after the kill switch is used. The minute tick is inert without Vault.
11. Confirm `log_statement` is not `all` (residual 9).

**Stage 2 (real device, sandbox)**

12. One real sandbox push to the owner's development-build token: `200` + `apns-id` + receipt on the device.
13. Run the measurements in §5 (authenticated throughput, pending → active conversion rate) and agree an owner threshold.

**App release**

14. **[prepared]** `PT_PUSH_ENABLED: "YES"` in Release and Release-IAP; `assert-built-flags.sh` enforces consistency (self-test `scripts/qa/test-assert-built-flags.sh`, now also run in CI job `ios-release-build`); `fastlane build` checks the signed IPA.
15. App Store privacy answers: add the App Functionality purpose to Device ID (Linked); the device token is stored with the account (`docs/APP_PRIVACY_DECLARATION.he.md`).

## 7. How to run locally

- Deno (light):

  ```sh
  cd supabase/functions/push-dispatch
  deno check *.ts && deno lint . && deno test --allow-net=127.0.0.1 --allow-run=openssl,psql --allow-read --allow-write --allow-env
  ```

- pgTAP (incl. `push_wake.test.sql`) and the Deno integration test against the isolated stack: `wave3-1.2.1/g-push-stack/run.sh` (earlier: `d2-stack/run.sh`) (project `perfecttap-121`, ports 558xx), always through `heavy.sh`. The integration test runs only when `PUSH_IT_API`, `PUSH_IT_SERVICE_KEY` and `PUSH_IT_DB` are set (`d2-stack/it.sh` reads them from `supabase status`; they are never echoed).
- iOS: `PushRegistrarTests`, `NotificationRoutingTests` in PerfectTapTests (offline fakes; no prompts, no network).

## 8. Local verification results (2026-12-09)

| Run | Result | Log (outside the repo, `wave3-1.2.1/d2-stack/logs/`) |
|---|---|---|
| Full pgTAP, isolated stack `perfecttap-121` | Files=17, Tests=1118, **PASS** (`push_notifications` 156/156) | `db_run4.log` |
| Deno integration against that stack | **6 passed / 0 failed** (two concurrent workers: 40/40 sent once each; stale fence; provider breaker; R15 cache; R18 anon denied) | `db_run4.log` |
| `deno check` / `deno lint` / `deno test` | 10 files checked; lint clean; **29 passed / 0 failed / 6 ignored** (the env-gated integration tests); OpenSSL 4.1.0 cross-check ran | `deno_final.log` |
| PerfectTapTests (Debug, iPhone 17 Pro) | **592 executed / 2 skipped / 0 failed** (549 baseline + 43 new: PushRegistrarTests 23, NotificationRoutingTests 12, SocialInboxPushOpenTests 8); the 2 skips are the existing opt-in render tests | `ios_run1_tests.log` |
| Release, generic iOS Simulator, unsigned | **BUILD SUCCEEDED**; `assert-built-flags.sh` PASS (`PT_PUSH_ENABLED = NO`); no `aps-environment`, no `UIBackgroundModes` in the built app | `ios_run1_release.log`, `ios_run1_flags.log` |

### 8.1 After the independent QA fixes (F_QA_W3 F-D2-1..8, 2026-12-09)

| Run | Result | Log (outside the repo, `wave3-1.2.1/d2fix-stack/logs/`) |
|---|---|---|
| Full pgTAP, isolated stack `perfecttap-121` | Files=18, Tests=1152, **PASS** (`push_notifications` 157, new `push_hardening` 33) | `db_run1.log` |
| F's original probes (efd0627) on the fixed schema | P1 (3 asserts), P2 and P4 FINDING asserts now **fail** = no longer reproduced; P3 (SQL-only) unchanged by design: the dispatcher invalidates the cache (residual 10, integration test) | `f_d2_probes_after_fix.txt` |
| Deno integration against that stack | **7 passed / 0 failed** (adds F-D2-5 cache invalidation + attempt not counted + 20-min floor) | `db_run1.log` |
| `deno lint` / `deno check` / `deno test` | lint clean, 10 files checked; **35 passed / 0 failed / 7 ignored** (env-gated integration) | `deno_unit.log` |
| PerfectTapTests (Debug, iPhone 17 Pro) | **616 executed / 2 skipped / 0 failed** (607 + 9 new PushRegistrarTests, now 32) | `ios_run2_tests.log` |
| Release, generic iOS Simulator, unsigned | **BUILD SUCCEEDED**; extended `assert-built-flags.sh` PASS (no remote-notification background mode, no embedded entitlements, source config clean) | `ios_run1_release.log`, `ios_run1_flags.log` |
| `scripts/qa/test-assert-built-flags.sh` | 13/13 cases | `flags_selftest.log` |

### 8.2 Push ON preparation (branch `g/push-on`, 2026-12-10)

| Run | Result | Log (outside the repo, `wave3-1.2.1/g-push-stack/logs/`) |
|---|---|---|
| Full pgTAP, isolated stack `perfecttap-121` (pg_net 0.20.4, pg_cron 1.6.4, supabase_vault 0.3.1) | Files=19, Tests=1185, **PASS** (new `push_wake` 33/33: absent-Vault no-op, partial/invalid config no-op, configured wake queues one `net.http_request_queue` row with the Vault URL + `x-push-dispatch-secret`, one wake per transaction, optional bearer, friend-request trigger path, due-work-only tick, idempotent cron jobs, privileges); queue empty after rollback | `db_run2.log` |
| Deno integration against that stack | **7 passed / 0 failed** | `db_run2.log` |
| `deno fmt --check` / `check` / `lint` / `test` (push-dispatch) and `scripts/qa/deno-functions.sh` | **35 passed / 0 failed / 7 ignored**; all functions ALL PASS | (console) |
| `scripts/qa/test-assert-built-flags.sh` | **27/27** cases (13 earlier, 1 reworded: YES on a push-off build now fails for the missing background mode; 14 new) | (console) |
| Release and Release-IAP, generic iOS Simulator, unsigned | **BUILD SUCCEEDED** (both); `assert-built-flags.sh` PASS / `--release-iap` PASS: `PT_PUSH_ENABLED = YES`, remote-notification in the built Info.plist, source `PerfectTap.Release.entitlements` = production (superseded by §8.3) | `ios_run1.log` |
| Not run | PerfectTapTests (only comments changed in Swift; Debug flag unchanged), any signed build / archive (needs the owner's capability), `fastlane build` (Ruby syntax check only), upgrade-from-prod-head script | |

### 8.3 Single entitlements file, automatic-signing pattern (rebased on `origin/develop/1.2.1` ef8d202, 2026-12-10)

`PerfectTap.Release.entitlements` removed; one `PerfectTap.entitlements` with `aps-environment = development` for every configuration. Guard: YES needs remote-notification + development in the configuration's entitlements file (unsigned / archive), `production` when signed (exported App Store build; `fastlane build` checks the IPA).

| Run | Result | Log |
|---|---|---|
| `scripts/qa/test-assert-built-flags.sh` | **27/27** (push-on cases reworked: production hard-coded in source now fails, missing / no-push entitlements fail) | (console) |
| Release and Release-IAP, generic iOS Simulator, unsigned | **BUILD SUCCEEDED** (both); `assert-built-flags.sh` PASS / `--release-iap` PASS: `PT_PUSH_ENABLED = YES`, remote-notification built in, source `PerfectTap.entitlements` = development | `wave3-1.2.1/g-push-stack/logs/ios_run2.log` |
| `ruby -c fastlane/Fastfile` | Syntax OK | (console) |
| Not run | pgTAP (no SQL change; develop tree identical to the previously tested base), signed builds | |

### 8.4 Local acceptance (branch `g/push-on` rebased on `271e77e`, 2026-12-17)

Case-by-case mapping, findings and the two-device script: `docs/push/PUSH_LOCAL_ACCEPTANCE_1.2.1.he.md`. Logs: `g-1.2.1/push/logs/` (outside the repo).

| Run | Result | Log |
|---|---|---|
| Full pgTAP, isolated stack `perfecttap-121` (558xx) | Files=20, Tests=1205, **PASS** (new `push_acceptance` 20/20: lock-screen names per binding, new binding after an account switch starts names-off, queued delivery of the previous owner never sent or re-pointed, Sandbox↔Sandbox delivered, Sandbox→Production refused at the source) | `db_run2.log` |
| Deno integration against that stack / Deno unit (`apns`, `apns_jwt`, `dispatcher`) | **7/7** / **35/35** | `db_run2.log`, `deno_unit.log` |
| PerfectTapTests subset (PushRegistrar, NotificationRouting, SocialInboxPushOpen, SocialInbox, PresentationCenter, GameplaySafety), Debug, own simulator `PT-PUSH-17` | **111 executed / 1 skipped (Keychain in test host) / 0 failed**; 6 new tests | `swift_run1.log` |
| `scripts/qa/test-assert-built-flags.sh` | **27/27** | `guard_selftest.log` |
| Fix: Settings toggle reflects iOS permission (re-check on appear / scene active; no automatic unregister). Full PerfectTapTests, Debug, `PT-PUSH-17` | **625 executed / 3 skipped / 0 failed**; push/social suites 113 (PushRegistrar 37 incl. 2 new) / 1 skipped / 0 failed | `swift_fix1.log` |
| Not run | real APNs delivery (needs the owner's capability, `.p8` and secrets, two physical devices), signed builds / IPA, UI tests | |

### 8.5 Last local closures (branch `g/push-final`, 2026-12-18)

Logs: `g-1.2.1/push/logs/` (outside the repo).

| Run | Result | Log |
|---|---|---|
| Full pgTAP, isolated stack `perfecttap-121` (558xx) | Files=20, Tests=1217, **PASS** (`push_wake` 33 → 45). Run 1 failed only on a wrong `plan()` count in `push_wake` | `final_db_run2.log` (`final_db_run1.log`) |
| pg_net ACL block with the tables owned by the migration role (simulated, rolled back) | `anon` / `authenticated`: permission denied on both tables | `final_db_run2.log` §3 |
| Upgrade 1.2.0 → 1.2.1 | 52/52 + 17/17, exposure ok incl. 6 new probes of schema `net` (406 `PGRST106`), 1.2.0 decoder ok | `final_db_run2.log` §4 |
| Deno integration / Deno unit | **7/7** / **35/35** (fmt, lint, check clean) | `final_db_run2.log`, `final_deno_unit.log` |
| PerfectTapTests subset (same six suites as §8.4), Debug, `PT-PUSH-17` | **127 executed / 1 skipped (Keychain in test host) / 0 failed**; PushRegistrar 43 (6 new) | `swift_final1.log` |
| `scripts/qa/test-assert-built-flags.sh` | ALL PASS | `final_guard.log` |
| Not run | full PerfectTapTests, UI tests, Release build, real APNs delivery, signed build | |
