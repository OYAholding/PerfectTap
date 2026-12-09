import Combine
import XCTest
#if canImport(PerfectTap)
@testable import PerfectTap
#endif

/// AccountSession (plan §8.5): epoch per account, stale stamps, scoped cancels.
@MainActor
final class AccountSessionTests: XCTestCase {

    func testSwitchAndLogoutBumpEpoch() {
        let session = AccountSession(accountID: "user-a")
        let a = session.stamp
        session.accountDidChange(to: "USER-A")   // same account, other case
        XCTAssertEqual(session.stamp, a)
        session.accountDidChange(to: "user-b")
        XCTAssertEqual(session.sessionEpoch, a.epoch + 1)
        session.accountDidChange(to: nil)
        XCTAssertEqual(session.sessionEpoch, a.epoch + 2)
        XCTAssertNil(session.currentAccountID)
    }

    func testStaleStampsAreRejected() {
        let session = AccountSession(accountID: "user-a")
        let old = session.stamp
        XCTAssertTrue(session.isCurrent(old))
        XCTAssertTrue(session.isCurrent(AccountStamp(accountID: "User-A", epoch: old.epoch)))
        session.accountDidChange(to: "user-b")
        XCTAssertFalse(session.isCurrent(old), "other account")
        session.accountDidChange(to: "user-a")
        XCTAssertFalse(session.isCurrent(old), "same account, older epoch")
        XCTAssertTrue(session.isCurrentAccount("user-a"))
    }

    func testScopedRegistrationsCancelOnSwitchOnlyOnce() {
        let session = AccountSession(accountID: "user-a")
        var cancelled = 0
        session.registerAccountScoped { cancelled += 1 }   // handle discarded on purpose
        let subject = PassthroughSubject<Int, Never>()
        var received = 0
        session.registerAccountScoped(subject.sink { _ in received += 1 })
        subject.send(1)
        session.accountDidChange(to: "user-b")
        subject.send(2)
        session.accountDidChange(to: nil)
        XCTAssertEqual(cancelled, 1)
        XCTAssertEqual(received, 1)
        XCTAssertEqual(session.accountScopedCount, 0)
    }

    func testUnregisterDoesNotCancel() {
        let session = AccountSession(accountID: "user-a")
        var cancelled = false
        let handle = session.registerAccountScoped { cancelled = true }
        handle.unregister()
        session.accountDidChange(to: "user-b")
        XCTAssertFalse(cancelled)
    }

    func testSwitchObserversGetNewStamp() {
        let session = AccountSession(accountID: "user-a")
        var stamps: [AccountStamp] = []
        let sub = session.observeSwitches { stamps.append($0) }
        defer { sub.cancel() }
        session.accountDidChange(to: "user-b")
        XCTAssertEqual(stamps, [session.stamp])
    }

    func testBindFollowsPublisher() async {
        let session = AccountSession()
        let uid = CurrentValueSubject<String?, Never>(nil)
        session.bind(to: uid.eraseToAnyPublisher())
        uid.send("user-z")
        for _ in 0..<20 where session.currentAccountID == nil { await Task.yield() }
        XCTAssertEqual(session.currentAccountID, "user-z")
    }

    // F-W2-5: a main-thread emission bumps the epoch before `send` returns.
    func testBindOnMainThreadBumpsEpochSynchronously() {
        let session = AccountSession(accountID: "user-a")
        let before = session.stamp
        let uid = CurrentValueSubject<String?, Never>("user-a")
        session.bind(to: uid.eraseToAnyPublisher())
        XCTAssertTrue(session.isCurrent(before), "same uid: no bump")
        uid.send("user-b")
        XCTAssertFalse(session.isCurrent(before), "old stamp is stale immediately")
        XCTAssertEqual(session.currentAccountID, "user-b")
    }

    func testRewardIntentStoreHonoursOwnerEpochAndLifetime() {
        var clock = Date(timeIntervalSince1970: 1_000_000)
        let store = RewardIntentStore(now: { clock })
        let session = AccountSession(accountID: "user-a")
        let stamp = session.stamp
        let intent = store.begin(eventKey: "evt-1", stamp: stamp)
        XCTAssertTrue(store.mayCelebrate(eventKey: "evt-1", isApplied: true, recordedAt: clock, stamp: stamp))
        XCTAssertFalse(store.mayCelebrate(eventKey: "evt-1", isApplied: false, recordedAt: clock, stamp: stamp))
        XCTAssertFalse(store.mayCelebrate(eventKey: "evt-1", isApplied: true,
                                          recordedAt: intent.createdAt.addingTimeInterval(-301), stamp: stamp),
                       "historical applied event")
        session.accountDidChange(to: "user-b")
        XCTAssertNil(store.liveIntent(for: "evt-1", stamp: session.stamp), "other account")
        XCTAssertEqual(store.liveEventKeys(stamp: stamp), ["evt-1"])
        clock = clock.addingTimeInterval(91)
        XCTAssertTrue(store.liveEventKeys(stamp: stamp).isEmpty, "expired after 90 s")
        XCTAssertEqual(store.purgeExpired().map(\.eventKey), ["evt-1"])
        XCTAssertEqual(store.count, 0)
    }
}
