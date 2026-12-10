import Foundation
import Supabase

// MARK: - ServerFunctionMemo (PerfectTap 1.2.1, F-W2-3)
//
// Session memory of server RPCs that answered "function does not exist"
// (PostgREST PGRST202, Postgres 42883, HTTP 404). 1.2.1 reads two functions
// that exist only after the O8/O5 deployment (`get_economy_event_status`,
// `get_leaderboard_v2`). After the first miss the client stops asking for the
// rest of the app session: the leaderboard goes straight to v1 and reward
// verification ends silently. In memory only (never persisted), so a relaunch
// after the deployment uses the new functions again. Presentation/read paths
// only: no purchase, redeem or credit path consults it.

final class ServerFunctionMemo: @unchecked Sendable {

    static let shared = ServerFunctionMemo()

    /// RPC names consulted by the memo.
    static let economyEventStatus = "get_economy_event_status"

    private let lock = NSLock()
    private var missing: Set<String> = []

    func isMissing(_ function: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return missing.contains(function)
    }

    func markMissing(_ function: String) {
        lock.lock(); defer { lock.unlock() }
        missing.insert(function)
    }

    /// Tests.
    func reset() {
        lock.lock(); defer { lock.unlock() }
        missing.removeAll()
    }

    /// True only when the error says the RPC function does not exist.
    static func isFunctionMissing(_ error: Error) -> Bool {
        if let postgrest = error as? PostgrestError {
            return isFunctionMissing(code: postgrest.code, httpStatus: nil)
        }
        if let http = error as? HTTPError {
            return isFunctionMissing(code: nil, httpStatus: http.response.statusCode)
        }
        return false
    }

    static func isFunctionMissing(code: String?, httpStatus: Int?) -> Bool {
        if let code, code == "PGRST202" || code == "42883" { return true }
        return httpStatus == 404
    }
}
