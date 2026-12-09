import Foundation
import UserNotifications

// MARK: - 1.2.1 push: opening / foreground handling (V3 §11.4-11.5)
//
// A push never presents anything by itself. Its payload only says WHICH row to
// look at; the row is re-fetched through RLS and shown by SocialInbox via the
// PresentationCenter (queued while a round is protected), with the same dedupe
// key as the Realtime card (`duel-invite:<id>`, `duel-accepted:<id>`,
// `friend-request:<id>`).
//
// Opening rule (R16, §11.5): no session, a different account, or a
// recipient_hint that is not THIS device's binding for the CURRENT account →
// nothing is shown and the notification is discarded.

enum PushOpenOutcome: Equatable {
    case presented          // enqueued (or already showing/queued)
    case deferred           // cold launch: replayed when the UI is up
    case unavailable        // row gone / expired / no longer pending → toast
    case dropped(PushDropReason)
}

enum PushDropReason: Equatable {
    case disabled, malformed, noSession, wrongRecipient, staleAccount
}

/// SocialInbox side of a push open (faked in tests).
@MainActor
protocol PushOpenHandling: AnyObject {
    func presentFromPush(kind: PushKind, sourceID: String, stamp: AccountStamp) async -> PushOpenOutcome
}

@MainActor
final class NotificationRouter {

    static let shared = NotificationRouter()

    private let isEnabled: () -> Bool
    private let session: AccountSession
    private let bindingID: (String?) -> String?
    private let removeDelivered: ([String]) -> Void
    /// Resolved lazily: the SocialInbox exists once the app UI is up.
    var handler: (@MainActor () -> PushOpenHandling?)?

    init(isEnabled: @escaping () -> Bool = { FeatureFlags.pushEnabled },
         session: AccountSession? = nil,
         bindingID: ((String?) -> String?)? = nil,
         removeDelivered: (([String]) -> Void)? = nil,
         handler: (@MainActor () -> PushOpenHandling?)? = nil) {
        self.isEnabled = isEnabled
        self.session = session ?? .shared
        self.bindingID = bindingID ?? { PushRegistrar.shared.bindingID(for: $0) }
        self.removeDelivered = removeDelivered ?? { ids in
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
        }
        self.handler = handler
    }

    /// Foreground arrival: never a system banner/sound/badge for our four
    /// categories (always `[]`, returned at once). The event is routed in-app
    /// instead, where the PresentationCenter respects GameplaySafety.
    func willPresent(_ userInfo: [AnyHashable: Any]) -> UNNotificationPresentationOptions {
        guard isEnabled() else { return [] }
        if PushOpenTarget.parse(userInfo) != nil {
            Task { await self.route(userInfo) }
        }
        return []
    }

    /// The user tapped a notification. On a cold launch the UI (SocialInbox)
    /// may not exist yet: the latest open is kept and replayed by
    /// `handlerDidBecomeAvailable()`; the account checks run at replay time.
    @discardableResult
    func didOpen(_ userInfo: [AnyHashable: Any]) async -> PushOpenOutcome {
        guard isEnabled() else { return .dropped(.disabled) }
        if handler?() == nil, PushOpenTarget.parse(userInfo) != nil {
            pendingOpen = userInfo
            return .deferred
        }
        return await route(userInfo)
    }

    @discardableResult
    func handlerDidBecomeAvailable() async -> PushOpenOutcome? {
        guard let info = pendingOpen, handler?() != nil else { return nil }
        pendingOpen = nil
        return await route(info)
    }

    private var pendingOpen: [AnyHashable: Any]?

    func route(_ userInfo: [AnyHashable: Any]) async -> PushOpenOutcome {
        guard isEnabled() else { return .dropped(.disabled) }
        guard let target = PushOpenTarget.parse(userInfo) else { return .dropped(.malformed) }
        let stamp = session.stamp
        guard let account = stamp.accountID else {
            removeDelivered([target.collapseID])
            return .dropped(.noSession)
        }
        guard let mine = bindingID(account), mine == target.recipientHint else {
            removeDelivered([target.collapseID])
            return .dropped(.wrongRecipient)
        }
        guard let handler = handler?() else { return .dropped(.noSession) }
        let outcome = await handler.presentFromPush(kind: target.kind, sourceID: target.sourceID, stamp: stamp)
        guard session.isCurrent(stamp) else { return .dropped(.staleAccount) }
        removeDelivered([target.collapseID])
        return outcome
    }
}

/// UNUserNotificationCenter delegate; installed only when the flag is on.
final class NotificationCenterDelegateAdapter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationCenterDelegateAdapter()

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let info = notification.request.content.userInfo
        Task { @MainActor in completionHandler(NotificationRouter.shared.willPresent(info)) }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        Task { @MainActor in
            await NotificationRouter.shared.didOpen(info)
            completionHandler()
        }
    }
}
