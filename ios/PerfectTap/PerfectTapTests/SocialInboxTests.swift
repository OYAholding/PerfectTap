import XCTest
#if canImport(PerfectTap)
@testable import PerfectTap
#endif

// MARK: - Fakes (shared with DuelAutoLaunchCoordinatorTests; no network)

@MainActor
final class SocialFeedbackSpy: FeedbackPlaying {
    var played: [FeedbackEvent] = []
    func play(_ event: FeedbackEvent) -> Bool { played.append(event); return true }
}

@MainActor
final class SocialAnnouncerSpy: PresentationAnnouncing {
    func announce(_ text: String) {}
}

/// In-memory SocialInboxBackend. Listeners are recorded with the uid they were
/// created for and only deliver when the test calls `deliver…`. `loadDuel` can
/// be gated to simulate a slow server reply.
@MainActor
final class FakeSocialBackend: SocialInboxBackend {
    enum Kind { case incomingInvites, outgoingInvites, incomingRequests, outgoingRequests }

    final class Listener {
        let kind: Kind
        let uid: String?
        var removed = false
        let invites: (@MainActor ([DuelInvitation]) -> Void)?
        let requests: (@MainActor ([FriendRequest]) -> Void)?
        init(kind: Kind, uid: String?,
             invites: (@MainActor ([DuelInvitation]) -> Void)? = nil,
             requests: (@MainActor ([FriendRequest]) -> Void)? = nil) {
            self.kind = kind; self.uid = uid; self.invites = invites; self.requests = requests
        }
    }

    var currentUID: String?
    private(set) var listeners: [Listener] = []

    var duels: [String: Duel] = [:]
    var invitationRows: [String: DuelInvitation] = [:]
    var incomingRequestRows: [FriendRequest] = []
    var friendUIDs: [String] = []
    var acceptError: Error?

    var gateLoadDuel = false
    var gateAccept = false
    private var gatedLoads: [CheckedContinuation<Void, Never>] = []
    private(set) var loadDuelCalls = 0
    private(set) var loadInvitationCalls = 0
    private(set) var markedInProgress: [String] = []
    private(set) var acceptedInvites: [String] = []
    private(set) var rejectedInvites: [String] = []

    init(uid: String?) { currentUID = uid }

    func active(_ kind: Kind? = nil) -> [Listener] {
        listeners.filter { !$0.removed && (kind == nil || $0.kind == kind) }
    }

    private func make(_ listener: Listener) -> Any? {
        guard currentUID != nil else { return nil }
        listeners.append(listener)
        return listener
    }

    func listenIncomingDuelInvitations(onChange: @escaping @MainActor ([DuelInvitation]) -> Void) -> Any? {
        make(Listener(kind: .incomingInvites, uid: currentUID, invites: onChange))
    }
    func listenOutgoingDuelInvitations(onChange: @escaping @MainActor ([DuelInvitation]) -> Void) -> Any? {
        make(Listener(kind: .outgoingInvites, uid: currentUID, invites: onChange))
    }
    func listenIncomingFriendRequests(onChange: @escaping @MainActor ([FriendRequest]) -> Void) -> Any? {
        make(Listener(kind: .incomingRequests, uid: currentUID, requests: onChange))
    }
    func listenOutgoingFriendRequests(onChange: @escaping @MainActor ([FriendRequest]) -> Void) -> Any? {
        make(Listener(kind: .outgoingRequests, uid: currentUID, requests: onChange))
    }
    func removeListener(_ listener: Any?) { (listener as? Listener)?.removed = true }

    /// Delivers to live listeners (and removed ones too, to simulate a late
    /// Realtime callback from an old channel).
    func deliver(_ kind: Kind, invites: [DuelInvitation], includeRemoved: Bool = false) {
        for l in listeners where l.kind == kind && (includeRemoved || !l.removed) { l.invites?(invites) }
    }
    func deliver(_ kind: Kind, requests: [FriendRequest], includeRemoved: Bool = false) {
        for l in listeners where l.kind == kind && (includeRemoved || !l.removed) { l.requests?(requests) }
    }

    func loadDuel(duelId: String) async -> Duel? {
        loadDuelCalls += 1
        if gateLoadDuel { await holdAtGate() }
        return duels[duelId]
    }
    /// Runs once a gated call is suspended.
    var onGated: (() -> Void)?
    private func holdAtGate() async {
        await withCheckedContinuation {
            gatedLoads.append($0)
            onGated?()
        }
    }
    func releaseLoads() {
        let pending = gatedLoads
        gatedLoads = []
        pending.forEach { $0.resume() }
    }
    var pendingLoadCount: Int { gatedLoads.count }

    func loadDuelInvitation(id: String) async -> DuelInvitation? {
        loadInvitationCalls += 1
        return invitationRows[id]
    }
    func loadIncomingFriendRequests() async -> [FriendRequest] { incomingRequestRows }
    func loadFriendUIDs() async -> [String] { friendUIDs }
    func acceptDuelInvitation(_ invitation: DuelInvitation) async throws {
        if gateAccept { await holdAtGate() }
        if let acceptError { throw acceptError }
        acceptedInvites.append(invitation.id)
    }
    func rejectDuelInvitation(_ invitation: DuelInvitation) async throws { rejectedInvites.append(invitation.id) }
    func markDuelInvitationInProgress(_ invitationId: String) async -> Bool {
        markedInProgress.append(invitationId)
        return true
    }
    private(set) var friendResponses: [String] = []
    func acceptFriendRequest(_ request: FriendRequest) async throws { friendResponses.append("accept:\(request.id)") }
    func rejectFriendRequest(_ request: FriendRequest) async throws { friendResponses.append("reject:\(request.id)") }
}

/// Builders + harness shared by the social tests.
@MainActor
class SocialTestCase: XCTestCase {
    var safety: GameplaySafety!
    var session: AccountSession!
    var center: PresentationCenter!
    var backend: FakeSocialBackend!
    var presented: [String] = []
    var dropped: [(String, PresentationDropReason)] = []
    var clock = Date()
    private var suite: String!

    override func setUp() async throws {
        DuelContext.clear()
        DuelInviteLaunchReceiptStore.clear()
        DuelLocalStateOwner.reset()
        safety = GameplaySafety()
        session = AccountSession(accountID: "user-a")
        backend = FakeSocialBackend(uid: "user-a")
        suite = "SocialTests.\(UUID().uuidString)"
        clock = Date()
        center = PresentationCenter(
            safety: safety, session: session, feedback: SocialFeedbackSpy(),
            announcer: SocialAnnouncerSpy(),
            store: PresentedEventStore(defaults: UserDefaults(suiteName: suite)!),
            autoDismiss: false, isVoiceOverRunning: { false },
            now: { [unowned self] in self.clock })
        presented = []
        dropped = []
        center.onPresent = { [unowned self] in self.presented.append($0.key) }
        center.onDrop = { [unowned self] in self.dropped.append(($0.key, $1)) }
    }

    override func tearDown() async throws {
        UserDefaults().removePersistentDomain(forName: suite)
        DuelContext.clear()
        DuelInviteLaunchReceiptStore.clear()
        DuelLocalStateOwner.reset()
        center = nil
    }

    func invite(_ id: String, from: String = "user-b", to: String = "user-a",
                status: DuelInvitation.Status = .pending, expiresIn: TimeInterval = 600,
                mode: GameMode = .classic) -> DuelInvitation {
        var i = DuelInvitation()
        i.id = id
        i.fromUID = from; i.toUID = to
        i.fromUsername = "ana"; i.toUsername = "ben"
        i.duelId = "duel-\(id)"
        i.mode = mode
        i.status = status
        i.createdAt = Date().addingTimeInterval(-60)
        i.expiresAt = Date().addingTimeInterval(expiresIn)
        return i
    }

    /// A duel the host (`host`) can play now.
    func readyDuel(for invite: DuelInvitation, host: String = "user-a") -> Duel {
        var d = Duel()
        d.id = invite.duelId
        d.hostId = host
        d.guestId = invite.toUID == host ? invite.fromUID : invite.toUID
        d.status = .inProgress
        d.mode = invite.mode
        return d
    }

    func request(_ id: String, from: String = "user-b", to: String = "user-a") -> FriendRequest {
        var r = FriendRequest()
        r.id = id; r.fromUID = from; r.toUID = to
        r.fromUsername = "ana"; r.toUsername = "ben"
        return r
    }

    func startRound() { safety.reportGamePhase(.playing) }
    func endRound() { safety.reportGamePhase(.finished) }

    /// Lets unstructured main-actor tasks (button actions, async resolution) run.
    func drain(_ times: Int = 20) async {
        for _ in 0..<times { await Task.yield() }
        await center.settle()
    }

    var currentKey: String? { center.current?.request.key }

    func currentCard(file: StaticString = #filePath, line: UInt = #line) -> ActionCardModel? {
        guard case .actionCard(let model)? = center.current?.request.content else {
            XCTFail("no action card showing", file: file, line: line)
            return nil
        }
        return model
    }

    func switchAccount(to uid: String?) {
        backend.currentUID = uid
        session.accountDidChange(to: uid)
    }
}

// MARK: - SocialInbox

/// SocialInbox (plan §10; F matrix D1-06, D1-09..D1-13).
@MainActor
final class SocialInboxTests: SocialTestCase {

    private var inbox: SocialInbox!
    private var router: AppRouter!

    override func setUp() async throws {
        try await super.setUp()
        router = AppRouter()
        inbox = SocialInbox(backend: backend, session: session, center: center,
                            launcher: DuelInviteLauncher(backend: { [unowned self] in self.backend },
                                                         session: { [unowned self] in self.session }),
                            router: { [unowned self] in self.router },
                            now: { [unowned self] in self.clock })
        inbox.start()
    }

    override func tearDown() async throws {
        inbox.stop()
        inbox = nil
        try await super.tearDown()
    }

    // MARK: Incoming invites

    func testIncomingInviteShowsHighPriorityCardAfterRevalidation() async {
        let i = invite("i1")
        backend.invitationRows["i1"] = i
        backend.deliver(.incomingInvites, invites: [i])
        await drain()

        XCTAssertEqual(currentKey, "duel-invite:i1")
        XCTAssertEqual(center.current?.request.priority, .high)
        XCTAssertEqual(center.current?.request.expiresAt, i.expiresAt)
        XCTAssertEqual(currentCard()?.expiry?.expiresAt, i.expiresAt)
        XCTAssertEqual(backend.loadInvitationCalls, 1)
    }

    func testRealtimeRedeliveryIsDeduped() async {
        let i = invite("i1")
        backend.invitationRows["i1"] = i
        for _ in 0..<3 { backend.deliver(.incomingInvites, invites: [i]) }   // event + resubscribe reloads
        await drain()
        for _ in 0..<2 { backend.deliver(.incomingInvites, invites: [i]) }
        await drain()

        XCTAssertEqual(presented, ["duel-invite:i1"])
        XCTAssertEqual(center.queuedCount, 0)
    }

    func testIncomingInviteDuringRoundIsQueuedAndRevalidatedAfter() async {
        startRound()
        let i = invite("i1")
        backend.invitationRows["i1"] = i
        backend.deliver(.incomingInvites, invites: [i])
        await drain()
        XCTAssertNil(center.current)
        XCTAssertEqual(backend.loadInvitationCalls, 0, "no revalidation while protected")

        endRound()
        await drain()
        XCTAssertEqual(currentKey, "duel-invite:i1")
        XCTAssertEqual(backend.loadInvitationCalls, 1)
    }

    func testIncomingInviteNoLongerPendingAfterRoundIsDiscarded() async {
        startRound()
        let i = invite("i1")
        backend.invitationRows["i1"] = i
        backend.deliver(.incomingInvites, invites: [i])
        backend.invitationRows["i1"]?.status = .cancelled
        endRound()
        await drain()

        XCTAssertNil(center.current)
        XCTAssertTrue(dropped.contains { $0.0 == "duel-invite:i1" && $0.1 == .invalidated })
    }

    func testIncomingInviteWithdrawnWhenRowLeavesTheList() async {
        startRound()
        backend.deliver(.incomingInvites, invites: [invite("i1")])
        XCTAssertEqual(center.queuedKeys, ["duel-invite:i1"])
        backend.deliver(.incomingInvites, invites: [])
        XCTAssertEqual(center.queuedCount, 0)
        XCTAssertTrue(dropped.contains { $0.0 == "duel-invite:i1" && $0.1 == .withdrawn })
    }

    func testExpiredIncomingInviteIsNotShown() async {
        backend.deliver(.incomingInvites, invites: [invite("i1", expiresIn: -5)])
        await drain()
        XCTAssertNil(center.current)
        XCTAssertEqual(presented, [])
    }

    // MARK: Outgoing invites: declined / expired

    func testDeclinedInviteToastWhenIdle() async {
        backend.deliver(.outgoingInvites, invites: [invite("o1", from: "user-a", to: "user-b")])   // baseline
        backend.deliver(.outgoingInvites, invites: [invite("o1", from: "user-a", to: "user-b", status: .rejected)])
        await drain()

        XCTAssertEqual(currentKey, "duel-declined:o1")
        XCTAssertEqual(center.current?.request.priority, .low)
        guard case .toast(let toast)? = center.current?.request.content else { return XCTFail("toast") }
        XCTAssertEqual(toast.message, "ben declined your duel invite")
    }

    func testDeclinedInviteToastIsDroppedWhileProtected() async {
        backend.deliver(.outgoingInvites, invites: [invite("o1", from: "user-a", to: "user-b")])
        startRound()
        backend.deliver(.outgoingInvites, invites: [invite("o1", from: "user-a", to: "user-b", status: .rejected)])
        XCTAssertTrue(dropped.contains { $0.0 == "duel-declined:o1" && $0.1 == .droppedWhileProtected })
        endRound()
        await drain()
        XCTAssertNil(center.current)
    }

    func testExpiredOutgoingInviteToastAndNoPlayNowCard() async {
        backend.deliver(.outgoingInvites, invites: [invite("o1", from: "user-a", to: "user-b")])
        backend.deliver(.outgoingInvites, invites: [invite("o1", from: "user-a", to: "user-b", status: .expired)])
        await drain()
        XCTAssertEqual(currentKey, "duel-expired:o1")
        XCTAssertFalse(presented.contains("duel-accepted:o1"))
    }

    func testHistoryOnFirstDeliveryProducesNoToasts() async {
        backend.deliver(.outgoingInvites, invites: [
            invite("o1", from: "user-a", to: "user-b", status: .rejected),
            invite("o2", from: "user-a", to: "user-b", status: .expired),
        ])
        await drain()
        XCTAssertEqual(presented, [])
    }

    // MARK: Friend requests

    func testFriendRequestMediumCardQueuedWhileProtected() async {
        let r = request("r1")
        backend.incomingRequestRows = [r]
        startRound()
        backend.deliver(.incomingRequests, requests: [r])
        backend.deliver(.incomingRequests, requests: [r])   // reconnect redelivery
        XCTAssertEqual(center.queuedKeys, ["friend-request:r1"])
        endRound()
        await drain()
        XCTAssertEqual(currentKey, "friend-request:r1")
        XCTAssertEqual(center.current?.request.priority, .medium)
        XCTAssertEqual(presented, ["friend-request:r1"])
    }

    func testFriendRequestNoLongerPendingIsDiscarded() async {
        let r = request("r1")
        backend.incomingRequestRows = []
        backend.deliver(.incomingRequests, requests: [r])
        await drain()
        XCTAssertNil(center.current)
        XCTAssertTrue(dropped.contains { $0.0 == "friend-request:r1" && $0.1 == .invalidated })
    }

    func testAcceptedFriendRequestToastIsQueuedWhileProtected() async {
        let r = request("r2", from: "user-a", to: "user-b")
        backend.deliver(.outgoingRequests, requests: [r])   // baseline
        backend.friendUIDs = ["USER-B"]
        startRound()
        backend.deliver(.outgoingRequests, requests: [])
        await drain()
        XCTAssertNil(center.current)
        XCTAssertEqual(center.queuedKeys, ["friend-accepted:r2"])

        endRound()
        await drain()
        XCTAssertEqual(currentKey, "friend-accepted:r2")
    }

    func testVanishedRequestThatIsNotAFriendIsNotGuessed() async {
        backend.deliver(.outgoingRequests, requests: [request("r2", from: "user-a", to: "user-b")])
        backend.friendUIDs = []
        backend.deliver(.outgoingRequests, requests: [])
        await drain()
        XCTAssertEqual(presented, [])
    }

    // MARK: F-W2-1: local dismissal, display lifetime, queue flow

    private func waitingToast(_ key: String) -> PresentationRequest {
        PresentationRequest(key: key, content: .toast(ToastModel(message: "Reward confirmed")),
                            stamp: session.stamp, priority: .low, whileProtected: .queue)
    }

    func testLaterDismissesFriendRequestLocallyAndQueueFlows() async {
        let r = request("r1")
        backend.incomingRequestRows = [r]
        backend.deliver(.incomingRequests, requests: [r])
        await drain()
        XCTAssertEqual(currentKey, "friend-request:r1")
        center.enqueue(waitingToast("reward:x"))
        XCTAssertEqual(center.queuedKeys, ["reward:x"], "waits behind the card")

        guard let card = currentCard(), let later = card.dismiss, let id = center.current?.id else {
            return XCTFail("friend-request card needs a Later button")
        }
        XCTAssertEqual(later.title, "Later")
        XCTAssertEqual(card.secondary?.title, "Decline", "Decline stays available")
        center.perform(later, in: id)
        await drain()

        XCTAssertEqual(backend.friendResponses, [], "Later never sends accept/reject")
        XCTAssertEqual(currentKey, "reward:x", "the next item flows after Later")
        XCTAssertTrue(inbox.isListening)

        // Realtime redeliveries of the same pending row: not shown again this epoch.
        center.dismissCurrent()
        for _ in 0..<3 { backend.deliver(.incomingRequests, requests: [r]) }
        await drain()
        XCTAssertNil(center.current)
        XCTAssertEqual(presented.filter { $0 == "friend-request:r1" }.count, 1)

        // A new event (new request row) is a new key and is shown.
        let r2 = request("r2", from: "user-c")
        backend.incomingRequestRows = [r, r2]
        backend.deliver(.incomingRequests, requests: [r, r2])
        await drain()
        XCTAssertEqual(currentKey, "friend-request:r2")
    }

    func testLaterOnIncomingDuelInviteSendsNothingAndIsNotReshown() async {
        let i = invite("i1")
        backend.invitationRows["i1"] = i
        backend.deliver(.incomingInvites, invites: [i])
        await drain()
        guard let card = currentCard(), let later = card.dismiss, let id = center.current?.id else {
            return XCTFail("duel invite card needs a Later button")
        }
        XCTAssertEqual(card.secondary?.title, "Decline")
        center.perform(later, in: id)
        await drain()
        XCTAssertNil(center.current)
        XCTAssertEqual(backend.rejectedInvites, [])
        XCTAssertEqual(backend.acceptedInvites, [])

        backend.deliver(.incomingInvites, invites: [i])
        await drain()
        XCTAssertNil(center.current, "same invite, same epoch: not re-presented")
        XCTAssertEqual(presented, ["duel-invite:i1"])
    }

    func testSocialCardsHaveADwellAndFriendRequestsADisplayLifetime() async {
        let r = request("r1")
        backend.incomingRequestRows = [r]
        backend.deliver(.incomingRequests, requests: [r])
        await drain()
        XCTAssertEqual(center.current?.request.dwell, SocialInbox.cardDwell)
        XCTAssertEqual(center.current?.request.expiresAt,
                       clock.addingTimeInterval(SocialInbox.friendRequestQueueLifetime))
        center.dismissCurrent()

        let i = invite("i1")
        backend.invitationRows["i1"] = i
        backend.deliver(.incomingInvites, invites: [i])
        await drain()
        XCTAssertEqual(center.current?.request.dwell, SocialInbox.cardDwell)
        XCTAssertEqual(center.current?.request.expiresAt, i.expiresAt, "invite keeps its server expiry")
    }

    func testFriendRequestWaitingPastItsDisplayLifetimeIsDropped() async {
        let r = request("r1")
        backend.incomingRequestRows = [r]
        startRound()
        backend.deliver(.incomingRequests, requests: [r])
        clock = clock.addingTimeInterval(SocialInbox.friendRequestQueueLifetime + 1)
        endRound()
        await drain()
        XCTAssertNil(center.current)
        XCTAssertTrue(dropped.contains { $0.0 == "friend-request:r1" && $0.1 == .expired })
    }

    // MARK: Account scoping (C-13a, D1-06, D1-13)

    func testListenersRestartOnAccountSwitch() {
        XCTAssertEqual(backend.active().count, 4)
        XCTAssertTrue(backend.active().allSatisfy { $0.uid == "user-a" })
        XCTAssertEqual(inbox.restartCount, 1)

        switchAccount(to: "user-b")

        XCTAssertEqual(backend.active().count, 4, "bounded: old channels removed")
        XCTAssertTrue(backend.active().allSatisfy { $0.uid == "user-b" })
        XCTAssertEqual(backend.listeners.filter { $0.uid == "user-a" && !$0.removed }.count, 0)
        XCTAssertEqual(inbox.restartCount, 2)
    }

    func testSignOutWithoutRemountRestartsForNewUID() {
        switchAccount(to: nil)
        XCTAssertEqual(backend.active().count, 0)
        switchAccount(to: "user-c")
        XCTAssertEqual(backend.active().count, 4)
        XCTAssertTrue(backend.active().allSatisfy { $0.uid == "user-c" })
    }

    func testLateDeliveryFromOldAccountListenerIsIgnored() async {
        let old = backend.active()
        switchAccount(to: "user-b")
        backend.invitationRows["i9"] = invite("i9")
        backend.incomingRequestRows = [request("r9")]
        for l in old {
            l.invites?([invite("i9"), invite("o9", from: "user-a", to: "user-b", status: .accepted)])
            l.requests?([request("r9")])
        }
        await drain()
        XCTAssertEqual(presented, [])
        XCTAssertEqual(center.queuedCount, 0)
        XCTAssertNil(center.current)
    }

    func testRepeatedSwitchesKeepChannelCountBounded() {
        for n in 0..<5 { switchAccount(to: "user-\(n)") }
        XCTAssertEqual(backend.active().count, 4)
    }

    func testListenersWaitUntilBackendReportsTheAccount() {
        backend.currentUID = "user-a"
        session.accountDidChange(to: "user-b")   // session ahead of the backend
        XCTAssertEqual(backend.active().count, 0)
        backend.currentUID = "user-b"
        inbox.ensureListening()
        XCTAssertEqual(backend.active().count, 4)
        XCTAssertTrue(backend.active().allSatisfy { $0.uid == "user-b" })
        inbox.ensureListening()   // idempotent
        XCTAssertEqual(backend.listeners.count, 8)
    }

    // MARK: G (UX gaps): recipient, cancel, expiry, answered elsewhere

    func testIncomingInviteCardShowsFriendAvatarModeAndAcceptDecline() async {
        var i = invite("i1", mode: .timed)
        i.fromAvatar = "avatar_ninja"
        backend.invitationRows["i1"] = i
        backend.deliver(.incomingInvites, invites: [i])
        await drain()
        let card = currentCard()
        XCTAssertEqual(card?.title, "ana")
        XCTAssertEqual(card?.avatarID, "avatar_ninja")
        XCTAssertEqual(card?.subtitle, "\(GameMode.timed.displayName) duel")
        XCTAssertEqual(card?.primary.title, "Accept")
        XCTAssertEqual(card?.secondary?.title, "Decline")
        XCTAssertEqual(card?.dismiss?.role, .cancel, "close control present")
        XCTAssertEqual(card?.primary.accessibilityLabel, "Accept duel from ana")
        XCTAssertEqual(card?.accessibilitySummary, "ana invited you to a \(GameMode.timed.displayName) duel")
    }

    func testIncomingInviteForAnotherRecipientIsNeverShown() async {
        let other = invite("i1", to: "user-c")
        backend.invitationRows["i1"] = other
        backend.deliver(.incomingInvites, invites: [other])
        await drain()
        XCTAssertNil(center.current)
        XCTAssertEqual(presented, [])
        XCTAssertEqual(backend.loadInvitationCalls, 0)
    }

    func testIncomingInviteWhoseRowNoLongerTargetsThisAccountIsDiscardedAtRevalidation() async {
        startRound()
        let i = invite("i1")
        backend.deliver(.incomingInvites, invites: [i])
        backend.invitationRows["i1"] = invite("i1", to: "user-c")   // server row says another recipient
        endRound()
        await drain()
        XCTAssertNil(center.current)
        XCTAssertTrue(dropped.contains { $0.0 == "duel-invite:i1" && $0.1 == .invalidated })
    }

    func testIncomingInviteRevalidationAfterBackendSwitchedAccountShowsNothing() async {
        startRound()
        let i = invite("i1")
        backend.invitationRows["i1"] = i
        backend.deliver(.incomingInvites, invites: [i])
        backend.currentUID = "user-c"   // backend moved on before the session noticed
        endRound()
        await drain()
        XCTAssertNil(center.current)
        XCTAssertEqual(presented, [])
    }

    func testShowingInviteCancelledBySenderIsRemoved() async {
        let i = invite("i1")
        backend.invitationRows["i1"] = i
        backend.deliver(.incomingInvites, invites: [i])
        await drain()
        XCTAssertEqual(currentKey, "duel-invite:i1")
        backend.deliver(.incomingInvites, invites: [invite("i1", status: .cancelled)])
        XCTAssertNil(center.current, "no stale card after cancel")
        XCTAssertEqual(center.queuedCount, 0)
    }

    func testShowingInviteAnsweredOnAnotherDeviceIsRemovedAndNotReshown() async {
        let i = invite("i1")
        backend.invitationRows["i1"] = i
        backend.deliver(.incomingInvites, invites: [i])
        await drain()
        XCTAssertEqual(currentKey, "duel-invite:i1")
        // Accepted (or declined) on the other device: the row leaves the pending list.
        backend.deliver(.incomingInvites, invites: [invite("i1", status: .accepted)])
        XCTAssertNil(center.current)
        backend.deliver(.incomingInvites, invites: [invite("i1", status: .accepted)])
        await drain()
        XCTAssertNil(center.current)
        XCTAssertEqual(presented, ["duel-invite:i1"])
    }

    func testQueuedInviteThatExpiresDuringTheRoundIsNeverShown() async {
        startRound()
        let i = invite("i1", expiresIn: 30)
        backend.invitationRows["i1"] = i
        backend.deliver(.incomingInvites, invites: [i])
        XCTAssertEqual(center.queuedKeys, ["duel-invite:i1"])
        clock = clock.addingTimeInterval(60)
        endRound()
        await drain()
        XCTAssertNil(center.current)
        XCTAssertTrue(dropped.contains { $0.0 == "duel-invite:i1" && $0.1 == .expired })
    }

    func testAcceptFailureShowsAnErrorToastAndDoesNotNavigate() async {
        struct Offline: LocalizedError { var errorDescription: String? { "No connection" } }
        let i = invite("i1")
        backend.invitationRows["i1"] = i
        backend.acceptError = Offline()
        backend.deliver(.incomingInvites, invites: [i])
        await drain()
        guard let card = currentCard(), let id = center.current?.id else { return }
        center.perform(card.primary, in: id)
        await drain()
        XCTAssertTrue(router.path.isEmpty, "no navigation on failure")
        guard case .toast(let toast)? = center.current?.request.content else { return XCTFail("error toast") }
        XCTAssertEqual(toast.tone, .error)
        XCTAssertEqual(toast.message, "No connection")
    }

    func testDisplayNameIsPlainAndCapped() {
        XCTAssertEqual(SocialInbox.displayName("  "), "A player")
        XCTAssertEqual(SocialInbox.displayName(String(repeating: "x", count: 40)).count, 25)
        XCTAssertEqual(SocialInbox.displayName("**ana**"), "**ana**")
    }
}
