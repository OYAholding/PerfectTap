import Foundation

/// Keeps this device's local game data inside one server-assigned environment
/// (owner decision 2026-12-03). A Sandbox identity (e.g. the App Review demo
/// account) and a Production player never share the local profile, coins,
/// items, bests or loadout, in either direction.
///
/// Fail closed: an account whose environment was never confirmed by the
/// server is "unknown" and its data never moves. The only exception is data
/// that already existed on this device before environment tracking started
/// (installed by 1.1.x, when every account was Production): it is seeded as
/// Production once, at the first 1.2.0 launch.
enum ProfileEnvironmentGuard {
    static let production = "Production"
    private static let ownerKey = "perfecttap_profile_owner_environment"
    private static let trackingKey = "perfecttap_profile_environment_tracking_v1"
    private static let archivePrefix = "perfecttap_player_profile_archive."

    /// Remembers the server-assigned environment of an account seen on this device.
    static func record(uid: String, environment: String, defaults: UserDefaults = .standard) {
        guard !uid.isEmpty else { return }
        var map = defaults.dictionary(forKey: ownerKey) as? [String: String] ?? [:]
        map[uid.lowercased()] = environment
        defaults.set(map, forKey: ownerKey)
        defaults.set(true, forKey: trackingKey)
    }

    /// First 1.2.0 launch: a profile already on the device came from 1.1.x
    /// (Production only). Later unknown accounts stay unknown.
    static func seedLegacyProfileIfNeeded(uid: String?, defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: trackingKey) else { return }
        if let uid, !uid.isEmpty { record(uid: uid, environment: production, defaults: defaults) }
        defaults.set(true, forKey: trackingKey)
    }

    /// Server-confirmed environment of an account, or nil when unknown.
    static func environment(of uid: String?, defaults: UserDefaults = .standard) -> String? {
        guard let uid, !uid.isEmpty else { return nil }
        let map = defaults.dictionary(forKey: ownerKey) as? [String: String] ?? [:]
        return map[uid.lowercased()]
    }

    /// Whether local data of `previousUID` may move to an account whose
    /// environment is `newEnvironment`. Either side unknown ⇒ no.
    static func mayCarry(from previousUID: String?, toEnvironment newEnvironment: String?,
                         defaults: UserDefaults = .standard) -> Bool {
        guard let newEnvironment, let previous = environment(of: previousUID, defaults: defaults) else { return false }
        return previous == newEnvironment
    }

    /// Keeps a copy of a profile that must not travel (restored when its own
    /// account signs in again).
    static func archive(_ profile: PlayerProfile, defaults: UserDefaults = .standard) {
        guard !profile.uid.isEmpty, let data = try? JSONEncoder().encode(profile) else { return }
        defaults.set(data, forKey: archivePrefix + profile.uid.lowercased())
    }

    static func archived(uid: String, defaults: UserDefaults = .standard) -> PlayerProfile? {
        guard let data = defaults.data(forKey: archivePrefix + uid.lowercased()) else { return nil }
        return try? JSONDecoder().decode(PlayerProfile.self, from: data)
    }

    static func removeArchive(uid: String, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: archivePrefix + uid.lowercased())
    }
}
