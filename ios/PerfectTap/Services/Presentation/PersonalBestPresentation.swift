import Foundation

// MARK: - PersonalBestPresentation (PerfectTap 1.2.1 G, plan §10 "שיא")
//
// Texts for the personal-best notice on Game Over. The value is always the
// STORED best of the round's mode (`PlayerProfile.bestScore(for:)`, read after
// GameViewModel saved the round), never the round score copied blindly, and
// always names the mode, so "Best 455"-style confusion between modes (1.2.0
// root cause, see player-data audit) cannot come back through this notice.
//
// Game Over keeps the inline, non-blocking badge (a blocking celebration would
// cover HOME / PLAY AGAIN on every first round, which is always a new best).
// `celebration(...)` is the PresentationCenter model for the same event
// (concept 3), used by the DEBUG review samples and available if the owner
// wants the modal form.

enum PersonalBestPresentation {

    /// Badge only when the round set a new best in a scored mode with a real stored value.
    static func shouldShow(isNewBest: Bool, mode: GameMode, storedBest: Int) -> Bool {
        isNewBest && mode.trackScore && storedBest > 0
    }

    static func badgeTitle(mode: GameMode) -> String {
        "NEW \(mode.modeLabel) BEST"
    }

    static func valueText(_ storedBest: Int) -> String {
        String(storedBest)   // same plain digits as the Game Over score
    }

    static func accessibilityLabel(mode: GameMode, storedBest: Int) -> String {
        "New personal best in \(mode.displayName): \(storedBest)"
    }

    static func celebration(mode: GameMode, storedBest: Int) -> CelebrationModel {
        CelebrationModel(
            eyebrow: "Personal best",
            title: "New \(mode.displayName) best!",
            value: valueText(storedBest),
            detail: "Your best in \(mode.displayName) is now \(valueText(storedBest)).",
            artImageName: ArtResolver.imageName(.crownBest),   // nil until approved (O3)
            systemImage: "trophy.fill",
            dismissTitle: "Continue",
            accessibilitySummary: accessibilityLabel(mode: mode, storedBest: storedBest))
    }

    /// Dedupe key: one notice per finished round.
    static func key(resultID: UUID) -> String { "personal-best:\(resultID.uuidString.lowercased())" }
}
