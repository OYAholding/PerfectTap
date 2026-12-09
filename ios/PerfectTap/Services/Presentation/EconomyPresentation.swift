import Combine
import Foundation

// MARK: - Economy presentation (PerfectTap 1.2.1, plan §9, addendum §1.4)
//
// DISPLAY ONLY. Nothing here grants, finishes, retries or drops a purchase or
// an economy event: StoreKit delivery, the outbox, the ledger, finish(),
// pricing and the commercial switches are unchanged. This file only decides
// what the player SEES for an outcome the existing code already produced.
//
// Rules:
//   - Celebrate only on a server first credit: IAP `granted` (creditedNow),
//     economy `applied`. `duplicate` / `already_owned` / replays are a silent
//     confirmation. `capped` / `rejected` get a neutral message.
//   - Owner binding: an IAP presentation needs appAccountToken == the current
//     account; a flow result also needs the epoch it started in (§9.1).
//   - Rewarded ads (4 states): confirmed / pending ("Verifying reward…",
//     inline, 2-5-10-20 s backoff, at most 90 s) / rejected (neutral) /
//     unavailable (one toast, then the pending UI disappears).
//   - Polling and celebrations need a LIVE RewardIntent (this session, this
//     account, this epoch). After a reinstall, a cache wipe, a relaunch or an
//     account switch there is none: no polling, no celebration, the balance
//     just updates.
//   - The 90 s window starts when the reward is earned (ad dismissed, `track`),
//     not before the ad: a long ad never eats the window (F-W2-2).
//   - Status RPC missing on the backend (before O8): no "couldn't confirm"
//     toast; the pending state ends silently, the balance refreshes, and the
//     miss is remembered for the session (F-W2-3).
//   - `applied` with 0 coins granted is a silent confirmation (no celebration).
//   - The status RPC can only see stored rows: it never says `duplicate` or
//     `rejected` (C-23), and a rolled-back claim reads as `not_found` (C-8), so
//     the timeout copy never promises the balance.

// MARK: Status vocabulary

enum EconomyStatusKind: String, Equatable, CaseIterable {
    case applied, duplicate, capped, rejected
    case notFound = "not_found"

    /// Maps a raw server status (status RPC or a synchronous economy reply).
    /// `already_owned` / `recorded` are confirmations of something already
    /// stored: silent, like `duplicate`. Unknown codes are `rejected`.
    init(serverStatus: String) {
        switch serverStatus {
        case "applied": self = .applied
        case "duplicate", "already_owned", "recorded", "already_claimed": self = .duplicate
        case "capped", "claim_limit": self = .capped
        case "not_found": self = .notFound
        default: self = .rejected
        }
    }
}

/// `{status, granted, recorded_at}` from `get_economy_event_status`.
struct EconomyEventStatus: Equatable {
    let kind: EconomyStatusKind
    let granted: Int
    let recordedAt: Date?

    static func decode(_ data: Data) -> EconomyEventStatus? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let status = object["status"] as? String else { return nil }
        let granted = (object["granted"] as? NSNumber)?.intValue ?? 0
        var recordedAt: Date?
        if let raw = object["recorded_at"] as? String { recordedAt = parseTimestamp(raw) }
        return EconomyEventStatus(kind: EconomyStatusKind(serverStatus: status), granted: max(0, granted),
                                  recordedAt: recordedAt)
    }

    /// Postgres jsonb timestamptz ("2026-12-01T10:00:00+00:00", optional fraction).
    static func parseTimestamp(_ raw: String) -> Date? {
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: raw) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }
}

enum EconomyStatusFetchFailure: Error, Equatable {
    case network
    case rateLimited
    /// The status RPC does not exist on this backend (PGRST202 / 42883 / 404:
    /// served before the O8 deployment). Ends verification silently (F-W2-3).
    case functionMissing
    /// Server refused / undecodable reply.
    case unavailable(String)
}

@MainActor
protocol EconomyEventStatusFetching: AnyObject {
    func fetchEconomyEventStatus(eventKey: UUID) async -> Result<EconomyEventStatus, EconomyStatusFetchFailure>
}

// MARK: Copy (one place, neutral wording)

enum EconomyCopy {
    static let verifyingTitle = "Verifying reward…"
    static let verifyingDetail = "You can keep playing"
    /// C-8 / C-23: never promises the balance (the event may be terminal).
    static let unavailable = "We couldn't confirm this reward yet."
    static let capped = "Daily reward limit reached."
    static let rejected = "This reward couldn't be added."

    static func rewardConfirmed(coins: Int) -> String {
        coins > 0 ? "Reward confirmed: +\(CoinFormat.string(coins)) coins" : "Reward confirmed"
    }

    static func neutral(for kind: EconomyStatusKind, code: String?) -> String {
        switch kind {
        case .capped: return capped
        default:
            if let code, code != "rejected" { return EconomyErrorPolicy.userMessage(for: code) }
            return rejected
        }
    }
}

// MARK: Decisions (pure; unit-tested in EconomyPresentationTests)

/// How a synchronous reply (Daily, Wheel, coin purchase) is presented.
enum SynchronousRewardPresentation: Equatable {
    case celebrate
    case silentConfirmed
    case neutral(String)
    /// The account or epoch changed while the request was in flight: nothing.
    case suppressed
}

/// How an IAP coin credit is presented.
enum IAPCreditPresentation: Equatable {
    case celebrate
    /// Confirmed but not a first credit (replay, reinstall, restore): no UI.
    case silent
    /// Not this account / not this epoch: no UI at all.
    case suppressed
}

@MainActor
enum EconomyPresentationPolicy {

    /// Synchronous economy reply. `serverStatus == nil` means the local
    /// (legacy) path applied it here and now. `startStamp` is the stamp taken
    /// when the player started the action.
    static func synchronous(serverStatus: String?, eventKey: UUID?, startStamp: AccountStamp,
                            session: AccountSession, intents: RewardIntentStore) -> SynchronousRewardPresentation {
        guard session.isCurrent(startStamp) else { return .suppressed }
        let kind = serverStatus.map(EconomyStatusKind.init(serverStatus:)) ?? .applied
        switch kind {
        case .applied:
            // Same gate as the asynchronous path: a live intent of this account
            // and epoch (the reply arrived in the flow the player started).
            guard let eventKey else { return .celebrate }
            let key = intentKey(eventKey)
            intents.begin(eventKey: key, stamp: startStamp)
            defer { intents.consume(eventKey: key) }
            return intents.mayCelebrate(eventKey: key, isApplied: true, recordedAt: nil, stamp: session.stamp)
                ? .celebrate : .silentConfirmed
        case .duplicate:
            return .silentConfirmed
        case .capped, .rejected, .notFound:
            return .neutral(EconomyCopy.neutral(for: kind, code: serverStatus))
        }
    }

    /// IAP credit published by PurchaseManager. `flowStamp`: the stamp taken
    /// when the player started the purchase (purchase-flow origin only).
    static func iapCredit(_ event: CoinPackCreditEvent, flowStamp: AccountStamp?,
                          session: AccountSession) -> IAPCreditPresentation {
        guard let token = event.appAccountToken,
              session.isCurrentAccount(token.uuidString) else { return .suppressed }
        switch event.origin {
        case .purchaseFlow:
            guard let flowStamp, session.isCurrent(flowStamp) else { return .suppressed }
        case .transactionListener:
            break   // listener of the current account (§9.1)
        case .restore:
            return .silent   // covered by the Restore summary
        }
        // C-11: the server's answer wins; no answer = the local ledger's first
        // credit (on-device verifier), which is what the client had before.
        return event.serverCredit == .alreadyCredited ? .silent : .celebrate
    }

    static func intentKey(_ eventKey: UUID) -> String { eventKey.uuidString.lowercased() }
}

// MARK: Requests

@MainActor
enum EconomyNotices {

    static func rewardConfirmed(eventKey: UUID, coins: Int, stamp: AccountStamp) -> PresentationRequest {
        let key = EconomyPresentationPolicy.intentKey(eventKey)
        return PresentationRequest(
            key: "reward:\(key)",
            content: .toast(ToastModel(message: EconomyCopy.rewardConfirmed(coins: coins), tone: .success)),
            stamp: stamp, priority: .medium, whileProtected: .queue,
            feedback: .reward, persistentKey: "reward:\(key)")
    }

    static func rewardNeutral(eventKey: UUID, message: String, stamp: AccountStamp) -> PresentationRequest {
        PresentationRequest(
            key: "reward-neutral:\(EconomyPresentationPolicy.intentKey(eventKey))",
            content: .toast(ToastModel(message: message, tone: .info)),
            stamp: stamp, whileProtected: .queue)
    }

    static func rewardUnavailable(eventKey: UUID, stamp: AccountStamp) -> PresentationRequest {
        PresentationRequest(
            key: "reward-unavailable:\(EconomyPresentationPolicy.intentKey(eventKey))",
            content: .toast(ToastModel(message: EconomyCopy.unavailable, tone: .info)),
            stamp: stamp, whileProtected: .queue)
    }

    static func iapCredit(_ event: CoinPackCreditEvent, stamp: AccountStamp) -> PresentationRequest {
        let key = "iap:\(event.transactionID.map(String.init) ?? event.productID)"
        return PresentationRequest(
            key: key,
            content: .toast(ToastModel(message: "Purchase completed: +\(CoinFormat.string(event.coins)) coins added.",
                                       tone: .success)),
            stamp: stamp, priority: .medium, whileProtected: .queue,
            feedback: .reward, persistentKey: event.transactionID == nil ? nil : key)
    }

    /// Pending purchase / payment card (Ask to Buy, deferred, provisional).
    static func pendingCard(eyebrow: String = "Pending", title: String, detail: String) -> PresentationContent {
        .actionCard(ActionCardModel(eyebrow: eyebrow, title: title, subtitle: detail, showsAvatar: false,
                                    tone: .info, primary: PresentationButton(title: "OK")))
    }

    /// One-button summary / acknowledgement modal.
    static func summaryModal(title: String, message: String?) -> PresentationContent {
        .modal(ModalModel(title: title, message: message, confirm: PresentationButton(title: "OK"), showsCancel: false))
    }

    static func coinPackResult(_ result: CoinPackPurchaseResult) -> PresentationContent? {
        switch result {
        case .success(let coins, .creditedNow):
            return .toast(ToastModel(message: "+\(CoinFormat.string(coins)) coins added!", tone: .success))
        case .success(let coins, .alreadyCredited):
            return .toast(ToastModel(message: "Purchase confirmed. +\(CoinFormat.string(coins)) coins were already applied.",
                                     tone: .info))
        case .pending:
            return pendingCard(title: "Waiting for approval",
                               detail: "Coins will be added automatically when the purchase completes.")
        case .cancelled:
            return nil
        case .failed(let message):
            return .banner(BannerModel(title: "Purchase not completed", message: message, tone: .error))
        }
    }

    static func premiumResult(_ result: PremiumPurchaseResult, itemName: String) -> PresentationContent? {
        switch result {
        case .success:
            return .toast(ToastModel(message: "\(itemName) is yours. Tap EQUIP to use it.", tone: .success))
        case .provisional:
            return pendingCard(eyebrow: "Pending confirmation", title: itemName,
                               detail: "Unlocked from your App Store purchase while the server confirms it.")
        case .pending:
            return pendingCard(title: "Waiting for approval",
                               detail: "\(itemName) will appear when the purchase is approved.")
        case .deferred:
            return pendingCard(title: "Payment received",
                               detail: "\(itemName) will be added as soon as verification completes.")
        case .cancelled:
            return nil
        case .failed(let message):
            return .banner(BannerModel(title: "Purchase not completed", message: message, tone: .error))
        }
    }

    static func removeAdsResult(_ result: PremiumPurchaseResult) -> PresentationContent? {
        switch result {
        case .success:
            return .toast(ToastModel(message: "Automatic interstitial ads removed. Optional rewarded ads remain available.",
                                     tone: .success))
        case .provisional:
            return pendingCard(eyebrow: "Pending confirmation", title: "Remove Forced Ads",
                               detail: "Active on this device while the server confirms the purchase.")
        case .pending:
            return pendingCard(title: "Waiting for approval",
                               detail: "Remove Ads will activate automatically when the purchase is approved.")
        case .deferred:
            return pendingCard(title: "Payment received",
                               detail: "Remove Ads will activate as soon as verification completes.")
        case .cancelled:
            return nil
        case .failed(let message):
            return .banner(BannerModel(title: "Purchase not completed", message: message, tone: .error))
        }
    }

    static func restoreSummary(_ result: RestorePurchasesResult) -> PresentationContent {
        switch result {
        case .restored(let count):
            return summaryModal(title: "Purchases restored",
                                message: "Restored \(count) purchase\(count == 1 ? "" : "s").")
        case .nothingToRestore:
            return summaryModal(title: "Nothing to restore", message: "No restorable purchases were found.")
        case .failed(let message):
            return summaryModal(title: "Restore failed", message: message)
        }
    }
}

// MARK: - Convenience: show a one-off notice now (current account / epoch)

@MainActor
extension PresentationCenter {
    /// Enqueues `content` for the current account. `key` deduplicates.
    @discardableResult
    func show(_ content: PresentationContent, key: String = UUID().uuidString, stamp: AccountStamp? = nil,
              feedback: FeedbackEvent? = nil, whileProtected: ProtectedPolicy? = nil,
              allowWhileBusy: Bool = false) -> PresentationEnqueueResult {
        enqueue(PresentationRequest(key: key, content: content, stamp: stamp ?? currentStamp,
                                    whileProtected: whileProtected, allowWhileBusy: allowWhileBusy,
                                    feedback: feedback))
    }
}

// MARK: - Rewarded-ad verification (4 states)

enum RewardVerificationOutcome: Equatable {
    case confirmed(celebrated: Bool)
    case confirmedSilently
    case rejected
    case unavailable
    /// Account / epoch changed or the intent disappeared: nothing shown.
    case abandoned
    /// The status RPC is absent on this backend: pending ends, nothing shown,
    /// the balance is refreshed (F-W2-3).
    case unverifiable
}

@MainActor
final class RewardVerificationTracker: ObservableObject {

    static let shared = RewardVerificationTracker()

    /// Gaps between polls; the last one repeats until the 90 s lifetime.
    static let pollDelays: [TimeInterval] = [2, 5, 10, 20]

    /// Event keys (lowercased) currently in the pending state, for inline UI.
    @Published private(set) var pendingKeys: Set<String> = []

    private let fetcherProvider: @MainActor () -> EconomyEventStatusFetching?
    private let intents: RewardIntentStore
    private let session: AccountSession
    private let center: PresentationCenter
    private let sleep: (TimeInterval) async -> Void
    private let now: () -> Date
    private let memo: ServerFunctionMemo
    private let refreshBalance: @MainActor () async -> Void
    private var tasks: [String: Task<RewardVerificationOutcome, Never>] = [:]
    private var subscriptions: Set<AnyCancellable> = []

    init(fetcher: (@MainActor () -> EconomyEventStatusFetching?)? = nil,
         intents: RewardIntentStore? = nil,
         session: AccountSession? = nil,
         center: PresentationCenter? = nil,
         sleep: ((TimeInterval) async -> Void)? = nil,
         now: @escaping () -> Date = Date.init,
         memo: ServerFunctionMemo = .shared,
         refreshBalance: (@MainActor () async -> Void)? = nil) {
        self.fetcherProvider = fetcher ?? { Backend.shared as? EconomyEventStatusFetching }
        self.memo = memo
        self.refreshBalance = refreshBalance ?? { await EconomyManager.shared.service.refreshConfirmedBalance() }
        self.intents = intents ?? .shared
        self.session = session ?? .shared
        self.center = center ?? .shared
        self.sleep = sleep ?? { seconds in try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000)) }
        self.now = now
        self.session.observeSwitches { [weak self] _ in self?.cancelAll() }.store(in: &subscriptions)
    }

    func isPending(_ eventKey: UUID?) -> Bool {
        guard let eventKey else { return false }
        return pendingKeys.contains(EconomyPresentationPolicy.intentKey(eventKey))
    }

    /// Records the live intent when the player STARTS a rewarded action.
    func beginIntent(eventKey: UUID, stamp: AccountStamp) {
        intents.begin(eventKey: EconomyPresentationPolicy.intentKey(eventKey), stamp: stamp)
    }

    /// The action did not complete (ad closed early): no intent, no polling.
    func cancelIntent(eventKey: UUID) {
        intents.consume(eventKey: EconomyPresentationPolicy.intentKey(eventKey))
    }

    /// Starts the pending state + polling for `eventKey`. Call it when the
    /// reward was EARNED (ad dismissed with reward, claim sent): the 90 s
    /// window starts here, not at `beginIntent` (F-W2-2). Requires an intent
    /// begun for the same account and epoch; without one nothing happens (no
    /// historical polling).
    @discardableResult
    func track(eventKey: UUID, stamp: AccountStamp) -> Task<RewardVerificationOutcome, Never>? {
        let key = EconomyPresentationPolicy.intentKey(eventKey)
        guard session.isCurrent(stamp) else { return nil }
        if let running = tasks[key] { return running }
        guard intents.startVerificationWindow(eventKey: key, stamp: stamp) != nil,
              intents.liveIntent(for: key, stamp: stamp) != nil else { return nil }
        if memo.isMissing(ServerFunctionMemo.economyEventStatus) {
            // Known absent this session: no pending UI, no toast (F-W2-3).
            intents.consume(eventKey: key)
            let refresh = refreshBalance
            Task { await refresh() }
            return nil
        }
        pendingKeys.insert(key)
        let task = Task { [weak self] () -> RewardVerificationOutcome in
            guard let self else { return .abandoned }
            let outcome = await self.poll(eventKey: eventKey, key: key, stamp: stamp)
            self.pendingKeys.remove(key)
            self.tasks[key] = nil
            return outcome
        }
        tasks[key] = task
        return task
    }

    private func poll(eventKey: UUID, key: String, stamp: AccountStamp) async -> RewardVerificationOutcome {
        guard let intent = intents.liveIntent(for: key, stamp: stamp) else { return .abandoned }
        let deadline = intent.windowStartedAt.addingTimeInterval(RewardIntentStore.lifetime)
        var attempt = 0
        while true {
            let delay = Self.pollDelays[min(attempt, Self.pollDelays.count - 1)]
            let remaining = deadline.timeIntervalSince(now())
            if remaining <= 0 { break }
            await sleep(min(delay, remaining))
            guard !Task.isCancelled, session.isCurrent(stamp) else { return .abandoned }
            if now() >= deadline { break }
            guard intents.liveIntent(for: key, stamp: stamp) != nil else { return .abandoned }
            guard let fetcher = fetcherProvider() else { return finishUnavailable(eventKey: eventKey, key: key, stamp: stamp) }
            let result = await fetcher.fetchEconomyEventStatus(eventKey: eventKey)
            guard !Task.isCancelled, session.isCurrent(stamp) else { return .abandoned }
            switch result {
            case .failure(.functionMissing):
                // Backend without the status RPC (before O8): the coins are
                // credited by the existing path; say nothing, refresh balance.
                memo.markMissing(ServerFunctionMemo.economyEventStatus)
                intents.consume(eventKey: key)
                let refresh = refreshBalance
                Task { await refresh() }   // pending ends now, not after the refresh
                return .unverifiable
            case .failure:
                // Network / rate limited / refused: one toast, no retry storm.
                return finishUnavailable(eventKey: eventKey, key: key, stamp: stamp)
            case .success(let status):
                switch status.kind {
                case .applied where status.granted <= 0:
                    // Nothing was added: no "Reward confirmed", no feedback.
                    intents.consume(eventKey: key)
                    return .confirmedSilently
                case .applied:
                    let celebrate = intents.mayCelebrate(eventKey: key, isApplied: true,
                                                         recordedAt: status.recordedAt, stamp: stamp)
                    intents.consume(eventKey: key)
                    if celebrate {
                        center.enqueue(EconomyNotices.rewardConfirmed(eventKey: eventKey, coins: status.granted, stamp: stamp))
                    }
                    return .confirmed(celebrated: celebrate)
                case .duplicate:
                    intents.consume(eventKey: key)
                    return .confirmedSilently
                case .capped, .rejected:
                    intents.consume(eventKey: key)
                    center.enqueue(EconomyNotices.rewardNeutral(
                        eventKey: eventKey, message: EconomyCopy.neutral(for: status.kind, code: nil), stamp: stamp))
                    return .rejected
                case .notFound:
                    attempt += 1
                }
            }
        }
        return finishUnavailable(eventKey: eventKey, key: key, stamp: stamp)
    }

    private func finishUnavailable(eventKey: UUID, key: String, stamp: AccountStamp) -> RewardVerificationOutcome {
        intents.consume(eventKey: key)
        center.enqueue(EconomyNotices.rewardUnavailable(eventKey: eventKey, stamp: stamp))
        return .unavailable
    }

    private func cancelAll() {
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        pendingKeys.removeAll()
    }
}

// MARK: - App-wide IAP listener credits (E1-M04)

@MainActor
enum EconomyPresentationBootstrap {
    private static var subscription: AnyCancellable?

    /// Background (Transaction.updates / unfinished) coin credits are presented
    /// from any screen, first credit + owner only. Purchase-flow and restore
    /// credits are presented by their flows.
    static func start(purchases: PurchaseManager? = nil, center: PresentationCenter? = nil,
                      session: AccountSession? = nil) {
        guard subscription == nil else { return }
        let purchases = purchases ?? .shared
        let center = center ?? .shared
        let session = session ?? .shared
        subscription = purchases.$lastCoinPackCreditEvent
            .compactMap { $0 }
            .filter { $0.origin == .transactionListener }
            .sink { event in
                guard EconomyPresentationPolicy.iapCredit(event, flowStamp: nil, session: session) == .celebrate else { return }
                center.enqueue(EconomyNotices.iapCredit(event, stamp: session.stamp))
            }
    }
}
