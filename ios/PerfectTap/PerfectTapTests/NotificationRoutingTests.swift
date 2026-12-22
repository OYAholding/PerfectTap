import UserNotifications
import XCTest
#if canImport(PerfectTap)
@testable import PerfectTap
#endif

@MainActor
final class PushOpenSpy: PushOpenHandling {
    var calls: [(PushKind, String, AccountStamp)] = []
    var outcome: PushOpenOutcome = .presented
    func presentFromPush(kind: PushKind, sourceID: String, stamp: AccountStamp) async -> PushOpenOutcome {
        calls.append((kind, sourceID, stamp))
        return outcome
    }
}

// MARK: - NotificationRouter (V3 §11.4-11.5, R16)

@MainActor
final class NotificationRoutingTests: XCTestCase {
    let uidA = "aaaaaaaa-0000-0000-0000-000000000001"
    let uidB = "bbbbbbbb-0000-0000-0000-000000000002"
    let bindingA = "11111111-1111-1111-1111-111111111111"
    let source = "33333333-3333-3333-3333-333333333333"

    var enabled = true
    var session: AccountSession!
    var bindings: [String: String] = [:]
    var removed: [String] = []
    var spy: PushOpenSpy!
    var spyAvailable = true
    var router: NotificationRouter!

    override func setUp() async throws {
        enabled = true
        session = AccountSession(accountID: uidA)
        bindings = [uidA: bindingA]
        removed = []
        spy = PushOpenSpy()
        spyAvailable = true
        router = NotificationRouter(
            isEnabled: { [unowned self] in self.enabled },
            session: session,
            bindingID: { [unowned self] in $0.flatMap { self.bindings[$0] } },
            removeDelivered: { [unowned self] in self.removed += $0 },
            handler: { [unowned self] in self.spyAvailable ? self.spy : nil })
    }

    func payload(kind: String = "invite", route: String = "duel_invite", hint: String? = nil,
                 source: String? = nil) -> [AnyHashable: Any] {
        ["aps": ["alert": ["body": "You have a new duel invitation"]],
         "kind": kind, "route": route, "source_id": source ?? self.source, "recipient_hint": hint ?? bindingA]
    }

    // MARK: Parsing (untrusted payload)

    func testPayloadParsingIsStrict() {
        XCTAssertEqual(PushOpenTarget.parse(payload()),
                       PushOpenTarget(kind: .invite, sourceID: source, recipientHint: bindingA))
        XCTAssertEqual(PushOpenTarget.parse(payload(source: source.uppercased()))?.sourceID, source)
        XCTAssertNil(PushOpenTarget.parse(payload(kind: "invite", route: "friend_request")), "route must match kind")
        XCTAssertNil(PushOpenTarget.parse(payload(kind: "payout", route: "duel_invite")))
        XCTAssertNil(PushOpenTarget.parse(payload(source: "1; drop table")))
        XCTAssertNil(PushOpenTarget.parse(payload(hint: "not-a-binding")))
        XCTAssertNil(PushOpenTarget.parse(["challenge_id": source, "nonce": String(repeating: "a", count: 32)]))
        XCTAssertEqual(PushOpenTarget.parse(payload(kind: "rematch"))?.kind, .rematch)
        XCTAssertEqual(PushOpenTarget.parse(payload(kind: "invite_accepted", route: "duel_accepted"))?.kind, .inviteAccepted)
        XCTAssertEqual(PushOpenTarget.parse(payload(kind: "friend_request", route: "friend_request"))?.kind, .friendRequest)
    }

    func testCollapseIDMatchesServer() {
        XCTAssertEqual(PushKind.inviteAccepted.collapseID(sourceID: source.uppercased()), "invite_accepted:\(source)")
        XCTAssertEqual(PushKind.allCases.map(\.route), ["duel_invite", "duel_invite", "duel_accepted", "friend_request"])
    }

    // MARK: Opening rule

    func testMatchingBindingRoutesToSocialInboxWithCurrentStamp() async {
        let outcome = await router.didOpen(payload())
        XCTAssertEqual(outcome, .presented)
        XCTAssertEqual(spy.calls.count, 1)
        XCTAssertEqual(spy.calls.first?.0, .invite)
        XCTAssertEqual(spy.calls.first?.1, source)
        XCTAssertEqual(spy.calls.first?.2, session.stamp)
        XCTAssertEqual(removed, ["invite:\(source)"])
    }

    func testFlagOffDropsEverything() async {
        enabled = false
        let outcome = await router.didOpen(payload())
        XCTAssertEqual(outcome, .dropped(.disabled))
        XCTAssertTrue(spy.calls.isEmpty)
    }

    func testNoSessionShowsNothingAndDiscards() async {
        session.accountDidChange(to: nil)
        let outcome = await router.didOpen(payload())
        XCTAssertEqual(outcome, .dropped(.noSession))
        XCTAssertTrue(spy.calls.isEmpty)
        XCTAssertEqual(removed, ["invite:\(source)"])
    }

    func testRecipientHintOfAnotherBindingShowsNothing() async {
        let outcome = await router.didOpen(payload(hint: "44444444-4444-4444-4444-444444444444"))
        XCTAssertEqual(outcome, .dropped(.wrongRecipient))
        XCTAssertTrue(spy.calls.isEmpty, "no row is even fetched")
        XCTAssertEqual(removed, ["invite:\(source)"])
    }

    func testAlertForPreviousAccountOnSharedDeviceShowsNothing() async {
        // A was signed in (binding A); B is now signed in on this device and has
        // no binding yet. A's alert (addressed to binding A) must not open for B.
        session.accountDidChange(to: uidB)
        let outcome = await router.didOpen(payload(hint: bindingA))
        XCTAssertEqual(outcome, .dropped(.wrongRecipient))
        XCTAssertTrue(spy.calls.isEmpty)
    }

    func testMalformedPayloadIsDropped() async {
        let outcome = await router.didOpen(["kind": "invite"])
        XCTAssertEqual(outcome, .dropped(.malformed))
        XCTAssertTrue(spy.calls.isEmpty)
    }

    func testAccountSwitchDuringResolutionIsDropped() async {
        spy.outcome = .presented
        let switching = PushOpenSwitchingSpy(session: session, to: uidB)
        router.handler = { switching }
        let outcome = await router.didOpen(payload())
        XCTAssertEqual(outcome, .dropped(.staleAccount))
    }

    // MARK: Foreground

    func testForegroundNeverShowsASystemBannerAndRoutesInApp() async {
        XCTAssertEqual(router.willPresent(payload()), [])
        XCTAssertEqual(router.willPresent(["aps": ["content-available": 1]]), [])
        enabled = false
        XCTAssertEqual(router.willPresent(payload()), [])
        enabled = true
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(spy.calls.count, 1, "the foreground alert went to the in-app path once")
    }

    // MARK: Cold launch

    func testColdLaunchOpenIsReplayedWhenTheInboxIsUp() async {
        spyAvailable = false
        let first = await router.didOpen(payload())
        XCTAssertEqual(first, .deferred)
        XCTAssertTrue(spy.calls.isEmpty)
        spyAvailable = true
        let replay = await router.handlerDidBecomeAvailable()
        XCTAssertEqual(replay, .presented)
        XCTAssertEqual(spy.calls.count, 1)
        let none = await router.handlerDidBecomeAvailable()
        XCTAssertNil(none, "replayed once")
    }

    func testColdLaunchReplayStillChecksTheAccount() async {
        spyAvailable = false
        _ = await router.didOpen(payload())
        session.accountDidChange(to: uidB)
        spyAvailable = true
        let replay = await router.handlerDidBecomeAvailable()
        XCTAssertEqual(replay, .dropped(.wrongRecipient))
        XCTAssertTrue(spy.calls.isEmpty)
    }
}

@MainActor
final class PushOpenSwitchingSpy: PushOpenHandling {
    let session: AccountSession
    let to: String
    init(session: AccountSession, to: String) { self.session = session; self.to = to }
    func presentFromPush(kind: PushKind, sourceID: String, stamp: AccountStamp) async -> PushOpenOutcome {
        session.accountDidChange(to: to)
        return .presented
    }
}

// MARK: - SocialInbox push opens (same cards / keys as Realtime)

@MainActor
final class SocialInboxPushOpenTests: SocialTestCase {
    private var inbox: SocialInbox!
    private var router: AppRouter!
    private var resolved: [String] = []

    override func setUp() async throws {
        try await super.setUp()
        router = AppRouter()
        resolved = []
        inbox = SocialInbox(backend: backend, session: session, center: center,
                            launcher: DuelInviteLauncher(backend: { [unowned self] in self.backend },
                                                         session: { [unowned self] in self.session }),
                            router: { [unowned self] in self.router },
                            now: { [unowned self] in self.clock })
        inbox.onPushItemsResolved = { [unowned self] in self.resolved += $0 }
        inbox.start()
    }

    override func tearDown() async throws {
        inbox.stop()
        inbox = nil
        try await super.tearDown()
    }

    func testInvitePushRefetchesAndShowsTheRealtimeCard() async {
        backend.invitationRows["i1"] = invite("i1")
        let outcome = await inbox.presentFromPush(kind: .invite, sourceID: "i1", stamp: session.stamp)
        await drain()
        XCTAssertEqual(outcome, .presented)
        XCTAssertEqual(currentKey, "duel-invite:i1")
        XCTAssertGreaterThanOrEqual(backend.loadInvitationCalls, 1, "row re-fetched, nothing built from push text")
    }

    func testPushAndRealtimeForOneEventShowOneCard() async {
        let i = invite("i1")
        backend.invitationRows["i1"] = i
        backend.deliver(.incomingInvites, invites: [i])
        await drain()
        _ = await inbox.presentFromPush(kind: .rematch, sourceID: "i1", stamp: session.stamp)
        await drain()
        XCTAssertEqual(presented.filter { $0 == "duel-invite:i1" }.count, 1)
        XCTAssertEqual(center.queuedCount, 0)
    }

    func testExpiredOrForeignInviteShowsOnlyAToast() async {
        backend.invitationRows["old"] = invite("old", expiresIn: -10)
        let o1 = await inbox.presentFromPush(kind: .invite, sourceID: "old", stamp: session.stamp)
        XCTAssertEqual(o1, .unavailable)
        backend.invitationRows["other"] = invite("other", to: "user-c")
        let o2 = await inbox.presentFromPush(kind: .invite, sourceID: "other", stamp: session.stamp)
        XCTAssertEqual(o2, .unavailable)
        let o3 = await inbox.presentFromPush(kind: .invite, sourceID: "missing", stamp: session.stamp)
        XCTAssertEqual(o3, .unavailable)
        await drain()
        XCTAssertFalse(presented.contains { $0.hasPrefix("duel-invite:") })
        XCTAssertTrue(presented.allSatisfy { $0.hasPrefix("push-unavailable:") })
    }

    func testFriendRequestPushShowsTheRequestCard() async {
        backend.incomingRequestRows = [request("r1")]
        let outcome = await inbox.presentFromPush(kind: .friendRequest, sourceID: "r1", stamp: session.stamp)
        await drain()
        XCTAssertEqual(outcome, .presented)
        XCTAssertEqual(currentKey, "friend-request:r1")
    }

    func testInviteAcceptedPushShowsPlayNowForTheSender() async {
        var i = invite("i9", from: "user-a", to: "user-b", status: .accepted)
        i.toUsername = "ben"
        backend.invitationRows["i9"] = i
        backend.duels[i.duelId] = readyDuel(for: i)
        let outcome = await inbox.presentFromPush(kind: .inviteAccepted, sourceID: "i9", stamp: session.stamp)
        XCTAssertEqual(outcome, .presented)
        XCTAssertTrue(center.queuedKeys.contains("duel-accepted:i9") || center.isRevalidating
                      || center.current?.request.key == "duel-accepted:i9")
    }

    func testInviteAcceptedPushForTheRecipientIsUnavailable() async {
        backend.invitationRows["i9"] = invite("i9", status: .accepted)   // to user-a: not the sender
        let outcome = await inbox.presentFromPush(kind: .inviteAccepted, sourceID: "i9", stamp: session.stamp)
        XCTAssertEqual(outcome, .unavailable)
    }

    func testStaleStampIsDropped() async {
        let old = session.stamp
        switchAccount(to: "user-b")
        backend.invitationRows["i1"] = invite("i1")
        let outcome = await inbox.presentFromPush(kind: .invite, sourceID: "i1", stamp: old)
        XCTAssertEqual(outcome, .dropped(.staleAccount))
    }

    // MARK: Local acceptance gaps (docs/push/PUSH_LOCAL_ACCEPTANCE_1.2.1.he.md)

    private let inviteUUID = "55555555-5555-5555-5555-555555555555"
    private let bindingA = "11111111-1111-1111-1111-111111111111"

    /// NotificationRouter wired to the real SocialInbox / PresentationCenter.
    private func foregroundRouter() -> NotificationRouter {
        NotificationRouter(isEnabled: { true }, session: session,
                           bindingID: { [unowned self] in $0 == "user-a" ? self.bindingA : nil },
                           removeDelivered: { _ in },
                           handler: { [unowned self] in self.inbox })
    }

    private func alert(hint: String? = nil) -> [AnyHashable: Any] {
        ["aps": ["alert": ["body": "You have a new duel invitation"]],
         "kind": "invite", "route": "duel_invite", "source_id": inviteUUID, "recipient_hint": hint ?? bindingA]
    }

    /// Foreground: no system banner, one in-app card even when the same event
    /// arrives by push, by Realtime and again by push (APNs is at-least-once).
    func testForegroundPushRealtimeAndDuplicatePushShowOneCardAndNoBanner() async {
        let i = invite(inviteUUID)
        backend.invitationRows[inviteUUID] = i
        let r = foregroundRouter()
        XCTAssertEqual(r.willPresent(alert()), [])
        await drain()
        XCTAssertEqual(currentKey, "duel-invite:\(inviteUUID)")
        backend.deliver(.incomingInvites, invites: [i])
        await drain()
        XCTAssertEqual(r.willPresent(alert()), [])
        await drain()
        XCTAssertEqual(presented.filter { $0 == "duel-invite:\(inviteUUID)" }.count, 1)
        XCTAssertEqual(center.queuedCount, 0)
    }

    /// Foreground push during a round: nothing interrupts the round; the card
    /// appears once the round ends.
    func testForegroundPushDuringARoundWaitsForTheRoundToEnd() async {
        backend.invitationRows[inviteUUID] = invite(inviteUUID)
        startRound()
        let r = foregroundRouter()
        XCTAssertEqual(r.willPresent(alert()), [])
        await drain()
        XCTAssertNil(center.current, "a push never interrupts a round")
        endRound()
        await drain()
        XCTAssertEqual(currentKey, "duel-invite:\(inviteUUID)")
        XCTAssertEqual(presented.filter { $0 == "duel-invite:\(inviteUUID)" }.count, 1)
    }

    /// Opening an alert addressed to another binding (shared device, previous
    /// account) never fetches the row and shows nothing, end to end.
    func testOpeningAnAlertForAnotherBindingFetchesNothing() async {
        backend.invitationRows[inviteUUID] = invite(inviteUUID)
        let outcome = await foregroundRouter().didOpen(alert(hint: "44444444-4444-4444-4444-444444444444"))
        await drain()
        XCTAssertEqual(outcome, .dropped(.wrongRecipient))
        XCTAssertEqual(backend.loadInvitationCalls, 0)
        XCTAssertNil(center.current)
    }

    func testResolvedItemsAreReportedForNotificationCleanup() async {
        let i = invite("i1")
        backend.invitationRows["i1"] = i
        backend.deliver(.incomingInvites, invites: [i])
        backend.deliver(.incomingInvites, invites: [])
        XCTAssertEqual(Set(resolved), ["invite:i1", "rematch:i1"])

        resolved = []
        backend.deliver(.incomingRequests, requests: [request("r1")])
        backend.deliver(.incomingRequests, requests: [])
        XCTAssertEqual(resolved, ["friend_request:r1"])

        resolved = []
        backend.deliver(.outgoingInvites, invites: [invite("o1", from: "user-a", to: "user-b", status: .rejected)])
        XCTAssertEqual(resolved, ["invite_accepted:o1"])
    }
}
