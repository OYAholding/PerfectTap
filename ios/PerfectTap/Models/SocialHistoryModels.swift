import Foundation

// Server contracts of migrations 20261204110000 (scores) and 20261204120000
// (social). All values come from the server; nothing here is computed from
// self-reported counters.

enum FriendshipState: String, Decodable, Equatable {
    case friend, none
    case pendingOut = "pending_out"
    case pendingIn = "pending_in"
    /// The caller blocked this player.
    case blocked
    /// This player blocked the caller: no identity, no actions.
    case unavailable
    case deleted

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = FriendshipState(rawValue: raw) ?? .none
    }
}

enum ServerDate {
    private static let fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let plain = ISO8601DateFormatter()

    static func parse(_ value: String?) -> Date? {
        guard var s = value, !s.isEmpty else { return nil }
        if s.contains(" ") && !s.contains("T") { s = s.replacingOccurrences(of: " ", with: "T") }
        return fractional.date(from: s) ?? plain.date(from: s)
    }
}

/// W/L/T over verified completed matches only (server definition, plan R3).
struct DuelRecord: Decodable, Equatable {
    let wins: Int
    let losses: Int
    let ties: Int
    let verifiedMatches: Int
    let unverifiedMatches: Int
    /// W / (W + L + T); nil until there is at least one verified match.
    let winRate: Double?

    static let empty = DuelRecord(wins: 0, losses: 0, ties: 0, verifiedMatches: 0, unverifiedMatches: 0, winRate: nil)

    enum CodingKeys: String, CodingKey {
        case wins, losses, ties
        case verifiedMatches = "verified_matches"
        case unverifiedMatches = "unverified_matches"
        case winRate = "win_rate"
    }
}

/// Firebase-era counters: shown on their own line, never mixed into ratios.
struct LegacyDuelCounters: Decodable, Equatable {
    let wins: Int
    let losses: Int
}

struct DuelRecordResponse: Decodable, Equatable {
    let uid: String
    let verified: DuelRecord
    let legacy: LegacyDuelCounters?
    let multiplayerBest: Int?

    enum CodingKeys: String, CodingKey {
        case uid, verified, legacy
        case multiplayerBest = "multiplayer_best"
    }
}

struct MatchOpponent: Decodable, Equatable {
    let uid: String?
    let username: String?
    let avatar: String?
    let deleted: Bool
    let unavailable: Bool

    enum CodingKeys: String, CodingKey { case uid, username, avatar, deleted, unavailable }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        uid = try c.decodeIfPresent(String.self, forKey: .uid)?.lowercased()
        username = try c.decodeIfPresent(String.self, forKey: .username)
        avatar = try c.decodeIfPresent(String.self, forKey: .avatar)
        deleted = try c.decodeIfPresent(Bool.self, forKey: .deleted) ?? false
        unavailable = try c.decodeIfPresent(Bool.self, forKey: .unavailable) ?? false
    }

    var displayName: String {
        if unavailable { return "Player unavailable" }
        if deleted { return username ?? "Deleted player" }
        return username ?? "Player"
    }
}

struct MatchHistoryEntry: Decodable, Identifiable, Equatable {
    enum Outcome: String, Decodable { case win, loss, tie }

    let duelId: String
    let mode: String
    let completedAt: Date?
    let myScore: Int
    let opponentScore: Int
    let verified: Bool
    let outcome: Outcome
    let opponent: MatchOpponent
    let friendshipState: FriendshipState
    let canRematch: Bool
    let canAddFriend: Bool

    var id: String { duelId }

    enum CodingKeys: String, CodingKey {
        case duelId = "duel_id", mode, outcome, opponent, verified
        case completedAt = "completed_at"
        case myScore = "my_score", opponentScore = "opponent_score"
        case friendshipState = "friendship_state"
        case canRematch = "can_rematch", canAddFriend = "can_add_friend"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        duelId = try c.decode(String.self, forKey: .duelId).lowercased()
        mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? "duel"
        completedAt = ServerDate.parse(try c.decodeIfPresent(String.self, forKey: .completedAt))
        myScore = try c.decodeIfPresent(Int.self, forKey: .myScore) ?? 0
        opponentScore = try c.decodeIfPresent(Int.self, forKey: .opponentScore) ?? 0
        verified = try c.decodeIfPresent(Bool.self, forKey: .verified) ?? false
        outcome = try c.decode(Outcome.self, forKey: .outcome)
        opponent = try c.decode(MatchOpponent.self, forKey: .opponent)
        friendshipState = try c.decodeIfPresent(FriendshipState.self, forKey: .friendshipState) ?? .none
        canRematch = try c.decodeIfPresent(Bool.self, forKey: .canRematch) ?? false
        canAddFriend = try c.decodeIfPresent(Bool.self, forKey: .canAddFriend) ?? false
    }
}

struct RecentPlayer: Decodable, Identifiable, Equatable {
    let uid: String
    let username: String
    let avatar: String
    let level: Int
    let lastPlayedAt: Date?
    let matches: Int
    let friendshipState: FriendshipState
    let headToHead: DuelRecord
    let canRematch: Bool

    var id: String { uid }

    enum CodingKeys: String, CodingKey {
        case uid, username, avatar, level, matches
        case lastPlayedAt = "last_played_at"
        case friendshipState = "friendship_state"
        case headToHead = "head_to_head"
        case canRematch = "can_rematch"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        uid = try c.decode(String.self, forKey: .uid).lowercased()
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        avatar = try c.decodeIfPresent(String.self, forKey: .avatar) ?? "default"
        level = try c.decodeIfPresent(Int.self, forKey: .level) ?? 1
        lastPlayedAt = ServerDate.parse(try c.decodeIfPresent(String.self, forKey: .lastPlayedAt))
        matches = try c.decodeIfPresent(Int.self, forKey: .matches) ?? 0
        friendshipState = try c.decodeIfPresent(FriendshipState.self, forKey: .friendshipState) ?? .none
        headToHead = try c.decodeIfPresent(DuelRecord.self, forKey: .headToHead) ?? .empty
        canRematch = try c.decodeIfPresent(Bool.self, forKey: .canRematch) ?? false
    }
}

struct HeadToHead: Decodable, Equatable {
    let opponent: String
    let record: DuelRecord
    let recent: [MatchHistoryEntry]
    /// The server's view of the relationship (single source of truth for actions).
    let friendshipState: FriendshipState?

    enum CodingKeys: String, CodingKey {
        case opponent, record, recent
        case friendshipState = "friendship_state"
    }
}

struct PlayerSearchResult: Decodable, Identifiable, Equatable {
    let uid: String
    let username: String
    let avatar: String
    let level: Int
    let friendshipState: FriendshipState

    var id: String { uid }

    enum CodingKeys: String, CodingKey {
        case uid, username, avatar, level
        case friendshipState = "friendship_state"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        uid = try c.decode(String.self, forKey: .uid).lowercased()
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        avatar = try c.decodeIfPresent(String.self, forKey: .avatar) ?? "default"
        level = try c.decodeIfPresent(Int.self, forKey: .level) ?? 1
        friendshipState = try c.decodeIfPresent(FriendshipState.self, forKey: .friendshipState) ?? .none
    }
}

struct BlockedPlayer: Decodable, Identifiable, Equatable {
    let uid: String
    let username: String
    let avatar: String

    var id: String { uid }
}

/// Every best of the signed-in player, per layer (server `get_my_bests`).
/// Keys are GameMode.bestScoreKey values (best_classic, best_tinywindow, ...).
struct PlayerBests: Decodable, Equatable {
    let environment: String
    let seasonId: String?
    let weekId: String?
    /// Self-reported personal records (monotonic on the server; never competitive).
    let personal: [String: Int]
    /// Server-verified personal bests (single-use session + plausibility).
    let verified: [String: Int]
    /// Firebase-era history.
    let legacy: [String: Int]
    let season: [String: Int]
    let week: [String: Int]
    let multiplayerBest: Int?
    let lastScore: Int?

    enum CodingKeys: String, CodingKey {
        case environment, personal, verified, legacy, season, week
        case seasonId = "season_id", weekId = "week_id"
        case multiplayerBest = "multiplayer_best"
        case lastScore = "last_score"
    }

    private struct LastScore: Decodable { let score: Int? }

    init(environment: String = "Production", seasonId: String? = nil, weekId: String? = nil,
         personal: [String: Int] = [:], verified: [String: Int] = [:], legacy: [String: Int] = [:],
         season: [String: Int] = [:], week: [String: Int] = [:], multiplayerBest: Int? = nil, lastScore: Int? = nil) {
        self.environment = environment; self.seasonId = seasonId; self.weekId = weekId
        self.personal = personal; self.verified = verified; self.legacy = legacy
        self.season = season; self.week = week; self.multiplayerBest = multiplayerBest; self.lastScore = lastScore
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        environment = try c.decodeIfPresent(String.self, forKey: .environment) ?? "Production"
        seasonId = try c.decodeIfPresent(String.self, forKey: .seasonId)
        weekId = try c.decodeIfPresent(String.self, forKey: .weekId)
        personal = try c.decodeIfPresent([String: Int].self, forKey: .personal) ?? [:]
        verified = try c.decodeIfPresent([String: Int].self, forKey: .verified) ?? [:]
        legacy = try c.decodeIfPresent([String: Int].self, forKey: .legacy) ?? [:]
        season = try c.decodeIfPresent([String: Int].self, forKey: .season) ?? [:]
        week = try c.decodeIfPresent([String: Int].self, forKey: .week) ?? [:]
        multiplayerBest = try c.decodeIfPresent(Int.self, forKey: .multiplayerBest)
        let last = (try? c.decodeIfPresent(LastScore.self, forKey: .lastScore)) ?? nil
        lastScore = last?.score
    }
}

/// Where a displayed best comes from (the label shown next to it).
enum BestSource: Equatable {
    case verified
    case firebase
    case unverified
}

struct DisplayedBest: Equatable {
    let score: Int
    let source: BestSource
}

enum BestResolver {
    /// Best of one mode for the Home screen: the highest of the device copy,
    /// the server's personal record, the verified best and the Firebase best,
    /// labelled with its provenance. Only an exact verified value earns "verified".
    static func resolve(key: String, local: Int, bests: PlayerBests?) -> DisplayedBest? {
        let verified = bests?.verified[key] ?? 0
        let legacy = bests?.legacy[key] ?? 0
        let personal = bests?.personal[key] ?? 0
        let top = max(local, verified, legacy, personal)
        guard top > 0 else { return nil }
        if verified == top { return DisplayedBest(score: top, source: .verified) }
        if legacy == top { return DisplayedBest(score: top, source: .firebase) }
        return DisplayedBest(score: top, source: .unverified)
    }
}

/// Last profile sync outcome, so a silent server refusal (e.g. username_taken
/// after a lost session) is surfaced instead of stopping sync invisibly.
@MainActor
final class ProfileSyncMonitor: ObservableObject {
    static let shared = ProfileSyncMonitor()
    @Published private(set) var failureCode: String?

    func recordSuccess() { if failureCode != nil { failureCode = nil } }
    func recordFailure(code: String) {
        // A planned, temporary refusal never hides a real one.
        if code == "economy_transition", let current = failureCode, current != code { return }
        failureCode = code
    }
    /// Account changed: the previous account's sync state does not apply.
    func reset() { failureCode = nil }

    var needsAttention: Bool {
        guard let code = failureCode else { return false }
        return code != "economy_transition"   // a planned, temporary refusal
    }
}

/// Raised when the server reports that a StoreKit purchase belongs to another
/// environment than this account (owner decision 2026-12-03). The purchase is
/// kept for support review and never credited here.
@MainActor
final class PurchaseEnvironmentNotice: ObservableObject {
    static let shared = PurchaseEnvironmentNotice()
    @Published var isPresented = false

    static let message = "This purchase was made in a test environment that doesn't match this game account, so it wasn't added. It's kept for review and you won't lose it. Use the account the purchase belongs to, or contact support."

    private static let storeKey = "perfecttap_purchase_environment_mismatches"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private func key(_ transactionID: UInt64, _ uid: String) -> String { "\(uid.lowercased()):\(transactionID)" }

    /// Remembers (on disk) that this transaction does not belong to this
    /// account's environment, and alerts once per transaction and account.
    func markMismatch(transactionID: UInt64, uid: String) {
        var seen = Set(defaults.stringArray(forKey: Self.storeKey) ?? [])
        guard seen.insert(key(transactionID, uid)).inserted else { return }
        defaults.set(Array(seen.suffix(500)), forKey: Self.storeKey)
        isPresented = true
    }

    func isMismatched(transactionID: UInt64, uid: String) -> Bool {
        (defaults.stringArray(forKey: Self.storeKey) ?? []).contains(key(transactionID, uid))
    }
}
