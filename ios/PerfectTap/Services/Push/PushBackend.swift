import Foundation
import Supabase

// MARK: - 1.2.1 push: client RPCs (authenticated role only)

enum PushBackendError: Error, Equatable {
    case notSignedIn
    case rateLimited
    case functionMissing      // backend without the push migration (not deployed: O7)
    case invalidResponse
    case server(String)       // short error code only, never a payload
    case network
}

protocol PushBackend: AnyObject {
    var currentUID: String? { get }
    func registerPushDevice(token: String, environment: APNsEnvironment,
                            installation: PushInstallation?) async throws -> PushRegistration
    func confirmPushChallenge(_ challenge: PushChallenge, installation: PushInstallation,
                              token: String) async throws -> PushChallengeResult
    func unregisterPushDevice(bindingID: String) async throws -> Bool
    func getPushPreferences(bindingID: String?) async throws -> PushPreferences
    /// First opt-in of an account: all four categories on. The server changes
    /// nothing when the account already has saved preferences.
    func initPushPreferences() async throws -> PushPreferences
    func setPushPreferences(_ preferences: PushPreferences) async throws -> PushPreferences
    func setPushLockScreenNames(bindingID: String, enabled: Bool) async throws -> Bool
}

extension SupabaseService: PushBackend {

    private func pushRPC(_ fn: String, _ params: some Encodable & Sendable) async throws -> Any? {
        guard currentUID != nil else { throw PushBackendError.notSignedIn }
        do {
            let data = try await client.rpc(fn, params: params).execute().data
            return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw Self.pushFailure(for: error)
        }
    }

    /// Pure error mapping (unit-tested). Never carries request values.
    static func pushFailure(for error: Error) -> PushBackendError {
        if let e = error as? PushBackendError { return e }
        if ServerFunctionMemo.isFunctionMissing(error) { return .functionMissing }
        if let postgrest = error as? PostgrestError {
            let code = postgrest.message.trimmingCharacters(in: .whitespacesAndNewlines)
            if code == "rate_limited" { return .rateLimited }
            if code == "not_authenticated" { return .notSignedIn }
            return .server(String(code.prefix(40)))
        }
        return .network
    }

    func registerPushDevice(token: String, environment: APNsEnvironment,
                            installation: PushInstallation?) async throws -> PushRegistration {
        struct P: Encodable {
            let p_token: String; let p_apns_env: String
            let p_installation_id: String?; let p_secret: String?
        }
        let raw = try await pushRPC("register_push_device", P(
            p_token: token, p_apns_env: environment.rawValue,
            p_installation_id: installation?.id, p_secret: installation?.secret))
        guard let reg = PushRegistration.decode(raw) else { throw PushBackendError.invalidResponse }
        return reg
    }

    func confirmPushChallenge(_ challenge: PushChallenge, installation: PushInstallation,
                              token: String) async throws -> PushChallengeResult {
        struct P: Encodable {
            let p_challenge_id: String; let p_nonce: String
            let p_installation_id: String; let p_secret: String; let p_token: String
        }
        let raw = try await pushRPC("confirm_push_challenge", P(
            p_challenge_id: challenge.challengeID, p_nonce: challenge.nonce,
            p_installation_id: installation.id, p_secret: installation.secret, p_token: token))
        return PushChallengeResult.decode(raw)
    }

    func unregisterPushDevice(bindingID: String) async throws -> Bool {
        struct P: Encodable { let p_binding_id: String }
        return (try await pushRPC("unregister_push_device", P(p_binding_id: bindingID)) as? Bool) ?? false
    }

    func getPushPreferences(bindingID: String?) async throws -> PushPreferences {
        struct P: Encodable { let p_binding_id: String? }
        guard let prefs = PushPreferences.decode(try await pushRPC("get_push_preferences", P(p_binding_id: bindingID)))
        else { throw PushBackendError.invalidResponse }
        return prefs
    }

    func initPushPreferences() async throws -> PushPreferences {
        struct P: Encodable {}
        guard let prefs = PushPreferences.decode(try await pushRPC("init_push_preferences", P()))
        else { throw PushBackendError.invalidResponse }
        return prefs
    }

    func setPushPreferences(_ p: PushPreferences) async throws -> PushPreferences {
        struct P: Encodable {
            let p_friend_requests: Bool; let p_duel_invites: Bool
            let p_invite_accepted: Bool; let p_rematch: Bool
        }
        guard var saved = PushPreferences.decode(try await pushRPC("set_push_preferences", P(
            p_friend_requests: p.friendRequests, p_duel_invites: p.duelInvites,
            p_invite_accepted: p.inviteAccepted, p_rematch: p.rematch)))
        else { throw PushBackendError.invalidResponse }
        saved.lockScreenNames = p.lockScreenNames
        return saved
    }

    func setPushLockScreenNames(bindingID: String, enabled: Bool) async throws -> Bool {
        struct P: Encodable { let p_binding_id: String; let p_enabled: Bool }
        return (try await pushRPC("set_push_lock_screen_names", P(p_binding_id: bindingID, p_enabled: enabled)) as? Bool) ?? false
    }
}
