import SwiftUI

// MARK: - Cosmetic purchase flow (shared by the Studio tab and the Preview Studio)
//
// One confirmed purchase path for every cosmetic: a single item, a collection
// bundle (pro-rated), or the unowned items of a Preview Studio draft.
// Rules: always ask for confirmation with the exact price, never send a
// purchase whose price changed after the player saw it (`expectedPrice`), no
// timers / pressure copy. Purchases are server only (authoritative economy,
// client policy open, re-checked right before the request). Closed ⇒ nothing
// is offered and the reason is shown (Preview only / temporarily unavailable).

@MainActor
final class CosmeticPurchaseFlow: ObservableObject {

    enum Request: Identifiable, Equatable {
        case item(CosmeticItem, price: Int)
        case bundle(CosmeticBundleQuote, name: String)
        case items([CosmeticItem], price: Int)

        var id: String {
            switch self {
            case .item(let item, _):     return "item.\(item.id)"
            case .bundle(let quote, _):  return "bundle.\(quote.bundleID)"
            case .items(let items, _):   return "items.\(items.map(\.id).joined(separator: ","))"
            }
        }

        var price: Int {
            switch self {
            case .item(_, let price), .items(_, let price): return price
            case .bundle(let quote, _): return quote.completionPrice
            }
        }

        var title: String {
            switch self {
            case .item(let item, let price):
                return "Unlock \(item.name) for \(CoinFormat.coins(price))?"
            case .bundle(let quote, let name):
                return quote.ownedCount > 0
                    ? "Complete \(name) for \(CoinFormat.coins(quote.completionPrice))?"
                    : "Unlock \(name) bundle for \(CoinFormat.coins(quote.completionPrice))?"
            case .items(let items, let price):
                return "Unlock \(items.count) item\(items.count == 1 ? "" : "s") for \(CoinFormat.coins(price))?"
            }
        }

        var detail: String {
            switch self {
            case .item(let item, _):
                return "\(CosmeticCatalog.collection(id: item.collectionID)?.name ?? "") · \(item.slot.title)"
            case .bundle(let quote, _):
                let missing = quote.missingItemIDs.count
                var text = "Adds the \(missing) item\(missing == 1 ? "" : "s") you don't own yet."
                if quote.ownedCount > 0 { text += " Items you already own are not charged again." }
                if quote.savings > 0 { text += " Saves \(CoinFormat.coins(quote.savings)) versus buying them one by one." }
                return text
            case .items(let items, _):
                return items.map(\.name).joined(separator: ", ")
            }
        }
    }

    @Published var pending: Request?
    @Published var message: String?
    /// Ids granted by the last successful multi-item purchase (offer "Equip now").
    @Published private(set) var lastGranted: [String] = []
    @Published private(set) var isPurchasing = false
    /// Account stamp taken when the purchase was confirmed, BEFORE the await.
    /// The Host result ("Equip now") is bound to it (F-W2-6).
    private(set) var resultStamp: AccountStamp?

    private let economy: EconomyManager
    /// Shows the "collection complete" celebration (tests replace it).
    var presentCelebration: @MainActor (PresentationRequest) -> Void = { PresentationCenter.shared.enqueue($0) }
    private var pendingCelebrations: [PresentationRequest] = []
    /// Called after any state change the host should re-read (profile, loadout).
    var onChange: () -> Void = {}

    init(economy: EconomyManager = .shared) {
        self.economy = economy
    }

    var purchasesAvailable: Bool { economy.cosmeticPurchasesAvailable }

    /// Banner text while purchases are closed (nil when open).
    var closedBannerText: String? {
        if case .closed(let reason) = economy.cosmeticPurchaseGate { return reason.bannerText }
        return nil
    }

    // MARK: Requests (ask for confirmation; never charge here)

    func requestItem(_ item: CosmeticItem, spendable: Int) {
        guard economy.canPurchaseCosmetic(item) else { return showPreviewOnly() }
        let price = ShopItem.cosmeticPrice(item.id)
        guard ensureAffordable(price, spendable: spendable) else { return }
        pending = .item(item, price: price)
    }

    func requestBundle(_ bundle: CosmeticBundle, profile: PlayerProfile, spendable: Int) {
        guard economy.canPurchaseCosmeticBundle(bundle) else { return showPreviewOnly() }
        let quote = economy.bundleQuote(bundle, in: profile)
        guard !quote.isComplete else {
            message = "You already own every item in this collection."
            return
        }
        guard ensureAffordable(quote.completionPrice, spendable: spendable) else { return }
        let name = CosmeticCatalog.collection(id: bundle.collectionID)?.name ?? "Collection"
        pending = .bundle(quote, name: name)
    }

    func requestItems(_ items: [CosmeticItem], profile: PlayerProfile, spendable: Int) {
        let unowned = items.filter { !economy.isCosmeticOwned($0, in: profile) }
        guard !unowned.isEmpty else { return }
        guard unowned.allSatisfy(economy.canPurchaseCosmetic) else { return showPreviewOnly() }
        if unowned.count == 1, let only = unowned.first { return requestItem(only, spendable: spendable) }
        // Never charge more than the bundle rate for a whole missing set.
        if let (bundle, _) = economy.cheaperBundle(for: unowned, in: profile) {
            return requestBundle(bundle, profile: profile, spendable: spendable)
        }
        let price = economy.cosmeticItemsPrice(unowned, in: profile)
        guard ensureAffordable(price, spendable: spendable) else { return }
        pending = .items(unowned, price: price)
    }

    // MARK: Confirmed purchase

    func confirm(_ request: Request) async {
        pending = nil
        guard !isPurchasing else { return }
        resultStamp = AccountSession.shared.stamp
        isPurchasing = true
        defer { isPurchasing = false; onChange() }
        lastGranted = []
        let before = economy.currentProfile()
        defer { noteCompletedCollections(request, ownedBefore: before) }

        switch request {
        case .item(let item, let price):
            handle(await economy.buyCosmeticItem(item, expectedPrice: price),
                   analyticsID: item.id, successName: item.name)

        case .bundle(let quote, let name):
            guard let bundle = CosmeticCatalog.bundles.first(where: { $0.id == quote.bundleID }) else { return }
            handle(await economy.buyCosmeticBundle(bundle, expectedPrice: quote.completionPrice),
                   analyticsID: bundle.id, successName: name)

        case .items(let items, let price):
            let batch = await economy.buyCosmeticItems(items, expectedPrice: price)
            guard !batch.granted.isEmpty else {
                handle(batch.stoppedBy ?? .failed("unknown"), analyticsID: "cosmetic_items", successName: "")
                return
            }
            if let charged = batch.charged { AnalyticsService.logShopItemBought(itemId: "cosmetic_items", price: charged) }
            lastGranted = batch.granted
            if let stop = batch.stoppedBy, let reason = stop.failureMessage {
                message = "Unlocked \(batch.granted.count) of \(items.count) items. \(reason)"
            } else {
                message = "\(batch.granted.count) item\(batch.granted.count == 1 ? "" : "s") unlocked."
            }
        }
    }

    /// Only items the server just granted can complete a collection here, so a
    /// replay, a restore or an already complete collection shows nothing.
    private func noteCompletedCollections(_ request: Request, ownedBefore before: PlayerProfile) {
        guard !lastGranted.isEmpty else { return }
        var owned = Set(lastGranted)
        // A granted bundle is complete even if the device did not know that the
        // server already owned one of its items.
        if case .bundle(let quote, _) = request,
           let bundle = CosmeticCatalog.bundles.first(where: { $0.id == quote.bundleID }) {
            owned.formUnion(bundle.itemIDs)
        }
        let now = economy.currentProfile()
        let stamp = resultStamp ?? AccountSession.shared.stamp
        pendingCelebrations = CollectionCelebration.completed(
            isOwnedBefore: { EconomyManager.isCosmeticOwned(id: $0, in: before) },
            isOwnedNow: { owned.contains($0) || EconomyManager.isCosmeticOwned(id: $0, in: now) })
            .map { CollectionCelebration.request(for: $0, stamp: stamp) }
    }

    /// Called once the purchase result is on its way to the screen, so "Equip
    /// now" comes first and the celebration follows it.
    func presentPendingCelebrations() {
        let requests = pendingCelebrations
        pendingCelebrations = []
        requests.forEach(presentCelebration)
    }

    /// Equip what the last purchase granted (explicit player action).
    func equipLastGranted() {
        for id in lastGranted {
            if let item = CosmeticCatalog.item(id: id) { economy.equipCosmetic(item) }
        }
        lastGranted = []
        onChange()
    }

    func clearGranted() { lastGranted = [] }

    /// Returns and clears the stamp of the last confirmed purchase.
    func consumeResultStamp() -> AccountStamp? {
        defer { resultStamp = nil }
        return resultStamp
    }

    // MARK: Helpers

    private func handle(_ result: CosmeticPurchaseResult, analyticsID: String, successName: String) {
        switch result {
        case .purchased(let granted, let charged):
            if let charged { AnalyticsService.logShopItemBought(itemId: analyticsID, price: charged) }
            lastGranted = granted
            // The server's charge is the truth; it is shown when it said so.
            message = charged.map { "\(successName) unlocked for \(CoinFormat.coins($0))." }
                ?? "\(successName) unlocked."
        case .alreadyOwned:
            // Ownership was confirmed by the server: offer to equip it.
            message = result.failureMessage
        default:
            message = result.failureMessage
        }
    }

    private func ensureAffordable(_ price: Int, spendable: Int) -> Bool {
        guard spendable >= price else {
            message = "Not enough coins. You need \(CoinFormat.string(price - spendable)) more."
            return false
        }
        return true
    }

    private func showPreviewOnly() {
        if case .closed(let reason) = economy.cosmeticPurchaseGate {
            message = reason.message
        } else {
            message = CommerceClosedReason.notForSale.message
        }
    }
}

// MARK: - Collection complete (plan §10: celebration without a reward)

@MainActor
enum CollectionCelebration {

    /// Purchasable collections that were incomplete before and are complete now.
    static func completed(isOwnedBefore: (String) -> Bool, isOwnedNow: (String) -> Bool) -> [CosmeticCollection] {
        CosmeticCatalog.bundles.compactMap { bundle in
            guard !bundle.itemIDs.allSatisfy(isOwnedBefore), bundle.itemIDs.allSatisfy(isOwnedNow) else { return nil }
            return CosmeticCatalog.collection(id: bundle.collectionID)
        }
    }

    /// `persistent`: at most once per account and collection, also across launches.
    static func request(for collection: CosmeticCollection, stamp: AccountStamp, persistent: Bool = true) -> PresentationRequest {
        let key = "collection-complete:\(collection.id)"
        return PresentationRequest(
            key: key,
            content: .celebration(CelebrationModel(
                eyebrow: "Collection complete",
                title: "\(collection.name) is all yours!",
                detail: "You own all \(collection.itemIDs.count) items in this collection.",
                artImageName: ArtResolver.imageName(.celebrateCollection),   // nil until approved (O3)
                systemImage: "checkmark.seal.fill",
                particles: true,
                dismissOnTap: true)),
            stamp: stamp, priority: .low, feedback: .achievement, persistentKey: persistent ? key : nil)
    }
}

// MARK: - Presentation

extension View {
    /// Confirmation dialog + result alert for a `CosmeticPurchaseFlow`.
    /// `useHost` (1.2.1, E1): present through PresentationCenter. Only for
    /// screens that are not inside a sheet (the Host sits under sheets); the
    /// Preview Studio sheet keeps the native alerts.
    @ViewBuilder
    func cosmeticPurchaseFlow(_ flow: CosmeticPurchaseFlow, useHost: Bool = false) -> some View {
        if useHost {
            modifier(CosmeticPurchaseFlowHostModifier(flow: flow))
        } else {
            modifier(CosmeticPurchaseFlowModifier(flow: flow))
        }
    }
}

/// Same confirm → result sequence as `CosmeticPurchaseFlowModifier`, through
/// the Host: a confirm modal (nothing is charged before "Unlock"), then a
/// result modal ("Equip now" / "Later") when items were granted, else a toast.
private struct CosmeticPurchaseFlowHostModifier: ViewModifier {
    @ObservedObject var flow: CosmeticPurchaseFlow

    func body(content: Content) -> some View {
        content
            .onChange(of: flow.pending) { request in
                guard let request else { return }
                flow.pending = nil
                PresentationCenter.shared.presentRequestedModal(key: "unlock:\(request.id)", ModalModel(
                    title: request.title, message: request.detail,
                    confirm: PresentationButton(title: "Unlock for \(CoinFormat.coins(request.price))") {
                        Task { await flow.confirm(request) }
                    }), feedback: .confirm)
            }
            .onChange(of: flow.message) { message in
                guard let message else { return }
                flow.message = nil
                // Purchase results carry the stamp taken before the await;
                // request-time messages (not affordable, closed) use the current one.
                let stamp = flow.consumeResultStamp() ?? AccountSession.shared.stamp
                if flow.lastGranted.isEmpty {
                    PresentationCenter.shared.show(.toast(ToastModel(message: message, tone: .info)), stamp: stamp)
                } else {
                    PresentationCenter.shared.show(.modal(ModalModel(
                        title: message,
                        confirm: PresentationButton(title: "Equip now") { flow.equipLastGranted() },
                        cancel: PresentationButton(title: "Later", role: .cancel) { flow.clearGranted() })),
                        stamp: stamp, feedback: .reward)
                }
                flow.presentPendingCelebrations()
            }
    }
}

private struct CosmeticPurchaseFlowModifier: ViewModifier {
    @ObservedObject var flow: CosmeticPurchaseFlow

    func body(content: Content) -> some View {
        content
            .alert(
                flow.pending?.title ?? "",
                isPresented: Binding(get: { flow.pending != nil }, set: { if !$0 { flow.pending = nil } }),
                presenting: flow.pending
            ) { request in
                Button("Unlock for \(CoinFormat.coins(request.price))") { Task { await flow.confirm(request) } }
                Button("Cancel", role: .cancel) { flow.pending = nil }
            } message: { request in
                Text(request.detail)
            }
            // Waits in the queue until this sheet closes (`gameplayBusy`).
            .onChange(of: flow.message) { if $0 != nil { flow.presentPendingCelebrations() } }
            .alert(
                flow.message ?? "",
                isPresented: Binding(get: { flow.message != nil && flow.pending == nil },
                                     set: { if !$0 { flow.message = nil } })
            ) {
                if !flow.lastGranted.isEmpty {
                    Button("Equip now") { flow.equipLastGranted() }
                    Button("Later", role: .cancel) { flow.clearGranted() }
                } else {
                    Button("OK", role: .cancel) {}
                }
            }
    }
}
