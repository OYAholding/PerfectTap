import XCTest
@testable import PerfectTap

/// Player data integrity (1.2.0): the reported "Best 455 instead of 4,070"
/// (RC-1 codec overwrite, RC-3 Home), provenance labels and the
/// environment rule for local data.
final class PlayerDataIntegrityTests: XCTestCase {

    // MARK: RC-1 codec

    /// The exact production shape: server best_classic 4070 plus a stale
    /// best_scores_extra copy of the Firebase value 455.
    func testDecodeNeverLetsAStaleExtraOverrideTheTypedBest() {
        let row: [String: Any] = [
            "uid": "a766e5c3-22ff-494d-876c-eda15d0aa103", "username": "Ohav",
            "best_classic": 4070, "best_combofrenzy": 7210, "best_tinywindow": 2550,
            "best_scores_extra": ["best_classic": 455, "best_combofrenzy": 7210, "best_tinywindow": 2550],
        ]
        guard let p = BackendCodec.decodeProfile(row) else { return XCTFail("decode failed") }
        XCTAssertEqual(p.bestClassic, 4070)
        XCTAssertNil(p.bestScoresExtra["best_classic"], "base keys never live in the extras")
        XCTAssertEqual(p.bestScoresExtra["best_tinywindow"], 2550)
    }

    func testEncodeSendsTheTypedBestNotAStaleExtra() {
        var p = PlayerProfile()
        p.uid = "u1"
        p.bestClassic = 4070
        p.bestScoresExtra = ["best_classic": 455, "best_tinywindow": 2550]   // a 1.1.x in-memory copy
        let data = BackendCodec.encodeProfile(p)
        XCTAssertEqual(BackendCodec.intValue(data["best_classic"]), 4070)
        let extra = data["best_scores_extra"] as? [String: Int] ?? [:]
        XCTAssertNil(extra["best_classic"])
        XCTAssertEqual(BackendCodec.intValue(data["best_tinywindow"]), 2550)
    }

    func testRoundTripKeepsEveryBest() {
        var p = PlayerProfile()
        p.uid = "u1"; p.username = "Ohav"
        p.bestClassic = 4070; p.bestComboFrenzy = 7210
        p.updateBestScore(2550, for: .tinyWindow)
        guard let back = BackendCodec.decodeProfile(BackendCodec.encodeProfile(p)) else { return XCTFail() }
        XCTAssertEqual(back.bestClassic, 4070)
        XCTAssertEqual(back.bestComboFrenzy, 7210)
        XCTAssertEqual(back.bestScore(for: .tinyWindow), 2550)
    }

    /// Profiles saved on device by 1.1.x are healed on load, never lowered.
    func testSavedOnePointOneProfileIsHealed() {
        var p = PlayerProfile()
        p.bestClassic = 4070
        p.bestScoresExtra = ["best_classic": 455]
        p.normalizeAndMigrate()
        XCTAssertEqual(p.bestClassic, 4070)
        XCTAssertNil(p.bestScoresExtra["best_classic"])

        var q = PlayerProfile()
        q.bestClassic = 455
        q.bestScoresExtra = ["best_classic": 5000]
        q.normalizeAndMigrate()
        XCTAssertEqual(q.bestClassic, 5000, "folding keeps the higher value")
    }

    func testALowerScoreNeverLowersTheLocalBest() {
        var p = PlayerProfile()
        p.updateBestScore(4070, for: .classic)
        p.updateBestScore(455, for: .classic)
        XCTAssertEqual(p.bestClassic, 4070)
    }

    // MARK: RC-3 Home best and provenance

    func testHomeBestIsTheHighestLayerWithItsProvenance() {
        let bests = PlayerBests(personal: ["best_classic": 455], verified: ["best_classic": 4070],
                                legacy: ["best_classic": 455, "best_combofrenzy": 7210])
        XCTAssertEqual(BestResolver.resolve(key: "best_classic", local: 455, bests: bests),
                       DisplayedBest(score: 4070, source: .verified))
        XCTAssertEqual(BestResolver.resolve(key: "best_combofrenzy", local: 0, bests: bests),
                       DisplayedBest(score: 7210, source: .firebase))
        XCTAssertEqual(BestResolver.resolve(key: "best_classic", local: 9000, bests: bests),
                       DisplayedBest(score: 9000, source: .unverified),
                       "a higher device-only value is shown as not verified")
        XCTAssertNil(BestResolver.resolve(key: "best_timed", local: 0, bests: bests))
        XCTAssertEqual(BestResolver.resolve(key: "best_classic", local: 4070, bests: nil),
                       DisplayedBest(score: 4070, source: .unverified), "offline: the device copy, labelled")
    }

    func testLastPlayedModeDrivesTheHomeBadge() {
        LastPlayedMode.record(.tinyWindow)
        XCTAssertEqual(LastPlayedMode.current, .tinyWindow)
        LastPlayedMode.record(.zen)                       // no best key: ignored
        XCTAssertEqual(LastPlayedMode.current, .tinyWindow)
        LastPlayedMode.record(.classic)
        XCTAssertEqual(LastPlayedMode.current, .classic)
    }

    func testPlayerBestsDecodesServerShape() throws {
        let json = """
        {"schemaVersion":1,"environment":"Production","season_id":"season_4","week_id":"2026-W49",
         "personal":{"best_classic":4070},"verified":{"best_classic":4070},"legacy":{"best_classic":455},
         "season":{"best_classic":4070},"week":{"best_classic":4070},"multiplayer_best":4195,
         "last_score":{"id":"x","score":4070,"date":"2026-12-03T10:08:44Z"}}
        """
        let b = try JSONDecoder().decode(PlayerBests.self, from: Data(json.utf8))
        XCTAssertEqual(b.verified["best_classic"], 4070)
        XCTAssertEqual(b.multiplayerBest, 4195)
        XCTAssertEqual(b.lastScore, 4070)
        XCTAssertEqual(b.weekId, "2026-W49")
    }

    // MARK: Environment rule for local data

    private func isolatedDefaults() -> UserDefaults {
        let name = "PlayerDataIntegrityTests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    func testLocalDataNeverCrossesEnvironments() {
        let d = isolatedDefaults()
        ProfileEnvironmentGuard.record(uid: "prod-1", environment: "Production", defaults: d)
        ProfileEnvironmentGuard.record(uid: "sbx-1", environment: "Sandbox", defaults: d)
        XCTAssertTrue(ProfileEnvironmentGuard.mayCarry(from: "prod-1", toEnvironment: "Production", defaults: d))
        XCTAssertFalse(ProfileEnvironmentGuard.mayCarry(from: "prod-1", toEnvironment: "Sandbox", defaults: d))
        XCTAssertFalse(ProfileEnvironmentGuard.mayCarry(from: "sbx-1", toEnvironment: "Production", defaults: d))
        XCTAssertFalse(ProfileEnvironmentGuard.mayCarry(from: "prod-1", toEnvironment: nil, defaults: d),
                       "unknown target environment fails closed")
        XCTAssertTrue(ProfileEnvironmentGuard.mayCarry(from: "old-1.1-uid", toEnvironment: "Production", defaults: d),
                      "1.1.x accounts were all Production")
    }

    func testIsolatedProfileIsArchivedNotDeleted() {
        let d = isolatedDefaults()
        var p = PlayerProfile()
        p.uid = "prod-1"; p.bestClassic = 4070
        ProfileEnvironmentGuard.archive(p, defaults: d)
        XCTAssertEqual(ProfileEnvironmentGuard.archived(uid: "prod-1", defaults: d)?.bestClassic, 4070)
    }

    // MARK: Purchases

    func testEnvironmentMismatchIsNeverCreditedNorFinished() {
        let body = Data(#"{"error":"environment_mismatch","retryable":false}"#.utf8)
        XCTAssertEqual(SupabaseService.purchaseVerification(httpStatus: 409, body: body), .invalidEnvironment,
                       "no grant, no finish, no provisional on-device unlock")
    }

    func testMatchHistoryDecodesUnavailableOpponent() throws {
        let json = """
        [{"duel_id":"1F85AAA7-50A7-429F-9749-5CC9561C7C21","mode":"duel","created_at":"2026-11-27T12:12:06+00:00",
          "completed_at":"2026-11-27 12:13:18.311997+00","my_score":4195,"opponent_score":5280,"my_verified":true,
          "opponent_verified":true,"verified":true,"outcome":"loss",
          "opponent":{"uid":null,"username":null,"avatar":"avatar_default","unavailable":true},
          "friendship_state":"unavailable","can_rematch":false,"can_add_friend":false}]
        """
        let rows = try JSONDecoder().decode([MatchHistoryEntry].self, from: Data(json.utf8))
        XCTAssertEqual(rows.first?.duelId, "1f85aaa7-50a7-429f-9749-5cc9561c7c21")
        XCTAssertEqual(rows.first?.outcome, .loss)
        XCTAssertEqual(rows.first?.opponent.displayName, "Player unavailable")
        XCTAssertNotNil(rows.first?.completedAt)
        XCTAssertFalse(rows.first?.canRematch ?? true)
    }
}
