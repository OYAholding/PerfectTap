import Foundation
import Supabase

// MARK: - SupabaseService: 1.2.1 E1 read paths (presentation only)
//
// Kept in its own file so the economy-status read and the "board failed vs
// empty" read stay separate from the delivery code in SupabaseService.swift.

extension SupabaseService: EconomyEventStatusFetching {

    /// `public.get_economy_event_status` (LOCAL migration 20261211100000, not
    /// deployed: gate O8). On a backend without it (PGRST202 / 42883 / 404)
    /// the answer is `.functionMissing` and is remembered for the app session,
    /// so later calls do not hit the network (F-W2-3). `rate_limited` is
    /// reported as such; other failures are `.unavailable`. Never retried here.
    func fetchEconomyEventStatus(eventKey: UUID) async -> Result<EconomyEventStatus, EconomyStatusFetchFailure> {
        struct Params: Encodable { let p_event_key: String }
        let memo = ServerFunctionMemo.shared
        if memo.isMissing(ServerFunctionMemo.economyEventStatus) { return .failure(.functionMissing) }
        do {
            let data = try await client.rpc(
                ServerFunctionMemo.economyEventStatus,
                params: Params(p_event_key: eventKey.uuidString.lowercased())).execute().data
            guard let status = EconomyEventStatus.decode(data) else { return .failure(.unavailable("invalid_response")) }
            return .success(status)
        } catch {
            let failure = Self.economyStatusFailure(for: error)
            if failure == .functionMissing { memo.markMissing(ServerFunctionMemo.economyEventStatus) }
            return .failure(failure)
        }
    }

    /// Pure error mapping (unit-tested).
    static func economyStatusFailure(for error: Error) -> EconomyStatusFetchFailure {
        if ServerFunctionMemo.isFunctionMissing(error) { return .functionMissing }
        if let postgrest = error as? PostgrestError {
            let code = postgrest.message.trimmingCharacters(in: .whitespacesAndNewlines)
            return code == "rate_limited" ? .rateLimited : .unavailable(code)
        }
        return .network
    }
}
