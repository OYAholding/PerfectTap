import Foundation
import os

// MARK: - Player Profile (mirrors Firestore document + local UserDefaults cache)
struct PlayerProfile: Codable {
    var uid: String = ""
    var username: String = ""
    var avatar: String = "default"
    var coins: Int = 0
    var level: Int = 1
    var xp: Int = 0

    // Best scores per mode
    var bestClassic: Int = 0
    var bestEndless: Int = 0
    var bestTimed: Int = 0
    var bestSudden: Int = 0
    var bestComboFrenzy: Int = 0

    // Social
    var friendCode: String = ""
    var friends: [String] = []   // array of UIDs

    // Cosmetics
    var ownedItems: [String] = []
    var equippedTheme: String = "default"
    var equippedAvatar: String = "default"
    var equippedTapFX: String = "fx_default"
    var equippedTrail: String = "trail_none"
    var equippedBadge: String = ""
    /// Cosmetic Studio loadout as synced with the server (`equipped_cosmetics`,
    /// docs/cosmetics/LOADOUT_SYNC_CONTRACT.md): slot rawValue → item id,
    /// defaults omitted. nil = no value known (old local profiles, a server
    /// copy without the key): the per-account local loadout is kept and the
    /// key is not sent, so the stored server value is kept too. Optional so
    /// every profile saved by an older build still decodes. Selecting only:
    /// ownership always comes from `ownedItems`.
    var equippedCosmetics: [String: String]? = nil

    // Season pass
    var seasonXP: Int = 0
    var seasonTier: Int = 0
    var seasonPremium: Bool = false
    var seasonAdProgress: Int = 0          // number of completed rewarded ads toward premium unlock
    var seasonClaimedTiers: [Int] = []     // tier IDs whose rewards have been granted
    /// Season number (`SeasonSchedule.number`) the season fields above belong
    /// to. nil = written by a build before seasonal reset (1.1.x / early 1.2):
    /// adopted as the current season without a reset.
    var seasonProgressNumber: Int? = nil

    // Daily rewards
    var dailyRewardStreak: Int = 0
    var dailyRewardLastClaim: String = ""   // ISO date string

    // Quests (stored as JSON string for Firestore flexibility)
    var questsJSON: String = "{}"

    // Achievements (array of achievement IDs)
    var achievements: [String] = []
    // Challenge completion state (separate from achievements)
    var completedChallenges: [String] = []

    // Stats
    var stats: PlayerStats = PlayerStats()

    // Score history (last 10 classic games)
    var scoreHistory: [ScoreEntry] = []

    // Active challenge
    var activeChallenge: String = ""

    // Score boost
    var boost: ScoreBoost? = nil

    // No-ads flag
    var noAds: Bool = false

    // Revive tracking: number of revives used today (anti-abuse)
    var revivesUsedToday: Int = 0
    var lastReviveDate: String = ""   // ISO date string "yyyy-MM-dd"

    // Generic best scores for new modes (keyed by GameMode.bestScoreKey)
    var bestScoresExtra: [String: Int] = [:]

    static func canonicalAvatarID(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "default" { return "avatar_default" }
        return trimmed
    }

    var socialAvatarID: String {
        Self.canonicalAvatarID(equippedAvatar.isEmpty ? avatar : equippedAvatar)
    }

    private static let legacyChallengeIDs: Set<String> = Set((1...10).map { "c\($0)" })

    mutating func normalizeAndMigrate() {
        // Canonicalize avatar storage and keep legacy `avatar` in sync with equipped avatar.
        let canonical = Self.canonicalAvatarID(equippedAvatar.isEmpty ? avatar : equippedAvatar)
        equippedAvatar = canonical
        avatar = canonical

        // Migrate legacy challenge IDs that were previously mixed into achievements.
        let legacyCompletions = achievements.filter { Self.legacyChallengeIDs.contains($0) }
        if !legacyCompletions.isEmpty {
            var seen = Set(completedChallenges)
            for id in legacyCompletions where seen.insert(id).inserted {
                completedChallenges.append(id)
            }
            achievements.removeAll { Self.legacyChallengeIDs.contains($0) }
        }

        foldBaseKeysOutOfExtras()
        applySeasonRollover(currentSeason: SeasonSchedule.current().number)
    }

    /// Keys of the five modes that have typed best fields.
    static let baseBestKeys: Set<String> = ["best_classic", "best_endless", "best_timed", "best_sudden", "best_combofrenzy"]

    /// Heals profiles saved by 1.1.x: a base-mode key in `bestScoresExtra` is
    /// folded into its typed field (never lowering it) and removed, so it can
    /// never be encoded over the real best again.
    mutating func foldBaseKeysOutOfExtras() {
        for key in Self.baseBestKeys {
            guard let stale = bestScoresExtra.removeValue(forKey: key) else { continue }
            switch key {
            case "best_classic":     bestClassic = max(bestClassic, stale)
            case "best_endless":     bestEndless = max(bestEndless, stale)
            case "best_timed":       bestTimed = max(bestTimed, stale)
            case "best_sudden":      bestSudden = max(bestSudden, stale)
            case "best_combofrenzy": bestComboFrenzy = max(bestComboFrenzy, stale)
            default: break
            }
        }
    }

    /// Seasonal reset (owner decision RC, 2026-11-27): when a new season
    /// starts, season XP, tier, claimed tiers, ad progress and the ad-unlocked
    /// premium track start over. Coins, owned items (including cosmetics and
    /// historical season rewards), achievements, challenges and lifetime
    /// stats are untouched. Only rolls forward: a device clock set back to an
    /// earlier season never wipes progress. Returns true when it reset.
    @discardableResult
    mutating func applySeasonRollover(currentSeason: Int) -> Bool {
        guard let stored = seasonProgressNumber else {
            seasonProgressNumber = currentSeason
            return false
        }
        guard currentSeason > stored else { return false }
        seasonXP = 0
        seasonTier = 0
        seasonClaimedTiers = []
        seasonAdProgress = 0
        seasonPremium = false
        seasonProgressNumber = currentSeason
        return true
    }

    func bestScore(for mode: GameMode) -> Int {
        switch mode {
        case .classic:     return bestClassic
        case .endless:     return bestEndless
        case .timed:       return bestTimed
        case .suddenDeath: return bestSudden
        case .comboFrenzy: return bestComboFrenzy
        default:
            let key = mode.bestScoreKey
            return key.isEmpty ? 0 : (bestScoresExtra[key] ?? 0)
        }
    }

    mutating func updateBestScore(_ score: Int, for mode: GameMode) {
        switch mode {
        case .classic:     if score > bestClassic     { bestClassic = score }
        case .endless:     if score > bestEndless     { bestEndless = score }
        case .timed:       if score > bestTimed       { bestTimed = score }
        case .suddenDeath: if score > bestSudden      { bestSudden = score }
        case .comboFrenzy: if score > bestComboFrenzy { bestComboFrenzy = score }
        default:
            let key = mode.bestScoreKey
            guard !key.isEmpty else { return }
            if score > (bestScoresExtra[key] ?? 0) { bestScoresExtra[key] = score }
        }
    }
}

struct PlayerStats: Codable {
    var totalGames: Int = 0
    var duelWins: Int = 0
    var duelLosses: Int = 0
    var duelTies: Int = 0
    var totalCoinsEarned: Int = 0
    var perfectTaps: Int = 0
    var highestCombo: Int = 0
}

struct ScoreEntry: Codable, Identifiable {
    var id: String = UUID().uuidString
    var score: Int
    var date: String   // ISO date
}

struct ScoreBoost: Codable {
    var value: Double   // e.g. 2.0 for 2×
    var used: Bool
    var games: Int
}

// MARK: - UserDefaults persistence
extension PlayerProfile {
    private static let key = "perfecttap_player_profile"

    /// In-memory copy of the last loaded/saved profile. `load()` was called
    /// 50+ times across views (several per screen, inside view initialisers)
    /// and each call decoded the full JSON blob on the main thread. UserDefaults
    /// stays the persistent store; this only avoids re-decoding the same bytes.
    /// Every write goes through `save()` / `clearSaved()`, which keep it in sync.
    private enum Cache {
        case unknown
        case value(PlayerProfile?)
    }
    private static let cache = OSAllocatedUnfairLock<Cache>(uncheckedState: .unknown)

    static func load() -> PlayerProfile? {
        if case .value(let cached) = cache.withLockUnchecked({ $0 }) { return cached }
        let decoded: PlayerProfile? = {
            guard let data = UserDefaults.standard.data(forKey: key),
                  var profile = try? JSONDecoder().decode(PlayerProfile.self, from: data)
            else { return nil }
            profile.normalizeAndMigrate()
            return profile
        }()
        cache.withLockUnchecked { $0 = .value(decoded) }
        return decoded
    }

    func save() {
        var normalized = self
        normalized.normalizeAndMigrate()
        if let data = try? JSONEncoder().encode(normalized) {
            UserDefaults.standard.set(data, forKey: PlayerProfile.key)
            PlayerProfile.cache.withLockUnchecked { $0 = .value(normalized) }
        }
    }

    /// Removes the saved profile (account deletion / sign-out cleanup).
    static func clearSaved() {
        UserDefaults.standard.removeObject(forKey: key)
        cache.withLockUnchecked { $0 = .value(nil) }
    }

    /// Test hook: forget the in-memory copy so the next load re-reads UserDefaults.
    static func resetCacheForTesting() {
        cache.withLockUnchecked { $0 = .unknown }
    }
}
