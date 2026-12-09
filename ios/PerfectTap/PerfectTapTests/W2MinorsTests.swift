import Combine
import XCTest
#if canImport(PerfectTap)
@testable import PerfectTap
#endif

@MainActor
private final class W2FeedbackSpy: FeedbackPlaying {
    var played: [FeedbackEvent] = []
    func play(_ event: FeedbackEvent) -> Bool { played.append(event); return true }
}

@MainActor
private final class W2AnnouncerSpy: PresentationAnnouncing {
    var texts: [String] = []
    func announce(_ text: String) { texts.append(text) }
}

/// Wave 3 follow-up of the Wave 2 minor findings (F_TEST_MATRIX_W2 §5):
/// F-W2-4 (round-finish hand-off), F-W2-12 (historical wheel spin, Game Over
/// deltas per result), F-W2-13 (PurchaseEnvironmentAlert gate).
@MainActor
final class W2MinorsTests: XCTestCase {

    private var suites: [String] = []

    override func tearDown() async throws {
        suites.forEach { UserDefaults().removePersistentDomain(forName: $0) }
        suites = []
    }

    private func isolatedDefaults() -> UserDefaults {
        let name = "W2MinorsTests.\(UUID().uuidString)"
        suites.append(name)
        return UserDefaults(suiteName: name)!
    }

    /// Lets the main queue run everything enqueued before this call.
    private func nextMainRunLoopTurn() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { c.resume() }
        }
    }

    private func bind(_ safety: GameplaySafety, _ router: AppRouter) {
        safety.bindAppSources(router: router,
                              purchaseInProgress: Just(false).eraseToAnyPublisher(),
                              appleSignInInProgress: Just(false).eraseToAnyPublisher())
    }

    private func result() -> GameResult {
        GameResult(score: 1, maxCombo: 0, mode: .classic, coinsEarned: 0, xpEarned: 0,
                   leveledUp: nil, newAchievements: [], isNewBest: false)
    }

    private func card(_ key: String, session: AccountSession) -> PresentationRequest {
        PresentationRequest(
            key: key,
            content: .actionCard(ActionCardModel(title: "Card \(key)",
                                                 primary: PresentationButton(title: "Play Now"))),
            stamp: session.stamp, feedback: .invitation)
    }

    // MARK: F-W2-4 round-finish hand-off

    func testFinishedRoundStaysProtectedUntilTheGameRouteIsReplacedThenOneRunLoopTurn() async {
        let safety = GameplaySafety()
        let router = AppRouter()
        bind(safety, router)
        router.push(.game(.classic))
        safety.reportGamePhase(.playing)
        safety.reportGamePhase(.finished)
        XCTAssertTrue(safety.isProtected, "finished on a game screen still on the stack = finish path")

        router.replaceStack(with: [.gameOver(result())])
        XCTAssertTrue(safety.isProtected, "held through the synchronous navigation change")
        XCTAssertTrue(safety.isHandingOffRoundEnd)
        XCTAssertNil(safety.gamePhase)

        await nextMainRunLoopTurn()
        XCTAssertFalse(safety.isProtected, "released on the next run-loop turn, Game Over on screen")
        XCTAssertFalse(safety.isHandingOffRoundEnd)
    }

    func testLeavingARunningRoundStillReleasesImmediately() {
        let safety = GameplaySafety()
        let router = AppRouter()
        bind(safety, router)
        router.push(.game(.zen))
        safety.reportGamePhase(.playing)
        router.popToRoot()   // EXIT button: not the finish path
        XCTAssertFalse(safety.isProtected)
        XCTAssertFalse(safety.isHandingOffRoundEnd)
    }

    func testANewRoundPushedDuringTheHandOffStaysProtected() async {
        let safety = GameplaySafety()
        let router = AppRouter()
        bind(safety, router)
        router.push(.game(.classic))
        safety.reportGamePhase(.finished)
        router.replaceStack(with: [.gameOver(result())])
        router.replaceStack(with: [.game(.classic)])   // "Play again" in the same turn
        await nextMainRunLoopTurn()
        XCTAssertTrue(safety.isProtected, "the new round's route keeps protection after the hand-off")
    }

    func testRealFinishPathPresentsNothingUntilGameOverIsOnScreen() async {
        let safety = GameplaySafety()
        let session = AccountSession(accountID: "user-a")
        let feedback = W2FeedbackSpy()
        let announcer = W2AnnouncerSpy()
        let center = PresentationCenter(safety: safety, session: session, feedback: feedback,
                                        announcer: announcer,
                                        store: PresentedEventStore(defaults: isolatedDefaults()),
                                        autoDismiss: false, isVoiceOverRunning: { false })
        let router = AppRouter()
        bind(safety, router)
        let vm = GameViewModel()
        // Same subscription GameView makes (its single `.onReceive(vm.$phase)` line).
        let sub = vm.$phase.sink { safety.reportGamePhase($0) }
        defer { sub.cancel(); vm.cleanup() }

        router.push(.game(.classic))
        vm.setup(mode: .classic, profile: PlayerProfile())
        vm.cleanup()   // drive frames manually
        for t in 0...3 { vm.step(now: 100 + CFTimeInterval(t)) }
        XCTAssertEqual(vm.phase, .playing)
        XCTAssertEqual(center.enqueue(card("invite", session: session)), .queued)

        var insideFinish: (shown: Bool, feedback: Int, announcements: Int)?
        vm.onGameFinished = { result in
            // GameView's existing callback: one stack replacement.
            router.replaceStack(with: [.gameOver(result)])
            insideFinish = (center.current != nil, feedback.played.count, announcer.texts.count)
        }
        vm.quit()

        XCTAssertEqual(vm.phase, .finished)
        XCTAssertEqual(insideFinish?.shown, false, "nothing presented inside finish()")
        XCTAssertEqual(insideFinish?.feedback, 0, "no feedback inside finish()")
        XCTAssertEqual(insideFinish?.announcements, 0, "no VoiceOver inside finish()")
        XCTAssertNil(center.current, "still nothing when finish() returns")
        XCTAssertEqual(feedback.played, [])

        await nextMainRunLoopTurn()
        XCTAssertEqual(center.current?.request.key, "invite", "shown once Game Over is the screen")
        XCTAssertEqual(feedback.played, [.invitation])
        XCTAssertEqual(announcer.texts.count, 1)
    }

    // MARK: F-W2-12 wheel spin resumed on appear

    func testResumedWheelSpinNeverCelebrates() {
        XCTAssertEqual(WheelSpinFinalizeDisplay.decide(celebrate: true, neutralMessage: nil, resumed: true), .silent,
                       "a historical spin never says \"You won\"")
        XCTAssertEqual(WheelSpinFinalizeDisplay.decide(celebrate: false, neutralMessage: "Daily limit reached.",
                                                       resumed: true), .silent)
    }

    func testLiveWheelSpinKeepsItsExistingDisplay() {
        XCTAssertEqual(WheelSpinFinalizeDisplay.decide(celebrate: true, neutralMessage: nil, resumed: false),
                       .youWon(playSound: true))
        XCTAssertEqual(WheelSpinFinalizeDisplay.decide(celebrate: false, neutralMessage: "Daily limit reached.",
                                                       resumed: false), .neutral("Daily limit reached."))
        XCTAssertEqual(WheelSpinFinalizeDisplay.decide(celebrate: false, neutralMessage: nil, resumed: false), .silent,
                       "duplicate reply: silent confirmation")
    }

    // MARK: F-W2-12 Game Over deltas once per result

    private func snapshot(_ xp: Int, challenges: [String] = []) -> GameOverProgressSnapshot {
        GameOverProgressSnapshot(seasonXP: xp, completedChallenges: challenges, questDay: "2026-12-09",
                                 completedQuestIDs: [])
    }

    func testGameOverBaselineIsTakenOncePerResult() {
        let d = isolatedDefaults()
        XCTAssertNil(GameOverProgressStore.baseline(forResult: "r1", current: snapshot(100), accountID: "u1", defaults: d),
                     "first Game Over: no baseline")
        XCTAssertNil(GameOverProgressStore.baseline(forResult: "r1", current: snapshot(100), accountID: "u1", defaults: d),
                     "same Game Over re-appearing keeps its (empty) baseline")

        XCTAssertEqual(GameOverProgressStore.baseline(forResult: "r2", current: snapshot(150), accountID: "u1", defaults: d),
                       snapshot(100), "next round compares with the previous round's state")
        // Re-appear of r2 (back from another screen): the same baseline, not r2 itself.
        XCTAssertEqual(GameOverProgressStore.baseline(forResult: "r2", current: snapshot(150), accountID: "u1", defaults: d),
                       snapshot(100), "deltas do not reset to zero on re-appear")
        XCTAssertEqual(GameOverProgressStore.load(accountID: "u1", defaults: d), snapshot(150))
        XCTAssertNil(GameOverProgressStore.baseline(forResult: "r2", current: snapshot(10), accountID: "u2", defaults: d),
                     "per account")
    }

    func testGameOverSummaryDeltaIsStableAcrossReappear() {
        let d = isolatedDefaults()
        var profile = PlayerProfile()
        profile.seasonXP = 400
        _ = GameOverProgressSection.summary(resultID: "r1", account: "u1", profile: profile, quests: [],
                                            day: "2026-12-09", defaults: d)
        profile.seasonXP = 460
        let first = GameOverProgressSection.summary(resultID: "r2", account: "u1", profile: profile, quests: [],
                                                    day: "2026-12-09", defaults: d)
        let again = GameOverProgressSection.summary(resultID: "r2", account: "u1", profile: profile, quests: [],
                                                    day: "2026-12-09", defaults: d)
        XCTAssertEqual(first.seasonXPGained, 60)
        XCTAssertEqual(again.seasonXPGained, 60, "was 0 before F-W2-12 (snapshot re-saved on every appear)")
    }

    func testGameOverStoreReadsTheWave2SnapshotAsBaseline() throws {
        let d = isolatedDefaults()
        d.set(try JSONEncoder().encode(snapshot(70)), forKey: "pt_gameover_progress_v1.u1")
        XCTAssertEqual(GameOverProgressStore.baseline(forResult: "r1", current: snapshot(90), accountID: "u1", defaults: d),
                       snapshot(70))
    }

    // MARK: F-W2-13 PurchaseEnvironmentAlert gate

    func testPurchaseEnvironmentAlertWaitsWhileProtectedOrBusy() {
        XCTAssertTrue(PurchaseEnvironmentAlert.mayShow(pending: true, isProtected: false, isBusy: false, hostKind: nil))
        XCTAssertFalse(PurchaseEnvironmentAlert.mayShow(pending: false, isProtected: false, isBusy: false, hostKind: nil))
        XCTAssertFalse(PurchaseEnvironmentAlert.mayShow(pending: true, isProtected: true, isBusy: false, hostKind: nil))
        XCTAssertFalse(PurchaseEnvironmentAlert.mayShow(pending: true, isProtected: false, isBusy: true, hostKind: nil),
                       "waits for the purchase flow / sheets / tutorial")
    }

    func testPurchaseEnvironmentAlertNeverCoShowsWithAHostModal() {
        XCTAssertFalse(PurchaseEnvironmentAlert.mayShow(pending: true, isProtected: false, isBusy: false, hostKind: .modal))
        XCTAssertFalse(PurchaseEnvironmentAlert.mayShow(pending: true, isProtected: false, isBusy: false,
                                                        hostKind: .celebration))
        for kind in [PresentationKind.toast, .banner, .actionCard] {
            XCTAssertTrue(PurchaseEnvironmentAlert.mayShow(pending: true, isProtected: false, isBusy: false, hostKind: kind),
                          "\(kind) is not a modal")
        }
    }

    func testPurchaseEnvironmentAlertIsRaisedOncePerTransaction() {
        let notice = PurchaseEnvironmentNotice(defaults: isolatedDefaults())
        notice.markMismatch(transactionID: 9, uid: "u1")
        XCTAssertTrue(notice.isPresented)
        notice.isPresented = false   // user tapped OK
        notice.markMismatch(transactionID: 9, uid: "u1")
        XCTAssertFalse(notice.isPresented, "the same transaction (listener + flow + relaunch) alerts once")
        notice.markMismatch(transactionID: 10, uid: "u1")
        XCTAssertTrue(notice.isPresented, "a different transaction alerts")
    }
}
