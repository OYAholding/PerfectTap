import Foundation

// Pure presentation rules for the social screens (Friends, Player Profile,
// Duel Results). Everything shown comes from the server; nothing here computes
// a record from self-reported counters. Kept free of SwiftUI so it is unit tested
// (SocialPresentationTests).

/// What a row/profile offers for a player, derived from the server's friendship state.
enum SocialFriendAction: Equatable {
    case addFriend      // state == .none
    case requested      // .pendingOut (no action, label only)
    case accept         // .pendingIn
    case friends        // .friend
    case unblock        // .blocked (the caller blocked them)
    case unavailable    // .unavailable / .deleted: no identity, no actions
}

/// Buttons on the Player Profile, in display order.
enum PlayerProfileAction: Equatable {
    case addFriend
    case requested
    case accept
    case inviteToDuel
    case removeFriend
    case block
    case unblock
}

enum SocialPresentation {

    // MARK: Records

    /// "W–L–T" with en dashes, e.g. "3–1–0".
    static func recordText(_ record: DuelRecord) -> String {
        "\(record.wins)–\(record.losses)–\(record.ties)"
    }

    /// Win rate as a whole percent ("67%"); "—" until there is a verified match.
    static func winRateText(_ winRate: Double?) -> String {
        guard let rate = winRate, rate.isFinite else { return "—" }
        let clamped = min(max(rate, 0), 1)
        return "\(Int((clamped * 100).rounded()))%"
    }

    /// Unverified matches line; nil when there are none.
    static func unverifiedText(_ count: Int) -> String? {
        guard count > 0 else { return nil }
        return count == 1 ? "1 unverified match" : "\(count) unverified matches"
    }

    /// Firebase-era counters on their own line; nil when the server sent none.
    static func legacyText(_ legacy: LegacyDuelCounters?) -> String? {
        guard let legacy else { return nil }
        return "Firebase era: \(legacy.wins)–\(legacy.losses)"
    }

    static func outcomeText(_ outcome: MatchHistoryEntry.Outcome) -> String {
        switch outcome {
        case .win: return "Win"
        case .loss: return "Loss"
        case .tie: return "Tie"
        }
    }

    // MARK: Friendship

    static func friendAction(for state: FriendshipState) -> SocialFriendAction {
        switch state {
        case .none: return .addFriend
        case .pendingOut: return .requested
        case .pendingIn: return .accept
        case .friend: return .friends
        case .blocked: return .unblock
        case .unavailable, .deleted: return .unavailable
        }
    }

    static func profileActions(for state: FriendshipState) -> [PlayerProfileAction] {
        switch state {
        case .friend: return [.inviteToDuel, .removeFriend, .block]
        case .none: return [.addFriend, .block]
        case .pendingOut: return [.requested, .block]
        case .pendingIn: return [.accept, .block]
        case .blocked: return [.unblock]
        case .unavailable, .deleted: return []
        }
    }

    /// Friendship state for a uid from the lists the client already loads
    /// (there is no single "relationship" RPC). Blocked wins over everything.
    static func deriveFriendshipState(
        uid: String,
        friendUIDs: [String],
        incomingFromUIDs: [String],
        outgoingToUIDs: [String],
        blockedUIDs: [String]
    ) -> FriendshipState {
        let id = uid.lowercased()
        func has(_ list: [String]) -> Bool { list.contains { $0.lowercased() == id } }
        if has(blockedUIDs) { return .blocked }
        if has(friendUIDs) { return .friend }
        if has(incomingFromUIDs) { return .pendingIn }
        if has(outgoingToUIDs) { return .pendingOut }
        return .none
    }

    // MARK: Match history

    struct HistoryRow: Equatable {
        let name: String
        let canOpenProfile: Bool
        let showRematch: Bool
        let showAddFriend: Bool
        let showUnverifiedTag: Bool
        let scoreText: String
        let outcomeText: String
    }

    static func historyRow(_ entry: MatchHistoryEntry) -> HistoryRow {
        let opponent = entry.opponent
        let hidden = opponent.unavailable || opponent.deleted
            || entry.friendshipState == .unavailable || entry.friendshipState == .deleted
        let name: String
        if opponent.unavailable || entry.friendshipState == .unavailable {
            name = "Player unavailable"
        } else if opponent.deleted || entry.friendshipState == .deleted {
            name = "Deleted player"
        } else {
            name = opponent.username ?? "Player"
        }
        let hasUID = !(opponent.uid ?? "").isEmpty
        return HistoryRow(
            name: name,
            canOpenProfile: !hidden && hasUID,
            showRematch: !hidden && entry.canRematch,
            showAddFriend: !hidden && hasUID && entry.canAddFriend,
            showUnverifiedTag: !entry.verified,
            scoreText: "\(entry.myScore.formatted()) – \(entry.opponentScore.formatted())",
            outcomeText: outcomeText(entry.outcome)
        )
    }

    /// Appends a page, dropping duplicates (a match can straddle a page edge).
    static func mergeHistory(_ existing: [MatchHistoryEntry], page: [MatchHistoryEntry]) -> [MatchHistoryEntry] {
        var seen = Set(existing.map(\.id))
        var merged = existing
        for entry in page where seen.insert(entry.id).inserted {
            merged.append(entry)
        }
        return merged
    }

    /// `before:` cursor for the next page: the last completedAt loaded.
    static func historyCursor(_ entries: [MatchHistoryEntry]) -> Date? {
        entries.last(where: { $0.completedAt != nil })?.completedAt
    }

    // MARK: Search

    /// Mirrors the server rule `^[a-z0-9_]{3,20}$` (after lowercasing).
    static func normalizedSearchQuery(_ raw: String) -> String? {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard (3...20).contains(q.count),
              q.range(of: "^[a-z0-9_]+$", options: .regularExpression) != nil else { return nil }
        return q
    }
}

/// Which actions a result screen may offer for an opponent, from the server's
/// friendship state (nil = unknown or unavailable ⇒ none).
enum SocialActionRules {
    static func canRematch(_ state: FriendshipState?) -> Bool {
        switch state {
        case .friend?, .none?, .pendingOut?, .pendingIn?: return true
        default: return false
        }
    }
}
