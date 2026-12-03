import Foundation

/// Keeps this device's local game data inside one server-assigned environment
/// (owner decision 2026-12-03). A Sandbox identity (e.g. the App Review demo
/// account) and a Production player never share the local profile, coins,
/// items, bests or loadout, in either direction.
enum ProfileEnvironmentGuard {
    static let production = "Production"
    private static let ownerKey = "perfecttap_profile_owner_environment"
    private static let archivePrefix = "perfecttap_player_profile_archive."

    /// Remembers the server-assigned environment of an account seen on this device.
    static func record(uid: String, environment: String, defaults: UserDefaults = .standard) {
        guard !uid.isEmpty else { return }
        var map = defaults.dictionary(forKey: ownerKey) as? [String: String] ?? [:]
        map[uid.lowercased()] = environment
        defaults.set(map, forKey: ownerKey)
    }

    /// Environment of a known account. Accounts from 1.1.x were never recorded:
    /// every one of them is Production (Sandbox identities did not exist).
    static func environment(of uid: String?, defaults: UserDefaults = .standard) -> String {
        guard let uid, !uid.isEmpty else { return production }
        let map = defaults.dictionary(forKey: ownerKey) as? [String: String] ?? [:]
        return map[uid.lowercased()] ?? production
    }

    /// Whether local data of `previousUID` may move to an account whose
    /// environment is `newEnvironment`. Unknown target ⇒ no (fail closed).
    static func mayCarry(from previousUID: String?, toEnvironment newEnvironment: String?,
                         defaults: UserDefaults = .standard) -> Bool {
        guard let newEnvironment else { return false }
        return environment(of: previousUID, defaults: defaults) == newEnvironment
    }

    /// Keeps a copy of a profile that must not travel (never deleted silently).
    static func archive(_ profile: PlayerProfile, defaults: UserDefaults = .standard) {
        guard !profile.uid.isEmpty, let data = try? JSONEncoder().encode(profile) else { return }
        defaults.set(data, forKey: archivePrefix + profile.uid.lowercased())
    }

    static func archived(uid: String, defaults: UserDefaults = .standard) -> PlayerProfile? {
        guard let data = defaults.data(forKey: archivePrefix + uid.lowercased()) else { return nil }
        return try? JSONDecoder().decode(PlayerProfile.self, from: data)
    }
}
