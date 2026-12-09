import Foundation
import Supabase

// MARK: - Leaderboard v2 with v1 fallback (PerfectTap 1.2.1 B3, plan §1.3, F C-18)
//
// 1.2.1 reads `get_leaderboard_v2` (adds the server's effective `avatar`, B4).
// v2 exists only once the B4 migration is deployed (O5/O8). Against a backend
// without it PostgREST answers PGRST202 (HTTP 404), or Postgres 42883; only then
// do we fall back to `get_leaderboard` v1, without avatars, so a 1.2.1 build on
// today's Production is not silently empty. Every other error propagates (the
// caller renders an error state). The v1 functions and the 1.2.0 decoder shape
// (`V1Row {username, score}`) are unchanged.

struct LeaderboardEntry: Equatable {
    let username: String
    let score: Int
    /// Server effective avatar id (v2), or nil (v1, Firebase, offline). Rendered
    /// only through `AvatarView`; never replaced by the local player's avatar.
    let avatar: String?
}

enum LeaderboardRPC {

    static let v2Function = "get_leaderboard_v2"
    static let v1Function = "get_leaderboard"

    /// 1.2.0 row shape for `get_leaderboard` (v1). Must keep decoding v1 JSON.
    struct V1Row: Decodable, Equatable {
        let username: String
        let score: Int
    }

    /// `get_leaderboard_v2` row: v1 columns plus optional `avatar`.
    struct V2Row: Decodable, Equatable {
        let username: String
        let score: Int
        let avatar: String?
    }

    struct Params: Encodable {
        let p_mode: String
        let p_limit: Int
    }

    /// True only when the error says the RPC function does not exist.
    static func isFunctionMissing(_ error: Error) -> Bool {
        ServerFunctionMemo.isFunctionMissing(error)
    }

    static func isFunctionMissing(code: String?, httpStatus: Int?) -> Bool {
        ServerFunctionMemo.isFunctionMissing(code: code, httpStatus: httpStatus)
    }

    /// v2, falling back to v1 (no avatars) only when v2 is absent. The first
    /// "v2 missing" answer is remembered for the app session (F-W2-3): later
    /// loads call v1 directly instead of failing a v2 request every time.
    static func load(v2: () async throws -> [V2Row],
                     v1: () async throws -> [V1Row],
                     isMissing: (Error) -> Bool = isFunctionMissing,
                     memo: ServerFunctionMemo = .shared) async throws -> [LeaderboardEntry] {
        func loadV1() async throws -> [LeaderboardEntry] {
            try await v1().map { LeaderboardEntry(username: $0.username, score: $0.score, avatar: nil) }
        }
        if memo.isMissing(v2Function) { return try await loadV1() }
        do {
            return try await v2().map { LeaderboardEntry(username: $0.username, score: $0.score, avatar: $0.avatar) }
        } catch {
            guard isMissing(error) else { throw error }
            memo.markMissing(v2Function)
            return try await loadV1()
        }
    }

    #if DEBUG
    /// Test seam: real supabase-swift error values without importing Supabase in tests.
    static func testPostgrestError(code: String?) -> Error {
        PostgrestError(code: code, message: "test")
    }

    static func testHTTPError(status: Int) -> Error {
        let url = URL(string: "https://example.invalid/rest/v1/rpc/\(v2Function)")!
        return HTTPError(data: Data(), response: HTTPURLResponse(url: url, statusCode: status,
                                                                 httpVersion: nil, headerFields: nil)!)
    }
    #endif
}
