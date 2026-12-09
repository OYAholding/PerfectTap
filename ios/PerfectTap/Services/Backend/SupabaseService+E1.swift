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
}
