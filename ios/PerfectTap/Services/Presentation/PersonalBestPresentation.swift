import Foundation

// MARK: - PersonalBestPresentation (PerfectTap 1.2.1 G, plan §10 "שיא")
//
// Texts for the personal-best notice on Game Over. The value is always the
// STORED best of the round's mode (`PlayerProfile.bestScore(for:)`, read after
// GameViewModel saved the round), never the round score copied blindly, and
// always names the mode, so "Best 455"-style confusion between modes (1.2.0
// root cause, see player-data audit) cannot come back through this notice.
//
// Owner decision 2026-12-18 (REVISE): a real record opens a full celebration
// (crown, count-up, difference, particles, sound, gentle haptic; any tap closes
// it). "Real" means the round beat an EXISTING best, on this device and in the
// server copy when Home has loaded it. The first score ever in a mode has no
// previous best to beat, so it keeps only the inline Game Over badge.

/// Server-side bests as last loaded, kept per account so it also works offline.
/// Keeps a fresh install from celebrating a score below the player's real record.
@MainActor
enum KnownServerBests {
    static var defaults = UserDefaults.standard

    private static func storageKey(_ uid: String) -> String { "pt_known_server_bests_v1.\(uid.lowercased())" }

    static func record(_ bests: PlayerBests, uid: String?) {
        guard let uid else { return }
        var values: [String: Int] = [:]
        for layer in [bests.personal, bests.verified, bests.legacy] {
            values.merge(layer) { max($0, $1) }
        }
        defaults.set(values, forKey: storageKey(uid))
    }

    /// Loads and records the signed-in account's bests. Not tied to any screen,
    /// so leaving Home at once does not lose the answer.
    static func refresh() async -> PlayerBests? {
        let uid = Backend.shared.currentUID
        guard let loaded = await Backend.shared.loadMyBests(), Backend.shared.currentUID == uid else { return nil }
        record(loaded, uid: uid)
        return loaded
    }

    /// Best to beat in `mode`: the higher of the device and server copies. 0 while
    /// the server copy was never loaded on this device: the real record is unknown,
    /// so nothing may claim to beat it.
    static func bestToBeat(for mode: GameMode, local: Int, uid: String?) -> Int {
        guard let uid else { return local }   // no account: the device is the only record
        guard let known = defaults.dictionary(forKey: storageKey(uid)) as? [String: Int] else { return 0 }
        return max(local, known[mode.bestScoreKey] ?? 0)
    }
}

enum PersonalBestPresentation {

    /// Badge only when the round set a new best in a scored mode with a real stored value.
    static func shouldShow(isNewBest: Bool, mode: GameMode, storedBest: Int) -> Bool {
        isNewBest && mode.trackScore && storedBest > 0
    }

    static func badgeTitle(mode: GameMode) -> String {
        "NEW \(mode.modeLabel) BEST"
    }

    static func valueText(_ storedBest: Int) -> String {
        storedBest.formatted()   // grouped digits, like the Game Over score
    }

    static func accessibilityLabel(mode: GameMode, storedBest: Int) -> String {
        "New personal best in \(mode.displayName): \(storedBest)"
    }

    static func celebration(mode: GameMode, storedBest: Int, previousBest: Int) -> CelebrationModel {
        let gain = storedBest - previousBest
        return CelebrationModel(
            eyebrow: "Personal best",
            title: "New \(mode.displayName) best!",
            value: valueText(storedBest),
            detail: "Previous best: \(valueText(previousBest))",
            artImageName: ArtResolver.imageName(.crownBest),   // nil until approved (O3)
            systemImage: "crown.fill",
            dismissTitle: "Continue",
            accessibilitySummary: "\(accessibilityLabel(mode: mode, storedBest: storedBest)). "
                + "\(gain) more than your previous best of \(previousBest).",
            countUp: min(previousBest, storedBest)...storedBest,
            highlight: "+\(gain.formatted()) over your previous best",
            particles: true,
            dismissOnTap: true)
    }

    /// The celebration for a finished round, or nil when it set no real record.
    static func request(for result: GameResult, storedBest: Int, stamp: AccountStamp) -> PresentationRequest? {
        guard shouldShow(isNewBest: result.isNewBest, mode: result.mode, storedBest: storedBest),
              result.previousBest > 0, result.score > result.previousBest, result.score == storedBest else { return nil }
        return PresentationRequest(
            key: key(resultID: result.id),
            content: .celebration(celebration(mode: result.mode, storedBest: storedBest, previousBest: result.previousBest)),
            stamp: stamp, feedback: .personalBest)
    }

    /// Dedupe key: one notice per finished round.
    static func key(resultID: UUID) -> String { "personal-best:\(resultID.uuidString.lowercased())" }
}
