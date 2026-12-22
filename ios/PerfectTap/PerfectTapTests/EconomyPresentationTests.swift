import XCTest
#if canImport(PerfectTap)
@testable import PerfectTap
#endif

// 1.2.1 E1: economy presentation (plan §9, addendum §1.4; F matrix E1-C*, E1-M03).
// Display only: these tests also prove the delivery outcome is unchanged.

private let userA = "aaaaaaaa-1111-1111-1111-111111111111"
private let userB = "bbbbbbbb-2222-2222-2222-222222222222"

@MainActor
private final class FakeStatusFetcher: EconomyEventStatusFetching {
    var replies: [Result<EconomyEventStatus, EconomyStatusFetchFailure>] = []
    var calls = 0
    var onCall: (() -> Void)?
    func fetchEconomyEventStatus(eventKey: UUID) async -> Result<EconomyEventStatus, EconomyStatusFetchFailure> {
        calls += 1
        onCall?()
        if replies.isEmpty { return .success(EconomyEventStatus(kind: .notFound, granted: 0, recordedAt: nil)) }
        return replies.count == 1 ? replies[0] : replies.removeFirst()
    }
}

@MainActor
private final class CreditReportingVerifier: PurchaseVerifying {
    var answer: PurchaseVerification = .verified
    var credit: PurchaseServerCredit?
    var calls = 0
    func verify(jws: String) async -> PurchaseVerification { calls += 1; return answer }
    func verifyReportingCredit(jws: String) async -> (verification: PurchaseVerification, credit: PurchaseServerCredit?) {
        (await verify(jws: jws), credit)
    }
}

@MainActor
private final class PlainVerifier: PurchaseVerifying {
    func verify(jws: String) async -> PurchaseVerification { .verified }
}

@MainActor
private final class QuietFeedback: FeedbackPlaying {
    var played: [FeedbackEvent] = []
    func play(_ event: FeedbackEvent) -> Bool { played.append(event); return true }
}

private struct NoSalesProvider: SalesStatusProviding {
    func fetchSalesStatus() async -> ServerSalesStatus? { nil }
}

@MainActor
final class EconomyPresentationTests: XCTestCase {

    private var safety: GameplaySafety!
    private var session: AccountSession!
    private var intents: RewardIntentStore!
    private var center: PresentationCenter!
    private var fetcher: FakeStatusFetcher!
    private var memo: ServerFunctionMemo!
    private var balanceRefreshes = 0
    private var presented: [PresentationRequest] = []
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private var suite: String!

    override func setUp() async throws {
        safety = GameplaySafety()
        session = AccountSession(accountID: userA)
        intents = RewardIntentStore(now: { [unowned self] in self.clock })
        suite = "EconomyPresentationTests.\(UUID().uuidString)"
        center = PresentationCenter(safety: safety, session: session, feedback: QuietFeedback(), announcer: nil,
                                    store: PresentedEventStore(defaults: UserDefaults(suiteName: suite)!),
                                    autoDismiss: false, isVoiceOverRunning: { false },
                                    now: { [unowned self] in self.clock })
        presented = []
        center.onPresent = { [unowned self] in self.presented.append($0) }
        fetcher = FakeStatusFetcher()
        memo = ServerFunctionMemo()
        balanceRefreshes = 0
    }

    override func tearDown() async throws {
        UserDefaults().removePersistentDomain(forName: suite)
    }

    private func makeTracker(fetcher: EconomyEventStatusFetching? = nil) -> RewardVerificationTracker {
        let f: EconomyEventStatusFetching = fetcher ?? self.fetcher
        return RewardVerificationTracker(fetcher: { f }, intents: intents, session: session, center: center,
                                         sleep: { [unowned self] seconds in self.clock += seconds },
                                         now: { [unowned self] in self.clock },
                                         memo: memo,
                                         refreshBalance: { [unowned self] in self.balanceRefreshes += 1 })
    }

    /// Every request the center accepted (shown or waiting).
    private var allKeys: [String] { presented.map(\.key) + center.queuedKeys }

    private func status(_ kind: EconomyStatusKind, granted: Int = 0, recordedAt: Date? = nil)
        -> Result<EconomyEventStatus, EconomyStatusFetchFailure> {
        .success(EconomyEventStatus(kind: kind, granted: granted, recordedAt: recordedAt))
    }

    // MARK: C-11 first credit (IAP)

    func testServerFirstCreditMappingIsExposedWithoutChangingVerification() {
        XCTAssertEqual(SupabaseService.purchaseServerCredit(status: "granted"), .firstCredit)
        XCTAssertEqual(SupabaseService.purchaseServerCredit(status: "already_granted"), .alreadyCredited)
        XCTAssertEqual(SupabaseService.purchaseServerCredit(status: "verified_local_restore"), .alreadyCredited)
        for other in ["revoked", "already_revoked", "fulfillment_held", "weird", ""] {
            XCTAssertNil(SupabaseService.purchaseServerCredit(status: other), other)
        }
        // Delivery mapping is unchanged: both statuses still verify.
        XCTAssertEqual(SupabaseService.purchaseVerification(status: "granted", reason: nil), .verified)
        XCTAssertEqual(SupabaseService.purchaseVerification(status: "already_granted", reason: nil), .verified)
    }

    func testPurchaseManagerRecordsServerCreditButDeliversExactlyTheSame() async {
        let savedUID = OfflineBackend.shared.uid
        let savedProfile = PlayerProfile.load()
        OfflineBackend.shared.uid = userA
        defer {
            OfflineBackend.shared.uid = savedUID
            if let savedProfile { savedProfile.save() } else { PlayerProfile.clearSaved() }
        }
        func run(_ credit: PurchaseServerCredit?, id: UInt64) async -> (PurchaseManager.DeliveryOutcome, PurchaseServerCredit?, Int) {
            let verifier = CreditReportingVerifier()
            verifier.credit = credit
            let pm = PurchaseManager(defaults: UserDefaults(suiteName: "e1-credit-\(UUID().uuidString)")!,
                                     verifier: verifier, salesStatusProvider: NoSalesProvider())
            pm.automaticRetryEnabled = false
            let event = PurchaseEvent(transactionID: id, productID: CoinPackID.small.rawValue, isRevoked: false,
                                      appAccountToken: UUID(uuidString: userA))
            let outcome = await pm.deliver(event, jws: "jws")
            return (outcome, pm.serverCredit(for: id), verifier.calls)
        }
        let first = await run(.firstCredit, id: 7001)
        let replay = await run(.alreadyCredited, id: 7002)
        let none = await run(nil, id: 7003)
        // Same delivery, same single verify call, whatever the server said.
        XCTAssertEqual(first.0, .delivered([.creditCoins(CoinPackID.small.coinAmount)]))
        XCTAssertEqual(replay.0, first.0)
        XCTAssertEqual(none.0, first.0)
        XCTAssertEqual([first.2, replay.2, none.2], [1, 1, 1])
        XCTAssertEqual(first.1, .firstCredit)
        XCTAssertEqual(replay.1, .alreadyCredited)
        XCTAssertNil(none.1)
    }

    func testPlainVerifierReportsNoCredit() async {
        let result = await PlainVerifier().verifyReportingCredit(jws: "x")
        XCTAssertEqual(result.verification, .verified)
        XCTAssertNil(result.credit)
    }

    // MARK: §9.1 owner + epoch (IAP)

    private func credit(origin: CoinPackCreditEventOrigin, token: String?, server: PurchaseServerCredit?) -> CoinPackCreditEvent {
        CoinPackCreditEvent(productID: CoinPackID.small.rawValue, coins: 500, origin: origin, transactionID: 42,
                            appAccountToken: token.flatMap(UUID.init(uuidString:)), serverCredit: server)
    }

    func testIAPCelebratesOnlyServerFirstCreditForTheCurrentAccount() {
        let flow = session.stamp
        XCTAssertEqual(EconomyPresentationPolicy.iapCredit(credit(origin: .transactionListener, token: userA, server: .firstCredit),
                                                           flowStamp: nil, session: session), .celebrate)
        XCTAssertEqual(EconomyPresentationPolicy.iapCredit(credit(origin: .transactionListener, token: userA, server: nil),
                                                           flowStamp: nil, session: session), .celebrate,
                       "no server answer: the local first credit, as before")
        XCTAssertEqual(EconomyPresentationPolicy.iapCredit(credit(origin: .transactionListener, token: userA, server: .alreadyCredited),
                                                           flowStamp: nil, session: session), .silent,
                       "reinstall / replay of an already-granted consumable is never celebrated (E1-C04a)")
        XCTAssertEqual(EconomyPresentationPolicy.iapCredit(credit(origin: .purchaseFlow, token: userA, server: .firstCredit),
                                                           flowStamp: flow, session: session), .celebrate)
        XCTAssertEqual(EconomyPresentationPolicy.iapCredit(credit(origin: .restore, token: userA, server: .firstCredit),
                                                           flowStamp: nil, session: session), .silent)
    }

    func testIAPForAnotherAccountOrStaleEpochIsNeverPresented() {
        let flow = session.stamp
        XCTAssertEqual(EconomyPresentationPolicy.iapCredit(credit(origin: .transactionListener, token: userB, server: .firstCredit),
                                                           flowStamp: nil, session: session), .suppressed)
        XCTAssertEqual(EconomyPresentationPolicy.iapCredit(credit(origin: .transactionListener, token: nil, server: .firstCredit),
                                                           flowStamp: nil, session: session), .suppressed)
        // Same account, new epoch (log out / back in) while the flow ran.
        session.accountDidChange(to: nil)
        session.accountDidChange(to: userA)
        XCTAssertEqual(EconomyPresentationPolicy.iapCredit(credit(origin: .purchaseFlow, token: userA, server: .firstCredit),
                                                           flowStamp: flow, session: session), .suppressed)
        XCTAssertEqual(EconomyPresentationPolicy.iapCredit(credit(origin: .transactionListener, token: userA.uppercased(), server: .firstCredit),
                                                           flowStamp: nil, session: session), .celebrate,
                       "listener of the current account, case-insensitive token")
    }

    func testAppWideListenerPresentsOnceAndOnlyFirstCredit() {
        let first = credit(origin: .transactionListener, token: userA, server: .firstCredit)
        XCTAssertEqual(center.enqueue(EconomyNotices.iapCredit(first, stamp: session.stamp)), .presented)
        XCTAssertEqual(center.enqueue(EconomyNotices.iapCredit(first, stamp: session.stamp)), .duplicate,
                       "flow + listener delivering the same transaction: one presentation")
        XCTAssertEqual(presented.first?.feedback, .reward)
        XCTAssertEqual(presented.first?.persistentKey, "iap:42")
    }

    // MARK: C-12 synchronous replies (Daily / Wheel / coin purchase)

    func testSynchronousCelebratesOnlyApplied() {
        let stamp = session.stamp
        func decide(_ status: String?) -> SynchronousRewardPresentation {
            EconomyPresentationPolicy.synchronous(serverStatus: status, eventKey: UUID(), startStamp: stamp,
                                                  session: session, intents: intents)
        }
        XCTAssertEqual(decide("applied"), .celebrate)
        XCTAssertEqual(decide(nil), .celebrate, "legacy: applied locally just now")
        XCTAssertEqual(decide("duplicate"), .silentConfirmed, "duplicate = silent confirmed")
        XCTAssertEqual(decide("already_owned"), .silentConfirmed)
        XCTAssertEqual(decide("recorded"), .silentConfirmed)
        XCTAssertEqual(decide("capped"), .neutral(EconomyCopy.capped))
        XCTAssertEqual(decide("claim_limit"), .neutral(EconomyCopy.capped))
        if case .neutral = decide("insufficient_coins") {} else { XCTFail("rejected → neutral") }
        XCTAssertEqual(intents.count, 0, "no intent is left behind")
    }

    func testSynchronousReplyAfterAccountSwitchIsSuppressed() {
        let stamp = session.stamp
        session.accountDidChange(to: userB)
        XCTAssertEqual(EconomyPresentationPolicy.synchronous(serverStatus: "applied", eventKey: UUID(), startStamp: stamp,
                                                             session: session, intents: intents), .suppressed)
    }

    func testDuplicateStaysSilentEvenWithPresentedEventStoreWiped() {
        UserDefaults().removePersistentDomain(forName: suite)   // §16.7: store is secondary only
        for _ in 0..<3 {
            XCTAssertEqual(EconomyPresentationPolicy.synchronous(serverStatus: "duplicate", eventKey: UUID(),
                                                                 startStamp: session.stamp, session: session,
                                                                 intents: intents), .silentConfirmed)
        }
    }

    // MARK: Rewarded ads: 4 states (E1-C05)

    func testConfirmedAfterPendingCelebratesOnceAndClearsPending() async {
        let tracker = makeTracker()
        let key = UUID()
        fetcher.replies = [status(.notFound), status(.notFound), status(.applied, granted: 30, recordedAt: clock)]
        tracker.beginIntent(eventKey: key, stamp: session.stamp)
        guard let task = tracker.track(eventKey: key, stamp: session.stamp) else { return XCTFail("no task") }
        XCTAssertTrue(tracker.isPending(key), "pending: inline Verifying reward…")
        let outcome = await task.value
        XCTAssertEqual(outcome, .confirmed(celebrated: true))
        XCTAssertEqual(fetcher.calls, 3)
        XCTAssertFalse(tracker.isPending(key))
        XCTAssertEqual(allKeys, ["reward:\(key.uuidString.lowercased())"])
        XCTAssertEqual(presented.first?.feedback, .reward)
        XCTAssertEqual(intents.count, 0, "intent consumed after presentation")
    }

    func testDuplicateStatusIsSilent() async {
        let tracker = makeTracker()
        let key = UUID()
        fetcher.replies = [status(.duplicate)]
        tracker.beginIntent(eventKey: key, stamp: session.stamp)
        let outcome = await tracker.track(eventKey: key, stamp: session.stamp)?.value
        XCTAssertEqual(outcome, .confirmedSilently)
        XCTAssertEqual(allKeys, [])
    }

    func testCappedAndRejectedShowNeutralMessage() async {
        for kind in [EconomyStatusKind.capped, .rejected] {
            presented = []
            let tracker = makeTracker()
            let key = UUID()
            fetcher.replies = [status(kind)]
            tracker.beginIntent(eventKey: key, stamp: session.stamp)
            let outcome = await tracker.track(eventKey: key, stamp: session.stamp)?.value
            XCTAssertEqual(outcome, .rejected)
            XCTAssertEqual(presented.count + center.queuedCount, 1)
            if case .toast(let toast)? = (presented.first?.content) {
                XCTAssertEqual(toast.tone, .info)
                XCTAssertNotEqual(toast.tone, .success)
            }
            center.dismissCurrent()
        }
    }

    func testNetworkOrMissingRPCIsUnavailableWithOneToastAndNoRetry() async {
        for failure in [EconomyStatusFetchFailure.network, .rateLimited, .unavailable("invalid_response")] {
            presented = []
            let tracker = makeTracker()
            let key = UUID()
            fetcher.calls = 0
            fetcher.replies = [.failure(failure)]
            tracker.beginIntent(eventKey: key, stamp: session.stamp)
            let outcome = await tracker.track(eventKey: key, stamp: session.stamp)?.value
            XCTAssertEqual(outcome, .unavailable, "\(failure)")
            XCTAssertEqual(fetcher.calls, 1, "no retry storm (\(failure))")
            XCTAssertEqual(presented.map(\.key), ["reward-unavailable:\(key.uuidString.lowercased())"])
            XCTAssertFalse(tracker.isPending(key), "pending disappears")
            center.dismissCurrent()
        }
    }

    func testTimeoutAfter90SecondsWithBackoffBudget() async {
        let tracker = makeTracker()
        let key = UUID()
        var callTimes: [TimeInterval] = []
        let start = clock
        fetcher.onCall = { [unowned self] in callTimes.append(self.clock.timeIntervalSince(start)) }
        tracker.beginIntent(eventKey: key, stamp: session.stamp)
        let outcome = await tracker.track(eventKey: key, stamp: session.stamp)?.value
        XCTAssertEqual(outcome, .unavailable)
        XCTAssertEqual(callTimes, [2, 7, 17, 37, 57, 77], "2/5/10/20 s backoff, at most 6 calls in 90 s (E1-C07)")
        XCTAssertLessThanOrEqual(clock.timeIntervalSince(start), 90.0001)
        XCTAssertFalse(tracker.isPending(key), "no permanent pending at T=90 s")
        XCTAssertEqual(tracker.pendingKeys.count, 0)
        XCTAssertEqual(presented.count, 1, "exactly one unavailable toast")
        if case .toast(let toast)? = presented.first?.content {
            XCTAssertEqual(toast.message, EconomyCopy.unavailable)
            XCTAssertFalse(toast.message.lowercased().contains("balance"), "C-8: never promises the balance")
        } else { XCTFail("toast expected") }
    }

    // MARK: F-W2-2: the window starts when the reward is earned

    func testLongAdStillGetsTheFull90SecondWindow() async {
        for adSeconds in [60.0, 100.0] {
            presented = []
            let tracker = makeTracker()
            let key = UUID()
            var callTimes: [TimeInterval] = []
            tracker.beginIntent(eventKey: key, stamp: session.stamp)   // before the ad
            clock += adSeconds                                         // the ad plays
            let dismissedAt = clock
            fetcher.calls = 0
            fetcher.replies = []
            fetcher.onCall = { [unowned self] in callTimes.append(self.clock.timeIntervalSince(dismissedAt)) }
            guard let task = tracker.track(eventKey: key, stamp: session.stamp) else {
                return XCTFail("a \(adSeconds) s ad must still get the pending state")
            }
            XCTAssertTrue(tracker.isPending(key))
            let outcome = await task.value
            XCTAssertEqual(outcome, .unavailable)
            XCTAssertEqual(callTimes, [2, 7, 17, 37, 57, 77], "full budget after a \(adSeconds) s ad")
            XCTAssertEqual(presented.count, 1)
            center.dismissCurrent()
        }
    }

    func testLongAdThenConfirmedCelebratesWithRecordedAtDuringTheAd() async {
        let tracker = makeTracker()
        let key = UUID()
        tracker.beginIntent(eventKey: key, stamp: session.stamp)
        let adStart = clock
        clock += 100
        // SSV recorded the row while the ad was still on screen.
        fetcher.replies = [status(.notFound), status(.applied, granted: 30, recordedAt: adStart.addingTimeInterval(40))]
        let outcome = await tracker.track(eventKey: key, stamp: session.stamp)?.value
        XCTAssertEqual(outcome, .confirmed(celebrated: true))
        XCTAssertEqual(allKeys, ["reward:\(key.uuidString.lowercased())"])
    }

    func testWindowRestartKeepsTheAccountAndEpochBinding() async {
        let tracker = makeTracker()
        let key = UUID()
        let stampA = session.stamp
        tracker.beginIntent(eventKey: key, stamp: stampA)
        clock += 100
        session.accountDidChange(to: userB)
        XCTAssertNil(tracker.track(eventKey: key, stamp: stampA))
        XCTAssertNil(tracker.track(eventKey: key, stamp: session.stamp))
        XCTAssertNil(intents.startVerificationWindow(eventKey: key.uuidString.lowercased(), stamp: session.stamp))
        XCTAssertEqual(fetcher.calls, 0)
    }

    func testIntentStoreWindowAndTolerance() {
        let stamp = session.stamp
        let begun = intents.begin(eventKey: "evt", stamp: stamp)
        clock += 120
        XCTAssertNil(intents.liveIntent(for: "evt", stamp: stamp), "dead without a restart")
        let restarted = intents.startVerificationWindow(eventKey: "evt", stamp: stamp)
        XCTAssertEqual(restarted?.createdAt, begun.createdAt, "createdAt kept for the 5 min tolerance")
        XCTAssertEqual(restarted?.windowStartedAt, clock)
        XCTAssertNotNil(intents.liveIntent(for: "evt", stamp: stamp))
        XCTAssertFalse(intents.mayCelebrate(eventKey: "evt", isApplied: true,
                                            recordedAt: begun.createdAt.addingTimeInterval(-301), stamp: stamp))
        XCTAssertTrue(intents.mayCelebrate(eventKey: "evt", isApplied: true,
                                           recordedAt: begun.createdAt.addingTimeInterval(60), stamp: stamp))
        clock += 91
        XCTAssertEqual(intents.purgeExpired().map(\.eventKey), ["evt"])
    }

    // MARK: F-W2-3: status RPC missing on the backend (before O8)

    func testMissingStatusFunctionEndsPendingSilentlyAndIsRemembered() async {
        let tracker = makeTracker()
        let first = UUID()
        fetcher.replies = [.failure(.functionMissing)]
        tracker.beginIntent(eventKey: first, stamp: session.stamp)
        let outcome = await tracker.track(eventKey: first, stamp: session.stamp)?.value
        XCTAssertEqual(outcome, .unverifiable)
        XCTAssertEqual(allKeys, [], "no 'couldn't confirm' toast")
        XCTAssertFalse(tracker.isPending(first))
        XCTAssertEqual(intents.count, 0)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(balanceRefreshes, 1, "balance refresh only")
        XCTAssertTrue(memo.isMissing(ServerFunctionMemo.economyEventStatus))

        // Same session: no pending UI, no request at all.
        let second = UUID()
        tracker.beginIntent(eventKey: second, stamp: session.stamp)
        XCTAssertNil(tracker.track(eventKey: second, stamp: session.stamp))
        XCTAssertFalse(tracker.isPending(second))
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(fetcher.calls, 1)
        XCTAssertEqual(balanceRefreshes, 2)
        XCTAssertEqual(allKeys, [])
        XCTAssertEqual(intents.count, 0)
    }

    func testStatusErrorMappingRecognisesAMissingFunction() {
        XCTAssertEqual(SupabaseService.economyStatusFailure(for: LeaderboardRPC.testPostgrestError(code: "PGRST202")),
                       .functionMissing)
        XCTAssertEqual(SupabaseService.economyStatusFailure(for: LeaderboardRPC.testPostgrestError(code: "42883")),
                       .functionMissing)
        XCTAssertEqual(SupabaseService.economyStatusFailure(for: LeaderboardRPC.testHTTPError(status: 404)),
                       .functionMissing)
        XCTAssertEqual(SupabaseService.economyStatusFailure(for: LeaderboardRPC.testPostgrestError(code: "P0001")),
                       .unavailable("test"))
        XCTAssertEqual(SupabaseService.economyStatusFailure(for: URLError(.notConnectedToInternet)), .network)
    }

    func testZeroCoinAppliedIsASilentConfirmation() async {
        let tracker = makeTracker()
        let key = UUID()
        fetcher.replies = [status(.applied, granted: 0, recordedAt: clock)]
        tracker.beginIntent(eventKey: key, stamp: session.stamp)
        let outcome = await tracker.track(eventKey: key, stamp: session.stamp)?.value
        XCTAssertEqual(outcome, .confirmedSilently)
        XCTAssertEqual(allKeys, [], "no 'Reward confirmed' for 0 coins")
        XCTAssertEqual(intents.count, 0)
    }

    // MARK: Live intent / no historical celebration (E1-C04, E1-C06)

    func testNoLiveIntentMeansNoPollingAndNoCelebration() async {
        let tracker = makeTracker()
        let key = UUID()
        // Reinstall / cache wipe / relaunch: the in-memory intent store is empty.
        fetcher.replies = [status(.applied, granted: 50, recordedAt: clock)]
        XCTAssertNil(tracker.track(eventKey: key, stamp: session.stamp))
        XCTAssertEqual(fetcher.calls, 0)
        XCTAssertEqual(allKeys, [])
    }

    func testIntentOfAnotherAccountOrEpochIsNotPolled() async {
        let tracker = makeTracker()
        let key = UUID()
        let stampA = session.stamp
        tracker.beginIntent(eventKey: key, stamp: stampA)
        session.accountDidChange(to: userB)
        XCTAssertNil(tracker.track(eventKey: key, stamp: stampA), "stale stamp")
        XCTAssertNil(tracker.track(eventKey: key, stamp: session.stamp), "intent belongs to A")
        XCTAssertEqual(fetcher.calls, 0)
    }

    func testAccountSwitchDuringPollingAbandonsSilently() async {
        let tracker = makeTracker()
        let key = UUID()
        fetcher.replies = [status(.notFound), status(.applied, granted: 30, recordedAt: clock)]
        fetcher.onCall = { [unowned self] in
            if self.fetcher.calls == 1 { self.session.accountDidChange(to: userB) }
        }
        tracker.beginIntent(eventKey: key, stamp: session.stamp)
        let outcome = await tracker.track(eventKey: key, stamp: session.stamp)?.value
        XCTAssertEqual(outcome, .abandoned)
        XCTAssertEqual(allKeys, [])
        XCTAssertFalse(tracker.isPending(key))
    }

    func testAppliedLongBeforeTheIntentIsNotCelebrated() async {
        let tracker = makeTracker()
        let key = UUID()
        // recorded_at < createdAt − 5 min: a historical event, not this action.
        fetcher.replies = [status(.applied, granted: 30, recordedAt: clock.addingTimeInterval(-600))]
        tracker.beginIntent(eventKey: key, stamp: session.stamp)
        let outcome = await tracker.track(eventKey: key, stamp: session.stamp)?.value
        XCTAssertEqual(outcome, .confirmed(celebrated: false))
        XCTAssertEqual(allKeys, [])
        XCTAssertEqual(intents.count, 0)
    }

    func testConfirmedRewardWaitsWhileProtected() async {
        let tracker = makeTracker()
        let key = UUID()
        fetcher.replies = [status(.applied, granted: 30, recordedAt: clock)]
        tracker.beginIntent(eventKey: key, stamp: session.stamp)
        safety.reportGamePhase(.playing)
        _ = await tracker.track(eventKey: key, stamp: session.stamp)?.value
        XCTAssertEqual(presented.count, 0, "nothing during a round")
        XCTAssertEqual(center.queuedCount, 1)
        safety.reportGamePhase(.finished)
        XCTAssertEqual(presented.map(\.key), ["reward:\(key.uuidString.lowercased())"])
    }

    // MARK: Status RPC decoding

    func testStatusDecoding() {
        let applied = EconomyEventStatus.decode(Data(#"{"status":"applied","granted":30,"recorded_at":"2026-12-01T10:00:00+00:00"}"#.utf8))
        XCTAssertEqual(applied?.kind, .applied)
        XCTAssertEqual(applied?.granted, 30)
        XCTAssertEqual(applied?.recordedAt, Date(timeIntervalSince1970: 1_796_119_200))
        let fraction = EconomyEventStatus.decode(Data(#"{"status":"capped","granted":0,"recorded_at":"2026-12-01T10:00:00.123456+00:00"}"#.utf8))
        XCTAssertEqual(fraction?.kind, .capped)
        XCTAssertNotNil(fraction?.recordedAt)
        let missing = EconomyEventStatus.decode(Data(#"{"status":"not_found","granted":0,"recorded_at":null}"#.utf8))
        XCTAssertEqual(missing, EconomyEventStatus(kind: .notFound, granted: 0, recordedAt: nil))
        XCTAssertNil(EconomyEventStatus.decode(Data("[]".utf8)))
        XCTAssertEqual(EconomyStatusKind(serverStatus: "something_new"), .rejected)
    }

    // MARK: Shop / restore presentation (E1-M03)

    func testShopOutcomesMapToTheirOwnPresentation() {
        guard case .toast(let first)? = EconomyNotices.coinPackResult(.success(creditedCoins: 500, delivery: .creditedNow)),
              case .toast(let replay)? = EconomyNotices.coinPackResult(.success(creditedCoins: 500, delivery: .alreadyCredited))
        else { return XCTFail("toasts expected") }
        XCTAssertEqual(first.tone, .success)
        XCTAssertEqual(replay.tone, .info)
        if case .actionCard(let card)? = EconomyNotices.coinPackResult(.pending) {
            XCTAssertEqual(card.eyebrow, "Pending")
        } else { XCTFail("pending → card") }
        XCTAssertNil(EconomyNotices.coinPackResult(.cancelled))
        if case .banner(let banner)? = EconomyNotices.coinPackResult(.failed(message: "x")) {
            XCTAssertEqual(banner.tone, .error)
        } else { XCTFail("failure → error banner") }
    }

    func testProvisionalIsPendingConfirmationNeverIsYours() {
        for content in [EconomyNotices.premiumResult(.provisional, itemName: "Neon"), EconomyNotices.removeAdsResult(.provisional)] {
            guard case .actionCard(let card)? = content else { return XCTFail("provisional → pending card") }
            XCTAssertEqual(card.eyebrow, "Pending confirmation")
            XCTAssertFalse(PresentationContent.actionCard(card).announcement.contains("is yours"))
        }
        for result in [PremiumPurchaseResult.pending, .deferred] {
            guard case .actionCard? = EconomyNotices.premiumResult(result, itemName: "Neon") else {
                return XCTFail("\(result) → pending card")
            }
        }
        if case .toast(let toast)? = EconomyNotices.premiumResult(.success, itemName: "Neon") {
            XCTAssertTrue(toast.message.contains("is yours"))
        } else { XCTFail() }
    }

    func testRestoreIsOneSummaryModalWithASingleButton() {
        for result in [RestorePurchasesResult.restored(2), .nothingToRestore, .failed(message: "offline")] {
            guard case .modal(let modal) = EconomyNotices.restoreSummary(result) else { return XCTFail("modal") }
            XCTAssertFalse(modal.showsCancel)
            XCTAssertEqual(modal.confirm.title, "OK")
        }
        if case .modal(let modal) = EconomyNotices.restoreSummary(.restored(1)) {
            XCTAssertEqual(modal.message, "Restored 1 purchase.")
        }
    }

    func testCenterShowHelperUsesTheCurrentStampAndUniqueKeys() {
        XCTAssertEqual(center.show(.toast(ToastModel(message: "a"))), .presented)
        XCTAssertEqual(center.show(.toast(ToastModel(message: "a"))), .queued, "user notices are not deduplicated")
        XCTAssertEqual(presented.first?.stamp, session.stamp)
    }

    // MARK: Game Over progress (read-only, E1-G01)

    func testGameOverProgressDeltasFromThePreviousSnapshot() {
        var profile = PlayerProfile()
        profile.seasonXP = 450
        profile.seasonTier = 2
        profile.completedChallenges = ["c1", "c2"]
        profile.activeChallenge = ""
        var quest = DailyQuest.generate(seed: 20261209)[0]
        quest.progress = quest.goal
        quest.completed = true
        let previous = GameOverProgressSnapshot(seasonXP: 400, completedChallenges: ["c1"], questDay: "2026-12-09",
                                                completedQuestIDs: [])
        let summary = GameOverProgressSummary.make(profile: profile, quests: [quest], questDay: "2026-12-09",
                                                   previous: previous, challengeTitle: { "Title \($0)" })
        XCTAssertEqual(summary.completedChallenge, "Title c2")
        XCTAssertEqual(summary.seasonXPGained, 50)
        XCTAssertEqual(summary.seasonXPInTier, 450 % GameConfig.seasonXPPerTier)
        XCTAssertEqual(summary.quests.first?.completedThisRound, true)

        let first = GameOverProgressSummary.make(profile: profile, quests: [quest], questDay: "2026-12-09",
                                                 previous: nil, challengeTitle: { "Title \($0)" })
        XCTAssertNil(first.seasonXPGained, "no snapshot: no invented delta")
        XCTAssertNil(first.completedChallenge)
        XCTAssertEqual(first.quests.first?.completedThisRound, false)
    }
}
