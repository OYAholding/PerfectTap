import XCTest
@testable import PerfectTap

/// `-PTUITestReviewScene` (DEBUG review screens) is inert unless the offline
/// backend is requested too, and its sample data is valid.
@MainActor
final class ReviewSceneTests: XCTestCase {

    func test_scene_requires_offline_backend() {
        XCTAssertNil(ReviewScene.requested(["-PTUITestReviewScene", "friends"]))
        XCTAssertNil(ReviewScene.requested(["-PTUITestOfflineBackend"]))
        XCTAssertNil(ReviewScene.requested(["-PTUITestOfflineBackend", "-PTUITestReviewScene"]))
        XCTAssertNil(ReviewScene.requested(["-PTUITestOfflineBackend", "-PTUITestReviewScene", "nope"]))
        XCTAssertEqual(ReviewScene.requested(["-PTUITestOfflineBackend", "-PTUITestReviewScene", "friends"]), .friends)
    }

    func test_samples_decode_and_match_their_scene() {
        XCTAssertEqual(ReviewSceneSamples.history.map(\.outcome), [.win, .loss, .tie])
        XCTAssertEqual(ReviewSceneSamples.recentPlayers.count, 5)
        XCTAssertEqual(ReviewSceneSamples.headToHead(uid: "u").recent.count, 3)
        XCTAssertEqual(ReviewSceneSamples.duelRecord(uid: "u").verified.wins, 18)
        XCTAssertEqual(ReviewSceneSamples.gameResult(.gameOverAchievements).newAchievements.count, 3)
        for scene in ReviewScene.allCases {
            guard let expected = scene.duelOutcome else { continue }
            XCTAssertEqual(ReviewSceneSamples.duel(scene, me: "me")?.result(forUID: "me"), expected)
        }
    }

    func test_social_rows_wait_until_the_scene_is_open() async {
        let backend = ReviewSceneBackend(scene: .friends)
        let before = await backend.loadIncomingFriendRequests()
        XCTAssertTrue(before.isEmpty)
        backend.deliversSocialRows = true
        let after = await backend.loadIncomingFriendRequests()
        XCTAssertEqual(after.count, 2)
    }
}
