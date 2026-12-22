import Combine
import XCTest
#if canImport(PerfectTap)
@testable import PerfectTap
#endif

/// GameplaySafety (plan §8.1): protection from game phase, system sheets and
/// busy reasons. Uses a fresh instance (never `.shared`).
@MainActor
final class GameplaySafetyTests: XCTestCase {

    func testProtectedPhasesMatchPlan() {
        XCTAssertTrue(GameplaySafety.isProtectedPhase(.countdown(3)))
        XCTAssertTrue(GameplaySafety.isProtectedPhase(.playing))
        XCTAssertTrue(GameplaySafety.isProtectedPhase(.revive))
        XCTAssertFalse(GameplaySafety.isProtectedPhase(.finished))
        XCTAssertFalse(GameplaySafety.isProtectedPhase(nil))
    }

    func testFollowsRealGameViewModelPhaseThroughObservationOnly() {
        let safety = GameplaySafety()
        let vm = GameViewModel()
        // Same subscription GameView makes (`.onReceive(vm.$phase)`).
        let sub = vm.$phase.sink { safety.reportGamePhase($0) }
        defer { sub.cancel(); vm.cleanup() }

        vm.setup(mode: .classic, profile: PlayerProfile())
        vm.cleanup()  // drive frames manually
        XCTAssertTrue(safety.isProtected, "countdown is protected")
        for t in 0...3 { vm.step(now: 100 + CFTimeInterval(t)) }
        XCTAssertEqual(vm.phase, .playing)
        XCTAssertTrue(safety.isProtected, "playing is protected")
        vm.quit()
        XCTAssertEqual(vm.phase, .finished)
        XCTAssertFalse(safety.isProtected, "finished is not protected")
    }

    func testGameRouteProtectsBeforeFirstPhaseAndLeavingClearsIt() {
        let safety = GameplaySafety()
        safety.setGameRouteActive(true)
        XCTAssertTrue(safety.isProtected, "route pushed, phase not reported yet")
        safety.reportGamePhase(.revive)
        XCTAssertTrue(safety.isProtected)
        safety.setGameRouteActive(false)
        XCTAssertFalse(safety.isProtected, "leaving the route clears a stale phase")
        XCTAssertNil(safety.gamePhase)
    }

    func testSystemSheetTokensAreCountedAndIdempotent() {
        let safety = GameplaySafety()
        let ad = safety.beginSystemSheet(.fullScreenAd)
        let att = safety.beginSystemSheet(.trackingAuthorization)
        XCTAssertTrue(safety.isProtected)
        ad.end()
        XCTAssertTrue(safety.isProtected, "ATT still open")
        ad.end()
        att.end()
        XCTAssertFalse(safety.isProtected)
    }

    func testBusyIsSeparateFromProtected() {
        let safety = GameplaySafety()
        let busy = safety.beginBusy(.tutorial)
        XCTAssertTrue(safety.isBusy)
        XCTAssertFalse(safety.isProtected)
        XCTAssertFalse(safety.isIdle)
        busy.end()
        XCTAssertTrue(safety.isIdle)
    }

    func testWhileSystemSheetHoldsProtectionForTheOperation() async {
        let safety = GameplaySafety()
        let seen: Bool = await safety.whileSystemSheet(.consentForm) { safety.isProtected }
        XCTAssertTrue(seen)
        XCTAssertFalse(safety.isProtected)
    }

    func testObserverRunsAfterStateIsStored() {
        let safety = GameplaySafety()
        var log: [(Bool, Bool, Bool)] = []
        let sub = safety.observe { p, b in log.append((p, b, safety.isProtected)) }
        defer { sub.cancel() }
        safety.reportGamePhase(.playing)
        safety.reportGamePhase(.playing)   // no change, no callback
        safety.reportGamePhase(.finished)
        XCTAssertEqual(log.count, 2)
        XCTAssertTrue(log[0].0 && log[0].2, "property already holds the new value")
        XCTAssertFalse(log[1].0)
    }

    func testBoundSourcesMapToSheetsAndBusy() {
        let safety = GameplaySafety()
        let router = AppRouter()
        let purchase = CurrentValueSubject<Bool, Never>(false)
        let siwa = CurrentValueSubject<Bool, Never>(false)
        safety.bindAppSources(router: router,
                              purchaseInProgress: purchase.eraseToAnyPublisher(),
                              appleSignInInProgress: siwa.eraseToAnyPublisher())
        XCTAssertTrue(safety.isIdle)
        purchase.send(true)
        XCTAssertTrue(safety.isProtected)
        XCTAssertTrue(safety.isBusy)
        purchase.send(false)
        XCTAssertTrue(safety.isIdle)
        siwa.send(true)
        XCTAssertEqual(safety.openSystemSheets, [.signInWithApple])
        siwa.send(false)
        router.push(.game(.classic))
        XCTAssertTrue(safety.isProtected)
        router.replaceStack(with: [])
        XCTAssertFalse(safety.isProtected)
    }
}
