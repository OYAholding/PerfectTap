import Foundation
import Supabase

// MARK: - SupabaseService: 1.2.1 E1 read paths (presentation only)
//
// Kept in its own file so the economy-status read and the "board failed vs
// empty" read stay separate from the delivery code in SupabaseService.swift.

extension SupabaseService: EconomyEventStatusFetching {

    /// `public.get_economy_event_status` (LOCAL migration 20261211100000, not
    /// deployed: gate O8). Any failure, including PGRST202 "function not
    /// found" on a backend without it, is `.unavailable`; `rate_limited` is
    /// reported as such. Never retried here.
    func fetchEconomyEventStatus(eventKey: UUID) async -> Result<EconomyEventStatus, EconomyStatusFetchFailure> {
        struct Params: Encodable { let p_event_key: String }
        do {
            let data = try await client.rpc(
                "get_economy_event_status",
                params: Params(p_event_key: eventKey.uuidString.lowercased())).execute().data
            guard let status = EconomyEventStatus.decode(data) else { return .failure(.unavailable("invalid_response")) }
            return .success(status)
        } catch {
            if let postgrest = error as? PostgrestError {
                let code = postgrest.message.trimmingCharacters(in: .whitespacesAndNewlines)
                return .failure(code == "rate_limited" ? .rateLimited : .unavailable(code))
            }
            return .failure(.network)
        }
    }

    /// Global board (v1 `get_leaderboard`), with a load failure reported as nil
    /// instead of an empty list. B3 owns the v2 / avatar call.
    func loadLeaderboardChecked(mode: GameMode, limit: Int) async -> [(username: String, score: Int)]? {
        struct Row: Decodable { let username: String; let score: Int }
        struct Params: Encodable { let p_mode: String; let p_limit: Int }
        do {
            let rows: [Row] = try await client.rpc(
                "get_leaderboard", params: Params(p_mode: mode.rawValue, p_limit: limit)).execute().value
            return rows.map { ($0.username, $0.score) }
        } catch {
            return Task.isCancelled ? [] : nil
        }
    }
}

extension GameBackend {
    /// nil = the global leaderboard could not be loaded (shown as an error with
    /// Retry, never as "No scores yet"). Other backends cannot fail this way.
    func loadLeaderboardOrFailure(mode: GameMode) async -> [(username: String, score: Int)]? {
        if let supabase = self as? SupabaseService {
            return await supabase.loadLeaderboardChecked(mode: mode, limit: 20)
        }
        return await loadLeaderboard(mode: mode)
    }
}
