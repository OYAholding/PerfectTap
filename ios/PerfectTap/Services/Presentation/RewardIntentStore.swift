import Foundation

// MARK: - RewardIntentStore (addendum §1.4, primitive only; E1 wires the economy)
//
// In-memory "live intent": the player started a rewarded action (watch ad, spin,
// claim) in THIS session. A celebration may only be shown for an event key that
// has a live intent for the current account and epoch, and only once.
//
// Never persisted: after relaunch, reinstall or an account switch there is no
// intent, so there is no polling and no historical celebration even if the event
// is `applied`. Presentation only: redemption is server-authoritative and never
// depends on this store.

struct RewardIntent: Hashable {
    let eventKey: String
    let accountID: String?
    let sessionEpoch: UInt64
    /// When the player started the action (before the ad). Used only for the
    /// 5 min `recorded_at` tolerance.
    let createdAt: Date
    /// Start of the 90 s verification window. Equals `createdAt` until
    /// `startVerificationWindow` moves it to the moment the reward was earned
    /// (ad dismissed), so the ad's own duration never eats the window (F-W2-2).
    var windowStartedAt: Date

    init(eventKey: String, accountID: String?, sessionEpoch: UInt64, createdAt: Date, windowStartedAt: Date? = nil) {
        self.eventKey = eventKey
        self.accountID = accountID
        self.sessionEpoch = sessionEpoch
        self.createdAt = createdAt
        self.windowStartedAt = windowStartedAt ?? createdAt
    }
}

@MainActor
final class RewardIntentStore {

    static let shared = RewardIntentStore()

    /// Intents whose verification window is older than this are dead (the
    /// "unavailable" state, plan §9.3).
    static let lifetime: TimeInterval = 90
    /// `recorded_at` may precede the intent by this much (clock skew, plan §1.4).
    static let recordedAtTolerance: TimeInterval = 5 * 60

    private var intents: [String: RewardIntent] = [:]
    private let now: () -> Date

    init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    /// Records a live intent for `eventKey` under `stamp` (replaces an older one).
    @discardableResult
    func begin(eventKey: String, stamp: AccountStamp) -> RewardIntent {
        let intent = RewardIntent(eventKey: eventKey,
                                  accountID: AccountSession.normalize(stamp.accountID),
                                  sessionEpoch: stamp.epoch,
                                  createdAt: now())
        intents[eventKey] = intent
        return intent
    }

    /// Restarts the 90 s window now (reward earned, ad dismissed). Only for an
    /// intent of the same account and epoch as `stamp`; works even if the ad
    /// outlasted the original window. `createdAt` is kept for the tolerance.
    @discardableResult
    func startVerificationWindow(eventKey: String, stamp: AccountStamp) -> RewardIntent? {
        guard var intent = intents[eventKey], belongs(intent, to: stamp) else { return nil }
        intent.windowStartedAt = max(intent.windowStartedAt, now())
        intents[eventKey] = intent
        return intent
    }

    /// The live intent for `eventKey` if it belongs to `stamp` and has not expired.
    func liveIntent(for eventKey: String, stamp: AccountStamp) -> RewardIntent? {
        guard let intent = intents[eventKey], isLive(intent, stamp: stamp) else { return nil }
        return intent
    }

    /// Event keys worth polling for `stamp` (only keys with a live intent).
    func liveEventKeys(stamp: AccountStamp) -> [String] {
        intents.values.filter { isLive($0, stamp: stamp) }.map(\.eventKey).sorted()
    }

    /// Celebration gate: live intent for `stamp`, server said applied, and
    /// `recordedAt` (if known) is not older than `createdAt − 5 min`.
    func mayCelebrate(eventKey: String, isApplied: Bool, recordedAt: Date?, stamp: AccountStamp) -> Bool {
        guard isApplied, let intent = liveIntent(for: eventKey, stamp: stamp) else { return false }
        if let recordedAt, recordedAt < intent.createdAt.addingTimeInterval(-Self.recordedAtTolerance) {
            return false
        }
        return true
    }

    /// Removes the intent (call right after presenting, or on a final state).
    @discardableResult
    func consume(eventKey: String) -> RewardIntent? {
        intents.removeValue(forKey: eventKey)
    }

    /// Drops expired intents and returns them (E1: one "unavailable" toast each).
    @discardableResult
    func purgeExpired() -> [RewardIntent] {
        let cutoff = now().addingTimeInterval(-Self.lifetime)
        let expired = intents.values.filter { $0.windowStartedAt < cutoff }
        for intent in expired { intents.removeValue(forKey: intent.eventKey) }
        return expired
    }

    /// Account switch / logout.
    func removeAll() { intents.removeAll() }

    var count: Int { intents.count }

    private func belongs(_ intent: RewardIntent, to stamp: AccountStamp) -> Bool {
        intent.sessionEpoch == stamp.epoch
            && intent.accountID != nil
            && intent.accountID == AccountSession.normalize(stamp.accountID)
    }

    private func isLive(_ intent: RewardIntent, stamp: AccountStamp) -> Bool {
        belongs(intent, to: stamp) && now().timeIntervalSince(intent.windowStartedAt) <= Self.lifetime
    }
}
