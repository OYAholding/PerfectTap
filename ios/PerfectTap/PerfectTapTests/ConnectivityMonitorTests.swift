import XCTest
#if canImport(PerfectTap)
@testable import PerfectTap
#endif

/// "You're offline" banner: when it appears, waits, and leaves.
@MainActor
final class ConnectivityMonitorTests: XCTestCase {
    private var safety: GameplaySafety!
    private var session: AccountSession!
    private var center: PresentationCenter!
    private var reconnects = 0

    override func setUp() async throws {
        safety = GameplaySafety()
        session = AccountSession(accountID: "user-a")
        center = PresentationCenter(safety: safety, session: session, store: nil, autoDismiss: false)
        reconnects = 0
    }

    private func makeMonitor(settle: @escaping @MainActor () async -> Void = {}) -> ConnectivityMonitor {
        ConnectivityMonitor(center: center, onReconnect: { [unowned self] in self.reconnects += 1 }, settle: settle)
    }

    private func lose(_ monitor: ConnectivityMonitor) async {
        monitor.pathChanged(isOnline: false)
        await monitor.settled()
        await center.settle()
    }

    private var bannerTitle: String? {
        if case .banner(let model)? = center.current?.request.content { return model.title }
        return nil
    }

    func testShownOnLossAndRemovedWithOneSyncOnReturn() async {
        let monitor = makeMonitor()
        monitor.pathChanged(isOnline: true)
        XCTAssertNil(center.current, "nothing while online")
        await lose(monitor)
        XCTAssertEqual(bannerTitle, "You're offline")
        XCTAssertNotNil(center.current?.request.dwell, "never holds the single slot")
        monitor.pathChanged(isOnline: true)
        XCTAssertNil(center.current)
        XCTAssertEqual(reconnects, 1)
    }

    func testAShortLossIsNotReported() async {
        var monitor: ConnectivityMonitor!
        monitor = makeMonitor(settle: { monitor.pathChanged(isOnline: true) })
        monitor.pathChanged(isOnline: false)
        await monitor.settled()
        await center.settle()
        XCTAssertNil(center.current)
        XCTAssertEqual(reconnects, 0)
    }

    func testNeverDuringARoundAndOnlyIfStillOfflineAfterIt() async {
        let monitor = makeMonitor()
        safety.setGameRouteActive(true)
        safety.reportGamePhase(.playing)
        await lose(monitor)
        XCTAssertNil(center.current, "a round is never interrupted")
        safety.setGameRouteActive(false)
        await center.settle()
        XCTAssertEqual(bannerTitle, "You're offline", "shown after the round")

        monitor.pathChanged(isOnline: true)
        safety.setGameRouteActive(true)
        safety.reportGamePhase(.playing)
        await lose(monitor)
        monitor.pathChanged(isOnline: true)
        safety.setGameRouteActive(false)
        await center.settle()
        XCTAssertNil(center.current, "connection came back during the round")
    }

    func testRetryWhileStillOfflineShowsItAgain() async throws {
        let monitor = makeMonitor()
        await lose(monitor)
        let first = try XCTUnwrap(center.current)
        guard case .banner(let model) = first.request.content, let retry = model.action else { return XCTFail("no Retry") }
        center.perform(retry, in: first.id)
        await center.settle()
        XCTAssertEqual(bannerTitle, "You're offline")
        XCTAssertNotEqual(center.current?.id, first.id)
        XCTAssertEqual(reconnects, 0)
    }

    func testARecordCelebrationComesFirst() async {
        let monitor = makeMonitor()
        monitor.yieldToCelebration()
        XCTAssertNil(center.current, "nothing to yield while online")
        await lose(monitor)
        center.enqueue(key: "record", .banner(BannerModel(title: "Record", message: "", tone: .success)), priority: .medium)
        XCTAssertEqual(bannerTitle, "You're offline")
        monitor.yieldToCelebration()
        await center.settle()
        XCTAssertEqual(bannerTitle, "Record")
        center.dismissCurrent()
        await center.settle()
        XCTAssertEqual(bannerTitle, "You're offline", "back after it, still offline")
        center.dismissCurrent()
        monitor.yieldToCelebration()
        await center.settle()
        XCTAssertNil(center.current, "a banner the player closed does not return")
    }

    func testEachLossIsReportedOnce() async {
        let monitor = makeMonitor()
        await lose(monitor)
        center.dismissCurrent()
        monitor.pathChanged(isOnline: false)   // repeated path update, same loss
        await monitor.settled()
        await center.settle()
        XCTAssertNil(center.current)
        monitor.pathChanged(isOnline: true)
        await lose(monitor)
        XCTAssertEqual(bannerTitle, "You're offline")
    }
}
