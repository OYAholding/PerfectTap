import XCTest
@testable import PerfectTap

/// Presentation rules of the social screens (Friends tabs, Player Profile, Duel Results).
final class SocialPresentationTests: XCTestCase {

    private func record(_ w: Int, _ l: Int, _ t: Int, unverified: Int = 0, rate: Double?) -> DuelRecord {
        DuelRecord(wins: w, losses: l, ties: t, verifiedMatches: w + l + t, unverifiedMatches: unverified, winRate: rate)
    }

    private func entry(_ json: [String: Any]) throws -> MatchHistoryEntry {
        var base: [String: Any] = [
            "duel_id": "D1", "mode": "duel", "completed_at": "2026-12-01T10:00:00Z",
            "my_score": 120, "opponent_score": 90, "verified": true, "outcome": "win",
            "opponent": ["uid": "U1", "username": "ana", "avatar": "default"],
            "friendship_state": "none", "can_rematch": true, "can_add_friend": true,
        ]
        json.forEach { base[$0.key] = $0.value }
        let data = try JSONSerialization.data(withJSONObject: base)
        return try JSONDecoder().decode(MatchHistoryEntry.self, from: data)
    }

    // MARK: Records

    func testRecordTextUsesEnDashes() {
        XCTAssertEqual(SocialPresentation.recordText(record(3, 1, 0, rate: 0.75)), "3–1–0")
        XCTAssertEqual(SocialPresentation.recordText(.empty), "0–0–0")
    }

    func testWinRateFormatting() {
        XCTAssertEqual(SocialPresentation.winRateText(nil), "—")
        XCTAssertEqual(SocialPresentation.winRateText(0), "0%")
        XCTAssertEqual(SocialPresentation.winRateText(2.0 / 3.0), "67%")
        XCTAssertEqual(SocialPresentation.winRateText(1), "100%")
        XCTAssertEqual(SocialPresentation.winRateText(.nan), "—")
    }

    func testUnverifiedAndLegacyLinesAreSeparateAndOptional() {
        XCTAssertNil(SocialPresentation.unverifiedText(0))
        XCTAssertEqual(SocialPresentation.unverifiedText(1), "1 unverified match")
        XCTAssertEqual(SocialPresentation.unverifiedText(4), "4 unverified matches")
        XCTAssertNil(SocialPresentation.legacyText(nil))
        XCTAssertEqual(SocialPresentation.legacyText(LegacyDuelCounters(wins: 12, losses: 7)), "Firebase era: 12–7")
    }

    // MARK: Friendship

    func testFriendActionPerState() {
        XCTAssertEqual(SocialPresentation.friendAction(for: .none), .addFriend)
        XCTAssertEqual(SocialPresentation.friendAction(for: .pendingOut), .requested)
        XCTAssertEqual(SocialPresentation.friendAction(for: .pendingIn), .accept)
        XCTAssertEqual(SocialPresentation.friendAction(for: .friend), .friends)
        XCTAssertEqual(SocialPresentation.friendAction(for: .blocked), .unblock)
        XCTAssertEqual(SocialPresentation.friendAction(for: .unavailable), .unavailable)
        XCTAssertEqual(SocialPresentation.friendAction(for: .deleted), .unavailable)
    }

    func testProfileActionsOnlyInviteFriends() {
        XCTAssertEqual(SocialPresentation.profileActions(for: .friend), [.inviteToDuel, .removeFriend, .block])
        XCTAssertEqual(SocialPresentation.profileActions(for: .none), [.addFriend, .block])
        XCTAssertEqual(SocialPresentation.profileActions(for: .pendingOut), [.requested, .block])
        XCTAssertEqual(SocialPresentation.profileActions(for: .pendingIn), [.accept, .block])
        XCTAssertEqual(SocialPresentation.profileActions(for: .blocked), [.unblock])
        XCTAssertEqual(SocialPresentation.profileActions(for: .unavailable), [])
        XCTAssertEqual(SocialPresentation.profileActions(for: .deleted), [])
        for state: FriendshipState in [.none, .pendingOut, .pendingIn, .blocked, .unavailable, .deleted] {
            XCTAssertFalse(SocialPresentation.profileActions(for: state).contains(.inviteToDuel), "\(state)")
        }
    }

    func testDeriveFriendshipStatePriority() {
        let uid = "ABC"
        XCTAssertEqual(SocialPresentation.deriveFriendshipState(uid: uid, friendUIDs: [], incomingFromUIDs: [], outgoingToUIDs: [], blockedUIDs: []), .none)
        XCTAssertEqual(SocialPresentation.deriveFriendshipState(uid: uid, friendUIDs: ["abc"], incomingFromUIDs: [], outgoingToUIDs: [], blockedUIDs: []), .friend)
        XCTAssertEqual(SocialPresentation.deriveFriendshipState(uid: uid, friendUIDs: [], incomingFromUIDs: ["abc"], outgoingToUIDs: [], blockedUIDs: []), .pendingIn)
        XCTAssertEqual(SocialPresentation.deriveFriendshipState(uid: uid, friendUIDs: [], incomingFromUIDs: [], outgoingToUIDs: ["abc"], blockedUIDs: []), .pendingOut)
        XCTAssertEqual(SocialPresentation.deriveFriendshipState(uid: uid, friendUIDs: ["abc"], incomingFromUIDs: [], outgoingToUIDs: [], blockedUIDs: ["abc"]), .blocked)
    }

    // MARK: Match history

    func testHistoryRowNormal() throws {
        let row = SocialPresentation.historyRow(try entry([:]))
        XCTAssertEqual(row.name, "ana")
        XCTAssertTrue(row.canOpenProfile)
        XCTAssertTrue(row.showRematch)
        XCTAssertTrue(row.showAddFriend)
        XCTAssertFalse(row.showUnverifiedTag)
        XCTAssertEqual(row.outcomeText, "Win")
        XCTAssertEqual(row.scoreText, "120 – 90")
    }

    func testHistoryRowRespectsServerFlagsAndVerification() throws {
        let row = SocialPresentation.historyRow(try entry([
            "can_rematch": false, "can_add_friend": false, "verified": false, "outcome": "tie",
        ]))
        XCTAssertFalse(row.showRematch)
        XCTAssertFalse(row.showAddFriend)
        XCTAssertTrue(row.showUnverifiedTag)
        XCTAssertEqual(row.outcomeText, "Tie")
    }

    func testHistoryRowUnavailableOpponentHasNoIdentityOrActions() throws {
        let row = SocialPresentation.historyRow(try entry([
            "opponent": ["unavailable": true], "friendship_state": "unavailable",
        ]))
        XCTAssertEqual(row.name, "Player unavailable")
        XCTAssertFalse(row.canOpenProfile)
        XCTAssertFalse(row.showRematch)
        XCTAssertFalse(row.showAddFriend)
    }

    func testHistoryRowDeletedOpponentHasNoActions() throws {
        let row = SocialPresentation.historyRow(try entry([
            "opponent": ["uid": "U9", "username": "old", "deleted": true], "friendship_state": "deleted",
        ]))
        XCTAssertEqual(row.name, "Deleted player")
        XCTAssertFalse(row.canOpenProfile)
        XCTAssertFalse(row.showRematch)
        XCTAssertFalse(row.showAddFriend)
    }

    func testHistoryPagingMergeAndCursor() throws {
        let a = try entry(["duel_id": "A", "completed_at": "2026-12-03T10:00:00Z"])
        let b = try entry(["duel_id": "B", "completed_at": "2026-12-02T10:00:00Z"])
        let c = try entry(["duel_id": "C", "completed_at": "2026-12-01T10:00:00Z"])
        let merged = SocialPresentation.mergeHistory([a, b], page: [b, c])
        XCTAssertEqual(merged.map(\.id), ["a", "b", "c"])
        XCTAssertEqual(SocialPresentation.historyCursor(merged), c.completedAt)
        XCTAssertNil(SocialPresentation.historyCursor([]))
    }

    // MARK: Search

    func testSearchQueryValidation() {
        XCTAssertNil(SocialPresentation.normalizedSearchQuery("ab"))
        XCTAssertNil(SocialPresentation.normalizedSearchQuery("a b c"))
        XCTAssertNil(SocialPresentation.normalizedSearchQuery("abc!"))
        XCTAssertNil(SocialPresentation.normalizedSearchQuery(String(repeating: "a", count: 21)))
        XCTAssertEqual(SocialPresentation.normalizedSearchQuery("  Tap_Master1 "), "tap_master1")
        XCTAssertEqual(SocialPresentation.normalizedSearchQuery("abc"), "abc")
    }
}
