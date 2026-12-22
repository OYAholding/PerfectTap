import XCTest
#if canImport(PerfectTap)
@testable import PerfectTap
#endif

@MainActor
private final class SpyFeedback: FeedbackPlaying {
    var played: [FeedbackEvent] = []
    func play(_ event: FeedbackEvent) -> Bool { played.append(event); return true }
}

@MainActor
private final class SpyAnnouncer: PresentationAnnouncing {
    var texts: [String] = []
    func announce(_ text: String) { texts.append(text) }
}

/// PresentationCenter (plan §8.2, §8.5, §10, acceptance criteria 5–6).
@MainActor
final class PresentationCenterTests: XCTestCase {

    private var safety: GameplaySafety!
    private var session: AccountSession!
    private var feedback: SpyFeedback!
    private var announcer: SpyAnnouncer!
    private var center: PresentationCenter!
    private var presented: [String] = []
    private var dropped: [(String, PresentationDropReason)] = []
    private var clock = Date(timeIntervalSince1970: 2_000_000)
    private var defaultsSuite: String!

    override func setUp() async throws {
        safety = GameplaySafety()
        session = AccountSession(accountID: "user-a")
        feedback = SpyFeedback()
        announcer = SpyAnnouncer()
        defaultsSuite = "PresentationCenterTests.\(UUID().uuidString)"
        let store = PresentedEventStore(defaults: UserDefaults(suiteName: defaultsSuite)!)
        center = PresentationCenter(safety: safety, session: session, feedback: feedback,
                                    announcer: announcer, store: store, autoDismiss: false,
                                    isVoiceOverRunning: { false }, now: { [unowned self] in self.clock })
        presented = []
        dropped = []
        center.onPresent = { [unowned self] in self.presented.append($0.key) }
        center.onDrop = { [unowned self] in self.dropped.append(($0.key, $1)) }
    }

    override func tearDown() async throws {
        UserDefaults().removePersistentDomain(forName: defaultsSuite)
        center = nil
    }

    // MARK: Helpers

    private func card(_ key: String, priority: PresentationPriority? = nil,
                      expiresAt: Date? = nil, stamp: AccountStamp? = nil,
                      feedback: FeedbackEvent? = .invitation,
                      persistentKey: String? = nil,
                      revalidate: (@MainActor () async -> Bool)? = nil) -> PresentationRequest {
        PresentationRequest(
            key: key,
            content: .actionCard(ActionCardModel(title: "Card \(key)",
                                                 primary: PresentationButton(title: "Play Now"))),
            stamp: stamp ?? session.stamp, priority: priority, expiresAt: expiresAt,
            feedback: feedback, persistentKey: persistentKey, revalidate: revalidate)
    }

    private func toast(_ key: String, policy: ProtectedPolicy? = nil) -> PresentationRequest {
        PresentationRequest(key: key, content: .toast(ToastModel(message: "Toast \(key)")),
                            stamp: session.stamp, whileProtected: policy, feedback: .success)
    }

    private func startRound() { safety.reportGamePhase(.countdown(3)) }
    private func endRound() { safety.reportGamePhase(.finished) }

    private func assertSilent(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(center.current, file: file, line: line)
        XCTAssertEqual(presented, [], file: file, line: line)
        XCTAssertEqual(feedback.played, [], file: file, line: line)
        XCTAssertEqual(announcer.texts, [], file: file, line: line)
    }

    // MARK: Modals the player asked for (Buy)

    private func buy() -> PresentationEnqueueResult {
        center.presentRequestedModal(key: "buy:x", ModalModel(title: "Buy?", confirm: PresentationButton(title: "Buy")))
    }

    func testRequestedModalOpensOverACardOnceAndTheCardComesBack() async {
        center.enqueue(card("invite"))
        XCTAssertEqual(center.current?.request.key, "invite")
        XCTAssertEqual(buy(), .presented)
        XCTAssertEqual(center.current?.request.key, "buy:x")
        XCTAssertEqual(buy(), .duplicate, "a second tap does not stack a second confirmation")
        XCTAssertEqual(center.queuedKeys, ["invite"])
        center.dismissCurrent()
        await center.settle()
        XCTAssertEqual(center.current?.request.key, "invite", "the displaced card is not lost")
        center.dismissCurrent()
        XCTAssertEqual(buy(), .presented, "the player may ask again")
    }

    func testRequestedModalReplacesAToast() {
        center.enqueue(toast("t"))
        XCTAssertEqual(buy(), .presented)
        XCTAssertEqual(center.queuedKeys, [], "a toast is not shown again")
    }

    func testRequestedModalNeverInterruptsARoundOrAnotherModal() {
        startRound()
        XCTAssertEqual(buy(), .queued)
        XCTAssertEqual(buy(), .duplicate)
        assertSilent()
        endRound()
        XCTAssertEqual(center.current?.request.key, "buy:x")
        XCTAssertEqual(center.presentRequestedModal(key: "buy:y", ModalModel(title: "Other?", confirm: PresentationButton(title: "Buy"))), .queued)
        XCTAssertEqual(center.current?.request.key, "buy:x")
    }

    // MARK: Criterion 5: nothing during countdown / playing / revive

    func testEventsDuringCountdownPlayingReviveProduceNothingThenShowAfter() async {
        var revalidations = 0
        safety.reportGamePhase(.countdown(3))
        center.enqueue(card("invite", revalidate: { revalidations += 1; return true }))
        safety.reportGamePhase(.countdown(1))
        safety.reportGamePhase(.playing)
        center.enqueue(card("friend", priority: .medium))
        safety.reportGamePhase(.revive)
        center.enqueue(PresentationRequest(
            key: "celebrate", content: .celebration(CelebrationModel(title: "New best")),
            stamp: session.stamp, priority: .low, feedback: .achievement))
        safety.reportGamePhase(.countdown(3))   // revived
        safety.reportGamePhase(.playing)
        assertSilent()
        XCTAssertEqual(revalidations, 0, "no revalidation while protected")
        XCTAssertEqual(center.queuedCount, 3)

        endRound()
        await center.settle()
        XCTAssertEqual(revalidations, 1, "revalidated right before display")
        XCTAssertEqual(presented, ["invite"])
        XCTAssertEqual(feedback.played, [.invitation])
        XCTAssertEqual(announcer.texts.count, 1)
    }

    func testSystemSheetAndFullScreenAdAlsoProtect() {
        let ad = safety.beginSystemSheet(.fullScreenAd)
        center.enqueue(card("a"))
        assertSilent()
        ad.end()
        XCTAssertEqual(presented, ["a"])
    }

    func testProtectionStartingWhileShowingRemovesWithoutAnimationAndRequeues() {
        center.enqueue(card("a"))
        XCTAssertEqual(center.current?.request.key, "a")
        XCTAssertTrue(center.animatesChanges)
        startRound()
        XCTAssertNil(center.current)
        XCTAssertFalse(center.animatesChanges, "dismissed without animation")
        XCTAssertEqual(center.queuedKeys, ["a"])
        endRound()
        XCTAssertEqual(center.current?.request.key, "a", "shown again after the round")
        XCTAssertEqual(presented, ["a", "a"])
    }

    func testShowingToastIsDiscardedWhenProtectionStarts() {
        center.enqueue(toast("t"))
        XCTAssertEqual(center.current?.request.key, "t")
        startRound()
        endRound()
        XCTAssertNil(center.current)
        XCTAssertEqual(dropped.map(\.1), [.droppedWhileProtected])
    }

    func testToastPolicyWhileProtected() {
        startRound()
        XCTAssertEqual(center.enqueue(toast("declined")), .dropped(.droppedWhileProtected))
        XCTAssertEqual(center.enqueue(toast("accepted", policy: .queue)), .queued)
        assertSilent()
        endRound()
        XCTAssertEqual(presented, ["accepted"])
    }

    func testRevalidationFailureDiscards() async {
        startRound()
        center.enqueue(card("stale-invite", revalidate: { false }))
        center.enqueue(card("next", priority: .low))
        endRound()
        await center.settle()
        XCTAssertEqual(presented, ["next"])
        XCTAssertTrue(dropped.contains { $0 == ("stale-invite", .invalidated) })
    }

    func testProtectionDuringRevalidationRequeuesAndRevalidatesAgain() async {
        var calls = 0
        var gate: CheckedContinuation<Void, Never>?
        center.enqueue(card("a", revalidate: {
            calls += 1
            if calls == 1 { await withCheckedContinuation { gate = $0 } }
            return true
        }))
        for _ in 0..<20 where gate == nil { await Task.yield() }
        XCTAssertTrue(center.isRevalidating)
        startRound()
        gate?.resume()
        await center.settle()
        assertSilent()
        XCTAssertEqual(center.queuedKeys, ["a"])
        endRound()
        await center.settle()
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(presented, ["a"])
    }

    // MARK: Criterion 6: account isolation

    func testStaleEpochIsDroppedAtEnqueue() {
        let old = session.stamp
        session.accountDidChange(to: "user-b")
        XCTAssertEqual(center.enqueue(card("late", stamp: old)), .dropped(.staleAccount))
        XCTAssertNil(center.current)
    }

    func testAccountSwitchClearsQueueAndCurrent() {
        center.enqueue(card("showing"))
        startRound()
        center.enqueue(card("queued"))
        session.accountDidChange(to: "user-b")
        XCTAssertNil(center.current)
        XCTAssertEqual(center.queuedCount, 0)
        endRound()
        XCTAssertNil(center.current)
        XCTAssertEqual(presented, ["showing"])
    }

    func testSwitchDuringRevalidationNeverShowsOldAccountRequest() async {
        var gate: CheckedContinuation<Void, Never>?
        center.enqueue(card("a", revalidate: { await withCheckedContinuation { gate = $0 }; return true }))
        for _ in 0..<20 where gate == nil { await Task.yield() }
        session.accountDidChange(to: "user-b")
        gate?.resume()
        await center.settle()
        XCTAssertNil(center.current)
        XCTAssertEqual(presented, [])
    }

    func testButtonActionIsDroppedForStaleStampAndRunsOtherwise() {
        var ran = 0
        let button = PresentationButton(title: "Play Now") { ran += 1 }
        center.enqueue(card("a"))
        center.perform(button, in: center.current!.id)
        XCTAssertEqual(ran, 1)
        XCTAssertNil(center.current)

        center.enqueue(card("b"))
        let id = center.current!.id
        center.perform(button, in: UUID())   // not the showing one
        XCTAssertEqual(ran, 1)
        center.perform(button, in: id)
        XCTAssertEqual(ran, 2)
    }

    // MARK: Queue semantics

    func testPriorityOrderThenFIFO() {
        startRound()
        center.enqueue(card("low", priority: .low))
        center.enqueue(card("med1", priority: .medium))
        center.enqueue(card("high", priority: .high))
        center.enqueue(card("med2", priority: .medium))
        XCTAssertEqual(center.queuedKeys, ["high", "med1", "med2", "low"])
        endRound()
        var order: [String] = []
        while let key = center.current?.request.key {
            order.append(key)
            center.dismissCurrent()
        }
        XCTAssertEqual(order, ["high", "med1", "med2", "low"])
    }

    func testDedupeByKeyAcrossQueueCurrentAndSession() {
        XCTAssertEqual(center.enqueue(card("row-1")), .presented)
        XCTAssertEqual(center.enqueue(card("row-1")), .duplicate)
        center.dismissCurrent()
        XCTAssertEqual(center.enqueue(card("row-1")), .duplicate, "already shown this session")
        center.forgetPresented(key: "row-1")
        XCTAssertEqual(center.enqueue(card("row-1")), .presented)
        startRound()
        XCTAssertEqual(center.enqueue(card("row-2")), .queued)
        XCTAssertEqual(center.enqueue(card("row-2")), .duplicate)
    }

    func testPersistentKeyDedupesViaPresentedEventStore() {
        center.enqueue(card("c1", persistentKey: "evt-9"))
        center.dismissCurrent()
        XCTAssertEqual(center.enqueue(card("c2", persistentKey: "evt-9")), .dropped(.alreadyPresented))
    }

    func testExpiryDropsQueuedAndExpiredAtEnqueue() {
        XCTAssertEqual(center.enqueue(card("past", expiresAt: clock.addingTimeInterval(-1))), .dropped(.expired))
        startRound()
        center.enqueue(card("soon", expiresAt: clock.addingTimeInterval(30)))
        center.enqueue(card("later", priority: .low, expiresAt: clock.addingTimeInterval(600)))
        clock = clock.addingTimeInterval(60)
        endRound()
        XCTAssertEqual(presented, ["later"])
        XCTAssertTrue(dropped.contains { $0 == ("soon", .expired) })
    }

    func testBusyHoldsCardsButAllowWhileBusyPasses() {
        let busy = safety.beginBusy(.homeSheet)
        center.enqueue(card("card"))
        XCTAssertNil(center.current)
        var urgent = card("urgent", priority: .low)
        urgent.allowWhileBusy = true
        center.enqueue(urgent)
        XCTAssertEqual(center.current?.request.key, "urgent")
        center.dismissCurrent()
        XCTAssertNil(center.current)
        busy.end()
        XCTAssertEqual(center.current?.request.key, "card")
    }

    // F-W2-1: a card with a dwell steps aside on its own; the queue flows and
    // the key is not shown again in this epoch.
    func testActionCardDwellStepsAsideAndNextItemFlows() async throws {
        let timed = PresentationCenter(safety: safety, session: session, feedback: feedback,
                                       announcer: announcer, store: nil, autoDismiss: true,
                                       isVoiceOverRunning: { false })
        var shown: [String] = []
        timed.onPresent = { shown.append($0.key) }
        var social = card("friend-request:r1")
        social.dwell = 0.05
        timed.enqueue(social)
        timed.enqueue(toast("reward:x", policy: .queue))
        XCTAssertEqual(timed.current?.request.key, "friend-request:r1")
        XCTAssertEqual(timed.queuedKeys, ["reward:x"])

        for _ in 0..<100 where timed.current?.request.key == "friend-request:r1" {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(timed.current?.request.key, "reward:x", "the card no longer blocks the queue")
        timed.dismissCurrent()
        XCTAssertEqual(timed.enqueue(social), .duplicate, "not re-presented after timing out")
        XCTAssertEqual(shown, ["friend-request:r1", "reward:x"])
    }

    func testCardDwellDoublesWithVoiceOver() async throws {
        let timed = PresentationCenter(safety: safety, session: session, feedback: feedback,
                                       announcer: announcer, store: nil, autoDismiss: true,
                                       isVoiceOverRunning: { true })
        var social = card("friend-request:r1")
        social.dwell = 0.5
        timed.enqueue(social)
        try await Task.sleep(nanoseconds: 650_000_000)
        XCTAssertEqual(timed.current?.request.key, "friend-request:r1", "0.5 s x2 with VoiceOver")
        for _ in 0..<300 where timed.current != nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNil(timed.current)
    }

    func testWithdrawRemovesQueuedAndShowing() {
        startRound()
        center.enqueue(card("x"))
        center.withdraw(key: "x")
        XCTAssertEqual(center.queuedCount, 0)
        endRound()
        center.enqueue(card("y"))
        center.withdraw(key: "y")
        XCTAssertNil(center.current)
    }

    func testModalIsNotAnnouncedButOthersAre() {
        center.enqueue(PresentationRequest(
            key: "m", content: .modal(ModalModel(title: "Remove?", confirm: PresentationButton(title: "Remove", role: .destructive))),
            stamp: session.stamp))
        XCTAssertEqual(announcer.texts, [])
        center.dismissCurrent()
        center.enqueue(toast("t"))
        XCTAssertEqual(announcer.texts, ["Toast t"])
    }

    // MARK: FeedbackEngine

    func testFeedbackEngineIsSilentWhileProtectedAndRespectsSettings() {
        var haptics: [FeedbackEngine.Haptic] = []
        var sounds: [SoundType] = []
        var protected = true
        var level = EffectsLevel.full
        let engine = FeedbackEngine(isProtected: { protected }, effectsLevel: { level },
                                    hapticsEnabled: { true },
                                    playHaptic: { haptics.append($0) }, playSound: { sounds.append($0) })
        XCTAssertFalse(engine.play(.reward))
        XCTAssertTrue(haptics.isEmpty && sounds.isEmpty)
        protected = false
        XCTAssertTrue(engine.play(.reward))
        XCTAssertEqual(haptics, [.impact(.soft)])
        XCTAssertEqual(sounds, [.dailyReward])
        level = .off
        engine.play(.achievement)
        XCTAssertEqual(sounds, [.dailyReward], "EffectsLevel off mutes UI stings")
        XCTAssertEqual(haptics.count, 2)
    }
}
