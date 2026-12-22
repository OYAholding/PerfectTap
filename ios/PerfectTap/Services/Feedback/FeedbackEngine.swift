import UIKit

// MARK: - FeedbackEngine (PerfectTap 1.2.1, plan §10 "feedback" column)
//
// UI feedback for presentations (invitation, success, reward …). Wraps the
// existing HapticsEngine (pre-warmed generators, Settings → Haptics toggle) and
// SoundEngine (Settings → Sound toggle). The audio session and the gameplay
// tap/miss pipeline are NOT touched: gameplay keeps calling HapticsEngine and
// SoundEngine directly.
//
// Rules:
//   - Nothing plays while `GameplaySafety.isProtected` (round, full-screen ad,
//     system sheet). The call is dropped, never deferred.
//   - EffectsLevel `.off` mutes the UI stings (haptics follow their own toggle).

enum FeedbackEvent: String, CaseIterable {
    case invitation, success, cancel, confirm, warning, error, achievement, reward, selection, personalBest
}

@MainActor
protocol FeedbackPlaying: AnyObject {
    /// Plays `event` if allowed. Returns true when something was played.
    @discardableResult func play(_ event: FeedbackEvent) -> Bool
}

@MainActor
final class FeedbackEngine: FeedbackPlaying {

    static let shared = FeedbackEngine()

    enum Haptic: Equatable {
        case impact(UIImpactFeedbackGenerator.FeedbackStyle)
        case notification(UINotificationFeedbackGenerator.FeedbackType)
        case selection
    }

    private let isProtected: @MainActor () -> Bool
    private let effectsLevel: () -> EffectsLevel
    private let hapticsEnabled: () -> Bool
    private let playHaptic: @MainActor (Haptic) -> Void
    private let playSound: @MainActor (SoundType) -> Void

    init(isProtected: @escaping @MainActor () -> Bool = { GameplaySafety.shared.isProtected },
         effectsLevel: @escaping () -> EffectsLevel = { EffectsLevel.stored },
         hapticsEnabled: @escaping () -> Bool = {
             UserDefaults.standard.object(forKey: "perfecttap_haptics") as? Bool ?? true
         },
         playHaptic: @escaping @MainActor (Haptic) -> Void = FeedbackEngine.liveHaptic,
         playSound: @escaping @MainActor (SoundType) -> Void = { SoundEngine.shared.play($0) }) {
        self.isProtected = isProtected
        self.effectsLevel = effectsLevel
        self.hapticsEnabled = hapticsEnabled
        self.playHaptic = playHaptic
        self.playSound = playSound
    }

    @discardableResult
    func play(_ event: FeedbackEvent) -> Bool {
        guard !isProtected() else { return false }
        var played = false
        if hapticsEnabled() {
            playHaptic(Self.haptic(for: event))
            played = true
        }
        if effectsLevel() != .off, let sound = Self.sound(for: event) {
            // SoundEngine applies the Settings → Sound toggle itself.
            playSound(sound)
            played = true
        }
        return played
    }

    static func haptic(for event: FeedbackEvent) -> Haptic {
        switch event {
        case .invitation:          return .impact(.medium)
        case .cancel:              return .impact(.light)
        case .confirm:             return .impact(.rigid)
        case .reward, .personalBest: return .impact(.soft)
        case .success, .achievement: return .notification(.success)
        case .warning:             return .notification(.warning)
        case .error:               return .notification(.error)
        case .selection:           return .selection
        }
    }

    /// Only the moments that already have a sting in SoundEngine.
    static func sound(for event: FeedbackEvent) -> SoundType? {
        switch event {
        case .reward:      return .dailyReward
        case .achievement, .personalBest: return .challengeComplete
        default:           return nil
        }
    }

    static func liveHaptic(_ haptic: Haptic) {
        switch haptic {
        case .impact(let style):
            // Pre-warmed pool; also honours the Haptics toggle.
            HapticsEngine.shared.impact(style)
        case .notification(let type):
            UINotificationFeedbackGenerator().notificationOccurred(type)
        case .selection:
            UISelectionFeedbackGenerator().selectionChanged()
        }
    }
}
