# Presentation framework 1.2.1 (C1): contract

Status: Wave 2 C1, local branch `wave2/c-presentation`. Plan: V3 §8, §10, §12, §14, §16 criteria 5–6; addendum §1.4.
Owner of these files: C. Consumers: D1 (social), E1 (alerts, economy), B3 (avatar art).

## 1. Pieces

| Type | File | Role |
|---|---|---|
| `GameplaySafety` | `ios/PerfectTap/Services/App/GameplaySafety.swift` | `isProtected` / `isBusy` / `isIdle` (one observable state) |
| `AccountSession`, `AccountStamp` | `Services/App/AccountSession.swift` | `currentAccountID` + `sessionEpoch`; switch observers; account-scoped cancels |
| `PresentationCenter` | `Services/Presentation/PresentationCenter.swift` | the only queue for toasts, banners, action cards, modals, celebrations |
| `PresentationRequest` + models | `Services/Presentation/PresentationModels.swift` | what to show |
| `PresentationHost` | `Services/Presentation/PresentationHost.swift` | single overlay at the app root (`PerfectTapApp`) |
| `PresentedEventStore` | `Services/Presentation/PresentedEventStore.swift` | secondary dedupe, UserDefaults per uid, cap 500, TTL 90 d |
| `RewardIntentStore`, `RewardIntent` | `Services/Presentation/RewardIntentStore.swift` | in-memory live intents, 90 s |
| `FeedbackEngine`, `FeedbackEvent` | `Services/Feedback/FeedbackEngine.swift` | UI haptic/sound, silent while protected |
| Views | `Components/Presentation/PresentationComponents.swift` | `PTToastView`, `PTBannerView`, `PTActionCardView` (+`PTExpiryRing`), `PTModalView`, `PTCelebrationView`, `PTInlineError`, `PTInlineErrorCard`, `PTPendingInline`, `PTButtonStyle` |
| Wiring | `Services/Presentation/PresentationBootstrap.swift` | observes existing state, called once from `PerfectTapApp` |

## 2. GameplaySafety

```swift
GameplaySafety.shared.isProtected   // round (countdown/playing/revive) OR full-screen ad OR system sheet
GameplaySafety.shared.isBusy        // tutorial, Home sheet, purchase flow
GameplaySafety.shared.isIdle        // !isProtected && !isBusy
let t = GameplaySafety.shared.beginSystemSheet(.storeKit); …; t.end()
let b = GameplaySafety.shared.beginBusy(.homeSheet); …; b.end()
try await GameplaySafety.shared.whileSystemSheet(.consentForm) { … }
view.gameplayBusy(.homeSheet, isActive: showSheet)
let sub = GameplaySafety.shared.observe { isProtected, isBusy in … }   // sync, after state is stored
```

Tokens are idempotent and also end on deinit (async safety net). `$isProtected` is a willSet publisher. Use `observe` if you need the stored value inside the callback.

### Inputs: covered vs best-effort

| Input | How | Coverage |
|---|---|---|
| Game phase | `GameView`: one additive `.onReceive(vm.$phase) { GameplaySafety.shared.reportGamePhase($0) }`. GameViewModel is unchanged | covered |
| Game route | `AppRouter.$path` observed. Protects between push and the first phase report. Leaving the route clears a stale phase | covered |
| Full-screen ad | `AdManager.showRewardedAd` / `showInterstitialAd`: token from just before `present` until the dismiss/fail continuation returns (publish only) | covered |
| UMP form | `ConsentManager`: `presentConsentFormIfRequired` and `presentPrivacyOptionsForm` wrapped in `whileSystemSheet(.consentForm)` | covered. UMP info update (network) is not protected, by design |
| ATT prompt | `ConsentManager`: `requestTrackingAuthorization` wrapped in `whileSystemSheet(.trackingAuthorization)` | covered |
| SIWA | `AuthViewModel.$isLinkingApple` observed (set by both `linkWithApple` entry points) | best-effort: the `SignInWithAppleButton` sheet itself is only covered once its completion calls `linkWithApple(authorization:)`. It is opened from `LoginView`, which is itself a sheet, so the user is not in a round |
| StoreKit sheet / purchase flow | `PurchaseManager.$purchaseInProgress` observed → `.storeKit` sheet + `.purchaseFlow` busy | covered while `purchaseInProgress`. `AppStore.sync` (Restore) is not covered |
| Tutorial, Home "bests" sheet | `HomeView`: `.gameplayBusy(.tutorial, isActive: showTutorial)`, `.gameplayBusy(.homeSheet, isActive: showBests)` | covered. The `AppUpdateNoticeView` sheet is not marked busy |
| Other sheets (Shop, Friends, Studio …) | not wired. Owners add `.gameplayBusy(.homeSheet, isActive:)` if needed | open |

## 3. AccountSession

```swift
let stamp = AccountSession.shared.stamp          // capture when the EVENT ARISES (listener creation / flow start)
AccountSession.shared.isCurrent(stamp)           // same account (case-insensitive) AND same epoch
AccountSession.shared.isCurrentAccount(uid)      // same account, any epoch (listener of current account, §9.1)
AccountSession.shared.registerAccountScoped(cancellable)   // AnyCancellable / Task / closure; cancelled on switch
AccountSession.shared.observeSwitches { newStamp in … }
```

It is derived from `AuthViewModel.$currentUID`, with one main-actor hop. Any change bumps the epoch: A→B, A→nil (logout), and nil→A (launch or sign-in). It is presentation only: a stale stamp drops UI and never touches redemption.

## 4. PresentationCenter

```swift
let r = PresentationRequest(
    key: "duel-invite:\(row.id)",            // dedupe key
    content: .actionCard(ActionCardModel(…)),
    stamp: stampCapturedAtEvent,
    priority: .high,                          // default per kind: toast low, banner/card/celebration medium, modal high
    expiresAt: row.expiresAt,
    whileProtected: .queue,                   // default: toast .drop, others .queue
    allowWhileBusy: false,
    feedback: .invitation,
    persistentKey: nil,                       // set for economy/IAP event keys (PresentedEventStore)
    dwell: nil,
    revalidate: { await …still valid? })
let result = PresentationCenter.shared.enqueue(r)  // .presented / .queued / .duplicate / .dropped(reason)
PresentationCenter.shared.withdraw(key:)
PresentationCenter.shared.forgetPresented(key:)
PresentationCenter.shared.dismissCurrent()
```

### Guaranteed (unit-tested in `PresentationCenterTests`)
- **While `isProtected`:** 0 presentations, 0 feedback, 0 VoiceOver announcements, 0 revalidations, and no view is built, so no art is decoded and no animation runs. `.queue` requests wait. `.drop` requests are discarded, both new ones and ones still waiting.
- If something is showing when protection starts, it is removed with no animation (`animatesChanges == false`). A toast is discarded. Anything else is re-queued at the front if not expired, re-validated, and shown again after the round. A re-shown request skips the `PresentedEventStore` check.
- While `isBusy`, everything waits unless `allowWhileBusy`.
- Ordering is High > Medium > Low, then FIFO. One request per key across the queue, the current item and the in-flight revalidation. A key shown in this epoch is `.duplicate` until `forgetPresented`.
- Expiry is checked at enqueue, before display and after revalidation. A showing item is auto-dismissed at `expiresAt`.
- `revalidate` runs right before display, after protection ends, and runs again if protection interrupts it. `false` discards the request.
- The stamp is checked at enqueue, before display, after revalidation and before a button action. An account switch cancels revalidation, clears the queue and removes the current item without animation.
- **No auto-navigation.** Button actions run only on a user tap, after dismissal, and only if the stamp is still current.
- Toasts dwell 3 s (4 s with VoiceOver). Banners without an action dwell 5 s. Cards, modals and celebrations stay until the user acts or they expire, unless the request sets a `dwell`. An action card's `dwell` doubles with VoiceOver.
- **Queue policy for social cards (F-W2-1).** The center has one slot and no pre-emption. So that one unanswered card never blocks the queue, the incoming duel-invite and friend-request cards have (a) a non-destructive close, `ActionCardModel.dismiss` ("Later", also the VoiceOver escape action), and (b) `dwell: SocialInbox.cardDwell` (20 s, 40 s with VoiceOver). Both only remove the card. Nothing is sent to the server, the row stays in the Friends lists (Accept / Decline stay there and on the card), and the key stays presented for the session epoch, so Realtime redeliveries do not bring it back. A new row (new key) is shown normally. After that, the next queued item (reward toast, IAP credit, update modal) is shown. A friend request has no server expiry, so its card waits at most `SocialInbox.friendRequestQueueLifetime` (10 min) in the queue. The "Play Now" card is unchanged (secondary "Later", invite expiry).

### Best effort
- Delivery. A request may be dropped (expiry, switch, app killed) and is not retried.
- `PresentedEventStore` dedupe across launches (capped, can be deleted).
- Cards over sheets. The host is a root overlay and sits under system or SwiftUI sheets. Mark sheets busy (above) so cards wait.

## 5. How downstream agents use it

### D1 (social; `DuelAutoLaunchCoordinator` stays D1's, C did not touch it)
- **Incoming invite / rematch:** `.actionCard`, priority `.high`, key `"duel-invite:\(id)"`, `expiresAt: invite.expiresAt`, `ActionCardModel(eyebrow: "Duel invite", title: username, subtitle: mode, avatarID: senderAvatar, expiry: .init(startsAt: createdAt, expiresAt: expiresAt), primary: Accept, secondary: Decline)`, `feedback: .invitation`. Add a `revalidate` that re-reads the row status.
- **"{username} accepted, Play Now" (§8.4):** `.actionCard`, `.high`, key `"duel-accepted:\(invite.id)"`. `revalidate`: `loadDuel` plus `presentationState == .readyToPlay`, not expired, `DuelContext.load() == nil`. The Play Now button action runs the existing flow (`DuelContext.save`, `router.push(.game)`, `markDuelInvitationInProgress`). Secondary is "Later". The center never navigates on its own.
- **Declined / expired:** `.toast` (default `.drop` while protected), `feedback: .cancel`. **Friend request:** `.actionCard` `.medium`, `dismiss: "Later"`, `dwell` 20 s, `expiresAt` = enqueue + 10 min. The incoming invite card also has `dismiss: "Later"` and `dwell` 20 s (see §4, queue policy). **Request accepted:** `.toast` with `whileProtected: .queue`.
- Capture `AccountSession.shared.stamp` when the listener starts. Register listeners with `registerAccountScoped`, and restart them from `observeSwitches`.
- `withdraw(key:)` when a row is cancelled or deleted.

### E1 (alerts, economy)
- **Alert migration:** use `.modal(ModalModel(title:message:confirm:cancel:))` or `.banner`. `PurchaseEnvironmentAlert` already waits while protected; its content and logic are unchanged (C1 change in `BestScoresCard.swift`). Migrating it is E1's choice.
- **Four reward states (§9.3):**
  - pending: `PTPendingInline` in place (not the center).
  - confirmed: `.celebration` or `.toast` with `persistentKey: eventKey` and `feedback: .reward`, only if `RewardIntentStore.shared.mayCelebrate(eventKey:isApplied:recordedAt:stamp:)` is true. Then call `consume(eventKey:)`.
  - rejected: neutral `.toast(tone: .info)`.
  - unavailable: for each `purgeExpired()` intent, one toast "Reward is still being verified…".
  - `duplicate`: silent.
- Call `RewardIntentStore.shared.begin(eventKey:stamp:)` when the user starts the action. Poll only `liveEventKeys(stamp:)`. Intents are cleared on account switch (bootstrap).
- **Verification window (F-W2-2).** The 90 s window starts when the reward is earned: `RewardVerificationTracker.track` (called when the ad is dismissed with a reward, or right after a claim is sent) calls `startVerificationWindow`, which moves `windowStartedAt` to now for an intent of the same account and epoch. `createdAt` (before the ad) is kept for the 5 min `recorded_at` tolerance. An ad of any length gets the full pending → confirmed / unavailable flow.
- **Status RPC missing (F-W2-3).** If `get_economy_event_status` answers PGRST202 / 42883 / 404 (a backend before O8), the tracker ends the pending state with no toast (`.unverifiable`), refreshes the confirmed balance (read only), and `ServerFunctionMemo` remembers the miss for the app session, so later rewards show no pending state and make no request. `get_leaderboard_v2` uses the same memo: after the first miss the board calls v1 directly. In memory only; a relaunch after the deployment uses the new functions. The deploy-order gate (O8 + B4 before a 1.2.1 build ships) stays in force regardless.
- `applied` with `granted == 0` is a silent confirmation: no "Reward confirmed", no feedback.
- **First credit (IAP):** celebrate only on `creditedNow`. Stamp the request with the transaction's `appAccountToken` as `accountID` and the epoch from flow start. `isCurrent` compares case-insensitively.

### B3 (avatar art)
- `PTActionCardView` renders `AvatarView(id:size:)` (`.l` inside the expiry ring, `.m` without it). New art is picked up through `ArtCatalog` with no API change.
- `CelebrationModel.artImageName` takes an approved asset name. It falls back to `systemImage` when the asset is missing. It is decoded only when the view exists, which never happens while protected.

## 6. Accessibility and design
- Tokens come from `PTTokens`. No white text on gold/orange fills (primary uses `textOnBrand`). Status is always icon + text. Text uses Dynamic Type styles (AX5, minimum caption2 11pt). Button rows stack at accessibility sizes. Targets are ≥ 44pt. Width is capped at 420pt (dialog 360pt).
- Reduce Motion: host transitions become fades, and the pending spinner becomes a static arc.
- VoiceOver: the center posts one announcement per shown item (not for modals). Modal and celebration take focus and expose an escape action. Toasts and banners have a Dismiss action.

## 7. Feedback
`FeedbackEngine.shared.play(.success)` drops the call while protected. Haptics follow Settings → Haptics (`HapticsEngine` pool for impacts). Stings play for `.reward` → `dailyReward` and `.achievement` → `challengeComplete` only, follow Settings → Sound, and are muted when `EffectsLevel == .off`. The audio session and the gameplay feedback path are unchanged.
