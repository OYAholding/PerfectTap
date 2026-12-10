import Foundation
import Security

// MARK: - 1.2.1 push: device credentials (Keychain)
//
// The installation secret (R2) and the device's current binding live in the
// Keychain with kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly: readable by a
// background (silent) push after the first unlock, never synced to iCloud and
// never restored to another device from a backup. Nothing here is logged.

protocol PushSecureStorage: AnyObject {
    func read(_ key: String) -> Data?
    func write(_ data: Data?, for key: String)
}

final class KeychainPushStorage: PushSecureStorage {
    private let service: String

    init(service: String = "com.perfecttap.push") { self.service = service }

    private func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: key,
         kSecAttrSynchronizable as String: false]
    }

    func read(_ key: String) -> Data? {
        var q = query(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    func write(_ data: Data?, for key: String) {
        let q = query(key)
        SecItemDelete(q as CFDictionary)
        guard let data else { return }
        var add = q
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
}

/// The binding this device holds, and for which account.
struct PushBindingRecord: Equatable, Codable, Sendable {
    let bindingID: String
    let accountID: String
    let token: String
    var state: String        // "pending" | "active"
    var updatedAt: Date
}

/// An unregister that could not reach the server (offline logout). Carries the
/// binding_id: the server only honours it while that binding is active AND
/// owned by the caller (R19), so it can never revoke a reassigned token.
struct PendingPushUnregister: Equatable, Codable, Sendable {
    let bindingID: String
    let accountID: String
    let createdAt: Date
}

final class PushCredentialStore {
    private enum Key {
        static let installation = "installation.v1"
        static let binding = "binding.v1"
        static let pendingUnregister = "pending-unregister.v1"
    }

    /// The server stops sending to a binding not refreshed for 30 days (R8), so
    /// an older deferred unregister has nothing left to do.
    static let pendingUnregisterLifetime: TimeInterval = 30 * 24 * 3600
    static let pendingUnregisterCap = 8

    private let storage: PushSecureStorage
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(storage: PushSecureStorage = KeychainPushStorage()) { self.storage = storage }

    private func load<T: Decodable>(_ type: T.Type, _ key: String) -> T? {
        storage.read(key).flatMap { try? decoder.decode(T.self, from: $0) }
    }

    private func save<T: Encodable>(_ value: T?, _ key: String) {
        storage.write(value.flatMap { try? encoder.encode($0) }, for: key)
    }

    /// Device-level; survives sign-out (R7: proof belongs to the installation).
    var installation: PushInstallation? {
        get { load(PushInstallation.self, Key.installation) }
        set { save(newValue, Key.installation) }
    }

    var binding: PushBindingRecord? {
        get { load(PushBindingRecord.self, Key.binding) }
        set { save(newValue, Key.binding) }
    }

    func pendingUnregisters(now: Date = Date()) -> [PendingPushUnregister] {
        (load([PendingPushUnregister].self, Key.pendingUnregister) ?? [])
            .filter { now.timeIntervalSince($0.createdAt) < Self.pendingUnregisterLifetime }
    }

    func addPendingUnregister(_ item: PendingPushUnregister, now: Date = Date()) {
        var list = pendingUnregisters(now: now).filter { $0.bindingID != item.bindingID }
        list.append(item)
        save(Array(list.suffix(Self.pendingUnregisterCap)), Key.pendingUnregister)
    }

    func removePendingUnregisters(where predicate: (PendingPushUnregister) -> Bool, now: Date = Date()) {
        save(pendingUnregisters(now: now).filter { !predicate($0) }, Key.pendingUnregister)
    }
}
