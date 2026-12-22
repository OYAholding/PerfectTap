import Foundation

// MARK: - EconomyManager
// Centralizes all reward granting, currency changes, purchase ownership,
// revive eligibility, and skin ownership/equip state.
// Single source of truth for the game economy.

@MainActor
final class EconomyManager {

    static let shared = EconomyManager()
    private init() {
        EconomyRuntime.shared.onPolicyChange = { [weak self] in self?.policyDidChange() }
    }

    /// Authoritative profile mutation path for economy/progression writes.
    /// Persists locally first, then queues cloud sync.
    @discardableResult
    func updateProfile(syncCloud: Bool = true, _ mutate: (inout PlayerProfile) -> Void) -> PlayerProfile {
        var profile = PlayerProfile.load() ?? PlayerProfile()
        mutate(&profile)
        persistProfile(profile, syncCloud: syncCloud)
        return profile
    }

    func persistProfile(_ profile: PlayerProfile, syncCloud: Bool = true) {
        profile.save()
        guard syncCloud else { return }
        Task { await Backend.shared.saveProfile(profile) }
    }

    func currentProfile() -> PlayerProfile {
        PlayerProfile.load() ?? PlayerProfile()
    }

    // MARK: - Economy service seam

    /// The single coin source/sink seam. Tests inject a fake or a
    /// `LedgerEconomyService` with an in-memory remote.
    var service: EconomyService = LedgerEconomyService.shared

    /// Cached Studio purchase decision for rendering (Buy buttons / banner).
    /// A purchase itself always re-fetches the policy (`purchaseCosmetic`).
    /// Tests inject a fixed decision.
    var cosmeticGateProvider: () -> CommerceGateDecision = { EconomyRuntime.shared.cachedDecision(for: .cosmetic) }

    /// The signed-in account changed (sign-in, switch, sign-out) or the app
    /// launched with an account: economy outbox, client policy (cache cleared
    /// and re-fetched) and the server copy of Studio ownership + loadout.
    func accountDidChange() {
        ProfileSyncMonitor.shared.reset()
        service.accountDidChange()
        EconomyRuntime.shared.accountDidChange()
        Task { await syncCosmeticsFromServer() }
    }

    /// A fetched policy changed something: deliver queued earnings if the
    /// authoritative path is now active (no-op on the legacy path).
    private func policyDidChange() {
        service.settleHeldGrants()
        service.scheduleFlush(reason: .retry)
    }

    /// Interactive claims (daily reward, wheel) decide their path only on a
    /// known server answer: an undetermined path re-reads the policy first.
    /// Still undetermined (offline) ⇒ the caller shows "try again later".
    func resolvedCoinPath() async -> EconomyCoinPath {
        if service.coinPath == .undetermined { await EconomyRuntime.shared.refresh() }
        return service.coinPath
    }

    /// Pulls the server's Studio ownership and loadout once (launch / account
    /// change; never during a round). Server ownership is the only source of
    /// Studio ids (protected server side in every mode): local-only ids are
    /// dropped and their slots fall back to Classic.
    func syncCosmeticsFromServer() async {
        guard CosmeticStudioFlag.isEnabled, let uid = Backend.shared.currentUID else { return }
        let generation = studioPurchaseGeneration(uid: uid)
        guard let server = await Backend.shared.loadProfile(), Backend.shared.currentUID == uid else { return }
        applyServerCosmetics(server, fetchGeneration: generation)
    }

    // MARK: Stale server copies (M3)

    /// Monotonic per-uid counter, bumped when a Studio purchase starts and
    /// when it ends. A server copy whose request started at an earlier
    /// generation may predate the purchase and is ignored. No wall clock, so
    /// moving the device clock cannot block reconciliation.
    private var studioPurchaseGenerations: [String: Int] = [:]

    func studioPurchaseGeneration(uid: String) -> Int {
        studioPurchaseGenerations[uid.lowercased(), default: 0]
    }

    func bumpStudioPurchaseGeneration(uid: String) {
        studioPurchaseGenerations[uid.lowercased(), default: 0] += 1
    }

    /// Applies a freshly loaded server copy of the signed-in profile to the
    /// local one: Studio ownership (server only) and the merged loadout.
    /// Touches nothing else (local progress may be newer than the server's).
    /// `fetchGeneration`: `studioPurchaseGeneration(uid:)` read when the
    /// request for `server` was sent. A copy requested before (or during) a
    /// Studio purchase may not contain the item just bought and is ignored.
    func applyServerCosmetics(_ server: PlayerProfile, fetchGeneration: Int) {
        guard CosmeticStudioFlag.isEnabled, let uid = Backend.shared.currentUID?.lowercased() else { return }
        guard fetchGeneration >= studioPurchaseGeneration(uid: uid) else { return }
        var profile = currentProfile()
        guard profile.uid.lowercased() == uid, server.uid.isEmpty || server.uid.lowercased() == uid else { return }
        let reconciled = Self.reconcileStudioOwnership(local: profile.ownedItems, server: server.ownedItems)
        if reconciled != profile.ownedItems {
            profile.ownedItems = reconciled
            profile.save()   // server-derived: no cloud write-back
        }
        CosmeticLoadoutStore.shared.applyServerLoadout(server.equippedCosmetics, profile: profile)
    }

    /// Studio item / bundle ids are owned only when the server says so
    /// (ECONOMY_RUNTIME_CONTRACT §7). Every other id keeps its legacy handling.
    nonisolated static func isProtectedStudioID(_ id: String) -> Bool {
        if let item = CosmeticCatalog.item(id: id) { return !item.isDefault }
        return CosmeticCatalog.bundles.contains { $0.id == id }
    }

    /// Local owned items with the Studio subset replaced by the server's.
    nonisolated static func reconcileStudioOwnership(local: [String], server: [String]) -> [String] {
        let serverStudio = server.filter(isProtectedStudioID)
        var out = local.filter { !isProtectedStudioID($0) || serverStudio.contains($0) }
        for id in serverStudio where !out.contains(id) { out.append(id) }
        return out
    }

    // MARK: - Currency

    /// Add coins from a legacy entry point. Flag OFF: unchanged local credit.
    /// Flag ON: no local mutation (each source has its own server path).
    func addCoins(_ amount: Int, source: CoinSource) {
        // Undetermined path: recordGrant holds it (M1) instead of crediting.
        guard amount > 0, service.coinPath != .authoritative else { return }
        _ = updateProfile { profile in
            self.service.recordGrant(.legacy(source), legacyCoins: amount,
                                     countsTowardTotalEarned: true, profile: &profile)
        }
    }

    /// Spend coins locally. Flag ON: refused — spending is server-side only.
    func spendCoins(_ amount: Int) -> Bool {
        guard amount > 0, !service.isAuthoritative else { return false }
        var didSpend = false
        _ = updateProfile { profile in
            guard profile.coins >= amount else { return }
            profile.coins -= amount
            didSpend = true
        }
        return didSpend
    }

    /// Current coin balance (flag ON: the server-confirmed balance).
    var coinBalance: Int {
        service.spendableBalance(profile: currentProfile())
    }

    // MARK: - Item Ownership

    /// Check if player owns an item
    func ownsItem(_ itemID: String) -> Bool {
        let profile = currentProfile()
        return isOwned(itemID, in: profile)
    }

    func isOwned(_ itemID: String, in profile: PlayerProfile) -> Bool {
        Self.isOwned(itemID, in: profile)
    }

    nonisolated static func isOwned(_ itemID: String, in profile: PlayerProfile) -> Bool {
        // Free items are always owned
        if let item = ShopItem.item(id: itemID), item.isFree {
            return true
        }
        return profile.ownedItems.contains(itemID)
    }

    /// Grant an item to the player (from purchase, achievement, challenge reward)
    func grantItem(_ itemID: String) {
        _ = updateProfile { profile in
            if !profile.ownedItems.contains(itemID) {
                profile.ownedItems.append(itemID)
            }
        }
    }

    /// Remove an item after a refund / revoked purchase. Unequips it.
    func revokeItem(_ itemID: String) {
        _ = updateProfile { profile in
            profile.ownedItems.removeAll { $0 == itemID }
            if itemID.hasPrefix("theme_"), profile.equippedTheme == ShopItem.themeName(forID: itemID) {
                profile.equippedTheme = "default"
            }
        }
    }

    /// Buy an item with coins locally (legacy path). Returns true if purchase
    /// succeeded. Premium skins are only sold through StoreKit, Cosmetic Studio
    /// items only by the server. Authoritative path: refused.
    func buyItem(_ item: ShopItem) -> Bool {
        guard !item.isFree, !item.isPremium, item.category != .cosmetics, !service.isAuthoritative else { return false }
        var purchased = false
        _ = updateProfile { profile in
            guard !self.isOwned(item.id, in: profile) else { return }
            guard profile.coins >= item.price else { return }
            profile.coins -= item.price
            if !profile.ownedItems.contains(item.id) {
                profile.ownedItems.append(item.id)
            }
            purchased = true
        }
        return purchased
    }

    /// Shop entry point for both rollout paths. A Cosmetic Studio item goes
    /// only to the server purchase (there is no legacy Studio purchase).
    func buyItemForCurrentRollout(_ item: ShopItem) async -> Bool {
        if item.category == .cosmetics {
            guard let cosmetic = item.cosmeticItem else { return false }
            if case .purchased = await buyCosmeticItem(cosmetic) { return true }
            return false
        }
        return await service.purchaseItem(item)
    }

    /// Same purchase, plus the presentation report (1.2.1, C-12). Cosmetics
    /// report `applied` only for a real purchase (their own flow handles the rest).
    func buyItemForCurrentRolloutReporting(_ item: ShopItem) async -> (Bool, EconomyActionReport) {
        if item.category == .cosmetics {
            let bought = await buyItemForCurrentRollout(item)
            return (bought, bought ? EconomyActionReport(serverStatus: "applied") : .none)
        }
        return await service.purchaseItemReporting(item)
    }

    // MARK: - Equip

    func equipItem(_ item: ShopItem) {
        guard ownsItem(item.id) else { return }
        if item.category == .cosmetics {
            if let cosmetic = item.cosmeticItem { equipCosmetic(cosmetic) }
            return
        }
        _ = updateProfile { profile in
            switch item.category {
            case .themes:
                profile.equippedTheme = ShopItem.themeName(forID: item.id)
            case .tapFX:
                profile.equippedTapFX = item.id
            case .trails:
                profile.equippedTrail = item.id
            case .badges:
                profile.equippedBadge = item.id
            case .avatars:
                let canonical = PlayerProfile.canonicalAvatarID(item.id)
                profile.equippedAvatar = canonical
                profile.avatar = canonical
            case .cosmetics:
                break   // handled above; the loadout is not part of PlayerProfile
            }
        }
    }

    func isEquipped(_ item: ShopItem) -> Bool {
        isEquipped(item, in: currentProfile())
    }

    func isEquipped(_ item: ShopItem, in profile: PlayerProfile) -> Bool {
        switch item.category {
        case .themes:
            return profile.equippedTheme == ShopItem.themeName(forID: item.id)
        case .tapFX:   return profile.equippedTapFX == item.id
        case .trails:  return profile.equippedTrail == item.id
        case .badges:  return profile.equippedBadge == item.id
        case .avatars: return profile.equippedAvatar == item.id
        case .cosmetics:
            guard let cosmetic = item.cosmeticItem else { return false }
            return isCosmeticEquipped(cosmetic, in: profile)
        }
    }

    // MARK: - Cosmetic Studio (docs/cosmetics/OWNERSHIP_AND_ECONOMY.md)

    /// Studio items are bought with coins only through the server
    /// (`purchase_economy_item` / `purchase_economy_bundle`) and only while the
    /// client policy allows it (contract §1). There is no legacy (local coin)
    /// Studio purchase: closed ⇒ Preview only / temporarily unavailable.
    var cosmeticPurchaseGate: CommerceGateDecision { cosmeticGateProvider() }
    var cosmeticPurchasesAvailable: Bool { cosmeticPurchaseGate.isOpen }

    /// The catalog's copy of `item` (QA-13). Ownership, price and availability
    /// are decided on this copy, never on fields of a caller-built value.
    /// nil when the id is unknown or the value claims another slot/collection
    /// than the catalog (a forged value is refused, not reinterpreted).
    nonisolated static func canonicalCosmetic(_ item: CosmeticItem) -> CosmeticItem? {
        guard let canonical = CosmeticCatalog.item(id: item.id),
              canonical.slot == item.slot, canonical.collectionID == item.collectionID else { return nil }
        return canonical
    }

    /// The item can be bought with coins right now (not owned is checked separately).
    func canPurchaseCosmetic(_ item: CosmeticItem) -> Bool {
        guard cosmeticPurchasesAvailable, let canonical = Self.canonicalCosmetic(item) else { return false }
        return !canonical.isDefault && canonical.availability == .available
            && ShopItem.cosmeticPrice(canonical.id) > 0
    }

    /// The catalog's copy of `bundle` (QA-21), like `canonicalCosmetic` for items:
    /// contents and price come from the catalog, never from a caller-built value.
    /// nil when the id is unknown or the value claims other contents.
    nonisolated static func canonicalCosmeticBundle(_ bundle: CosmeticBundle) -> CosmeticBundle? {
        guard let canonical = CosmeticCatalog.bundles.first(where: { $0.id == bundle.id }),
              canonical.collectionID == bundle.collectionID, canonical.itemIDs == bundle.itemIDs else { return nil }
        return canonical
    }

    func canPurchaseCosmeticBundle(_ bundle: CosmeticBundle) -> Bool {
        guard cosmeticPurchasesAvailable, let bundle = Self.canonicalCosmeticBundle(bundle) else { return false }
        return bundle.itemIDs.allSatisfy { id in
            guard let item = CosmeticCatalog.item(id: id) else { return false }
            return item.availability == .available
        }
    }

    /// Owned = the CATALOG item for this id is a free default, or the id is in
    /// `ownedItems` (QA-13). A caller-supplied `isDefault` / `collectionID` is
    /// never trusted: a forged value "claiming default" for a paid id is not owned.
    func isCosmeticOwned(_ item: CosmeticItem, in profile: PlayerProfile) -> Bool {
        Self.isCosmeticOwned(id: item.id, in: profile)
    }

    nonisolated static func isCosmeticOwned(id: String, in profile: PlayerProfile) -> Bool {
        guard let canonical = CosmeticCatalog.item(id: id) else { return false }
        return canonical.isDefault || isOwned(canonical.id, in: profile)
    }

    /// Equipped = what gameplay will actually render for that slot (the stored
    /// selection validated against this profile's ownership). O(1) per call
    /// (QA-17): only the stored selection of the item's own slot is validated —
    /// the same rule `ResolvedCosmetics.resolve` applies per slot — instead of
    /// resolving all nine slots for every card.
    func isCosmeticEquipped(_ item: CosmeticItem, in profile: PlayerProfile) -> Bool {
        Self.isCosmeticEquipped(item, loadout: CosmeticLoadoutStore.shared.loadout, in: profile)
    }

    nonisolated static func isCosmeticEquipped(_ item: CosmeticItem, loadout: CosmeticLoadout,
                                               in profile: PlayerProfile) -> Bool {
        guard let canonical = CosmeticCatalog.item(id: item.id), canonical.slot == item.slot else { return false }
        let selectedID = loadout.itemID(for: canonical.slot)
        let rendersSelection: Bool = {
            guard let selected = CosmeticCatalog.item(id: selectedID), selected.slot == canonical.slot else { return false }
            return selected.isDefault || isOwned(selectedID, in: profile)
        }()
        let renderedID = rendersSelection ? selectedID : CosmeticCatalog.defaultItemID(for: canonical.slot)
        return renderedID == canonical.id
    }

    /// Cheapest check for views that already hold a resolved loadout (e.g.
    /// `CosmeticLoadoutStore.shared.resolved`, read once per render): a
    /// dictionary lookup, no ownership work at all. Same answer as
    /// `isCosmeticEquipped(_:in: profile)` whenever `resolved` was resolved
    /// against that profile.
    nonisolated static func isCosmeticEquipped(_ item: CosmeticItem, in resolved: ResolvedCosmetics) -> Bool {
        resolved.item(for: item.slot).id == item.id
    }

    /// Equip one cosmetic. Refuses (returns false, changes nothing) when not owned.
    @discardableResult
    func equipCosmetic(_ item: CosmeticItem) -> Bool {
        guard isCosmeticOwned(item, in: currentProfile()) else { return false }
        return CosmeticLoadoutStore.shared.equip(item)
    }

    /// Equip every owned item of a collection; unowned slots stay as they are.
    @discardableResult
    func equipOwnedCosmetics(of collection: CosmeticCollection) -> [String] {
        CosmeticLoadoutStore.shared.equip(collection: collection)
    }

    func bundleQuote(_ bundle: CosmeticBundle, in profile: PlayerProfile) -> CosmeticBundleQuote {
        CosmeticBundlePricing.quote(for: bundle, bundlePrice: ShopItem.cosmeticBundlePrice(bundle),
                                    price: ShopItem.cosmeticPrice,
                                    isOwned: { Self.isOwned($0, in: profile) })
    }

    func bundleQuote(_ bundle: CosmeticBundle) -> CosmeticBundleQuote {
        bundleQuote(bundle, in: currentProfile())
    }

    typealias CosmeticPurchaseResult = PerfectTap.CosmeticPurchaseResult

    /// Outcome of a Preview Studio "Unlock N items" (one server purchase per item).
    struct CosmeticBatchResult: Equatable {
        var granted: [String] = []
        var charged: Int? = 0
        /// Why the batch stopped early (or failed at once); nil = all done.
        var stoppedBy: CosmeticPurchaseResult? = nil
    }

    /// Double-charge protection: one Studio purchase at a time (the server
    /// path is asynchronous); every purchase also re-checks ownership and the
    /// confirmed price first, and the server refuses to charge an owned item.
    private var cosmeticPurchaseInFlight = false

    /// One Studio item, server only. `expectedPrice`: the price the player
    /// confirmed; a different catalog price sends nothing.
    func buyCosmeticItem(_ item: CosmeticItem, expectedPrice: Int? = nil) async -> CosmeticPurchaseResult {
        guard let canonical = Self.canonicalCosmetic(item) else { return .unavailable(.notForSale) }
        guard canPurchaseCosmetic(canonical) else { return .unavailable(closedReason) }
        guard !Self.isOwned(canonical.id, in: currentProfile()) else { return .alreadyOwned }
        let price = ShopItem.cosmeticPrice(canonical.id)
        if let expectedPrice, expectedPrice != price { return .priceChanged(current: price) }
        return await runCosmeticPurchase(.item(canonical.id))
    }

    /// Unlock the missing items of a collection bundle. The server prices the
    /// missing items (pro-rated) and grants them atomically.
    /// `expectedPrice`: the price shown in the confirmation; if ownership
    /// changed since, the local quote differs and nothing is sent.
    func buyCosmeticBundle(_ bundle: CosmeticBundle, expectedPrice: Int? = nil) async -> CosmeticPurchaseResult {
        guard let bundle = Self.canonicalCosmeticBundle(bundle) else { return .unavailable(.notForSale) }
        guard canPurchaseCosmeticBundle(bundle) else { return .unavailable(closedReason) }
        let quote = bundleQuote(bundle)
        guard !quote.missingItemIDs.isEmpty else { return .alreadyOwned }
        if let expectedPrice, expectedPrice != quote.completionPrice {
            return .priceChanged(current: quote.completionPrice)
        }
        return await runCosmeticPurchase(.bundle(bundle.id))
    }

    /// Several individual items (Preview Studio "Unlock N items"): one server
    /// purchase per missing item, stopping at the first refusal.
    func buyCosmeticItems(_ items: [CosmeticItem], expectedPrice: Int? = nil) async -> CosmeticBatchResult {
        guard !items.isEmpty, items.allSatisfy(canPurchaseCosmetic) else {
            return CosmeticBatchResult(charged: nil, stoppedBy: .unavailable(closedReason))
        }
        let profile = currentProfile()
        var seen = Set<String>()
        let missing = items.compactMap(Self.canonicalCosmetic)
            .filter { !Self.isOwned($0.id, in: profile) && seen.insert($0.id).inserted }
        guard !missing.isEmpty else { return CosmeticBatchResult(charged: nil, stoppedBy: .alreadyOwned) }
        let price = missing.reduce(0) { $0 + ShopItem.cosmeticPrice($1.id) }
        if let expectedPrice, expectedPrice != price {
            return CosmeticBatchResult(charged: nil, stoppedBy: .priceChanged(current: price))
        }
        var batch = CosmeticBatchResult()
        for item in missing {
            switch await runCosmeticPurchase(.item(item.id)) {
            case .purchased(let granted, let charged):
                batch.granted += granted
                if let sum = batch.charged, let charged { batch.charged = sum + charged } else { batch.charged = nil }
            case .alreadyOwned:
                continue
            case let other:
                batch.stoppedBy = other
                return batch
            }
        }
        return batch
    }

    /// The gate's reason when closed; an open gate with a refused item means
    /// the item itself is not sellable (default, unavailable).
    private var closedReason: CommerceClosedReason {
        if case .closed(let reason) = cosmeticPurchaseGate { return reason }
        return .notForSale
    }

    private func runCosmeticPurchase(_ target: CosmeticPurchaseTarget) async -> CosmeticPurchaseResult {
        guard !cosmeticPurchaseInFlight else { return .inProgress }
        cosmeticPurchaseInFlight = true
        defer { cosmeticPurchaseInFlight = false }
        let uid = Backend.shared.currentUID
        // Bumped before and after the request: a server copy fetched before
        // or while it is in flight must not undo the purchase locally (M3).
        if let uid { bumpStudioPurchaseGeneration(uid: uid) }
        let result = await service.purchaseCosmetic(target)
        if let uid { bumpStudioPurchaseGeneration(uid: uid) }
        CosmeticLoadoutStore.shared.refresh()
        return result
    }

    /// A bundle whose missing items are exactly the unowned ones of `items`
    /// and whose completion price is lower — the player gets the bundle rate.
    func cheaperBundle(for items: [CosmeticItem], in profile: PlayerProfile) -> (bundle: CosmeticBundle, quote: CosmeticBundleQuote)? {
        let unowned = Set(items.map(\.id).filter { !Self.isOwned($0, in: profile) })
        guard !unowned.isEmpty else { return nil }
        let individual = cosmeticItemsPrice(items, in: profile)
        for bundle in CosmeticCatalog.bundles where canPurchaseCosmeticBundle(bundle) {
            let quote = bundleQuote(bundle, in: profile)
            if Set(quote.missingItemIDs) == unowned, quote.completionPrice < individual { return (bundle, quote) }
        }
        return nil
    }

    /// Price for `items` that would be charged now (owned ones excluded).
    func cosmeticItemsPrice(_ items: [CosmeticItem], in profile: PlayerProfile) -> Int {
        Set(items.map(\.id)).filter { !Self.isOwned($0, in: profile) }
            .reduce(0) { $0 + ShopItem.cosmeticPrice($1) }
    }

    // MARK: - Theme Ownership Check (for Settings)

    func ownsTheme(_ themeName: String) -> Bool {
        if themeName == "default" { return true }
        let themeID = "theme_\(themeName)"
        return ownsItem(themeID)
    }

    // MARK: - Revive Eligibility

    /// Check if revive is available for the current session.
    /// Session guard: one revive per game. The rewarded placement separately
    /// enforces the owner-candidate cap of three verified claims per server day.
    func canRevive(mode: GameMode, hasUsedReviveThisGame: Bool) -> Bool {
        guard mode.supportsRevive else { return false }
        guard !hasUsedReviveThisGame else { return false }
        return true
    }

    // MARK: - No Ads

    var hasNoAds: Bool {
        currentProfile().noAds
    }

    func grantNoAds() {
        _ = updateProfile { profile in
            profile.noAds = true
        }
    }

    /// Refunded Remove Ads purchase.
    func revokeNoAds() {
        _ = updateProfile { profile in
            profile.noAds = false
        }
    }

    /// Refunded coin pack: remove the credited coins, never below zero.
    func debitCoins(_ amount: Int) {
        guard amount > 0 else { return }
        service.applyPurchasedCoins(-amount)
    }

    /// StoreKit entry point used by PurchaseManager. Coin effects go through
    /// the economy service (flag ON: the server ledger credits/debits them).
    func apply(_ effect: EntitlementEffect) {
        switch effect {
        case .creditCoins(let n): if n > 0 { service.applyPurchasedCoins(n) }
        case .debitCoins(let n):  debitCoins(n)
        case .grantNoAds:         grantNoAds()
        case .revokeNoAds:        revokeNoAds()
        case .grantItem(let id):  grantItem(id)
        case .revokeItem(let id): revokeItem(id)
        }
    }

}

// MARK: - Coin Sources (for analytics/tracking)
enum CoinSource: String {
    case gameplay       // All game mode earnings
    case purchase       // Real money IAP
    case achievement    // Achievement reward
    case challenge      // Challenge completion
    case quest          // Daily quest
    case dailyReward    // Daily login reward
    case wheelSpin      // Lucky wheel
    case rewardedAd     // Optional, capped rewarded placement
}
