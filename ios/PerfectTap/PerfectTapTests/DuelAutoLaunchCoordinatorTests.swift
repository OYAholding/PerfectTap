import XCTest
#if canImport(PerfectTap)
@testable import PerfectTap
#endif

/// DuelAutoLaunchCoordinator + DuelInviteLauncher (plan §8.3–8.4; F matrix
/// D1-01..D1-08, conflicts C-13 and C-14).
@MainActor
final class DuelAutoLaunchCoordinatorTests: SocialTestCase {

    private var coordinator: DuelAutoLaunchCoordinator!
    private var launcher: DuelInviteLauncher!
    private var router: AppRouter!

    override func setUp() async throws {
        try await super.setUp()
        router = AppRouter()
        launcher = DuelInviteLauncher(backend: { [unowned self] in self.backend },
                                      session: { [unowned self] in self.session })
        coordinator = DuelAutoLaunchCoordinator(backend: backend, session: session,
                                                center: center, launcher: launcher)
        coordinator.start(router: router)
    }

    override func tearDown() async throws {
        coordinator.stop()
        coordinator = nil
        try await super.tearDown()
    }

    /// Our outgoing invite (we host) that the friend accepted.
    private func accepted(_ id: String = "o1", expiresIn: TimeInterval = 600) -> DuelInvitation {
        invite(id, from: "user-a", to: "user-b", status: .accepted, expiresIn: expiresIn)
    }

    private func tapPrimary() async {
        guard let active = center.current, let card = currentCard() else { return }
        center.perform(card.primary, in: active.id)
        await drain()
    }

    // MARK: D1-01 no auto-navigation

    func testAcceptedInviteNeverNavigatesInAnyRoute() async {
        let routes: [[AppRoute]] = [[], [.friends], [.friendDetail("user-b")], [.duelLobby], [.shop], [.settings]]
        for (n, path) in routes.enumerated() {
            let i = accepted("o\(n)")
            backend.duels[i.duelId] = readyDuel(for: i)
            router.path = path
            backend.deliver(.outgoingInvites, invites: [i])
            await drain()
            XCTAssertEqual(router.path, path, "listener must not navigate (route \(path))")
            XCTAssertNil(DuelContext.load())
            center.dismissCurrent(animated: false)
        }
        XCTAssertEqual(backend.markedInProgress, [])
    }

    // MARK: D1-02 / D1-03 card during a round, revalidated at display

    func testAcceptDuringRoundShowsPlayNowCardAfterRoundWithoutNavigation() async {
        let i = accepted()
        backend.duels[i.duelId] = readyDuel(for: i)
        router.path = [.game(.classic)]
        startRound()

        backend.deliver(.outgoingInvites, invites: [i])
        await drain()
        XCTAssertNil(center.current)
        XCTAssertEqual(backend.loadDuelCalls, 0, "revalidation happens at display, not at enqueue")
        XCTAssertEqual(router.path, [.game(.classic)])

        endRound()
        router.path = []
        await drain()

        XCTAssertEqual(currentKey, "duel-accepted:o1")
        XCTAssertEqual(center.current?.request.priority, .high)
        XCTAssertEqual(currentCard()?.title, "ben accepted")
        XCTAssertEqual(currentCard()?.primary.title, "Play Now")
        XCTAssertEqual(backend.loadDuelCalls, 1)
        XCTAssertEqual(router.path, [], "showing the card does not navigate")
    }

    func testCardWaitsWhileBusy() async {
        let i = accepted()
        backend.duels[i.duelId] = readyDuel(for: i)
        let busy = safety.beginBusy(.tutorial)
        backend.deliver(.outgoingInvites, invites: [i])
        await drain()
        XCTAssertNil(center.current)
        busy.end()
        await drain()
        XCTAssertEqual(currentKey, "duel-accepted:o1")
    }

    func testNotActionableAtDisplayTimeDropsCard() async {
        let i = accepted()
        var duel = readyDuel(for: i)
        backend.duels[i.duelId] = duel
        startRound()
        backend.deliver(.outgoingInvites, invites: [i])
        duel.hostScore = 120   // host already played elsewhere while queued
        backend.duels[i.duelId] = duel
        endRound()
        await drain()

        XCTAssertNil(center.current)
        XCTAssertTrue(dropped.contains { $0.0 == "duel-accepted:o1" && $0.1 == .invalidated })
    }

    func testInviteExpiringWhileQueuedIsNeverShown() async {
        let i = accepted(expiresIn: 30)
        backend.duels[i.duelId] = readyDuel(for: i)
        startRound()
        backend.deliver(.outgoingInvites, invites: [i])
        clock = clock.addingTimeInterval(120)
        endRound()
        await drain()

        XCTAssertNil(center.current)
        XCTAssertTrue(dropped.contains { $0.0 == "duel-accepted:o1" && $0.1 == .expired })
    }

    func testAlreadyExpiredAcceptedInviteMakesNoCard() async {
        let i = accepted(expiresIn: -1)
        backend.duels[i.duelId] = readyDuel(for: i)
        backend.deliver(.outgoingInvites, invites: [i])
        await drain()
        XCTAssertNil(center.current)
        XCTAssertEqual(backend.loadDuelCalls, 0)
    }

    func testExistingDuelContextSuppressesCard() async {
        let i = accepted()
        backend.duels[i.duelId] = readyDuel(for: i)
        DuelContext.save(duelId: "other", role: .guest, mode: .duel)
        backend.deliver(.outgoingInvites, invites: [i])
        await drain()
        XCTAssertNil(center.current)
    }

    // MARK: D1-04 / D1-05 tap

    func testPlayNowRunsTheSharedLaunchFlow() async {
        let i = accepted()
        backend.duels[i.duelId] = readyDuel(for: i)
        backend.deliver(.outgoingInvites, invites: [i])
        await drain()
        XCTAssertEqual(currentKey, "duel-accepted:o1")

        await tapPrimary()

        XCTAssertEqual(router.path, [.game(.classic)])
        XCTAssertEqual(DuelContext.load()?.duelId, i.duelId)
        XCTAssertEqual(DuelContext.load()?.role, .host)
        XCTAssertTrue(DuelInviteLaunchReceiptStore.isHandled(inviteId: i.id, duelId: i.duelId))
        XCTAssertEqual(backend.markedInProgress, ["o1"])
    }

    func testTapWhenNoLongerPlayableDoesNothingAndExplains() async {
        let i = accepted()
        var duel = readyDuel(for: i)
        backend.duels[i.duelId] = duel
        backend.deliver(.outgoingInvites, invites: [i])
        await drain()
        duel.status = .completed
        backend.duels[i.duelId] = duel

        await tapPrimary()

        XCTAssertEqual(router.path, [])
        XCTAssertNil(DuelContext.load())
        XCTAssertFalse(DuelInviteLaunchReceiptStore.isHandled(inviteId: i.id, duelId: i.duelId))
        XCTAssertEqual(backend.markedInProgress, [])
        guard case .toast(let toast)? = center.current?.request.content else { return XCTFail("toast") }
        XCTAssertEqual(toast.message, "This duel is no longer playable.")
    }

    func testDoubleTapPushesTheGameOnce() async {
        let i = accepted()
        backend.duels[i.duelId] = readyDuel(for: i)
        backend.gateLoadDuel = true
        let calls = await startOverlapping(whenHeld: { backend.onGated = $0 }) { [launcher, router] in
            await launcher!.launchOutgoing(i, router: router!)
        }
        XCTAssertEqual(backend.pendingLoadCount, 1)
        backend.releaseLoads()
        let outcomes = [await calls.first.value, await calls.second.value]
        XCTAssertEqual(outcomes.filter { $0 == .launched }.count, 1)
        XCTAssertEqual(router.path, [.game(.classic)])

        // A later tap (e.g. from Friends) finds the receipt / the round on the stack.
        backend.gateLoadDuel = false
        let third = await launcher.launchOutgoing(i, router: router)
        XCTAssertEqual(third, .ignored)
        router.path = []
        let fourth = await launcher.launchOutgoing(i, router: router)
        XCTAssertEqual(fourth, .notPlayable)
        XCTAssertEqual(backend.loadDuelCalls, 2)
    }

    // MARK: F-W2-4 an ignored tap never loses the card

    func testIgnoredPlayNowTapRequeuesTheCard() async {
        let i = accepted()
        backend.duels[i.duelId] = readyDuel(for: i)
        backend.deliver(.outgoingInvites, invites: [i])
        await drain()
        XCTAssertEqual(currentKey, "duel-accepted:o1")

        router.path = [.game(.classic)]   // a round is on the stack: the launcher ignores the tap
        await tapPrimary()

        XCTAssertEqual(router.path, [.game(.classic)], "nothing launched")
        XCTAssertNil(DuelContext.load())
        XCTAssertEqual(backend.markedInProgress, [])
        XCTAssertEqual(currentKey, "duel-accepted:o1", "the card comes back instead of being lost for the epoch")
        XCTAssertEqual(presented.filter { $0 == "duel-accepted:o1" }.count, 2)
    }

    func testIgnoredPlayNowTapAfterALaunchElsewhereIsDroppedAtRevalidation() async {
        let i = accepted()
        backend.duels[i.duelId] = readyDuel(for: i)
        backend.deliver(.outgoingInvites, invites: [i])
        await drain()
        XCTAssertEqual(currentKey, "duel-accepted:o1")

        // Launched from Friends meanwhile: receipt + round on the stack.
        DuelInviteLaunchReceiptStore.markHandled(inviteId: i.id, duelId: i.duelId)
        router.path = [.game(.classic)]
        await tapPrimary()

        XCTAssertNil(center.current, "no second card for a duel already launched")
        XCTAssertTrue(dropped.contains { $0.0 == "duel-accepted:o1" && $0.1 == .invalidated })
    }

    func testIgnoredAcceptTapRequeuesTheIncomingInviteCard() async {
        let i = invite("i1")
        backend.invitationRows["i1"] = i
        backend.deliver(.incomingInvites, invites: [i])
        await drain()
        XCTAssertEqual(currentKey, "duel-invite:i1")

        router.path = [.game(.classic)]
        await tapPrimary()

        XCTAssertEqual(backend.acceptedInvites, [], "nothing sent to the server")
        XCTAssertEqual(currentKey, "duel-invite:i1", "the invite card is queued again, not lost")
    }

    func testAcceptIncomingSavesGuestContextAndPushes() async throws {
        let i = invite("i1")
        let outcome = try await launcher.acceptIncoming(i, router: router)
        XCTAssertEqual(outcome, .launched)
        XCTAssertEqual(backend.acceptedInvites, ["i1"])
        XCTAssertEqual(DuelContext.load()?.role, .guest)
        XCTAssertEqual(router.path, [.game(.classic)])
    }

    /// The accept reaches the server while a round starts here: the invite is no
    /// longer pending anywhere, so the duel must be offered again after the round.
    func testAcceptThatLandsDuringARoundOffersTheDuelAgain() async {
        let i = invite("i1")
        backend.invitationRows["i1"] = i
        backend.duels[i.duelId] = readyDuel(for: i, host: i.fromUID)
        backend.gateAccept = true
        backend.deliver(.incomingInvites, invites: [i])
        await drain()
        XCTAssertEqual(currentKey, "duel-invite:i1")
        let held = expectation(description: "accept RPC in flight")
        backend.onGated = { held.fulfill() }
        await tapPrimary()
        await fulfillment(of: [held], timeout: 30)

        router.path = [.game(.classic)]
        backend.releaseLoads()
        await drain()
        XCTAssertEqual(backend.acceptedInvites, ["i1"])
        XCTAssertNil(DuelContext.load(), "the round being played is not the duel")
        XCTAssertEqual(currentKey, "duel-ready:i1")

        router.path = []
        await tapPrimary()
        XCTAssertEqual(DuelContext.load()?.role, .guest)
        XCTAssertEqual(router.path, [.game(i.mode)])
        XCTAssertEqual(backend.acceptedInvites, ["i1"], "accepted once")
    }

    /// Accepts the way Friends does (straight through the launcher) with a round starting meanwhile.
    private func acceptFromFriendsDuringARound(_ i: DuelInvitation) async throws {
        backend.gateAccept = true
        let held = expectation(description: "accept RPC in flight")
        backend.onGated = { held.fulfill() }
        let (launcher, router) = (launcher!, router!)
        let accept = Task { @MainActor in try await launcher.acceptIncoming(i, router: router) }
        await fulfillment(of: [held], timeout: 30)
        router.path = [.game(.classic)]
        backend.releaseLoads()
        let outcome = try await accept.value
        XCTAssertEqual(outcome, .acceptedNotLaunched)
        await drain()
    }

    func testAcceptFromFriendsDuringARoundIsOfferedEvenAfterAnotherDuel() async throws {
        let i = invite("i1")
        backend.duels[i.duelId] = readyDuel(for: i, host: i.fromUID)
        // The round in progress is another duel; its context stays after it.
        DuelContext.save(duelId: "other-duel", role: .host, mode: .classic)
        try await acceptFromFriendsDuringARound(i)
        XCTAssertEqual(currentKey, "duel-ready:i1")
        router.path = []
        await tapPrimary()
        XCTAssertEqual(DuelContext.load()?.duelId, i.duelId)
        XCTAssertEqual(router.path, [.game(i.mode)])
    }

    func testAcceptedDuelIsKeptWhileOffline() async throws {
        let i = invite("i1")
        try await acceptFromFriendsDuringARound(i)   // loadDuel returns nil
        XCTAssertEqual(currentKey, "duel-ready:i1", "a failed check does not lose the duel")
        router.path = []
        await tapPrimary()
        XCTAssertEqual(router.path, [])
        XCTAssertNil(DuelContext.load())
        backend.duels[i.duelId] = readyDuel(for: i, host: i.fromUID)
        center.dismissCurrent()   // the "couldn't load" toast, if it is still up
        await drain()
        XCTAssertEqual(currentKey, "duel-ready:i1")
        await tapPrimary()
        XCTAssertEqual(router.path, [.game(i.mode)])
    }

    func testLaunchAcceptedRefusesADuelThatIsNotOurs() async {
        let i = invite("i1")
        backend.duels[i.duelId] = readyDuel(for: i, host: "user-a")   // we are the host here
        let outcome = await launcher.launchAccepted(i, router: router)
        XCTAssertEqual(outcome, .notPlayable)
        XCTAssertEqual(router.path, [])
        XCTAssertNil(DuelContext.load())
    }

    // MARK: C-13 account switch

    func testSwitchDuringRevalidationLoadDuelShowsNothingForOldAccount() async {
        let i = accepted()
        backend.duels[i.duelId] = readyDuel(for: i)
        backend.gateLoadDuel = true
        let held = expectation(description: "loadDuel in flight")
        backend.onGated = { held.fulfill() }
        backend.deliver(.outgoingInvites, invites: [i])
        await fulfillment(of: [held], timeout: 30)
        XCTAssertEqual(backend.pendingLoadCount, 1, "revalidation in flight")

        switchAccount(to: "user-b")
        backend.releaseLoads()
        await drain()

        XCTAssertNil(center.current)
        XCTAssertEqual(presented, [])
        XCTAssertEqual(router.path, [])
        XCTAssertNil(DuelContext.load())
    }

    func testSwitchDuringTapLoadDuelDoesNotLaunch() async {
        let i = accepted()
        backend.duels[i.duelId] = readyDuel(for: i)
        backend.gateLoadDuel = true
        let held = expectation(description: "loadDuel in flight")
        backend.onGated = { held.fulfill() }
        let outcome = Task { await launcher.launchOutgoing(i, router: router) }
        await fulfillment(of: [held], timeout: 30)
        XCTAssertEqual(backend.pendingLoadCount, 1)
        switchAccount(to: "user-b")
        backend.releaseLoads()

        let result = await outcome.value
        XCTAssertEqual(result, .staleAccount)
        XCTAssertEqual(router.path, [])
        XCTAssertNil(DuelContext.load())
        XCTAssertFalse(DuelInviteLaunchReceiptStore.isHandled(inviteId: i.id, duelId: i.duelId))
        XCTAssertEqual(backend.markedInProgress, [])
    }

    func testSwitchDuringAcceptIncomingDoesNotLaunch() async throws {
        let i = invite("i1")
        backend.gateAccept = true
        let held = expectation(description: "accept RPC in flight")
        backend.onGated = { held.fulfill() }
        let outcome = Task { try await launcher.acceptIncoming(i, router: router) }
        await fulfillment(of: [held], timeout: 30)
        XCTAssertEqual(backend.pendingLoadCount, 1, "accept RPC in flight")
        switchAccount(to: "user-b")
        backend.releaseLoads()

        let result = try await outcome.value
        XCTAssertEqual(result, .staleAccount)
        XCTAssertEqual(router.path, [])
        XCTAssertNil(DuelContext.load())
    }

    func testListenerRestartedOnSwitchAndNewAccountCardAppears() async {
        let oldListeners = backend.active(.outgoingInvites)
        switchAccount(to: "user-b")
        XCTAssertTrue(oldListeners.allSatisfy(\.removed))
        XCTAssertEqual(backend.active(.outgoingInvites).map(\.uid), ["user-b"])

        // A late event on the old channel does nothing.
        let stale = accepted("old")
        backend.duels[stale.duelId] = readyDuel(for: stale)
        oldListeners.forEach { $0.invites?([stale]) }
        await drain()
        XCTAssertEqual(presented, [])

        // The new account's accepted invite shows its card on the first event.
        var mine = invite("new", from: "user-b", to: "user-c", status: .accepted)
        mine.toUsername = "cy"
        backend.duels[mine.duelId] = readyDuel(for: mine, host: "user-b")
        backend.deliver(.outgoingInvites, invites: [mine])
        await drain()
        XCTAssertEqual(currentKey, "duel-accepted:new")
        XCTAssertEqual(center.current?.request.stamp, session.stamp)
    }

    func testAccountSwitchClearsOtherAccountsDuelState() {
        // user-a was adopted at start(); write A's state.
        XCTAssertEqual(DuelLocalStateOwner.owner, "user-a")
        DuelContext.save(duelId: "duel-a", role: .host, mode: .duel)
        DuelInviteLaunchReceiptStore.markHandled(inviteId: "inv-a", duelId: "duel-a")

        switchAccount(to: nil)   // logout alone keeps it
        XCTAssertNotNil(DuelContext.load())

        switchAccount(to: "user-b")
        XCTAssertNil(DuelContext.load(), "A's context must not block B")
        XCTAssertFalse(DuelInviteLaunchReceiptStore.isHandled(inviteId: "inv-a", duelId: "duel-a"))
        XCTAssertEqual(DuelLocalStateOwner.owner, "user-b")
    }

    func testSameAccountKeepsDuelStateAcrossRelaunch() {
        DuelContext.save(duelId: "duel-a", role: .host, mode: .duel)
        DuelLocalStateOwner.adopt(accountID: "USER-A")
        XCTAssertNotNil(DuelContext.load())
    }

    func testStopRemovesListenersAndRestartIsClean() {
        XCTAssertEqual(backend.active().count, 4)
        coordinator.stop()
        XCTAssertEqual(backend.active().count, 0)
        coordinator.start(router: router)
        coordinator.start(router: router)   // uid emission while started
        XCTAssertEqual(backend.active().count, 4)
    }
}
