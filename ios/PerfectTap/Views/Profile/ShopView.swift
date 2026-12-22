import SwiftUI

// MARK: - ShopView
//
// Select an item to preview it on a live tap bar, then buy / equip it from the
// action bar. Coin purchases ask for confirmation. Premium skins are sold only
// through StoreKit and are listed only when FeatureFlags allow it.
// Deliberately absent: loot boxes, countdown timers, "limited time" pressure,
// streak-loss offers.

struct ShopView: View {
    @EnvironmentObject var router: AppRouter
    @EnvironmentObject var themeManager: ThemeManager
    @Environment(\.effectsLevel) private var effects
    @StateObject private var purchaseManager = PurchaseManager.shared
    @ObservedObject private var authVM = AuthViewModel.shared
    @State private var profile: PlayerProfile = PlayerProfile.load() ?? PlayerProfile()
    @State private var selectedCategory: ShopTab = .themes
    @State private var selectedItem: ShopItem?
    @State private var showCoinPacks = false
    @State private var claimingStarter = false
    @ObservedObject private var economyStatus = EconomyManager.shared.service.status

    /// Coins the player may spend (flag ON: server-confirmed balance only;
    /// pending coins are never spendable).
    private var spendable: Int { EconomyManager.shared.service.spendableBalance(profile: profile) }
    /// Flag ON, brand-new players only: free Common starter choices.
    private var starterChoices: [ShopItem] { EconomyManager.shared.service.starterItemChoices(profile: profile) }

    private var iapEnabled: Bool { FeatureFlags.coinPacksVisible || FeatureFlags.removeAdsVisible }

    /// Shop tabs: the visible cosmetic categories plus Premium (when allowed)
    /// and Studio (Cosmetic Studio, when FeatureFlags.cosmeticStudioEnabled).
    enum ShopTab: Hashable {
        case themes, tapFX, avatars, premium, studio

        var title: String {
            switch self {
            case .themes:  return "Themes"
            case .tapFX:   return "Tap FX"
            case .avatars: return "Avatars"
            case .premium: return "Premium"
            case .studio:  return "Studio"
            }
        }

        var icon: String {
            switch self {
            case .themes:  return ShopCategory.themes.icon
            case .tapFX:   return ShopCategory.tapFX.icon
            case .avatars: return ShopCategory.avatars.icon
            case .premium: return "crown.fill"
            case .studio:  return "wand.and.stars"
            }
        }

        var items: [ShopItem] {
            switch self {
            case .themes:  return ShopItem.themes
            case .tapFX:   return ShopItem.tapFX
            case .avatars: return ShopItem.avatars
            case .premium: return ShopItem.premium
            case .studio:  return []   // rendered by CosmeticStudioShopSection
            }
        }

        static var visible: [ShopTab] {
            visible(premium: FeatureFlags.premiumSkinsVisible, studio: FeatureFlags.cosmeticStudioEnabled)
        }

        static func visible(premium: Bool, studio: Bool) -> [ShopTab] {
            var tabs: [ShopTab] = [.themes, .tapFX, .avatars]
            if premium { tabs.append(.premium) }
            if studio { tabs.append(.studio) }
            return tabs
        }
    }

    var body: some View {
        ZStack {
            Color(red: 0.039, green: 0.039, blue: 0.059).ignoresSafeArea()
            VStack(spacing: 0) {
                navBar(title: "SHOP") { router.pop() }

                balanceRow
                    .padding(.horizontal, 20)
                    .padding(.bottom, 10)

                if !starterChoices.isEmpty {
                    starterBanner
                        .padding(.horizontal, 20)
                        .padding(.bottom, 10)
                }

                if iapEnabled && showCoinPacks {
                    coinPacksSection
                        .transition(.opacity)
                }

                if selectedCategory == .studio {
                    categoryTabs
                        .padding(.bottom, 10)
                    CosmeticStudioShopSection(profile: $profile, spendable: spendable)
                } else {
                    ShopPreview(item: previewItem, equippedFX: profile.equippedTapFX,
                                equippedTheme: themeManager.current, glowStrength: effects.glowStrength)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 12)

                    categoryTabs
                        .padding(.bottom, 10)

                    ScrollView(showsIndicators: false) {
                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                            ForEach(selectedCategory.items) { item in
                                ShopItemCard(
                                    item: item,
                                    isOwned: !FeatureFlags.iapPreview && EconomyManager.shared.isOwned(item.id, in: profile),
                                    isEquipped: !FeatureFlags.iapPreview && EconomyManager.shared.isEquipped(item, in: profile),
                                    isSelected: selectedItem?.id == item.id,
                                    canAfford: spendable >= item.price,
                                    priceLabel: priceLabel(for: item)
                                ) {
                                    selectedItem = item
                                }
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.bottom, 16)

                        if selectedCategory == .premium {
                            premiumFooter
                                .padding(.horizontal, 20)
                                .padding(.bottom, 24)
                        }
                    }

                    if let item = selectedItem {
                        actionBar(for: item)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 12)
                            .background(Color.black.opacity(0.35))
                    }
                }
            }
        }
        .navigationBarHidden(true)
        // 1.2.1 (E1): results go through PresentationCenter, one presentation
        // per outcome. Background credits are presented app-wide
        // (EconomyPresentationBootstrap); here the balance is only re-read.
        .onReceive(purchaseManager.$lastCoinPackCreditEvent) { event in
            guard let event else { return }
            defer { purchaseManager.consumeLastCoinPackCreditEvent() }
            guard event.origin == .transactionListener else { return }
            profile = PlayerProfile.load() ?? PlayerProfile()
        }
        .onAppear {
            profile = EconomyManager.shared.currentProfile()
            let economy = EconomyManager.shared.service
            if economy.isAuthoritative {
                Task {
                    await economy.refreshConfirmedBalance()
                    profile = EconomyManager.shared.currentProfile()
                }
            }
        }
    }

    // MARK: - Sections

    private var previewItem: ShopItem? {
        selectedItem
    }

    private var balanceRow: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                // Shared with every Studio price (QA-19). Same fixed size as
                // the balance text: without a font the symbol followed Dynamic
                // Type alone and grew to ~60 pt at XXXL (QA-20 residual).
                Image(systemName: StudioStyle.coinSymbol)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(Color(red: 0.98, green: 0.73, blue: 0.26))
                    .accessibilityHidden(true)
                Text(CoinFormat.coins(spendable))
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(Color(red: 0.98, green: 0.73, blue: 0.26))
                if economyStatus.pendingCoins > 0 {
                    Text("+\(CoinFormat.string(economyStatus.pendingCoins)) pending")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.white.opacity(0.5))
                }
            }
            .accessibilityElement(children: .combine)
            Spacer()
            if iapEnabled {
                Button {
                    showCoinPacks.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus.circle.fill").font(.system(size: 13))
                        Text("BUY COINS").font(.system(size: 11, weight: .black)).tracking(1)
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(Color(red: 0.98, green: 0.62, blue: 0.18))
                    .cornerRadius(10)
                }
            }
        }
    }

    private var categoryTabs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(ShopTab.visible, id: \.self) { tab in
                    Button {
                        selectedCategory = tab
                        selectedItem = nil
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: tab.icon).font(.system(size: 11))
                            Text(tab.title).font(.system(size: 11, weight: .bold)).tracking(1)
                        }
                        .foregroundColor(selectedCategory == tab ? .white : .white.opacity(0.4))
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(selectedCategory == tab ? Color.white.opacity(0.12) : Color.clear)
                        .cornerRadius(10)
                    }
                    .accessibilityAddTraits(selectedCategory == tab ? .isSelected : [])
                }
            }
            .padding(.horizontal, 20)
        }
    }

    private var premiumFooter: some View {
        VStack(spacing: 8) {
            Text("Premium skins change how the game looks, never how it plays: the zones, the centre line and the indicator size are the same in every skin. Effects follow your Visual Effects setting.")
                .font(.system(size: 11))
                .foregroundColor(.white.opacity(0.4))
                .multilineTextAlignment(.center)
            Button {
                // Stamp BEFORE the await: the summary never reaches the next account (F-W2-6).
                let stamp = AccountSession.shared.stamp
                Task {
                    let result = await purchaseManager.restorePurchases()
                    profile = EconomyManager.shared.currentProfile()
                    PresentationCenter.shared.show(EconomyNotices.restoreSummary(result), stamp: stamp)
                }
            } label: {
                Text("Restore Purchases")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Color(red: 0.59, green: 0.28, blue: 0.98))
            }
        }
    }

    // MARK: - Action bar

    @ViewBuilder
    private func actionBar(for item: ShopItem) -> some View {
        let owned = !FeatureFlags.iapPreview && EconomyManager.shared.isOwned(item.id, in: profile)
        let equipped = !FeatureFlags.iapPreview && EconomyManager.shared.isEquipped(item, in: profile)
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(.white)
                Text(item.isPremium ? "Premium skin" : item.rarity.rawValue.capitalized)
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.45))
            }
            Spacer()
            if equipped {
                Label("EQUIPPED", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12, weight: .black))
                    .foregroundColor(Color(red: 0.22, green: 0.82, blue: 0.49))
            } else if owned {
                actionButton("EQUIP", color: Color(red: 0.22, green: 0.82, blue: 0.49)) { equip(item) }
            } else if item.isPremium {
                if let product = purchaseManager.product(for: item) {
                    actionButton("BUY \(product.displayPrice)", color: Color(red: 0.98, green: 0.73, blue: 0.26)) {
                        buyPremium(item)
                    }
                    .disabled(purchaseManager.purchaseInProgress)
                } else {
                    Text("Not available yet")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.white.opacity(0.4))
                }
            } else if starterChoices.contains(where: { $0.id == item.id }) {
                actionButton("CLAIM FREE", color: Color(red: 0.22, green: 0.82, blue: 0.49)) {
                    Task { await claimStarter(item) }
                }
                .disabled(claimingStarter)
            } else {
                actionButton("BUY \(item.price) \u{1FA99}",
                             color: spendable >= item.price ? Color(red: 0.98, green: 0.73, blue: 0.26) : .gray) {
                    if spendable >= item.price {
                        presentBuyConfirmation(item)
                    } else {
                        PresentationCenter.shared.show(.banner(BannerModel(
                            title: "Not enough coins",
                            message: "You need \(item.price - spendable) more.", tone: .warning)),
                            feedback: .warning)
                    }
                }
            }
        }
    }

    private func actionButton(_ title: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ArtText.withCoinGlyph(title, size: 16)
                .font(.system(size: 13, weight: .black))
                .tracking(1)
                .foregroundColor(.black)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(color)
                .cornerRadius(12)
        }
    }

    private func priceLabel(for item: ShopItem) -> String {
        if item.isPremium { return purchaseManager.product(for: item)?.displayPrice ?? "Premium" }
        return "\(item.price) \u{1FA99}"
    }

    // MARK: - Actions

    private func equip(_ item: ShopItem) {
        EconomyManager.shared.equipItem(item)
        profile = EconomyManager.shared.currentProfile()
        if item.category == .themes { themeManager.apply(profile: profile) }
    }

    /// Host confirm (was a confirmationDialog). Nothing is charged until "Buy".
    private func presentBuyConfirmation(_ item: ShopItem) {
        PresentationCenter.shared.presentRequestedModal(key: "buy:\(item.id)", ModalModel(
            title: "Buy \(item.name) for \(item.price) coins?",
            confirm: PresentationButton(title: "Buy for \(item.price) coins") {
                Task { await buyWithCoins(item) }
            }), feedback: .confirm)
    }

    private func buyWithCoins(_ item: ShopItem) async {
        let stamp = AccountSession.shared.stamp
        let (bought, report) = await EconomyManager.shared.buyItemForCurrentRolloutReporting(item)
        guard bought else {
            PresentationCenter.shared.show(.banner(BannerModel(
                title: "Purchase not confirmed", message: "Your coins were not changed.", tone: .error)),
                stamp: stamp, feedback: .error)
            return
        }
        AnalyticsService.logShopItemBought(itemId: item.id, price: item.price)
        profile = EconomyManager.shared.currentProfile()
        // C-12: a first purchase (`applied`) is confirmed with feedback; an
        // `already_owned` / `duplicate` reply is a quiet confirmation.
        switch EconomyPresentationPolicy.synchronous(serverStatus: report.serverStatus, eventKey: report.eventKey,
                                                     startStamp: stamp, session: .shared, intents: .shared) {
        case .celebrate:
            PresentationCenter.shared.show(.toast(ToastModel(message: "\(item.name) is yours. Tap EQUIP to use it.",
                                                             tone: .success)), stamp: stamp, feedback: .reward)
        case .silentConfirmed:
            PresentationCenter.shared.show(.toast(ToastModel(message: "You already own \(item.name).", tone: .info)),
                                           stamp: stamp)
        case .neutral(let message):
            PresentationCenter.shared.show(.toast(ToastModel(message: message, tone: .info)), stamp: stamp)
        case .suppressed:
            break
        }
    }

    private var starterBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "gift.fill")
                .foregroundColor(Color(red: 0.22, green: 0.82, blue: 0.49))
            Text("Welcome gift: pick one free starter item — \(starterChoices.map(\.name).joined(separator: ", ")).")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.white.opacity(0.8))
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Color(red: 0.22, green: 0.82, blue: 0.49).opacity(0.08))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(red: 0.22, green: 0.82, blue: 0.49).opacity(0.25)))
        .cornerRadius(12)
        .accessibilityElement(children: .combine)
    }

    private func claimStarter(_ item: ShopItem) async {
        guard !claimingStarter else { return }
        claimingStarter = true
        defer { claimingStarter = false }
        let stamp = AccountSession.shared.stamp
        if await EconomyManager.shared.service.claimStarterItem(item.id) {
            profile = EconomyManager.shared.currentProfile()
            PresentationCenter.shared.show(.toast(ToastModel(message: "\(item.name) is yours. Tap EQUIP to use it.",
                                                             tone: .success)), stamp: stamp, feedback: .reward)
        } else {
            profile = EconomyManager.shared.currentProfile()
            PresentationCenter.shared.show(.banner(BannerModel(
                title: "Starter gift not confirmed", message: "Please try again later.", tone: .warning)),
                stamp: stamp)
        }
    }

    private func buyPremium(_ item: ShopItem) {
        Task {
            let stamp = AccountSession.shared.stamp
            let result = await purchaseManager.purchasePremium(item)
            profile = EconomyManager.shared.currentProfile()
            if case .failed(let message) = result { return presentPurchaseFailure(message, stamp: stamp) }
            guard let content = EconomyNotices.premiumResult(result, itemName: item.name) else { return }
            PresentationCenter.shared.show(content, stamp: stamp, feedback: result == .success ? .reward : nil)
        }
    }

    // MARK: - Coin Packs IAP Section
    private var coinPacksSection: some View {
        VStack(spacing: 8) {
            if FeatureFlags.coinPacksVisible {
                ForEach(CoinPackID.allCases, id: \.rawValue) { pack in
                    coinPackRow(pack)
                }
            }

            // Remove Ads
            if FeatureFlags.removeAdsVisible && (FeatureFlags.iapPreview || !EconomyManager.shared.hasNoAds) {
                Button {
                    Task {
                        let stamp = AccountSession.shared.stamp
                        let result = await purchaseManager.purchaseRemoveAds()
                        if result == .success || result == .provisional {
                            profile = PlayerProfile.load() ?? PlayerProfile()
                        }
                        if case .failed(let message) = result { return presentPurchaseFailure(message, stamp: stamp) }
                        guard let content = EconomyNotices.removeAdsResult(result) else { return }
                        PresentationCenter.shared.show(content, stamp: stamp, feedback: result == .success ? .reward : nil)
                    }
                } label: {
                    HStack {
                        ArtImage(.iapRemoveAds, size: 28) {
                            Image(systemName: "xmark.circle.fill").font(.system(size: 16))
                                .foregroundColor(.green)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Remove Forced Ads")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(.white)
                            Text("Removes automatic interstitials. Optional rewarded ads remain.")
                                .font(.system(size: 9))
                                .foregroundColor(.white.opacity(0.45))
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        if let product = purchaseManager.specialProducts.first(where: { $0.id == SpecialProductID.removeAds.rawValue }) {
                            Text(product.displayPrice)
                                .font(.system(size: 13, weight: .black))
                                .foregroundColor(.green)
                                .accessibilityIdentifier("iap.removeAds.price")
                        } else {
                            Text("Loading...")
                                .font(.system(size: 11))
                                .foregroundColor(.white.opacity(0.3))
                        }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(Color.green.opacity(0.08))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.green.opacity(0.2)))
                    .cornerRadius(12)
                }
            }

            if purchaseManager.purchaseInProgress {
                ProgressView().tint(.white).padding(.top, 4)
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 12)
    }

    private func coinPackRow(_ pack: CoinPackID) -> some View {
        Button {
            Task {
                let stamp = AccountSession.shared.stamp
                let result = await purchaseManager.purchaseCoinPack(pack)
                if case .success = result { profile = PlayerProfile.load() ?? PlayerProfile() }
                if case .failed(let message) = result { return presentPurchaseFailure(message, stamp: stamp) }
                guard let content = EconomyNotices.coinPackResult(result) else { return }
                // Celebrate only a server first credit (C-11: creditedNow is
                // derived from `granted` vs `already_granted`).
                var firstCredit = false
                if case .success(_, .creditedNow) = result { firstCredit = true }
                PresentationCenter.shared.show(content, stamp: stamp, feedback: firstCredit ? .reward : nil)
            }
        } label: {
            HStack {
                ArtImage(pack.artID, size: 32) {
                    Image(systemName: "dollarsign.circle.fill")
                        .font(.system(size: 18))
                        .foregroundColor(Color(red: 0.98, green: 0.73, blue: 0.26))
                }

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(pack.displayName)
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(.white)
                        if let value = valueLabel(for: pack) {
                            Text(value)
                                .font(.system(size: 8, weight: .black))
                                .tracking(0.5)
                                .foregroundColor(.green)
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .background(Color.green.opacity(0.15))
                                .cornerRadius(4)
                        }
                    }
                    Text("\(pack.coinAmount) coins")
                        .font(.system(size: 11))
                        .foregroundColor(Color(red: 0.98, green: 0.73, blue: 0.26).opacity(0.7))
                }

                Spacer()

                if let product = purchaseManager.coinProducts.first(where: { $0.id == pack.rawValue }) {
                    Text(product.displayPrice)
                        .font(.system(size: 14, weight: .black))
                        .foregroundColor(Color(red: 0.98, green: 0.73, blue: 0.26))
                        .accessibilityIdentifier("iap.\(pack.rawValue).price")
                } else {
                    Text("...")
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.3))
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(Color(red: 0.98, green: 0.73, blue: 0.26).opacity(0.06))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(red: 0.98, green: 0.73, blue: 0.26).opacity(0.15)))
            .cornerRadius(12)
        }
        .disabled(purchaseManager.purchaseInProgress)
    }

    private func valueLabel(for pack: CoinPackID) -> String? {
        guard pack != .small,
              let base = purchaseManager.coinProducts.first(where: { $0.id == CoinPackID.small.rawValue }),
              let product = purchaseManager.coinProducts.first(where: { $0.id == pack.rawValue }) else { return nil }
        let basePrice = NSDecimalNumber(decimal: base.price).doubleValue
        let price = NSDecimalNumber(decimal: product.price).doubleValue
        guard basePrice > 0, price > 0 else { return nil }
        let baseRate = Double(CoinPackID.small.coinAmount) / basePrice
        let rate = Double(pack.coinAmount) / price
        let percent = Int((((rate / baseRate) - 1) * 100).rounded())
        return percent >= 5 ? "\(percent)% BETTER VALUE" : nil
    }

    private func presentPurchaseFailure(_ message: String, stamp: AccountStamp) {
        let offerAppleSignIn = !Backend.shared.isPermanentAccount
            && message == MonetizationBlocker.permanentAccountRequired.message
        if offerAppleSignIn {
            // The Sign in with Apple sheet itself stays native (linkWithApple).
            PresentationCenter.shared.show(.modal(ModalModel(
                title: "Sign in to buy", message: message,
                confirm: PresentationButton(title: "Sign in with Apple") {
                    Task { _ = await AuthViewModel.shared.linkWithApple() }
                },
                cancel: PresentationButton(title: "Not now", role: .cancel))), stamp: stamp)
        } else {
            PresentationCenter.shared.show(.banner(BannerModel(
                title: "Purchase not completed", message: message, tone: .error)), stamp: stamp, feedback: .error)
        }
    }

}

// MARK: - Live preview

/// Static tap bar (indicator parked just left of centre) in the selected
/// theme, or the selected Tap FX / avatar. No animation: zero per-frame cost.
private struct ShopPreview: View {
    let item: ShopItem?
    let equippedFX: String
    let equippedTheme: AppTheme
    let glowStrength: Double

    private static let relay: IndicatorRelay = {
        let r = IndicatorRelay()
        r.position = 0.46
        return r
    }()

    private var theme: AppTheme {
        guard let item, item.category == .themes else { return equippedTheme }
        return AppTheme.named(ShopItem.themeName(forID: item.id))
    }

    var body: some View {
        VStack(spacing: 10) {
            if let item, item.category == .avatars {
                AvatarView.orLegacy(id: item.id, size: .l) { Text(item.icon).font(.system(size: 56)) }
                    .frame(height: 84)
            } else {
                TapBarView(indicatorRelay: Self.relay, theme: theme, glowStrength: glowStrength)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                if let item, item.category == .tapFX {
                    fxSwatches(item.id)
                } else if let colors = theme.particleColors {
                    swatches(colors)
                }
            }
            Text(item.map { "Preview: \($0.name)" } ?? "Select an item to preview it")
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.white.opacity(0.45))
        }
        .padding(14)
        .background(theme.backgroundColor)
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color.white.opacity(0.08)))
        .clipShape(RoundedRectangle(cornerRadius: 20))
    }

    private func fxSwatches(_ id: String) -> some View {
        swatches(ParticleEffectView.previewColors(for: id))
    }

    private func swatches(_ colors: [Color]) -> some View {
        HStack(spacing: 6) {
            ForEach(Array(colors.prefix(6).enumerated()), id: \.offset) { _, c in
                Circle().fill(c).frame(width: 12, height: 12)
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Shop Item Card
private struct ShopItemCard: View {
    let item: ShopItem
    let isOwned: Bool
    let isEquipped: Bool
    let isSelected: Bool
    let canAfford: Bool
    let priceLabel: String
    let onTap: () -> Void

    private var rarityColor: Color {
        switch item.rarity {
        case .common:    return .white.opacity(0.5)
        case .rare:      return Color(red: 0.22, green: 0.58, blue: 0.98)
        case .epic:      return Color(red: 0.59, green: 0.28, blue: 0.98)
        case .legendary: return Color(red: 0.98, green: 0.73, blue: 0.26)
        }
    }

    private var status: String {
        if isEquipped { return "EQUIPPED" }
        if isOwned { return "OWNED" }
        return priceLabel
    }

    var body: some View {
        Button(action: onTap) {
            VStack(spacing: 6) {
                if item.category == .avatars {
                    AvatarView.orLegacy(id: item.id, size: .m, state: isEquipped ? .equipped : (isOwned ? .unselected : .locked)) {
                        Text(item.icon).font(.system(size: 28))
                    }
                } else {
                    ShopItemIcon(item: item, size: 28)
                }
                Text(item.name)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                ArtText.withCoinGlyph(status, size: 12)
                    .font(.system(size: 9, weight: .black)).tracking(0.5)
                    .foregroundColor(isEquipped ? Color(red: 0.22, green: 0.82, blue: 0.49)
                                     : isOwned ? .white.opacity(0.4)
                                     : (canAfford || item.isPremium) ? Color(red: 0.98, green: 0.73, blue: 0.26) : .red.opacity(0.6))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: 14)
                    .fill(isSelected ? rarityColor.opacity(0.12) : Color.white.opacity(0.04))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14)
                            .stroke(isSelected ? rarityColor.opacity(0.7) : isEquipped ? rarityColor.opacity(0.3) : Color.white.opacity(0.07),
                                    lineWidth: isSelected ? 2 : 1)
                    )
            )
        }
        .accessibilityIdentifier("shop.item.\(item.id)")
        .accessibilityLabel("\(item.name), \(status)")
        .accessibilityValue(status)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
