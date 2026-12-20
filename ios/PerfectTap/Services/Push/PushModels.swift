import Foundation

// MARK: - 1.2.1 push: shared value types (docs/push/PUSH_1.2.1.md)
//
// Wire contract with supabase/functions/push-dispatch/apns.ts and the SQL in
// supabase/migrations/20261212100000_push_notifications.sql. Everything parsed
// from a notification payload is untrusted: strict formats, unknown → nil.

/// The four alert kinds. Raw values are the server `push_outbox.kind`, the APNs
/// category and thread-id; the collapse-id (and the iOS notification
/// identifier) is `<kind>:<source_id>`.
enum PushKind: String, CaseIterable, Sendable {
    case invite
    case rematch
    case inviteAccepted = "invite_accepted"
    case friendRequest = "friend_request"

    /// The `route` field the server writes for this kind.
    var route: String {
        switch self {
        case .invite, .rematch: return "duel_invite"
        case .inviteAccepted:   return "duel_accepted"
        case .friendRequest:    return "friend_request"
        }
    }

    func collapseID(sourceID: String) -> String { "\(rawValue):\(sourceID.lowercased())" }
}

enum APNsEnvironment: String, Sendable {
    case development, production

    /// The app's aps-environment: development for Debug builds signed with a
    /// development profile, production for TestFlight / App Store.
    static var current: APNsEnvironment {
        #if DEBUG
        return .development
        #else
        return .production
        #endif
    }
}

/// Per-account categories (server `push_preferences`). OFF until the player turns
/// the main switch on for the first time, which turns the four on together; after
/// that only the player changes them. No marketing category exists: one would need
/// its own explicit consent and must never join the first-opt-in set.
/// plus the per-device lock-screen names flag (binding `lock_screen_names`).
struct PushPreferences: Equatable, Sendable {
    var friendRequests = false
    var duelInvites = false
    var inviteAccepted = false
    var rematch = false
    var lockScreenNames = false

    static let off = PushPreferences()

    var anyCategoryOn: Bool { friendRequests || duelInvites || inviteAccepted || rematch }

    /// Strict decoder of `get_push_preferences` / `set_push_preferences`.
    static func decode(_ object: Any?) -> PushPreferences? {
        guard let o = object as? [String: Any],
              let f = o["friend_requests"] as? Bool, let d = o["duel_invites"] as? Bool,
              let a = o["invite_accepted"] as? Bool, let r = o["rematch"] as? Bool else { return nil }
        return PushPreferences(friendRequests: f, duelInvites: d, inviteAccepted: a, rematch: r,
                               lockScreenNames: o["lock_screen_names"] as? Bool ?? false)
    }
}

/// Result of `register_push_device`.
struct PushRegistration: Equatable, Sendable {
    enum State: String, Sendable { case pending, active }
    let bindingID: String
    let state: State
    /// Present only when the server created a new installation (returned once).
    let newInstallation: PushInstallation?

    static func decode(_ object: Any?) -> PushRegistration? {
        guard let o = object as? [String: Any],
              let id = PushFormat.uuid(o["binding_id"]),
              let state = (o["state"] as? String).flatMap(State.init(rawValue:)) else { return nil }
        var installation: PushInstallation?
        if let inst = PushFormat.uuid(o["installation_id"]),
           let secret = o["installation_secret"] as? String, PushFormat.isHex(secret, length: 64) {
            installation = PushInstallation(id: inst, secret: secret)
        }
        return PushRegistration(bindingID: id, state: state, newInstallation: installation)
    }
}

/// Result of `confirm_push_challenge`.
enum PushChallengeResult: Equatable, Sendable {
    case active(bindingID: String)
    case proven
    case expired
    case rejected

    static func decode(_ object: Any?) -> PushChallengeResult {
        guard let o = object as? [String: Any], let status = o["status"] as? String else { return .rejected }
        switch status {
        case "active":
            guard let id = PushFormat.uuid(o["binding_id"]) else { return .rejected }
            return .active(bindingID: id)
        case "proven":  return .proven
        case "expired": return .expired
        default:        return .rejected
        }
    }
}

/// Server-generated device installation credentials (Keychain only).
struct PushInstallation: Equatable, Codable, Sendable {
    let id: String
    let secret: String
}

/// A silent challenge push: `{aps:{content-available:1}, challenge_id, nonce}`.
struct PushChallenge: Equatable, Sendable {
    let challengeID: String
    let nonce: String

    static func parse(_ userInfo: [AnyHashable: Any]) -> PushChallenge? {
        guard userInfo["kind"] == nil, userInfo["route"] == nil,
              let id = PushFormat.uuid(userInfo["challenge_id"]),
              let nonce = userInfo["nonce"] as? String, PushFormat.isHex(nonce, length: 32) else { return nil }
        return PushChallenge(challengeID: id, nonce: nonce.lowercased())
    }
}

/// A tapped / foreground alert: `{route, source_id, kind, recipient_hint}`.
struct PushOpenTarget: Equatable, Sendable {
    let kind: PushKind
    let sourceID: String
    /// The binding_id this alert was addressed to (R16): compared with the
    /// binding this device holds for the CURRENT account before any content.
    let recipientHint: String

    var collapseID: String { kind.collapseID(sourceID: sourceID) }

    static func parse(_ userInfo: [AnyHashable: Any]) -> PushOpenTarget? {
        guard let kind = (userInfo["kind"] as? String).flatMap(PushKind.init(rawValue:)),
              (userInfo["route"] as? String) == kind.route,
              let source = PushFormat.uuid(userInfo["source_id"]),
              let hint = PushFormat.uuid(userInfo["recipient_hint"]) else { return nil }
        return PushOpenTarget(kind: kind, sourceID: source, recipientHint: hint)
    }
}

enum PushFormat {
    /// Lower-cased canonical UUID string, or nil.
    static func uuid(_ value: Any?) -> String? {
        guard let s = value as? String, s.count == 36, let u = UUID(uuidString: s) else { return nil }
        return u.uuidString.lowercased()
    }

    static func isHex(_ s: String, length: Int) -> Bool {
        s.utf8.count == length && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) || (65...70).contains($0) }
    }

    /// APNs device token bytes → lower-case hex (what the server validates).
    static func hex(_ token: Data) -> String { token.map { String(format: "%02x", $0) }.joined() }
}
