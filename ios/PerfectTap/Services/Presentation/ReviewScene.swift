#if DEBUG
import Foundation

// MARK: - Review scenes (owner-review screenshots, 1.2.1)
//
// `-PTUITestReviewScene <name>` opens one REAL production screen through the
// normal router, with sample data from ReviewSceneBackend. Only active together
// with `-PTUITestOfflineBackend`; compiled out of Release. Popups have their own
// argument (`-PTUITestPresentationSample`, PresentationReviewSamples).
//
// gameOver*, dailyRewards and seasonPass also write sample progress to this
// simulator's local profile, because those screens read it from there.

enum ReviewScene: String, CaseIterable {
    case friends, friendsEmpty, friendDetail
    case duelLobbyWaiting, duelLobbyJoined
    case duelWin, duelLoss, duelTie
    case leaderboard, leaderboardError, leaderboardEmpty
    case gameOverLevelUp, gameOverAchievements, gameOverDuel
    case dailyRewards, seasonPass

    static let launchArgument = "-PTUITestReviewScene"

    static func requested(_ arguments: [String] = ProcessInfo.processInfo.arguments) -> ReviewScene? {
        guard arguments.contains("-PTUITestOfflineBackend"),
              let index = arguments.firstIndex(of: launchArgument), index + 1 < arguments.count else { return nil }
        return ReviewScene(rawValue: arguments[index + 1])
    }

    var duelOutcome: Duel.DuelResult? {
        switch self {
        case .duelWin: return .win
        case .duelLoss: return .loss
        case .duelTie: return .tie
        default: return nil
        }
    }

    @MainActor
    var route: AppRoute {
        switch self {
        case .friends, .friendsEmpty: return .friends
        case .friendDetail: return .friendDetail(ReviewSceneSamples.maya.uid)
        case .duelLobbyWaiting, .duelLobbyJoined: return .duelLobby
        case .duelWin, .duelLoss, .duelTie: return .duelResults
        case .leaderboard, .leaderboardError, .leaderboardEmpty: return .leaderboard
        case .gameOverLevelUp, .gameOverAchievements, .gameOverDuel:
            return .gameOver(ReviewSceneSamples.gameResult(self))
        case .dailyRewards: return .dailyRewards
        case .seasonPass: return .seasonPass
        }
    }
}

@MainActor
enum ReviewSceneLauncher {
    private static var started = false

    static func startIfRequested(router: AppRouter) {
        guard !started, let scene = ReviewScene.requested() else { return }
        started = true
        Task { @MainActor in
            // Wait for Home: authenticated, tutorial finished, nothing pushed (max ~90 s).
            for _ in 0..<180 {
                if AuthViewModel.shared.authState == .authenticated, router.path.isEmpty,
                   UserDefaults.standard.bool(forKey: "perfecttap_tutorial_done") { break }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            ReviewSceneSamples.seedProfile(for: scene)
            if scene.duelOutcome != nil {
                DuelContext.save(duelId: ReviewSceneSamples.duelID, role: .host, mode: .duel)
            }
            (Backend.shared as? ReviewSceneBackend)?.deliversSocialRows = true
            router.push(scene.route)
        }
    }
}

// MARK: - Sample data

enum ReviewSceneSamples {
    struct Player {
        let uid: String, name: String, avatar: String, level: Int, best: Int
    }

    private static func player(_ n: Int, _ name: String, _ avatar: String, _ level: Int, _ best: Int) -> Player {
        Player(uid: "00000000-0000-4000-8000-0000000001" + String(format: "%02d", n),
               name: name, avatar: avatar, level: level, best: best)
    }

    static let maya = player(1, "Maya", "avatar_dragon", 12, 4070)
    static let noam = player(2, "Noam", "avatar_king", 9, 3310)
    static let dana = player(3, "Dana", "avatar_unicorn", 15, 5280)
    static let lior = player(4, "Lior", "avatar_robot", 4, 1240)
    static let adi = player(5, "Adi", "avatar_alien", 7, 2150)
    static let tal = player(6, "Tal", "avatar_wizard", 21, 7420)
    static let gal = player(7, "Gal", "avatar_ninja", 3, 860)
    static let shir = player(8, "Shir", "avatar_cool", 6, 1990)
    static let omer = player(9, "Omer", "avatar_devil", 11, 3905)
    static let yael = player(10, "Yael", "avatar_default", 2, 540)
    static let players = [maya, noam, dana, lior, adi, tal, gal, shir, omer, yael]
    static let friends = [maya, dana, tal, omer, lior]

    static let duelID = "00000000-0000-4000-8000-000000000201"
    static let duelCode = "K7M2QX"

    static let leaderboard = players.enumerated().map {
        LeaderboardEntry(username: $1.name, score: 9800 - $0 * 640, avatar: $1.avatar)
    }

    static func profile(_ player: Player) -> PlayerProfile {
        var p = PlayerProfile()
        p.uid = player.uid
        p.username = player.name
        p.avatar = player.avatar
        p.equippedAvatar = player.avatar
        p.equippedTheme = "fire"
        p.equippedBadge = "badge_pro"
        p.level = player.level
        p.bestClassic = player.best
        p.bestEndless = player.best / 2
        p.stats.totalGames = player.level * 14
        p.stats.perfectTaps = player.level * 120
        p.stats.highestCombo = 10 + player.level
        return p
    }

    // MARK: Requests and invites

    private static func request(_ id: String, from: Player?, to: Player?, me: String) -> FriendRequest {
        var r = FriendRequest()
        r.id = id
        r.fromUID = from?.uid ?? me; r.fromUsername = from?.name ?? ""; r.fromAvatar = from?.avatar ?? "default"
        r.toUID = to?.uid ?? me; r.toUsername = to?.name ?? ""; r.toAvatar = to?.avatar ?? "default"
        return r
    }
    static func incomingRequests(me: String) -> [FriendRequest] {
        [request("review-in-1", from: noam, to: nil, me: me), request("review-in-2", from: shir, to: nil, me: me)]
    }
    static func outgoingRequests(me: String) -> [FriendRequest] {
        [request("review-out-1", from: nil, to: adi, me: me), request("review-out-2", from: nil, to: yael, me: me)]
    }

    private static func invite(_ id: String, from: Player?, to: Player?, mode: GameMode, me: String) -> DuelInvitation {
        var i = DuelInvitation()
        i.id = id
        i.duelId = id + "-duel"
        i.fromUID = from?.uid ?? me; i.fromUsername = from?.name ?? ""; i.fromAvatar = from?.avatar ?? "default"
        i.toUID = to?.uid ?? me; i.toUsername = to?.name ?? ""; i.toAvatar = to?.avatar ?? "default"
        i.mode = mode
        i.expiresAt = Date().addingTimeInterval(600)
        return i
    }
    static func incomingInvites(me: String) -> [DuelInvitation] {
        [invite("review-duel-in", from: maya, to: nil, mode: .classic, me: me)]
    }
    static func outgoingInvites(me: String) -> [DuelInvitation] {
        [invite("review-duel-out", from: nil, to: dana, mode: .rush, me: me)]
    }

    // MARK: Server JSON (these models are Decodable only)

    private static func decode<T: Decodable>(_ json: Any) -> T {
        do { return try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: json)) }
        catch { preconditionFailure("Bad review sample: \(error)") }
    }
    private static func date(hoursAgo: Double) -> String {
        ISO8601DateFormatter().string(from: Date().addingTimeInterval(-hoursAgo * 3600))
    }
    private static func record(_ wins: Int, _ losses: Int, _ ties: Int, unverified: Int = 0) -> [String: Any] {
        let total = wins + losses + ties
        return ["wins": wins, "losses": losses, "ties": ties, "verified_matches": total,
                "unverified_matches": unverified, "win_rate": Double(wins) / Double(max(1, total))]
    }
    private static func match(_ n: Int, _ player: Player, _ outcome: String, _ mine: Int, _ theirs: Int,
                              mode: GameMode, state: String, hoursAgo: Double) -> [String: Any] {
        ["duel_id": "review-match-\(n)", "mode": mode.rawValue, "completed_at": date(hoursAgo: hoursAgo),
         "my_score": mine, "opponent_score": theirs, "verified": true, "outcome": outcome,
         "opponent": ["uid": player.uid, "username": player.name, "avatar": player.avatar],
         "friendship_state": state, "can_rematch": true, "can_add_friend": state == "none"]
    }

    static var history: [MatchHistoryEntry] {
        decode([match(1, maya, "win", 1840, 1520, mode: .duel, state: "friend", hoursAgo: 2),
                match(2, gal, "loss", 960, 1310, mode: .classic, state: "none", hoursAgo: 26),
                match(3, dana, "tie", 2100, 2100, mode: .rush, state: "friend", hoursAgo: 75)])
    }

    private static func recent(_ player: Player, state: String, hoursAgo: Double,
                               _ w: Int, _ l: Int, _ t: Int) -> [String: Any] {
        ["uid": player.uid, "username": player.name, "avatar": player.avatar, "level": player.level,
         "last_played_at": date(hoursAgo: hoursAgo), "matches": w + l + t, "friendship_state": state,
         "head_to_head": record(w, l, t), "can_rematch": true]
    }
    static var recentPlayers: [RecentPlayer] {
        decode([recent(maya, state: "friend", hoursAgo: 2, 3, 1, 0),
                recent(gal, state: "none", hoursAgo: 26, 0, 1, 0),
                recent(dana, state: "friend", hoursAgo: 75, 2, 2, 1),
                recent(noam, state: "pending_in", hoursAgo: 120, 1, 0, 0),
                recent(adi, state: "pending_out", hoursAgo: 190, 0, 2, 0)])
    }

    static func duelRecord(uid: String) -> DuelRecordResponse {
        decode(["uid": uid, "verified": record(18, 9, 3), "multiplayer_best": 2640])
    }
    static func headToHead(uid: String) -> HeadToHead {
        decode(["opponent": uid, "record": record(3, 1, 1), "friendship_state": "friend",
                "recent": [match(1, maya, "win", 1840, 1520, mode: .duel, state: "friend", hoursAgo: 2),
                           match(4, maya, "loss", 1105, 1390, mode: .rush, state: "friend", hoursAgo: 50),
                           match(5, maya, "tie", 1500, 1500, mode: .classic, state: "friend", hoursAgo: 98)]])
    }

    // MARK: Duels

    static func duel(_ scene: ReviewScene, me: String) -> Duel? {
        let local = PlayerProfile.load() ?? PlayerProfile()
        var d = Duel()
        d.id = duelID
        d.code = duelCode
        d.hostId = me
        d.hostName = local.username
        d.hostAvatar = local.equippedAvatar
        func join(_ guest: Player) { d.guestId = guest.uid; d.guestName = guest.name; d.guestAvatar = guest.avatar }
        switch scene {
        case .duelLobbyWaiting: d.status = .waiting
        case .duelLobbyJoined: join(maya); d.status = .inProgress
        case .duelWin: join(maya); d.status = .completed; d.hostScore = 1840; d.guestScore = 1520
        case .duelLoss: join(gal); d.status = .completed; d.hostScore = 960; d.guestScore = 1310   // not a friend yet
        case .duelTie: join(dana); d.status = .completed; d.hostScore = 2100; d.guestScore = 2100
        default: return nil
        }
        return d
    }

    // MARK: Game Over

    static func gameResult(_ scene: ReviewScene) -> GameResult {
        switch scene {
        case .gameOverAchievements:
            let ids = ["score_2000", "combo_20", "perfect_100"]
            return GameResult(score: 2460, maxCombo: 24, mode: .classic, coinsEarned: 38, xpEarned: 120, leveledUp: nil,
                              newAchievements: Achievement.all.filter { ids.contains($0.id) }, isNewBest: false)
        case .gameOverDuel:
            return GameResult(score: 1840, maxCombo: 17, mode: .duel, coinsEarned: 25, xpEarned: 90, leveledUp: nil,
                              newAchievements: [], isNewBest: false, isDuelSession: true)
        default:
            return GameResult(score: 3120, maxCombo: 31, mode: .classic, coinsEarned: 45, xpEarned: 160, leveledUp: 8,
                              newAchievements: [], isNewBest: false)
        }
    }

    // MARK: Local progress

    static func utcDay(daysAgo: Int = 0) -> String {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date().addingTimeInterval(-Double(daysAgo) * 86_400))
    }

    @MainActor
    static func seedProfile(for scene: ReviewScene) {
        var p = PlayerProfile.load() ?? PlayerProfile()
        switch scene {
        case .gameOverLevelUp, .gameOverAchievements, .gameOverDuel:
            p.level = 8; p.xp = 70; p.bestClassic = 4070
        case .dailyRewards:
            // Days 1-3 claimed, day 4 can be claimed, days 5-7 still locked.
            p.dailyRewardStreak = 3; p.dailyRewardLastClaim = utcDay(daysAgo: 1)
        case .seasonPass:
            // Tier 1 claimed, tier 2 can be claimed, tier 3 and up locked.
            p.seasonProgressNumber = SeasonSchedule.current().number
            p.seasonXP = GameConfig.seasonXPPerTier * 2 + 120; p.seasonTier = 2; p.seasonClaimedTiers = [1]
            p.seasonPremium = false; p.seasonAdProgress = 1
        default: return
        }
        p.save()
    }
}
#endif
