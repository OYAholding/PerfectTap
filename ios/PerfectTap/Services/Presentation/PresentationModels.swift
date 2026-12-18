import Foundation

// MARK: - Presentation models (PerfectTap 1.2.1, plan §10)
//
// Value types describing WHAT to show. PresentationCenter decides WHEN; the
// views in Components/Presentation decide HOW. Button actions are closures run
// only after an explicit user tap (never automatically), and only while the
// request's account stamp is still current.

enum PresentationPriority: Int, Comparable, CaseIterable {
    case low = 0, medium = 1, high = 2
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

enum PresentationKind: String, CaseIterable {
    case toast, banner, actionCard, modal, celebration

    var defaultPriority: PresentationPriority {
        switch self {
        case .toast: return .low
        case .banner, .actionCard, .celebration: return .medium
        case .modal: return .high
        }
    }
}

/// Status of a message. Always rendered as icon + text, never colour alone.
enum PresentationTone: String, CaseIterable {
    case success, info, warning, error, neutral

    var systemImage: String {
        switch self {
        case .success: return "checkmark.circle.fill"
        case .info:    return "info.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error:   return "xmark.octagon.fill"
        case .neutral: return "bell.fill"
        }
    }

    /// Spoken prefix so the tone is not conveyed by colour/icon only.
    var accessibilityPrefix: String? {
        switch self {
        case .warning: return "Warning"
        case .error:   return "Error"
        default:       return nil
        }
    }
}

/// What to do while `GameplaySafety.isProtected` (plan §10 column 5).
enum ProtectedPolicy: Equatable {
    /// Keep it queued and show it after the round (re-validated first if a
    /// revalidation closure is given).
    case queue
    /// Discard it (e.g. "invite declined/expired" toasts).
    case drop
}

struct PresentationButton {
    enum Role: Equatable { case primary, secondary, destructive, cancel }

    let title: String
    var role: Role = .primary
    var accessibilityLabel: String? = nil
    /// Runs after the user taps, after the presentation is dismissed.
    var action: @MainActor () -> Void = {}
}

struct ToastModel {
    var message: String
    var tone: PresentationTone = .info
}

struct BannerModel {
    var title: String
    var message: String? = nil
    var tone: PresentationTone = .info
    var action: PresentationButton? = nil
}

struct ActionCardModel {
    struct Expiry: Equatable {
        let startsAt: Date
        let expiresAt: Date
    }

    var eyebrow: String? = nil
    var title: String
    var subtitle: String? = nil
    /// Avatar id rendered with `AvatarView` (nil + `showsAvatar` = default art).
    var avatarID: String? = nil
    var showsAvatar: Bool = true
    var tone: PresentationTone? = nil
    /// Draws the countdown ring around the avatar.
    var expiry: Expiry? = nil
    var primary: PresentationButton
    var secondary: PresentationButton? = nil
    /// Non-destructive close ("Later", F-W2-1): rendered as a close button and
    /// the VoiceOver escape action. It only removes the card from the screen;
    /// nothing is sent to the server, the item stays in its list (Friends,
    /// Duels) and the same key is not shown again this session epoch.
    var dismiss: PresentationButton? = nil
    /// One VoiceOver sentence for the whole card (falls back to the texts).
    var accessibilitySummary: String? = nil
}

struct ModalModel {
    var title: String
    var message: String? = nil
    var confirm: PresentationButton
    /// Cancel is the default / escape action.
    var cancel: PresentationButton = PresentationButton(title: "Cancel", role: .cancel)
    /// false = one-button acknowledgement (E1: summaries); escape still runs `cancel`.
    var showsCancel: Bool = true
}

struct CelebrationModel {
    var eyebrow: String? = nil
    var title: String
    /// Large numeric / hero text (score, coins); also plain text for VoiceOver.
    var value: String? = nil
    var detail: String? = nil
    /// Approved art asset name (B3); falls back to `systemImage`.
    var artImageName: String? = nil
    var systemImage: String? = "trophy.fill"
    var dismissTitle: String = "Continue"
    var accessibilitySummary: String? = nil
    /// Counts the shown number up over this range, then ends on `value`'s number
    /// (skipped with Reduce Motion / effects not Full).
    var countUp: ClosedRange<Int>? = nil
    /// Short highlighted line under the value, e.g. "+115 over your previous best".
    var highlight: String? = nil
    /// One short burst; only at EffectsLevel Full without Reduce Motion.
    var particles: Bool = false
    /// Tapping anywhere closes it at once (the button and escape always do).
    var dismissOnTap: Bool = false
}

enum PresentationContent {
    case toast(ToastModel)
    case banner(BannerModel)
    case actionCard(ActionCardModel)
    case modal(ModalModel)
    case celebration(CelebrationModel)

    var kind: PresentationKind {
        switch self {
        case .toast: return .toast
        case .banner: return .banner
        case .actionCard: return .actionCard
        case .modal: return .modal
        case .celebration: return .celebration
        }
    }

    /// Text posted as a VoiceOver announcement when shown (never while protected).
    var announcement: String {
        func join(_ parts: [String?]) -> String {
            parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ". ")
        }
        switch self {
        case .toast(let m):
            return join([m.tone.accessibilityPrefix, m.message])
        case .banner(let m):
            return join([m.tone.accessibilityPrefix, m.title, m.message])
        case .actionCard(let m):
            return m.accessibilitySummary ?? join([m.eyebrow, m.title, m.subtitle])
        case .modal(let m):
            return join([m.title, m.message])
        case .celebration(let m):
            return m.accessibilitySummary ?? join([m.eyebrow, m.title, m.value, m.detail])
        }
    }
}

struct PresentationRequest: Identifiable {
    let id = UUID()
    /// Dedupe key: one live request per key (row id, duel id, event key …).
    let key: String
    var content: PresentationContent
    var priority: PresentationPriority
    /// Account + epoch this request belongs to (captured when the event arose).
    var stamp: AccountStamp
    var expiresAt: Date?
    var whileProtected: ProtectedPolicy
    /// Show even while `GameplaySafety.isBusy` (default: wait).
    var allowWhileBusy: Bool
    var feedback: FeedbackEvent?
    /// If set, also deduped across launches via PresentedEventStore (per account).
    var persistentKey: String?
    /// Run right before display (after protection ends). false = discard.
    var revalidate: (@MainActor () async -> Bool)?
    /// Auto-dismiss after this many seconds (nil = kind default; toasts 3 s / 4 s with VoiceOver).
    var dwell: TimeInterval?

    init(key: String,
         content: PresentationContent,
         stamp: AccountStamp,
         priority: PresentationPriority? = nil,
         expiresAt: Date? = nil,
         whileProtected: ProtectedPolicy? = nil,
         allowWhileBusy: Bool = false,
         feedback: FeedbackEvent? = nil,
         persistentKey: String? = nil,
         dwell: TimeInterval? = nil,
         revalidate: (@MainActor () async -> Bool)? = nil) {
        self.key = key
        self.content = content
        self.stamp = stamp
        self.priority = priority ?? content.kind.defaultPriority
        self.expiresAt = expiresAt
        self.whileProtected = whileProtected ?? (content.kind == .toast ? .drop : .queue)
        self.allowWhileBusy = allowWhileBusy
        self.feedback = feedback
        self.persistentKey = persistentKey
        self.dwell = dwell
        self.revalidate = revalidate
    }

    var kind: PresentationKind { content.kind }

    func isExpired(at date: Date) -> Bool {
        guard let expiresAt else { return false }
        return expiresAt <= date
    }
}
