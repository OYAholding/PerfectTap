import Foundation

// MARK: - Social backend seam (PerfectTap 1.2.1, D1)
//
// The narrow slice of GameBackend used by SocialInbox and DuelInviteLauncher,
// so tests can drive them with a fake (no network). Listener callbacks are
// delivered on the main actor. Only existing listeners and RPCs; no new backend.

@MainActor
protocol SocialInboxBackend: AnyObject {
    var currentUID: String? { get }
    func listenIncomingDuelInvitations(onChange: @escaping @MainActor ([DuelInvitation]) -> Void) -> Any?
    func listenOutgoingDuelInvitations(onChange: @escaping @MainActor ([DuelInvitation]) -> Void) -> Any?
    func listenIncomingFriendRequests(onChange: @escaping @MainActor ([FriendRequest]) -> Void) -> Any?
    func listenOutgoingFriendRequests(onChange: @escaping @MainActor ([FriendRequest]) -> Void) -> Any?
    func removeListener(_ listener: Any?)
    func loadDuel(duelId: String) async -> Duel?
    func loadDuelInvitation(id: String) async -> DuelInvitation?
    func loadIncomingFriendRequests() async -> [FriendRequest]
    func loadFriendUIDs() async -> [String]
    func acceptDuelInvitation(_ invitation: DuelInvitation) async throws
    func rejectDuelInvitation(_ invitation: DuelInvitation) async throws
    func markDuelInvitationInProgress(_ invitationId: String) async -> Bool
    func acceptFriendRequest(_ request: FriendRequest) async throws
    func rejectFriendRequest(_ request: FriendRequest) async throws
}

/// Forwards to `Backend.shared` (resolved on each call).
@MainActor
final class LiveSocialBackend: SocialInboxBackend {
    static let shared = LiveSocialBackend()
    private var backend: GameBackend { Backend.shared }

    var currentUID: String? { backend.currentUID }

    func listenIncomingDuelInvitations(onChange: @escaping @MainActor ([DuelInvitation]) -> Void) -> Any? {
        backend.listenIncomingDuelInvitations { value in Task { @MainActor in onChange(value) } }
    }
    func listenOutgoingDuelInvitations(onChange: @escaping @MainActor ([DuelInvitation]) -> Void) -> Any? {
        backend.listenOutgoingDuelInvitations { value in Task { @MainActor in onChange(value) } }
    }
    func listenIncomingFriendRequests(onChange: @escaping @MainActor ([FriendRequest]) -> Void) -> Any? {
        backend.listenIncomingFriendRequests { value in Task { @MainActor in onChange(value) } }
    }
    func listenOutgoingFriendRequests(onChange: @escaping @MainActor ([FriendRequest]) -> Void) -> Any? {
        backend.listenOutgoingFriendRequests { value in Task { @MainActor in onChange(value) } }
    }
    func removeListener(_ listener: Any?) { backend.removeListener(listener) }
    func loadDuel(duelId: String) async -> Duel? { await backend.loadDuel(duelId: duelId) }
    func loadDuelInvitation(id: String) async -> DuelInvitation? { await backend.loadDuelInvitation(id: id) }
    func loadIncomingFriendRequests() async -> [FriendRequest] { await backend.loadIncomingFriendRequests() }
    func loadFriendUIDs() async -> [String] { await backend.loadFriendUIDs() }
    func acceptDuelInvitation(_ invitation: DuelInvitation) async throws { try await backend.acceptDuelInvitation(invitation) }
    func rejectDuelInvitation(_ invitation: DuelInvitation) async throws { try await backend.rejectDuelInvitation(invitation) }
    func markDuelInvitationInProgress(_ invitationId: String) async -> Bool {
        await backend.markDuelInvitationInProgress(invitationId)
    }
    func acceptFriendRequest(_ request: FriendRequest) async throws { try await backend.acceptFriendRequest(request) }
    func rejectFriendRequest(_ request: FriendRequest) async throws { try await backend.rejectFriendRequest(request) }
}

// MARK: - DuelInviteLauncher (one launch flow for every entry point, C-14)
//
// Used by the "Play Now" card (SocialInbox), FriendsView and FriendDetailView.
// Host launch, in this single order:
//   1. revalidate: loadDuel → presentationState == .readyToPlay (current uid,
//      receipts), and the account stamp captured at the tap is still current
//   2. DuelInviteLaunchReceiptStore.markHandled
//   3. DuelContext.save(role: .host)
//   4. router.push(.game(mode))
//   5. markDuelInvitationInProgress (status label only; result unused, as before)
// It only runs from a user tap; it never navigates on its own. A second tap while
// one launch is in flight, or after it (receipt), pushes nothing.

enum DuelLaunchOutcome: Equatable {
    case launched
    /// The duel can no longer be played (expired, already played, cancelled …).
    case notPlayable
    /// The account changed while waiting for the server: nothing was done.
    case staleAccount
    /// Another launch is in flight, or a round is already on the stack.
    case ignored
    /// Guest only: the server accepted, but a round started while waiting for it.
    /// The duel is still to be played (`launchAccepted`).
    case acceptedNotLaunched
    /// `launchAccepted` only: the duel could not be loaded (offline).
    case unreachable
}

@MainActor
final class DuelInviteLauncher {
    static let shared = DuelInviteLauncher()

    /// Set by `SocialInbox`: offers the duel after the round, whichever screen accepted it.
    var onAcceptedNotLaunched: ((DuelInvitation, AccountStamp) -> Void)?

    private let backendProvider: @MainActor () -> SocialInboxBackend
    private let sessionProvider: @MainActor () -> AccountSession
    private var inFlight: Set<String> = []

    init(backend: (@MainActor () -> SocialInboxBackend)? = nil,
         session: (@MainActor () -> AccountSession)? = nil) {
        self.backendProvider = backend ?? { LiveSocialBackend.shared }
        self.sessionProvider = session ?? { AccountSession.shared }
    }

    private var backend: SocialInboxBackend { backendProvider() }
    private var session: AccountSession { sessionProvider() }

    /// The invite is playable by the signed-in host right now.
    func isReadyToPlay(_ invite: DuelInvitation, duel: Duel?) -> Bool {
        invite.presentationState(
            currentUID: backend.currentUID,
            duel: duel,
            isHandled: DuelInviteLaunchReceiptStore.isHandled(inviteId: invite.id, duelId: invite.duelId)
        ) == .readyToPlay
    }

    /// Host side: the friend accepted our invite and the user tapped play.
    func launchOutgoing(_ invite: DuelInvitation, router: AppRouter) async -> DuelLaunchOutcome {
        guard !router.isGameOnStack, inFlight.insert(invite.id).inserted else { return .ignored }
        defer { inFlight.remove(invite.id) }
        let stamp = session.stamp
        let duel = await backend.loadDuel(duelId: invite.duelId)
        guard isCurrent(stamp) else { return .staleAccount }
        guard !router.isGameOnStack else { return .ignored }
        guard isReadyToPlay(invite, duel: duel) else { return .notPlayable }

        DuelInviteLaunchReceiptStore.markHandled(inviteId: invite.id, duelId: invite.duelId)
        DuelContext.save(duelId: invite.duelId, role: .host, mode: invite.mode)
        router.push(.game(invite.mode))
        let backend = self.backend
        Task { @MainActor in _ = await backend.markDuelInvitationInProgress(invite.id) }
        return .launched
    }

    /// Guest side: the user accepted an incoming invite. Throws the accept error.
    func acceptIncoming(_ invite: DuelInvitation, router: AppRouter) async throws -> DuelLaunchOutcome {
        guard !router.isGameOnStack, inFlight.insert(invite.id).inserted else { return .ignored }
        defer { inFlight.remove(invite.id) }
        let stamp = session.stamp
        try await backend.acceptDuelInvitation(invite)
        guard isCurrent(stamp) else { return .staleAccount }
        guard !router.isGameOnStack else {
            onAcceptedNotLaunched?(invite, stamp)
            return .acceptedNotLaunched
        }
        startAsGuest(invite, router: router)
        return .launched
    }

    /// Guest side, after `.acceptedNotLaunched`: the server already has our accept.
    func launchAccepted(_ invite: DuelInvitation, router: AppRouter) async -> DuelLaunchOutcome {
        guard !router.isGameOnStack, inFlight.insert(invite.id).inserted else { return .ignored }
        defer { inFlight.remove(invite.id) }
        let stamp = session.stamp
        let duel = await backend.loadDuel(duelId: invite.duelId)
        guard isCurrent(stamp) else { return .staleAccount }
        guard !router.isGameOnStack else { return .ignored }
        guard let duel else { return .unreachable }
        guard isReadyForGuest(duel) else { return .notPlayable }
        startAsGuest(invite, router: router)
        return .launched
    }

    /// The signed-in player is the guest of `duel` and has not played it yet.
    func isReadyForGuest(_ duel: Duel?) -> Bool {
        guard let uid = backend.currentUID, let duel else { return false }
        return duel.participantRole(forUID: uid) == .guest && duel.isActionableForPlay(forUID: uid)
    }

    /// Save DuelContext and route directly to game (skip the lobby).
    private func startAsGuest(_ invite: DuelInvitation, router: AppRouter) {
        DuelContext.save(duelId: invite.duelId, role: .guest, mode: invite.mode)
        router.push(.game(invite.mode))
    }

    /// Same account and epoch as when the tap started, and the backend still
    /// reports that account (a late reply must not act for another account).
    private func isCurrent(_ stamp: AccountStamp) -> Bool {
        session.isCurrent(stamp)
            && stamp.accountID != nil
            && AccountSession.normalize(backend.currentUID) == stamp.accountID
    }
}
