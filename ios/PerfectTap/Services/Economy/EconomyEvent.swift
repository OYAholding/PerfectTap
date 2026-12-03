import Foundation

// MARK: - Economy wire types (docs/ECONOMY_SERVICE_CONTRACT.md, v1)
//
// The client never sends an amount. It sends *what happened* (`source` +
// `payload`) under a client-generated `event_key` that is created once, stored
// in the outbox before the first send and reused on every retry.

/// JSON scalar used in `p_payload`. Kept tiny on purpose: payloads are flat.
enum EconomyJSONValue: Codable, Equatable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Bool.self) { self = .bool(value); return }
        if let value = try? container.decode(Int.self) { self = .int(value); return }
        if let value = try? container.decode(Double.self) { self = .double(value); return }
        self = .string(try container.decode(String.self))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        }
    }
}

/// `p_source` values the client submits through `submit_economy_event`
/// (plus `daily_reward`, which travels through `claim_daily_economy_reward`).
enum EconomyEventSource: String, Codable, CaseIterable {
    case gameplay
    case duel
    case quest
    case achievement
    case challenge
    case seasonTier = "season_tier"
    case wheel
    case starterItem = "starter_item"
    case dailyReward = "daily_reward"
}

/// One persisted outbox entry.
struct EconomyEvent: Codable, Equatable, Identifiable {
    let eventKey: UUID
    let source: EconomyEventSource
    let payload: [String: EconomyJSONValue]
    let createdAt: Date
    var attempts: Int = 0
    var nextAttemptAt: Date? = nil
    /// Client-side estimate shown to the player as "pending". Never sent.
    var estimatedCoins: Int = 0

    var id: UUID { eventKey }
}

/// Normalized result of any economy RPC (contract "Response").
struct EconomyRPCResult: Equatable {
    var status: String
    var granted: Int? = nil
    var balance: Int? = nil
    var coinDebt: Int? = nil
    var segmentIndex: Int? = nil
    var itemID: String? = nil
    /// `purchase_economy_bundle`: the ids the server granted (the missing ones)
    /// and the coins it charged. The client never sends either.
    var itemIDs: [String]? = nil
    var charged: Int? = nil
}

/// `get_my_economy_state()`.
struct EconomyStateSnapshot: Equatable {
    var confirmedBalance: Int
    var coinDebt: Int
    var configVersion: String?
    var legacyStatus: String
}

/// Why an economy RPC failed.
enum EconomyRemoteFailure: Error, Equatable {
    /// Did not reach the server (offline, timeout, 5xx relay, no session).
    case network
    /// `private.fail(code)` — the contract error code.
    case server(String)
}

/// What the outbox does with an event after a failure.
enum EconomyErrorDisposition: Equatable {
    /// The server already holds the effect: remove the event.
    case success
    /// Keep the event and retry with backoff.
    case retry
    /// Terminal rejection: drop the event and log it.
    case drop
    /// Keep the event and retry with backoff, without stopping the flush of
    /// the events queued after it (season claims across a boundary).
    case retryNonBlocking
}

enum EconomyErrorPolicy {
    /// Contract: `duplicate`, `already_claimed`, `already_owned` are terminal-success.
    static let terminalSuccess: Set<String> = ["duplicate", "already_claimed", "already_owned"]
    /// Temporary server states: the event stays valid and is retried.
    /// `economy_transition` (mode activating) and `economy_contained` (C1/C2)
    /// change nothing server side: the event stays valid (ECONOMY_RUNTIME_CONTRACT §3).
    static let retryable: Set<String> = ["economy_disabled", "rate_limited", "profile_required",
                                          "economy_transition", "economy_contained"]
    /// Kept and retried without holding up the events behind them:
    /// - `legacy_review_required`: the account's legacy balance is waiting
    ///   for reconciliation / support. Earned events stay valid and are paid
    ///   once it is resolved; retried slowly (`reviewBackoff`) so an
    ///   unreconciled account never causes a retry storm.
    /// - `duel_score_pending`: the duel score lands after the coin event.
    /// - `progress_daily_limit`: achievement/challenge payouts over today's
    ///   server cap are paid on a later day.
    static let retryLater: Set<String> = ["legacy_review_required", "account_under_review",
                                           "duel_score_pending", "progress_daily_limit"]
    /// Terminal rejections: the event can never succeed, drop it and log.
    static let terminal: Set<String> = ["insufficient_coins", "claim_limit", "item_unavailable",
                                         "invalid_payload", "implausible_result", "invalid_metadata",
                                         "invalid_source", "wrong_day", "invalid_response",
                                         "duel_not_found"]

    /// Player-facing text for interactive failures.
    static func userMessage(for code: String) -> String {
        switch code {
        case "legacy_review_required", "account_under_review":
            return "Your coin balance is being reviewed. Rewards resume once the review is finished."
        case "insufficient_coins":
            return "Not enough confirmed coins."
        case "claim_limit", "already_claimed":
            return "This reward was already claimed today."
        default:
            return "The server could not confirm this reward. No coins were changed."
        }
    }
    /// Response statuses that mean the event was accepted.
    static let acceptedStatuses: Set<String> = ["applied", "duplicate", "capped",
                                                 "already_owned", "recorded"]

    static func disposition(for failure: EconomyRemoteFailure) -> EconomyErrorDisposition {
        switch failure {
        case .network:
            return .retry
        case .server(let code):
            if terminalSuccess.contains(code) { return .success }
            if terminal.contains(code) { return .drop }
            if retryLater.contains(code) { return .retryNonBlocking }
            // Retryable codes and anything unknown (e.g. an RPC not deployed
            // yet) keep the earned event; `maximumEventAge` bounds the retries.
            return .retry
        }
    }

    /// Event-aware disposition. A `season_tier` refused as `invalid_payload`
    /// (wrong / closed / not-yet-open season) is dropped only once its season
    /// is outside the claim window by the shared calendar rule (current season,
    /// or the previous one until end + `grace_hours`). Inside the window the
    /// refusal can only be clock skew around a boundary, so the earned tier is
    /// kept and retried (`retryNonBlocking`: it never holds up other events).
    static func disposition(for failure: EconomyRemoteFailure, event: EconomyEvent, now: Date,
                            rule: EconomyConfig.SeasonCalendarRule = EconomyConfig.current.seasonCalendar)
        -> EconomyErrorDisposition {
        let base = disposition(for: failure)
        guard base == .drop, event.source == .seasonTier, failure == .server("invalid_payload"),
              case .string(let seasonID)? = event.payload["season_id"],
              SeasonSchedule.isClaimable(seasonID: seasonID, now: now, rule: rule) else { return base }
        return .retryNonBlocking
    }

    /// Exponential backoff: 5 s, 10 s, 20 s … capped at one hour.
    static func backoff(attempts: Int) -> TimeInterval {
        let exponent = min(max(attempts - 1, 0), 10)
        return min(3_600, 5 * pow(2, Double(exponent)))
    }

    /// Retry delay after a failure. A pending legacy review is retried at
    /// most every six hours.
    static func backoff(attempts: Int, failure: EconomyRemoteFailure) -> TimeInterval {
        let base = backoff(attempts: attempts)
        return failure == .server("legacy_review_required") ? max(base, reviewBackoff) : base
    }
    static let reviewBackoff: TimeInterval = 6 * 3_600

    /// Events older than this are dropped (the server rejects stale gameplay
    /// after 72 h anyway); prevents an unbounded outbox.
    static let maximumEventAge: TimeInterval = 7 * 24 * 3_600

    /// Once-per-account events (bounded by their ids) never expire: the
    /// server accepts them whenever they arrive, so dropping one would lose
    /// an earned reward (e.g. while a legacy review is pending).
    static func expires(_ event: EconomyEvent) -> Bool {
        switch event.source {
        case .achievement, .challenge, .starterItem: return false
        default: return true
        }
    }
}

// MARK: - Rewarded-ad server-side verification payload

/// Passed to AdMob's `ServerSideVerificationOptions`. Google forwards it to
/// the `admob-ssv` Edge Function, which grants via `record_verified_rewarded_claim`.
struct RewardedAdVerification: Equatable {
    let userIdentifier: String
    let eventKey: UUID
    let source: String
    let claimIndex: Int
    let referenceEventKey: UUID?

    /// Compact JSON for `customRewardText` (`custom_data` in the SSV callback).
    var customData: String {
        var object: [String: Any] = [
            "event_key": eventKey.uuidString.lowercased(),
            "source": source,
            "claim_index": claimIndex,
        ]
        if let referenceEventKey {
            object["reference_event_key"] = referenceEventKey.uuidString.lowercased()
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "" }
        return text
    }
}

extension RewardClaimLimiter.Placement {
    /// Contract source for `record_verified_rewarded_claim`.
    var serverSource: String {
        switch self {
        case .homeCoins: return "home_rewarded"
        case .doubleCoins: return "double_coins"
        case .revive: return "revive"
        case .seasonProgress: return "season_progress"
        }
    }
}

// MARK: - Grants (what happened, described once for both rollout paths)

struct GameplayFacts: Equatable {
    var mode: GameMode
    var score: Int
    var maxCombo: Int
    var perfects: Int
    var taps: Int
    var durationMs: Int
    var playedAt: Date
    var sessionID: String
}

enum EconomyGrant: Equatable {
    case gameplay(GameplayFacts)
    case duel(duelID: String)
    case quest(id: String, difficulty: DailyQuest.Difficulty, serverDay: String)
    case achievement(id: String)
    case challenge(id: String)
    case seasonTier(seasonID: String, tier: Int)
    /// Legacy-only entry points (flag ON: server-picked / SSV / StoreKit).
    case legacy(CoinSource)

    /// Outbox source when the authoritative economy is enabled; `nil` means
    /// the grant is never submitted by the client.
    var outboxSource: EconomyEventSource? {
        switch self {
        case .gameplay: return .gameplay
        case .duel: return .duel
        case .quest: return .quest
        case .achievement: return .achievement
        case .challenge: return .challenge
        case .seasonTier: return .seasonTier
        case .legacy: return nil
        }
    }

    var payload: [String: EconomyJSONValue] {
        switch self {
        case .gameplay(let facts):
            return [
                "mode": .string(facts.mode.rawValue),
                "score": .int(facts.score),
                "max_combo": .int(facts.maxCombo),
                "perfects": .int(facts.perfects),
                "taps": .int(facts.taps),
                "duration_ms": .int(max(1, facts.durationMs)),
                "played_at": .string(EconomyDates.iso8601.string(from: facts.playedAt)),
                "session_id": .string(facts.sessionID),
            ]
        case .duel(let duelID):
            return ["duel_id": .string(duelID)]
        case .quest(let id, let difficulty, let serverDay):
            return ["quest_id": .string(id), "difficulty": .string(difficulty.rawValue),
                    "server_day": .string(serverDay)]
        case .achievement(let id):
            return ["achievement_id": .string(id)]
        case .challenge(let id):
            return ["challenge_id": .string(id)]
        case .seasonTier(let seasonID, let tier):
            return ["season_id": .string(seasonID), "tier": .int(tier)]
        case .legacy:
            return [:]
        }
    }
}

enum EconomyDates {
    static let iso8601: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    /// UTC calendar day ("yyyy-MM-dd"), the server's day boundary.
    static func utcDay(_ date: Date = Date()) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 1970, c.month ?? 1, c.day ?? 1)
    }
}

// MARK: - Client policy (docs/ECONOMY_RUNTIME_CONTRACT.md §1, fail closed)
//
// `public.get_client_policy()` tells this client which economy the server runs
// and whether coin purchases may start. The binary's compiled flags are only a
// capability: the server decides at runtime. Every unknown, missing, stale or
// undecodable answer closes purchases; nothing here ever opens one by default.

/// `economyMode` of the canonical runtime row (`private.economy_runtime`).
enum EconomyRuntimeMode: String, Equatable, CaseIterable {
    case legacy, activating, authoritative, contained

    /// Modes that only exist after the authoritative cutover. Seeing one sets
    /// the sticky per-account marker (no legacy economic operation afterwards).
    var isPostCutover: Bool { self == .authoritative || self == .contained }
}

/// `accountStatus`: the caller's `legacy_status`.
enum EconomyAccountStatus: String, Equatable, CaseIterable {
    case accepted, review, rejected, unreconciled
}

struct ClientPolicy: Equatable {
    static let supportedSchemaVersion = 1
    /// Max age of a policy before it no longer allows a purchase.
    static let maxAge: TimeInterval = 10 * 60

    let economyMode: EconomyRuntimeMode
    let cosmeticPurchasesEnabled: Bool
    let fulfillmentHold: Bool
    /// Compared with CFBundleVersion. UX only, never a security boundary.
    let minSupportedBuild: Int?
    /// Display text only (e.g. "1.2.0").
    let minSupportedVersionLabel: String?
    let accountStatus: EconomyAccountStatus
    /// Kept as text: display / diagnostics only, never trusted for logic.
    let serverTime: String

    static let requiredKeys = ["schemaVersion", "economyMode", "cosmeticPurchasesEnabled", "fulfillmentHold",
                               "minSupportedBuild", "minSupportedVersionLabel", "accountStatus", "serverTime"]

    /// Strict decoder. nil (⇒ purchases closed) on: not an object, any missing
    /// key, schemaVersion ≠ 1, unknown enum value, a wrong JSON type (a number
    /// where a bool is expected or the reverse), a negative / fractional build.
    static func decode(_ data: Data) -> ClientPolicy? {
        guard let root = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return nil }
        return decode(json: root)
    }

    static func decode(json raw: Any) -> ClientPolicy? {
        guard let root = raw as? [String: Any], requiredKeys.allSatisfy({ root[$0] != nil }) else { return nil }
        guard strictInt(root["schemaVersion"]) == supportedSchemaVersion,
              let modeRaw = root["economyMode"] as? String, let mode = EconomyRuntimeMode(rawValue: modeRaw),
              let cosmetic = strictBool(root["cosmeticPurchasesEnabled"]),
              let hold = strictBool(root["fulfillmentHold"]),
              let statusRaw = root["accountStatus"] as? String,
              let status = EconomyAccountStatus(rawValue: statusRaw),
              let serverTime = root["serverTime"] as? String, !serverTime.isEmpty
        else { return nil }

        let minBuild: Int?
        switch root["minSupportedBuild"] {
        case is NSNull: minBuild = nil
        case let value:
            guard let build = strictInt(value), build >= 0 else { return nil }
            minBuild = build
        }
        let label: String?
        switch root["minSupportedVersionLabel"] {
        case is NSNull: label = nil
        case let value as String: label = value
        default: return nil
        }
        return ClientPolicy(economyMode: mode, cosmeticPurchasesEnabled: cosmetic, fulfillmentHold: hold,
                            minSupportedBuild: minBuild, minSupportedVersionLabel: label,
                            accountStatus: status, serverTime: serverTime)
    }

    /// JSONSerialization bridges `true` to 1 and 1 to `true`; the CF type
    /// check keeps a bool from passing as a number and the reverse.
    private static func strictBool(_ raw: Any?) -> Bool? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func strictInt(_ raw: Any?) -> Int? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        if CFNumberIsFloatType(number) {
            let value = number.doubleValue
            guard value.rounded() == value, abs(value) < 1e15 else { return nil }
            return Int(value)
        }
        return number.intValue
    }
}

/// A policy fetched for one Supabase uid at one local time.
struct ClientPolicySnapshot: Equatable {
    let uid: String
    let policy: ClientPolicy
    let fetchedAt: Date

    /// Fresh = fetched less than 10 minutes ago (a clock that jumped back more
    /// than a minute makes it stale too).
    func isFresh(now: Date) -> Bool {
        fetchedAt <= now.addingTimeInterval(60) && now.timeIntervalSince(fetchedAt) < ClientPolicy.maxAge
    }

    func belongs(to uid: String?) -> Bool {
        guard let uid, !uid.isEmpty else { return false }
        return self.uid.lowercased() == uid.lowercased()
    }
}

/// Why a coin purchase is not offered / was refused. Player-facing copy is
/// short, never blames the player, and always says whether coins changed.
enum CommerceClosedReason: Equatable {
    /// Compiled `PT_COSMETIC_STUDIO_ENABLED` is off.
    case studioDisabled
    /// Compiled `PT_AUTHORITATIVE_ECONOMY_ENABLED` is off: Studio items stay preview only.
    case capabilityMissing
    case noAccount
    /// Policy missing, stale, undecodable, for another account, or the
    /// re-fetch before the purchase failed.
    case policyUnavailable
    /// `economyMode == legacy` / `economy_disabled`.
    case economyNotActive
    /// `activating` / `economy_transition`.
    case economyTransition
    /// `contained` / `economy_contained`.
    case economyContained
    /// `cosmeticPurchasesEnabled == false` / `cosmetic_purchases_disabled`.
    case cosmeticPurchasesDisabled
    /// `accountStatus != accepted` / `account_under_review`, `legacy_review_required`.
    case accountUnderReview
    /// This account has seen the authoritative economy: the legacy (local)
    /// economy never runs for it again.
    case legacyEconomyRetired
    /// Not a sellable catalog item (Classic default, unknown or forged value).
    case notForSale

    init?(serverCode code: String) {
        switch code {
        case "economy_disabled":            self = .economyNotActive
        case "economy_transition":          self = .economyTransition
        case "economy_contained":           self = .economyContained
        case "cosmetic_purchases_disabled": self = .cosmeticPurchasesDisabled
        case "account_under_review", "legacy_review_required": self = .accountUnderReview
        default: return nil
        }
    }

    var message: String {
        switch self {
        case .studioDisabled, .capabilityMissing:
            // Never "coming soon" (App Review guideline 2.5.19: no dormant features).
            return "Purchases are temporarily unavailable. You can still preview every item. Your coins were not changed."
        case .noAccount:
            return "Your player account is still connecting. Please try again. Your coins were not changed."
        case .policyUnavailable:
            return "Purchases are temporarily unavailable. Check your connection and try again. Your coins were not changed."
        case .economyNotActive, .legacyEconomyRetired:
            return "Purchases are temporarily unavailable. You can keep playing; your rewards are saved. Your coins were not changed."
        case .economyTransition:
            return "The shop is being updated. Please try again in a few minutes. Your coins were not changed."
        case .economyContained:
            return "Purchases are paused for maintenance. Please try again later. Your coins were not changed."
        case .cosmeticPurchasesDisabled:
            return "Studio purchases are paused right now. You can still preview every item. Your coins were not changed."
        case .accountUnderReview:
            return "Your coin balance is being reviewed. Purchases resume once the review is finished. Your coins were not changed."
        case .notForSale:
            return "This item is not for sale. Your coins were not changed."
        }
    }

    /// Short banner text for the Studio when purchases are closed.
    var bannerText: String {
        switch self {
        case .accountUnderReview:
            return "Purchases resume once your coin balance review is finished. You can try every item for free."
        default:
            return "Studio purchases are temporarily unavailable. You can try every item for free."
        }
    }
}

enum CommerceGateDecision: Equatable {
    case open
    case closed(CommerceClosedReason)

    var isOpen: Bool { self == .open }
}

/// What kind of coin purchase is being gated.
enum CommerceKind: Equatable {
    /// Cosmetic Studio item / bundle (`purchase_economy_item` / `purchase_economy_bundle`).
    case cosmetic
    /// Pre-1.2.0 shop item on the authoritative path (`purchase_economy_item`).
    case authoritativeShop
    /// Pre-1.2.0 shop item bought with local coins (legacy economy).
    case legacyShop
}

/// Pure rules of contract §1 (unit-tested row by row).
enum CommercePolicy {
    /// Studio purchase: ALL of compiled Studio flag, compiled authoritative
    /// capability, a fresh policy for the CURRENT uid (the caller re-fetches it
    /// immediately before the purchase), mode authoritative, the cosmetic
    /// switch on and the account accepted.
    static func cosmeticPurchase(studioCompiled: Bool, authoritativeCompiled: Bool, uid: String?,
                                 snapshot: ClientPolicySnapshot?, now: Date) -> CommerceGateDecision {
        guard studioCompiled else { return .closed(.studioDisabled) }
        guard authoritativeCompiled else { return .closed(.capabilityMissing) }
        switch authoritativeShopPurchase(authoritativeCompiled: true, uid: uid, snapshot: snapshot, now: now) {
        case .closed(let reason): return .closed(reason)
        case .open:
            return snapshot?.policy.cosmeticPurchasesEnabled == true ? .open : .closed(.cosmeticPurchasesDisabled)
        }
    }

    /// Coin-shop purchase on the authoritative path (any server catalog item).
    static func authoritativeShopPurchase(authoritativeCompiled: Bool, uid: String?,
                                          snapshot: ClientPolicySnapshot?, now: Date) -> CommerceGateDecision {
        guard authoritativeCompiled else { return .closed(.capabilityMissing) }
        guard let uid, !uid.isEmpty else { return .closed(.noAccount) }
        guard let snapshot, snapshot.belongs(to: uid), snapshot.isFresh(now: now) else {
            return .closed(.policyUnavailable)
        }
        switch snapshot.policy.economyMode {
        case .legacy:        return .closed(.economyNotActive)
        case .activating:    return .closed(.economyTransition)
        case .contained:     return .closed(.economyContained)
        case .authoritative: break
        }
        guard snapshot.policy.accountStatus == .accepted else { return .closed(.accountUnderReview) }
        return .open
    }

    /// Local (legacy) coin purchase of a pre-1.2.0 shop item. A binary without
    /// the authoritative capability keeps the pre-1.2.0 behaviour exactly (no
    /// network). With the capability, the server must confirm `legacy` for
    /// this uid right now, and an account that has seen the authoritative
    /// economy never buys locally again.
    static func legacyShopPurchase(authoritativeCompiled: Bool, uid: String?, hasSeenAuthoritative: Bool,
                                   snapshot: ClientPolicySnapshot?, now: Date) -> CommerceGateDecision {
        guard authoritativeCompiled else { return .open }
        guard !hasSeenAuthoritative else { return .closed(.legacyEconomyRetired) }
        guard let uid, !uid.isEmpty else { return .closed(.noAccount) }
        guard let snapshot, snapshot.belongs(to: uid), snapshot.isFresh(now: now) else {
            return .closed(.policyUnavailable)
        }
        switch snapshot.policy.economyMode {
        case .legacy:        return .open
        case .activating:    return .closed(.economyTransition)
        case .contained:     return .closed(.economyContained)
        case .authoritative: return .closed(.legacyEconomyRetired)
        }
    }

    /// Which coin path runs grants / spends for this account (fail closed):
    /// - no capability compiled in: legacy (pre-1.2.0, unchanged);
    /// - sticky marker, or a policy for this uid in a post-cutover mode:
    ///   authoritative (outbox, server RPCs);
    /// - a FRESH `legacy` policy for this uid and no marker: legacy;
    /// - anything else (no policy yet, offline launch, stale, `activating`,
    ///   marker unreadable before first unlock without a fresh legacy answer):
    ///   undetermined. Nothing is credited locally; grants are queued / held
    ///   and settled once the server's answer is known.
    static func coinPath(authoritativeCompiled: Bool, hasSeenAuthoritative: Bool,
                         snapshot: ClientPolicySnapshot?, uid: String?, now: Date) -> EconomyCoinPath {
        guard authoritativeCompiled else { return .legacy }
        if hasSeenAuthoritative { return .authoritative }
        guard let snapshot, snapshot.belongs(to: uid) else { return .undetermined }
        if snapshot.policy.economyMode.isPostCutover { return .authoritative }
        if snapshot.policy.economyMode == .legacy, snapshot.isFresh(now: now) { return .legacy }
        return .undetermined
    }

    static func usesAuthoritativePath(authoritativeCompiled: Bool, hasSeenAuthoritative: Bool,
                                      snapshot: ClientPolicySnapshot?, uid: String?,
                                      now: Date = Date()) -> Bool {
        coinPath(authoritativeCompiled: authoritativeCompiled, hasSeenAuthoritative: hasSeenAuthoritative,
                 snapshot: snapshot, uid: uid, now: now) != .legacy
    }
}

/// The coin path for the signed-in account (see `CommercePolicy.coinPath`).
enum EconomyCoinPath: Equatable {
    case legacy
    case authoritative
    /// Server answer unknown: no local credit, no local spend.
    case undetermined
}

/// `minSupportedBuild` UX (never a security boundary).
enum AppUpdateRequirement: Equatable {
    case none
    /// This build is below the server's minimum supported build. Gameplay
    /// keeps working; the player is told to update from the App Store.
    case updateRequired(versionLabel: String?)

    /// App Store page of PerfectTap (App Apple ID 6760975737).
    static let appStoreURL = URL(string: "https://apps.apple.com/app/id6760975737")!

    static func evaluate(policy: ClientPolicy?, bundleBuild: Int?) -> AppUpdateRequirement {
        guard let minimum = policy?.minSupportedBuild, let bundleBuild, bundleBuild < minimum else { return .none }
        let label = policy?.minSupportedVersionLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        return .updateRequired(versionLabel: (label?.isEmpty ?? true) ? nil : label)
    }

    /// CFBundleVersion as an integer (nil when absent or not an integer).
    static var currentBundleBuild: Int? {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
            .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    var title: String { "Update required" }

    var message: String {
        guard case .updateRequired(let label) = self else { return "" }
        let version = label.map { "version \($0)" } ?? "the latest version"
        return "Please update PerfectTap to \(version) from the App Store. You can keep playing while you update; newer features may need the latest version."
    }
}
