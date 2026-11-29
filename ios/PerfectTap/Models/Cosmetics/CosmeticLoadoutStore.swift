import Foundation
import Combine

// MARK: - Loadout store
//
// Holds the equipped loadout for the signed-in account and publishes the
// ownership-validated `resolved` cosmetics. Selection is local (per account);
// ownership always comes from PlayerProfile.ownedItems. Editing the stored
// loadout can never grant an item: unowned selections resolve to defaults.
//
// Storage: UserDefaults `pt_cosmetic_loadout.<uid|anon>` = JSON `CosmeticLoadout`.
// Keyed by account so signing into another account shows that account's
// selection, and the selection of a signed-out account never leaks into the
// next one. This is the cache and the offline copy.
//
// Cross-device sync (docs/cosmetics/LOADOUT_SYNC_CONTRACT.md): each local equip
// writes `PlayerProfile.equippedCosmetics` and adds the changed slots to the
// account's pending set (`pt_cosmetic_loadout_pending.<uid>`), cleared when a
// cloud save that carried the value succeeds. When a server profile arrives,
// the server wins per slot except pending slots; selections the profile does
// not own (revoked / stripped by the server) drop back to Classic. Nothing
// here runs during gameplay or makes a network request of its own.
//
// Performance: everything here is O(slots) on in-memory data (PlayerProfile is
// cached; UserDefaults is in-memory after first read). Gameplay reads
// `resolved` once at round bootstrap — never per tap.

@MainActor
final class CosmeticLoadoutStore: ObservableObject {
    static let shared = CosmeticLoadoutStore(persistProfile: { EconomyManager.shared.persistProfile($0) })

    static let storageKeyPrefix = "pt_cosmetic_loadout."
    static let pendingKeyPrefix = "pt_cosmetic_loadout_pending."

    @Published private(set) var loadout: CosmeticLoadout = .default
    @Published private(set) var resolved: ResolvedCosmetics = .defaults

    /// UserDefaults key of the account the current `loadout` belongs to.
    private(set) var storageKey: String

    private let defaults: UserDefaults
    private let loadProfile: () -> PlayerProfile
    private let isEnabled: () -> Bool
    /// Local save + cloud sync of the profile carrying `equippedCosmetics`.
    /// nil (tests) ⇒ the profile is not written; the loadout cache still is.
    private let persistProfile: ((PlayerProfile) -> Void)?
    /// Ownership snapshot taken at the last refresh/equip.
    private var profile: PlayerProfile

    /// - Parameters:
    ///   - defaults: where loadouts are stored (tests pass a throwaway suite).
    ///   - loadProfile: current profile (ownership + account id).
    ///   - isEnabled: Cosmetic Studio flag. OFF ⇒ `resolved` is always `.defaults`.
    init(defaults: UserDefaults = .standard,
         loadProfile: @escaping () -> PlayerProfile = { PlayerProfile.load() ?? PlayerProfile() },
         isEnabled: @escaping () -> Bool = { CosmeticStudioFlag.isEnabled },
         persistProfile: ((PlayerProfile) -> Void)? = nil) {
        self.defaults = defaults
        self.loadProfile = loadProfile
        self.isEnabled = isEnabled
        self.persistProfile = persistProfile
        let profile = loadProfile()
        self.profile = profile
        self.storageKey = Self.storageKey(forUID: profile.uid)
        let stored = Self.readLoadout(defaults: defaults, key: storageKey)
        self.loadout = stored
        self.resolved = Self.resolve(stored, profile: profile, enabled: isEnabled())
    }

    static func storageKey(forUID uid: String) -> String {
        storageKeyPrefix + (uid.isEmpty ? "anon" : uid)
    }

    static func pendingKey(forUID uid: String) -> String {
        pendingKeyPrefix + (uid.isEmpty ? "anon" : uid)
    }

    private var pendingKey: String {
        Self.pendingKeyPrefix + String(storageKey.dropFirst(Self.storageKeyPrefix.count))
    }

    /// Slots equipped on this device that no successful cloud save has carried yet.
    var pendingSlots: Set<CosmeticSlot> { Self.readPending(defaults: defaults, key: pendingKey) }

    // MARK: Server sync

    /// A server copy of the signed-in profile arrived (sign-in merge, launch /
    /// account-change refresh). `server.equippedCosmetics` nil = the server has
    /// no loadout yet: the local one is kept and every local selection becomes
    /// pending so the next save uploads it. Otherwise: server wins per slot,
    /// pending local slots win, and every selection `profile` does not own
    /// drops back to Classic (revoked, or stripped by the server).
    /// `profile` is the local profile after the server's ownership was applied.
    func applyServerLoadout(_ serverValue: [String: String]?, profile: PlayerProfile) {
        reloadProfile()
        guard Self.storageKey(forUID: profile.uid) == storageKey else { return }   // another account
        self.profile = profile
        let local = loadout
        var pending = pendingSlots
        let merged: CosmeticLoadout
        if let serverValue {
            merged = CosmeticLoadoutSync.merge(server: CosmeticLoadoutSync.decode(serverValue), local: local,
                                               pendingLocalSlots: pending)
        } else {
            merged = local
            pending.formUnion(CosmeticLoadoutSync.changedSlots(from: .default, to: local))
        }
        let owned = Self.droppingUnowned(merged, profile: profile)
        // A pending slot whose item is no longer owned is now "default"; the
        // server drops it as well, so it no longer needs uploading.
        pending.subtract(CosmeticLoadoutSync.changedSlots(from: merged, to: owned))
        writePending(pending)
        if owned != loadout {
            loadout = owned
            Self.writeLoadout(owned, defaults: defaults, key: storageKey)
        }
        publishResolved()
        syncProfileField(cloud: false)
    }

    /// A cloud save that carried `sent` succeeded for `uid`: its slots whose
    /// value is still the local one are no longer pending.
    func acknowledgeSavedLoadout(_ sent: [String: String]?, forUID uid: String) {
        guard let sent else { return }
        let key = Self.pendingKey(forUID: uid)
        var pending = Self.readPending(defaults: defaults, key: key)
        guard !pending.isEmpty else { return }
        let stored = Self.readLoadout(defaults: defaults, key: Self.storageKey(forUID: uid))
        let acknowledged = CosmeticLoadoutSync.decode(sent)
        for slot in pending where acknowledged.itemID(for: slot) == stored.itemID(for: slot) {
            pending.remove(slot)
        }
        Self.writePending(pending, defaults: defaults, key: key)
    }

    /// Selections that are not owned by `profile` removed (Classic for that slot).
    static func droppingUnowned(_ loadout: CosmeticLoadout, profile: PlayerProfile) -> CosmeticLoadout {
        CosmeticLoadout(selections: loadout.selections.filter { slot, id in
            guard let item = CosmeticCatalog.item(id: id), item.slot == slot else { return false }
            return isOwned(id, profile: profile)
        })
    }

    // MARK: Ownership

    /// Default items are always owned; everything else must be in ownedItems.
    func isOwned(_ item: CosmeticItem) -> Bool {
        Self.isOwned(item.id, profile: profile)
    }

    private static func isOwned(_ itemID: String, profile: PlayerProfile) -> Bool {
        if let item = CosmeticCatalog.item(id: itemID), item.isDefault { return true }
        return EconomyManager.isOwned(itemID, in: profile)
    }

    // MARK: Equip

    /// Equip one item. Returns false (and changes nothing) if not owned.
    @discardableResult
    func equip(_ item: CosmeticItem) -> Bool {
        reloadProfile()
        // Trust only the catalog's copy: a caller-built CosmeticItem with a
        // borrowed id must not be able to smuggle different assets in.
        guard let catalogItem = CosmeticCatalog.item(id: item.id), catalogItem.slot == item.slot,
              Self.isOwned(catalogItem.id, profile: profile) else { return false }
        var next = loadout
        select(catalogItem, in: &next)
        commit(next)
        return true
    }

    /// Equip every *owned* item of a collection; unowned slots are left as they are.
    /// Returns the ids that were equipped.
    @discardableResult
    func equip(collection: CosmeticCollection) -> [String] {
        reloadProfile()
        var next = loadout
        var equipped: [String] = []
        for id in collection.itemIDs {
            guard let item = CosmeticCatalog.item(id: id), Self.isOwned(id, profile: profile) else { continue }
            select(item, in: &next)
            equipped.append(id)
        }
        if !equipped.isEmpty { commit(next) }
        return equipped
    }

    /// Re-validate after ownership or account changes (purchase, refund, sign-in/out).
    /// Re-reads the profile and the stored loadout of *its* account, so a
    /// different uid picks up a different selection and a revoked item falls
    /// back to its slot default on the next resolve.
    func refresh() {
        reloadProfile()
        let stored = Self.readLoadout(defaults: defaults, key: storageKey)
        if stored != loadout { loadout = stored }
        publishResolved()
    }

    /// Resolve an arbitrary (preview) loadout without ownership checks — Preview Studio only.
    static func previewResolved(_ loadout: CosmeticLoadout) -> ResolvedCosmetics {
        ResolvedCosmetics.resolve(loadout, isOwned: { _ in true })
    }

    // MARK: Internals

    /// Default items are stored as "no selection" so the stored JSON only ever
    /// holds deliberate choices.
    private func select(_ item: CosmeticItem, in loadout: inout CosmeticLoadout) {
        if item.isDefault {
            loadout.selections[item.slot] = nil
        } else {
            loadout.select(item)
        }
    }

    private func commit(_ next: CosmeticLoadout) {
        if next != loadout {
            var pending = pendingSlots
            pending.formUnion(CosmeticLoadoutSync.changedSlots(from: loadout, to: next))
            writePending(pending)
            loadout = next
            Self.writeLoadout(next, defaults: defaults, key: storageKey)
            syncProfileField(cloud: true)
        }
        publishResolved()
    }

    /// Mirrors the loadout into `PlayerProfile.equippedCosmetics` (local save,
    /// plus a cloud save after a player equip). Never touches anything else.
    private func syncProfileField(cloud: Bool) {
        guard let persistProfile else { return }
        var current = loadProfile()
        guard Self.storageKey(forUID: current.uid) == storageKey else { return }
        let wire = CosmeticLoadoutSync.encode(loadout)
        guard current.equippedCosmetics != wire || cloud else { return }
        current.equippedCosmetics = wire
        if cloud {
            persistProfile(current)
        } else {
            current.save()
        }
    }

    private func writePending(_ pending: Set<CosmeticSlot>) {
        Self.writePending(pending, defaults: defaults, key: pendingKey)
    }

    private static func readPending(defaults: UserDefaults, key: String) -> Set<CosmeticSlot> {
        Set((defaults.stringArray(forKey: key) ?? []).compactMap(CosmeticSlot.init(rawValue:)))
    }

    private static func writePending(_ pending: Set<CosmeticSlot>, defaults: UserDefaults, key: String) {
        if pending.isEmpty {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set(pending.map(\.rawValue).sorted(), forKey: key)
        }
    }

    /// Picks up the current profile; on an account switch, loads that account's loadout.
    private func reloadProfile() {
        profile = loadProfile()
        let key = Self.storageKey(forUID: profile.uid)
        guard key != storageKey else { return }
        storageKey = key
        let stored = Self.readLoadout(defaults: defaults, key: key)
        if stored != loadout { loadout = stored }
    }

    private func publishResolved() {
        let next = Self.resolve(loadout, profile: profile, enabled: isEnabled())
        if next != resolved { resolved = next }
    }

    private static func resolve(_ loadout: CosmeticLoadout, profile: PlayerProfile, enabled: Bool) -> ResolvedCosmetics {
        guard enabled else { return .defaults }
        #if DEBUG
        if let forced = forcedFromLaunchArguments { return forced }
        #endif
        return ResolvedCosmetics.resolve(loadout, isOwned: { isOwned($0, profile: profile) })
    }

    #if DEBUG
    // QA / perf only (docs/cosmetics/QA_REPORT.md): `-PTForceCosmeticCollection <id>`
    // resolves every slot of one collection, like ThemeManager's `-PTForceTheme`.
    // Ownership is bypassed and nothing is persisted. Compiled out of Release.
    static let forceCollectionArgument = "-PTForceCosmeticCollection"

    private static let forcedFromLaunchArguments = forcedResolved(arguments: ProcessInfo.processInfo.arguments)

    static func forcedResolved(arguments: [String]) -> ResolvedCosmetics? {
        guard let i = arguments.firstIndex(of: forceCollectionArgument), i + 1 < arguments.count,
              let collection = CosmeticCatalog.collection(id: arguments[i + 1]) else { return nil }
        var loadout = CosmeticLoadout()
        loadout.apply(collection: collection)
        return ResolvedCosmetics.resolve(loadout, isOwned: { _ in true })
    }
    #endif

    private static func readLoadout(defaults: UserDefaults, key: String) -> CosmeticLoadout {
        // Corrupt or foreign data reads as "nothing selected", never as an error
        // the player can see.
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode(CosmeticLoadout.self, from: data) else { return .default }
        return decoded
    }

    private static func writeLoadout(_ loadout: CosmeticLoadout, defaults: UserDefaults, key: String) {
        if loadout.selections.isEmpty {
            defaults.removeObject(forKey: key)
        } else if let data = try? JSONEncoder().encode(loadout) {
            defaults.set(data, forKey: key)
        }
    }
}
