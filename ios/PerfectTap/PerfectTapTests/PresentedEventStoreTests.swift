import XCTest
#if canImport(PerfectTap)
@testable import PerfectTap
#endif

/// PresentedEventStore (plan §9.2): per uid, cap 500, TTL 90 days.
final class PresentedEventStoreTests: XCTestCase {

    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() {
        suite = "PresentedEventStoreTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    func testPerAccountIsolationAndCaseInsensitiveUID() {
        let store = PresentedEventStore(defaults: defaults)
        store.markPresented("evt", accountID: "User-A")
        XCTAssertTrue(store.wasPresented("evt", accountID: "user-a"))
        XCTAssertFalse(store.wasPresented("evt", accountID: "user-b"))
        XCTAssertFalse(store.wasPresented("evt", accountID: nil))
        store.markPresented("evt2", accountID: nil)   // signed out: not recorded
        XCTAssertEqual(store.count(accountID: nil), 0)
    }

    func testCapKeepsNewest() {
        var t: TimeInterval = 1_000
        let store = PresentedEventStore(defaults: defaults, now: { Date(timeIntervalSince1970: t) })
        for i in 0..<505 {
            t += 1
            store.markPresented("e\(i)", accountID: "u")
        }
        XCTAssertEqual(store.count(accountID: "u"), PresentedEventStore.defaultCap)
        XCTAssertFalse(store.wasPresented("e0", accountID: "u"))
        XCTAssertFalse(store.wasPresented("e4", accountID: "u"))
        XCTAssertTrue(store.wasPresented("e5", accountID: "u"))
        XCTAssertTrue(store.wasPresented("e504", accountID: "u"))
    }

    func testTTLExpiresAfter90Days() {
        var now = Date(timeIntervalSince1970: 10_000_000)
        let store = PresentedEventStore(defaults: defaults, now: { now })
        store.markPresented("old", accountID: "u")
        now = now.addingTimeInterval(89 * 86_400)
        XCTAssertTrue(store.wasPresented("old", accountID: "u"))
        now = now.addingTimeInterval(2 * 86_400)
        XCTAssertFalse(store.wasPresented("old", accountID: "u"))
        store.markPresented("new", accountID: "u")
        XCTAssertEqual(store.count(accountID: "u"), 1, "expired entries are pruned on write")
    }

    func testRemoveAllOnlyAffectsThatAccount() {
        let store = PresentedEventStore(defaults: defaults)
        store.markPresented("x", accountID: "a")
        store.markPresented("x", accountID: "b")
        store.removeAll(accountID: "a")
        XCTAssertFalse(store.wasPresented("x", accountID: "a"))
        XCTAssertTrue(store.wasPresented("x", accountID: "b"))
    }
}
