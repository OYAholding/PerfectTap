import Foundation

// MARK: - PresentedEventStore (plan §9.2, addendum §1.4)
//
// SECONDARY, best-effort dedupe: remembers which event keys were already shown
// to an account so the same server answer arriving twice in a short window (flow
// + listener) is not celebrated twice. It is NOT a source of truth: it is capped
// (500 per account), expires (90 days) and is lost on reinstall. Double
// celebrations are prevented primarily by server first-credit semantics
// (`creditedNow` / `applied`). Nothing financial ever reads this store.

final class PresentedEventStore {

    static let defaultCap = 500
    static let defaultTTL: TimeInterval = 90 * 24 * 60 * 60

    private let defaults: UserDefaults
    private let cap: Int
    private let ttl: TimeInterval
    private let now: () -> Date
    private let prefix = "pt_presented_events_v1."

    init(defaults: UserDefaults = .standard,
         cap: Int = PresentedEventStore.defaultCap,
         ttl: TimeInterval = PresentedEventStore.defaultTTL,
         now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.cap = max(1, cap)
        self.ttl = ttl
        self.now = now
    }

    private func storageKey(_ accountID: String) -> String? {
        AccountSession.normalize(accountID).map { prefix + $0 }
    }

    /// [eventKey: presentedAt (seconds since 1970)], expired entries removed.
    private func load(_ key: String) -> [String: Double] {
        let raw = defaults.dictionary(forKey: key) as? [String: Double] ?? [:]
        let cutoff = now().timeIntervalSince1970 - ttl
        return raw.filter { $0.value >= cutoff }
    }

    func wasPresented(_ eventKey: String, accountID: String?) -> Bool {
        guard let accountID, let key = storageKey(accountID) else { return false }
        return load(key)[eventKey] != nil
    }

    /// Records `eventKey` for `accountID`; keeps the newest `cap` entries.
    func markPresented(_ eventKey: String, accountID: String?) {
        guard let accountID, let key = storageKey(accountID) else { return }
        var entries = load(key)
        entries[eventKey] = now().timeIntervalSince1970
        if entries.count > cap {
            let keep = entries.sorted { $0.value > $1.value }.prefix(cap)
            entries = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        defaults.set(entries, forKey: key)
    }

    func count(accountID: String?) -> Int {
        guard let accountID, let key = storageKey(accountID) else { return 0 }
        return load(key).count
    }

    func removeAll(accountID: String?) {
        guard let accountID, let key = storageKey(accountID) else { return }
        defaults.removeObject(forKey: key)
    }
}
