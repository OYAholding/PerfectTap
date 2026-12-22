import Combine
import Foundation

// MARK: - SocialInbox (PerfectTap 1.2.1, plan §8.4, §10; D1)
//
// Turns the existing Realtime social listeners into PresentationCenter
// requests. Server rows only: every item comes from a RealtimeQueryListener
// reload (RLS-filtered SELECT) or an existing RPC; nothing is built from push
// text or guesses.
//
//   event                              kind         priority  while protected
//   incoming duel invite / rematch     action card  high      queue + revalidate (row status, expires_at)
//   our invite accepted ("Play Now")   action card  high      queue + revalidate (loadDuel → readyToPlay)
//   our invite declined / expired      toast        low       dropped
//   incoming friend request            action card  medium    queue + revalidate (still pending)
//   our friend request accepted        toast        low       queue
//
// Card lifetime (F-W2-1). Incoming invite and friend-request cards carry a
// non-destructive close ("Later") next to Accept / Decline: it only removes
// the card; nothing is sent, the row stays in the Friends lists (where Accept /
// Decline remain), and the key is not shown again this session epoch. A new
// row (new invite, new request) has a new key and is shown normally. Both cards
// also leave the screen on their own after `cardDwell` on screen (x2 with
// VoiceOver), with the same effect as "Later", so a card the player ignores
// never blocks the queue: whatever waits behind it (reward toasts, IAP credits,
// the update modal) follows. A friend request waits at most
// `friendRequestQueueLifetime` in the queue (it has no server expiry); after
// that it is only in the Friends list. The "Play Now" card keeps its "Later"
// secondary and its invite expiry (unchanged).
//
// Dedupe key: "<kind>:<row id>". The center keeps one live request per key and
// does not show a key twice per session epoch, so Realtime redeliveries (every
// event and every resubscribe reloads the full list) are absorbed.
//
// Account scoped: listeners carry the stamp captured when they were created.
// On every account switch (including logout and sign-out without a remount)
// they are removed and recreated for the new uid; deliveries for an old stamp
// are ignored. Nothing here navigates on its own: launches only run from a
// button tap, through DuelInviteLauncher.

@MainActor
final class SocialInbox {

    enum Keys {
        static func duelInvite(_ id: String) -> String { "duel-invite:\(id)" }
        static func duelAccepted(_ id: String) -> String { "duel-accepted:\(id)" }
        /// Guest: accepted, not played yet.
        static func duelReady(_ id: String) -> String { "duel-ready:\(id)" }
        static func duelDeclined(_ id: String) -> String { "duel-declined:\(id)" }
        static func duelExpired(_ id: String) -> String { "duel-expired:\(id)" }
        static func friendRequest(_ id: String) -> String { "friend-request:\(id)" }
        static func friendAccepted(_ id: String) -> String { "friend-accepted:\(id)" }
    }

    /// Time a social card stays on screen before it steps aside (F-W2-1).
    static let cardDwell: TimeInterval = 20
    /// Longest a friend-request card may wait in the queue (no server expiry).
    static let friendRequestQueueLifetime: TimeInterval = 10 * 60

    private let backend: SocialInboxBackend
    private let session: AccountSession
    private let center: PresentationCenter
    private let launcher: DuelInviteLauncher
    private let routerProvider: @MainActor () -> AppRouter?
    private let now: () -> Date

    private var listeners: [Any] = []
    /// Stamp the live listeners were created for (nil = none).
    private(set) var listenerStamp: AccountStamp?
    private var switchSubscription: AnyCancellable?
    private var scopedRegistration: AccountScopedRegistration?

    // Per-listener state, reset on every restart.
    private var incomingInviteIDs: Set<String> = []
    private var incomingRequestIDs: Set<String> = []
    private var outgoingInviteStatus: [String: DuelInvitation.Status]?   // nil = no baseline yet
    private var outgoingRequests: [String: FriendRequest]?               // nil = no baseline yet

    /// 1.2.1 push (flag on only): told which delivered notifications
    /// (`<kind>:<source_id>`) no longer matter, so they are removed from the
    /// device's notification list. Best-effort, local only.
    var onPushItemsResolved: (@MainActor ([String]) -> Void)?

    /// Tests / diagnostics: number of listener (re)creations.
    private(set) var restartCount = 0
    var isListening: Bool { !listeners.isEmpty }

    init(backend: SocialInboxBackend,
         session: AccountSession,
         center: PresentationCenter,
         launcher: DuelInviteLauncher,
         router: @escaping @MainActor () -> AppRouter?,
         now: @escaping () -> Date = Date.init) {
        self.now = now
        self.backend = backend
        self.session = session
        self.center = center
        self.launcher = launcher
        self.routerProvider = router
        launcher.onAcceptedNotLaunched = { [weak self] in self?.offerAcceptedDuel($0, stamp: $1) }
    }

    // MARK: Lifecycle

    /// Starts listening for the current account and follows account switches.
    func start() {
        if switchSubscription == nil {
            switchSubscription = session.observeSwitches { [weak self] stamp in
                self?.restart(for: stamp)
            }
        }
        restart(for: session.stamp)
    }

    /// Retries when the listeners could not be created yet (e.g. launched
    /// offline, or the backend uid caught up after the session switch).
    func ensureListening() {
        guard switchSubscription != nil else { return }
        if listenerStamp == session.stamp, isListening { return }
        restart(for: session.stamp)
    }

    func stop() {
        switchSubscription?.cancel()
        switchSubscription = nil
        removeListeners()
    }

    private func restart(for stamp: AccountStamp) {
        removeListeners()
        DuelLocalStateOwner.adopt(accountID: stamp.accountID)
        // Listen only when the backend already reports this account: its
        // Realtime filter is captured at creation and must match the stamp.
        guard session.isCurrent(stamp), let account = stamp.accountID,
              AccountSession.normalize(backend.currentUID) == account else { return }

        restartCount += 1
        listenerStamp = stamp
        let handles: [Any?] = [
            backend.listenIncomingDuelInvitations { [weak self] in self?.handleIncomingInvites($0, stamp: stamp) },
            backend.listenOutgoingDuelInvitations { [weak self] in self?.handleOutgoingInvites($0, stamp: stamp) },
            backend.listenIncomingFriendRequests { [weak self] in self?.handleIncomingRequests($0, stamp: stamp) },
            backend.listenOutgoingFriendRequests { [weak self] in self?.handleOutgoingRequests($0, stamp: stamp) },
        ]
        listeners = handles.compactMap { $0 }
        if listeners.isEmpty {
            listenerStamp = nil
            return
        }
        scopedRegistration = session.registerAccountScoped { [weak self] in self?.removeListeners() }
    }

    private func removeListeners() {
        scopedRegistration?.unregister()
        scopedRegistration = nil
        for listener in listeners { backend.removeListener(listener) }
        listeners = []
        listenerStamp = nil
        incomingInviteIDs = []
        incomingRequestIDs = []
        outgoingInviteStatus = nil
        outgoingRequests = nil
    }

    /// Delivery belongs to the live listeners of the current account.
    private func accepts(_ stamp: AccountStamp) -> Bool {
        listenerStamp == stamp && session.isCurrent(stamp)
    }

    // MARK: Incoming duel invites / rematches

    func handleIncomingInvites(_ invites: [DuelInvitation], stamp: AccountStamp) {
        guard accepts(stamp) else { return }
        // Only rows addressed to this account (RLS already filters; a row for
        // another recipient is treated as gone, never as a card).
        let live = invites.filter {
            $0.status == .pending && !$0.isExpired && Self.isRecipient($0, of: stamp)
        }
        let liveIDs = Set(live.map(\.id))
        let goneInvites = incomingInviteIDs.subtracting(liveIDs)
        for gone in goneInvites {
            center.withdraw(key: Keys.duelInvite(gone))
        }
        if !goneInvites.isEmpty {
            onPushItemsResolved?(goneInvites.flatMap { [PushKind.invite.collapseID(sourceID: $0),
                                                        PushKind.rematch.collapseID(sourceID: $0)] })
        }
        incomingInviteIDs = liveIDs
        for invite in live { center.enqueue(incomingInviteRequest(invite, stamp: stamp)) }
    }

    private func incomingInviteRequest(_ invite: DuelInvitation, stamp: AccountStamp) -> PresentationRequest {
        let name = Self.displayName(invite.fromUsername)
        let mode = invite.mode.displayName
        let backend = self.backend
        let card = ActionCardModel(
            eyebrow: "Duel invite",
            title: name,
            subtitle: "\(mode) duel",
            avatarID: invite.fromAvatar,
            expiry: .init(startsAt: invite.createdAt, expiresAt: invite.expiresAt),
            primary: PresentationButton(title: "Accept", accessibilityLabel: "Accept duel from \(name)") { [weak self] in
                Task { await self?.acceptIncoming(invite, stamp: stamp) }
            },
            secondary: PresentationButton(title: "Decline", role: .secondary,
                                          accessibilityLabel: "Decline duel from \(name)") {
                Task { try? await backend.rejectDuelInvitation(invite) }
            },
            dismiss: Self.laterButton(accessibilityLabel: "Later. The invite stays in Friends"),
            accessibilitySummary: "\(name) invited you to a \(mode) duel")
        return PresentationRequest(
            key: Keys.duelInvite(invite.id), content: .actionCard(card), stamp: stamp,
            priority: .high, expiresAt: invite.expiresAt, whileProtected: .queue,
            feedback: .invitation, dwell: Self.cardDwell,
            revalidate: { [session] in
                // Right before display: the row is still pending, not expired,
                // addressed to the signed-in account, and the backend still
                // reports that account (cancelled / expired / answered on
                // another device → discarded, no stale card).
                guard let row = await backend.loadDuelInvitation(id: invite.id) else { return false }
                guard session.isCurrent(stamp), Self.isRecipient(row, of: stamp),
                      AccountSession.normalize(backend.currentUID) == stamp.accountID else { return false }
                return row.status == .pending && !row.isExpired
            })
    }

    private func acceptIncoming(_ invite: DuelInvitation, stamp: AccountStamp) async {
        guard session.isCurrent(stamp), let router = routerProvider() else { return }
        do {
            let outcome = try await launcher.acceptIncoming(invite, router: router)
            if outcome == .ignored { requeueAfterIgnoredTap(incomingInviteRequest(invite, stamp: stamp)) }
        } catch {
            guard session.isCurrent(stamp) else { return }
            center.enqueue(PresentationRequest(
                key: "duel-accept-failed:\(invite.id):\(UUID().uuidString)",
                content: .toast(ToastModel(message: error.localizedDescription, tone: .error)),
                stamp: stamp, allowWhileBusy: true, feedback: .error))
        }
    }

    /// Accepted on the server while a round started here: the invite is no longer
    /// pending (Friends does not list it), so the duel is offered after the round.
    private func offerAcceptedDuel(_ invite: DuelInvitation, stamp: AccountStamp) {
        guard session.isCurrent(stamp) else { return }
        center.enqueue(guestPlayNowRequest(invite, stamp: stamp))
    }

    private func guestPlayNowRequest(_ invite: DuelInvitation, stamp: AccountStamp) -> PresentationRequest {
        let name = Self.displayName(invite.fromUsername)
        let backend = self.backend
        let launcher = self.launcher
        let session = self.session
        let card = ActionCardModel(
            eyebrow: "Duel ready",
            title: "Your duel with \(name)",
            subtitle: "\(invite.mode.displayName) duel",
            avatarID: invite.fromAvatar,
            tone: .success,
            primary: PresentationButton(title: "Play Now", accessibilityLabel: "Play duel with \(name) now") { [weak self] in
                Task { await self?.playAccepted(invite, stamp: stamp) }
            },
            secondary: PresentationButton(title: "Later", role: .secondary),
            accessibilitySummary: "Your duel with \(name) is ready. Play Now.")
        return PresentationRequest(
            key: Keys.duelReady(invite.id), content: .actionCard(card), stamp: stamp,
            priority: .high, whileProtected: .queue, feedback: .success,
            revalidate: {
                let duel = await backend.loadDuel(duelId: invite.duelId)
                guard session.isCurrent(stamp),
                      AccountSession.normalize(backend.currentUID) == stamp.accountID else { return false }
                // Already opened (its context is saved). A context left by another,
                // finished duel does not matter.
                if DuelContext.load()?.duelId == invite.duelId { return false }
                // Not reachable right now: keep the offer; the tap checks again.
                guard let duel else { return true }
                return launcher.isReadyForGuest(duel)
            })
    }

    private func playAccepted(_ invite: DuelInvitation, stamp: AccountStamp) async {
        guard session.isCurrent(stamp), let router = routerProvider() else { return }
        let outcome = await launcher.launchAccepted(invite, router: router)
        if outcome == .ignored { return requeueAfterIgnoredTap(guestPlayNowRequest(invite, stamp: stamp)) }
        if outcome == .notPlayable { showNotPlayable(invite, stamp: stamp) }
        if outcome == .unreachable, session.isCurrent(stamp) {
            center.enqueue(PresentationRequest(
                key: "duel-unreachable:\(invite.id):\(UUID().uuidString)",
                content: .toast(ToastModel(message: "Couldn't load the duel. Check your connection and try again.", tone: .error)),
                stamp: stamp, priority: .high, whileProtected: .queue, feedback: .error))
            requeueAfterIgnoredTap(guestPlayNowRequest(invite, stamp: stamp))
        }
    }

    // MARK: Outgoing duel invites: accepted ("Play Now"), declined, expired

    func handleOutgoingInvites(_ invites: [DuelInvitation], stamp: AccountStamp) {
        guard accepts(stamp) else { return }
        let previous = outgoingInviteStatus
        var statuses: [String: DuelInvitation.Status] = [:]
        for invite in invites {
            statuses[invite.id] = invite.status
            let before = previous?[invite.id]
            switch invite.status {
            case .accepted:
                if !invite.isExpired,
                   !DuelInviteLaunchReceiptStore.isHandled(inviteId: invite.id, duelId: invite.duelId) {
                    center.enqueue(playNowRequest(invite, stamp: stamp))
                }
            case .rejected where before == .pending:
                center.withdraw(key: Keys.duelAccepted(invite.id))
                center.enqueue(outcomeToast(invite, key: Keys.duelDeclined(invite.id),
                                            message: "\(Self.displayName(invite.toUsername)) declined your duel invite",
                                            stamp: stamp))
            case .expired where before == .pending || before == .accepted:
                center.withdraw(key: Keys.duelAccepted(invite.id))
                center.enqueue(outcomeToast(invite, key: Keys.duelExpired(invite.id),
                                            message: "Your duel invite to \(Self.displayName(invite.toUsername)) expired",
                                            stamp: stamp))
            default:
                // in progress (launched elsewhere), cancelled, history: no card.
                center.withdraw(key: Keys.duelAccepted(invite.id))
            }
            if invite.status != .accepted || invite.isExpired {
                onPushItemsResolved?([PushKind.inviteAccepted.collapseID(sourceID: invite.id)])
            }
        }
        outgoingInviteStatus = statuses
    }

    private func playNowRequest(_ invite: DuelInvitation, stamp: AccountStamp) -> PresentationRequest {
        let name = Self.displayName(invite.toUsername)
        let backend = self.backend
        let launcher = self.launcher
        let session = self.session
        let card = ActionCardModel(
            eyebrow: "Duel accepted",
            title: "\(name) accepted",
            subtitle: "\(invite.mode.displayName) duel",
            avatarID: invite.toAvatar,
            tone: .success,
            expiry: .init(startsAt: invite.createdAt, expiresAt: invite.expiresAt),
            primary: PresentationButton(title: "Play Now", accessibilityLabel: "Play duel with \(name) now") { [weak self] in
                Task { await self?.playNow(invite, stamp: stamp) }
            },
            secondary: PresentationButton(title: "Later", role: .secondary),
            accessibilitySummary: "\(name) accepted your duel invite. Play Now.")
        return PresentationRequest(
            key: Keys.duelAccepted(invite.id), content: .actionCard(card), stamp: stamp,
            priority: .high, expiresAt: invite.expiresAt, whileProtected: .queue,
            feedback: .success,
            revalidate: {
                guard !invite.isExpired else { return false }
                let duel = await backend.loadDuel(duelId: invite.duelId)
                // A late reply must not act for another account.
                guard session.isCurrent(stamp),
                      AccountSession.normalize(backend.currentUID) == stamp.accountID else { return false }
                return DuelContext.load() == nil && launcher.isReadyToPlay(invite, duel: duel)
            })
    }

    private func playNow(_ invite: DuelInvitation, stamp: AccountStamp) async {
        guard session.isCurrent(stamp), let router = routerProvider() else { return }
        let outcome = await launcher.launchOutgoing(invite, router: router)
        if outcome == .ignored { return requeueAfterIgnoredTap(playNowRequest(invite, stamp: stamp)) }
        if outcome == .notPlayable { showNotPlayable(invite, stamp: stamp) }
    }

    private func showNotPlayable(_ invite: DuelInvitation, stamp: AccountStamp) {
        guard session.isCurrent(stamp) else { return }
        center.enqueue(PresentationRequest(
            key: "duel-not-playable:\(invite.id):\(UUID().uuidString)",
            content: .toast(ToastModel(message: "This duel is no longer playable.", tone: .info)),
            stamp: stamp, allowWhileBusy: true, feedback: .cancel))
    }

    /// F-W2-4: a card tap that did nothing (`.ignored`: a round is on the stack,
    /// or another launch for this invite is in flight) must not lose the card
    /// for the rest of the epoch. The tap already dismissed it and its key is
    /// still "presented", so forget the key and queue the card again. Its
    /// revalidation at display time drops it if the duel was launched
    /// meanwhile (receipt / DuelContext) or the invite is no longer pending.
    private func requeueAfterIgnoredTap(_ request: PresentationRequest) {
        guard session.isCurrent(request.stamp) else { return }
        center.forgetPresented(key: request.key)
        center.enqueue(request)
    }

    private func outcomeToast(_ invite: DuelInvitation, key: String, message: String,
                              stamp: AccountStamp) -> PresentationRequest {
        // Toast default: dropped (not queued) while a round is protected.
        PresentationRequest(key: key, content: .toast(ToastModel(message: message, tone: .info)),
                            stamp: stamp, priority: .low, whileProtected: .drop, feedback: .cancel)
    }

    // MARK: Friend requests

    func handleIncomingRequests(_ requests: [FriendRequest], stamp: AccountStamp) {
        guard accepts(stamp) else { return }
        let live = requests.filter { $0.status == .pending }
        let liveIDs = Set(live.map(\.id))
        let goneRequests = incomingRequestIDs.subtracting(liveIDs)
        for gone in goneRequests {
            center.withdraw(key: Keys.friendRequest(gone))
        }
        if !goneRequests.isEmpty {
            onPushItemsResolved?(goneRequests.map { PushKind.friendRequest.collapseID(sourceID: $0) })
        }
        incomingRequestIDs = liveIDs
        for request in live { center.enqueue(friendRequestCard(request, stamp: stamp)) }
    }

    private func friendRequestCard(_ request: FriendRequest, stamp: AccountStamp) -> PresentationRequest {
        let name = Self.displayName(request.fromUsername)
        let backend = self.backend
        let card = ActionCardModel(
            eyebrow: "Friend request",
            title: name,
            subtitle: "wants to be friends",
            avatarID: request.fromAvatar,
            primary: PresentationButton(title: "Accept", accessibilityLabel: "Accept friend request from \(name)") { [weak self] in
                Task { await self?.respond(to: request, accept: true, stamp: stamp) }
            },
            secondary: PresentationButton(title: "Decline", role: .secondary,
                                          accessibilityLabel: "Decline friend request from \(name)") { [weak self] in
                Task { await self?.respond(to: request, accept: false, stamp: stamp) }
            },
            dismiss: Self.laterButton(accessibilityLabel: "Later. The request stays in Friends"),
            accessibilitySummary: "Friend request from \(name)")
        return PresentationRequest(
            key: Keys.friendRequest(request.id), content: .actionCard(card), stamp: stamp,
            priority: .medium, expiresAt: now().addingTimeInterval(Self.friendRequestQueueLifetime),
            whileProtected: .queue, feedback: .invitation, dwell: Self.cardDwell,
            revalidate: {
                await backend.loadIncomingFriendRequests().contains { $0.id == request.id }
            })
    }

    private func respond(to request: FriendRequest, accept: Bool, stamp: AccountStamp) async {
        guard session.isCurrent(stamp) else { return }
        do {
            if accept {
                try await backend.acceptFriendRequest(request)
            } else {
                try await backend.rejectFriendRequest(request)
            }
        } catch {
            guard session.isCurrent(stamp) else { return }
            center.enqueue(PresentationRequest(
                key: "friend-request-failed:\(request.id):\(UUID().uuidString)",
                content: .toast(ToastModel(message: error.localizedDescription, tone: .error)),
                stamp: stamp, allowWhileBusy: true, feedback: .error))
        }
    }

    /// The server lists only pending outgoing requests. One that vanished is
    /// reported as accepted only when that player is now a friend (RPC); other
    /// outcomes are not guessed.
    func handleOutgoingRequests(_ requests: [FriendRequest], stamp: AccountStamp) {
        guard accepts(stamp) else { return }
        let previous = outgoingRequests
        var current: [String: FriendRequest] = [:]
        for request in requests where request.status == .pending { current[request.id] = request }
        outgoingRequests = current
        guard let previous else { return }   // first delivery = baseline
        let vanished = previous.values.filter { current[$0.id] == nil }
        guard !vanished.isEmpty else { return }
        Task { [weak self] in await self?.resolveVanished(vanished, stamp: stamp) }
    }

    private func resolveVanished(_ vanished: [FriendRequest], stamp: AccountStamp) async {
        let friends = Set(await backend.loadFriendUIDs().map { $0.lowercased() })
        guard accepts(stamp) else { return }
        for request in vanished where friends.contains(request.toUID.lowercased()) {
            center.enqueue(PresentationRequest(
                key: Keys.friendAccepted(request.id),
                content: .toast(ToastModel(
                    message: "\(Self.displayName(request.toUsername)) accepted your friend request",
                    tone: .success)),
                stamp: stamp, priority: .low, whileProtected: .queue, feedback: .success))
        }
    }

    // MARK: Helpers

    /// The invite is addressed to the account of `stamp`.
    nonisolated static func isRecipient(_ invite: DuelInvitation, of stamp: AccountStamp) -> Bool {
        guard let account = stamp.accountID else { return false }
        return AccountSession.normalize(invite.toUID) == account
    }

    /// "Later": dismiss only. The center removes the card; no server call.
    static func laterButton(accessibilityLabel: String) -> PresentationButton {
        PresentationButton(title: "Later", role: .cancel, accessibilityLabel: accessibilityLabel)
    }

    /// Usernames are user controlled; shown as plain text, capped.
    static func displayName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "A player" }
        return trimmed.count > 24 ? String(trimmed.prefix(24)) + "…" : trimmed
    }
}

// MARK: - Social screen feedback through PresentationCenter (D1)

/// Result toasts of user actions on the social screens ("Friend request sent!").
@MainActor
enum SocialToast {
    static func show(_ message: String, tone: PresentationTone = .success,
                     center: PresentationCenter = .shared) {
        center.enqueue(PresentationRequest(
            key: "social-toast:\(UUID().uuidString)",
            content: .toast(ToastModel(message: message, tone: tone)),
            stamp: center.currentStamp, allowWhileBusy: true,
            feedback: tone == .success ? .success : nil))
    }
}

/// User-initiated confirmations on the social screens (remove friend, block).
@MainActor
enum SocialConfirm {
    static func show(key: String, _ model: ModalModel, center: PresentationCenter = .shared) {
        center.forgetPresented(key: key)   // the user may ask again later
        center.enqueue(PresentationRequest(
            key: key, content: .modal(model), stamp: center.currentStamp,
            whileProtected: .drop, allowWhileBusy: true, feedback: .warning))
    }
}

// MARK: - 1.2.1 push opens (docs/push/PUSH_1.2.1.md, V3 §11.5)
//
// The notification only names a row. It is re-fetched through RLS, checked
// for the current account, status and expiry, then shown with the SAME request
// builders and dedupe keys as the Realtime path (so a push and a Realtime
// delivery of one event become one card). Nothing is built from push text.

extension SocialInbox: PushOpenHandling {

    func presentFromPush(kind: PushKind, sourceID: String, stamp: AccountStamp) async -> PushOpenOutcome {
        guard session.isCurrent(stamp), let account = stamp.accountID,
              AccountSession.normalize(backend.currentUID) == account else { return .dropped(.staleAccount) }
        let id = sourceID.lowercased()
        switch kind {
        case .invite, .rematch:
            let row = await backend.loadDuelInvitation(id: id)
            guard session.isCurrent(stamp) else { return .dropped(.staleAccount) }
            guard let row, AccountSession.normalize(row.toUID) == account,
                  row.status == .pending, !row.isExpired else {
                return pushUnavailable("This duel invitation is no longer available.", id: id, stamp: stamp)
            }
            return Self.pushOutcome(center.enqueue(incomingInviteRequest(row, stamp: stamp)))
        case .inviteAccepted:
            let row = await backend.loadDuelInvitation(id: id)
            guard session.isCurrent(stamp) else { return .dropped(.staleAccount) }
            guard let row, AccountSession.normalize(row.fromUID) == account,
                  row.status == .accepted, !row.isExpired,
                  !DuelInviteLaunchReceiptStore.isHandled(inviteId: row.id, duelId: row.duelId) else {
                return pushUnavailable("This duel is no longer playable.", id: id, stamp: stamp)
            }
            return Self.pushOutcome(center.enqueue(playNowRequest(row, stamp: stamp)))
        case .friendRequest:
            let rows = await backend.loadIncomingFriendRequests()
            guard session.isCurrent(stamp) else { return .dropped(.staleAccount) }
            guard let row = rows.first(where: { $0.id.lowercased() == id && $0.status == .pending }),
                  AccountSession.normalize(row.toUID) == account else {
                return pushUnavailable("This friend request is no longer available.", id: id, stamp: stamp)
            }
            return Self.pushOutcome(center.enqueue(friendRequestCard(row, stamp: stamp)))
        }
    }

    private func pushUnavailable(_ message: String, id: String, stamp: AccountStamp) -> PushOpenOutcome {
        center.enqueue(PresentationRequest(
            key: "push-unavailable:\(id)", content: .toast(ToastModel(message: message, tone: .info)),
            stamp: stamp, priority: .low, whileProtected: .drop, feedback: .cancel))
        return .unavailable
    }

    static func pushOutcome(_ result: PresentationEnqueueResult) -> PushOpenOutcome {
        switch result {
        case .presented, .queued, .duplicate, .dropped(.alreadyPresented): return .presented
        case .dropped(.staleAccount): return .dropped(.staleAccount)
        case .dropped: return .unavailable
        }
    }
}
