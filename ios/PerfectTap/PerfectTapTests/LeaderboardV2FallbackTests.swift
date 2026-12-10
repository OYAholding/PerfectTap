import XCTest
@testable import PerfectTap

/// Leaderboard v2 → v1 fallback (F C-18, B3-06/07/08). Fakes only, no network.
final class LeaderboardV2FallbackTests: XCTestCase {

    private struct Boom: Error {}

    private let v2JSON = Data("""
    [{"username":"ana","score":900,"verified":true,"avatar":"avatar_ninja"},
     {"username":"bo","score":800,"verified":true,"avatar":null},
     {"username":"cy","score":700,"verified":false}]
    """.utf8)

    /// Exactly what get_leaderboard (v1) returns today: table(username, score, verified).
    private let v1JSON = Data("""
    [{"username":"ana","score":900,"verified":true},{"username":"bo","score":800,"verified":true}]
    """.utf8)

    /// The 1.2.0 client's private decoder shape (SupabaseService.loadLeaderboard Row).
    private struct Client120Row: Decodable { let username: String; let score: Int }

    private func decodeV2() throws -> [LeaderboardRPC.V2Row] {
        try JSONDecoder().decode([LeaderboardRPC.V2Row].self, from: v2JSON)
    }

    private func decodeV1() throws -> [LeaderboardRPC.V1Row] {
        try JSONDecoder().decode([LeaderboardRPC.V1Row].self, from: v1JSON)
    }

    func testV2DecodesOptionalAvatar() async throws {
        var v1Calls = 0
        let rows = try await LeaderboardRPC.load(v2: { try self.decodeV2() },
                                                 v1: { v1Calls += 1; return try self.decodeV1() },
                                                 memo: ServerFunctionMemo())
        XCTAssertEqual(rows, [
            LeaderboardEntry(username: "ana", score: 900, avatar: "avatar_ninja"),
            LeaderboardEntry(username: "bo", score: 800, avatar: nil),
            LeaderboardEntry(username: "cy", score: 700, avatar: nil),
        ])
        XCTAssertEqual(v1Calls, 0, "v1 must not be called when v2 succeeds")
    }

    func testFunctionMissingFallsBackToV1WithoutAvatars() async throws {
        let missing: [Error] = [
            LeaderboardRPC.testPostgrestError(code: "PGRST202"),
            LeaderboardRPC.testPostgrestError(code: "42883"),
            LeaderboardRPC.testHTTPError(status: 404),
        ]
        for error in missing {
            let rows = try await LeaderboardRPC.load(v2: { throw error }, v1: { try self.decodeV1() },
                                                     memo: ServerFunctionMemo())
            XCTAssertEqual(rows, [
                LeaderboardEntry(username: "ana", score: 900, avatar: nil),
                LeaderboardEntry(username: "bo", score: 800, avatar: nil),
            ], "\(error)")
        }
    }

    func testOtherErrorsPropagateAndNeverSilentlyEmpty() async {
        let others: [Error] = [
            LeaderboardRPC.testPostgrestError(code: "P0001"),
            LeaderboardRPC.testPostgrestError(code: nil),
            LeaderboardRPC.testHTTPError(status: 500),
            LeaderboardRPC.testHTTPError(status: 401),
            URLError(.notConnectedToInternet),
            CancellationError(),
            DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "bad json")),
            Boom(),
        ]
        for error in others {
            var v1Calls = 0
            do {
                _ = try await LeaderboardRPC.load(v2: { throw error },
                                                  v1: { v1Calls += 1; return try self.decodeV1() },
                                                  memo: ServerFunctionMemo())
                XCTFail("expected \(error) to propagate")
            } catch {
                // propagated
            }
            XCTAssertEqual(v1Calls, 0, "no v1 fallback for \(error)")
        }
    }

    func testV1FailureAfterFallbackPropagates() async {
        do {
            _ = try await LeaderboardRPC.load(v2: { throw LeaderboardRPC.testPostgrestError(code: "PGRST202") },
                                              v1: { throw URLError(.timedOut) },
                                              memo: ServerFunctionMemo())
            XCTFail("expected the v1 error")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut)
        }
    }

    func testUndecodableV2IsAnErrorNotAFallback() async {
        do {
            _ = try await LeaderboardRPC.load(
                v2: { try JSONDecoder().decode([LeaderboardRPC.V2Row].self, from: Data("{\"nope\":1}".utf8)) },
                v1: { XCTFail("no fallback on decode error"); return [] },
                memo: ServerFunctionMemo())
            XCTFail("expected a decoding error")
        } catch {
            XCTAssertTrue(error is DecodingError)
        }
    }

    // F-W2-3: after the first "v2 missing" answer v1 is called directly for
    // the rest of the session; other errors are never remembered.
    func testMissingV2IsRememberedForTheSession() async throws {
        let memo = ServerFunctionMemo()
        var v2Calls = 0, v1Calls = 0
        for _ in 0..<3 {
            let rows = try await LeaderboardRPC.load(
                v2: { v2Calls += 1; throw LeaderboardRPC.testPostgrestError(code: "PGRST202") },
                v1: { v1Calls += 1; return try self.decodeV1() }, memo: memo)
            XCTAssertEqual(rows.map(\.username), ["ana", "bo"])
        }
        XCTAssertEqual(v2Calls, 1, "one failed v2 request per session, not one per open")
        XCTAssertEqual(v1Calls, 3)
        XCTAssertTrue(memo.isMissing(LeaderboardRPC.v2Function))

        let other = ServerFunctionMemo()
        _ = try? await LeaderboardRPC.load(v2: { throw LeaderboardRPC.testHTTPError(status: 500) },
                                           v1: { try self.decodeV1() }, memo: other)
        XCTAssertFalse(other.isMissing(LeaderboardRPC.v2Function), "a 500 is not 'function missing'")
    }

    func testFunctionMissingClassifier() {
        XCTAssertTrue(LeaderboardRPC.isFunctionMissing(code: "PGRST202", httpStatus: nil))
        XCTAssertTrue(LeaderboardRPC.isFunctionMissing(code: "42883", httpStatus: nil))
        XCTAssertTrue(LeaderboardRPC.isFunctionMissing(code: nil, httpStatus: 404))
        XCTAssertFalse(LeaderboardRPC.isFunctionMissing(code: "PGRST116", httpStatus: 406))
        XCTAssertFalse(LeaderboardRPC.isFunctionMissing(code: nil, httpStatus: 500))
        XCTAssertFalse(LeaderboardRPC.isFunctionMissing(Boom()))
    }

    func testV1And120DecodersStillAcceptV1JSON() throws {
        // B3-07: v1 and the 1.2.0 client decoder are unchanged and still decode v1 output.
        XCTAssertEqual(try decodeV1().map(\.username), ["ana", "bo"])
        XCTAssertEqual(try JSONDecoder().decode([Client120Row].self, from: v1JSON).map(\.score), [900, 800])
        // ...and a 1.2.0 client would even accept v2 rows (extra columns ignored).
        XCTAssertEqual(try JSONDecoder().decode([Client120Row].self, from: v2JSON).count, 3)
        XCTAssertEqual(LeaderboardRPC.v1Function, "get_leaderboard")
        XCTAssertEqual(LeaderboardRPC.v2Function, "get_leaderboard_v2")
    }

    func testOfflineBackendDefaultHasNoAvatars() async throws {
        let rows = try await OfflineBackend.shared.loadLeaderboardEntries(mode: .classic, limit: 20)
        XCTAssertEqual(rows, [])
    }

    func testBoardAvatarRendersThroughAvatarViewDefaultForGroupB() {
        // B3-10 / B3-01: a server avatar that is inactive or unknown never shows its own art.
        XCTAssertEqual(ArtCatalog.avatarArtID(for: "avatar_knight"), .avatarDefault)
        XCTAssertEqual(ArtCatalog.avatarArtID(for: nil), .avatarDefault)
        XCTAssertEqual(ArtCatalog.avatarArtID(for: "avatar_ninja"), .avatarNinja)
    }
}
