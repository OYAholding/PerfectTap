import SwiftUI
import XCTest
@testable import PerfectTap

/// 1.2.1 G (UX gaps, docs/ux/GAPS_G_1.2.1.he.md): emoji gating of cosmetic
/// icons, avatar persistence per account, personal-best notice and the DEBUG
/// review samples.
@MainActor
final class UXGapsTests: XCTestCase {

    // MARK: Cosmetic icons (plan §6): themes / Tap FX = procedural swatch, others = art-gated glyph

    func testThemesAndTapFXRenderProceduralSwatchesNeverEmoji() {
        for item in ShopItem.themes + ShopItem.premium {
            let name = ShopItem.themeName(forID: item.id)
            XCTAssertEqual(AppTheme.named(name).name, name, "\(item.id): its own theme colours (13 swatches)")
        }
        for item in ShopItem.themes + ShopItem.premium + ShopItem.tapFX {
            guard case .swatch(let colors, _) = ShopItemIcon.rendering(for: item) else {
                return XCTFail("\(item.id) must be a swatch (P), not emoji")
            }
            XCTAssertFalse(colors.isEmpty, item.id)
        }
        let neon = AppTheme.named("neon")
        XCTAssertEqual(ShopItemIcon.rendering(for: ShopItem.item(id: "theme_neon")!),
                       .swatch(colors: [neon.barGradient.0, neon.barGradient.1, neon.accentColor],
                               background: neon.backgroundColor))
    }

    func testBadgesAndTrailsGoThroughTheGlyphTable() {
        func glyph(_ id: String) -> ArtID?? {
            guard case .glyph(let art) = ShopItemIcon.rendering(for: ShopItem.item(id: id)!) else { return nil }
            return .some(art)
        }
        XCTAssertEqual(glyph("badge_pro"), .some(.glyphStar))
        XCTAssertEqual(glyph("badge_rookie"), .some(.glyphMedal))
        XCTAssertEqual(glyph("badge_legend"), .some(.crownBest))
        XCTAssertEqual(glyph("badge_onfire"), .some(.glyphFire))
        XCTAssertEqual(glyph("badge_neon"), .some(.glyphBolt))
        XCTAssertEqual(glyph("badge_diamond"), .some(nil), "no glyph: the emoji stays (fallback)")
        XCTAssertEqual(glyph("trail_fire"), .some(.glyphFire))
        for item in ShopItem.badges {
            guard case .glyph(let art) = ShopItemIcon.rendering(for: item) else { return XCTFail(item.id) }
            if let art { XCTAssertEqual(ArtCatalog.entry(art)?.group, .a, "only group A art (\(item.id))") }
        }
    }

    func testCosmeticIconsDrawNoArtWhileNothingIsApproved() {
        for item in ShopItem.badges + ShopItem.trails {
            guard case .glyph(let art) = ShopItemIcon.rendering(for: item) else { continue }
            XCTAssertNil(ArtResolver.imageName(art), "\(item.id): emoji fallback until O3")
        }
    }

    func testIconRenderingKeepsIdsPricesAndOwnershipUntouched() {
        let before = ShopItem.allItems.map { "\($0.id)|\($0.price)|\($0.icon)" }
        _ = ShopItem.allItems.map(ShopItemIcon.rendering(for:))
        XCTAssertEqual(ShopItem.allItems.map { "\($0.id)|\($0.price)|\($0.icon)" }, before)
    }

    func testFriendProfileShowsBadgeThenNonDefaultTheme() {
        var fp = PlayerProfile()
        fp.equippedBadge = "badge_pro"
        fp.equippedTheme = "fire"
        XCTAssertEqual(FriendDetailView.equippedCosmetics(fp).map(\.id), ["badge_pro", "theme_fire"])
        fp.equippedTheme = "default"
        fp.equippedBadge = "badge_unknown"
        XCTAssertEqual(FriendDetailView.equippedCosmetics(fp).map(\.id), [])
        fp.equippedBadge = ""
        fp.equippedTheme = "neon"
        XCTAssertEqual(FriendDetailView.equippedCosmetics(fp).map(\.id), ["theme_neon"])
    }

    func testShopItemIconBuildsForEveryCategory() {
        for item in ShopItem.allItems where item.category != .avatars {
            _ = ShopItemIcon(item: item, size: 28).body
        }
    }

    // MARK: Avatars persisted per account (plan §4)

    private func roundTrip(_ profile: PlayerProfile) throws -> PlayerProfile? {
        let data = try JSONEncoder().encode(JSONPayload(BackendCodec.encodeProfile(profile)))
        let dict = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return BackendCodec.decodeProfile(dict)
    }

    func testEquippedAvatarSurvivesTheServerProfileRoundTrip() throws {
        var p = PlayerProfile()
        p.uid = "0f9c7f9e-1111-4222-8333-444455556666"
        p.ownedItems = ["avatar_ninja"]
        p.equippedAvatar = "avatar_ninja"
        let out = try XCTUnwrap(try roundTrip(p))
        XCTAssertEqual(out.equippedAvatar, "avatar_ninja")
        XCTAssertEqual(out.socialAvatarID, "avatar_ninja")
    }

    func testMissingServerAvatarIsTheRookieDefault() throws {
        let decoded = try XCTUnwrap(BackendCodec.decodeProfile(["username": "x"]))
        XCTAssertEqual(decoded.socialAvatarID, "avatar_default")
        XCTAssertEqual(ArtCatalog.avatarArtID(for: decoded.equippedAvatar), .avatarDefault)
        XCTAssertEqual(PlayerProfile.canonicalAvatarID(""), "avatar_default")
        XCTAssertEqual(PlayerProfile.canonicalAvatarID("default"), "avatar_default")
        XCTAssertEqual(ShopItem.avatarEmoji(for: nil), ShopItem.avatarEmoji(for: "avatar_default"))
        XCTAssertEqual(ShopItem.avatarEmoji(for: "avatar_from_the_future"), ShopItem.avatarEmoji(for: "avatar_default"))
        XCTAssertEqual(AvatarView.resolve(id: "avatar_from_the_future").label, "PerfectTap Rookie avatar")
    }

    func testSignInMergeAdoptsTheAccountsOwnAvatarAndRejectsUnownedOnes() {
        let auth = AuthViewModel.shared
        var local = PlayerProfile()
        local.equippedAvatar = "avatar_robot"
        local.ownedItems = ["avatar_robot"]
        var cloud = PlayerProfile()
        cloud.uid = "44444444-4444-4444-4444-444444444444"
        cloud.ownedItems = ["avatar_ninja"]
        cloud.equippedAvatar = "avatar_ninja"

        let merged = auth.mergeProfiles(local: local, cloud: cloud, firebaseUID: cloud.uid, authoritative: true)
        XCTAssertEqual(merged.equippedAvatar, "avatar_ninja", "the account's server avatar wins")

        cloud.equippedAvatar = "avatar_dragon"   // not owned by that account
        cloud.ownedItems = []
        local.ownedItems = []
        local.equippedAvatar = "avatar_robot"
        let fallback = auth.mergeProfiles(local: local, cloud: cloud, firebaseUID: cloud.uid, authoritative: true)
        XCTAssertEqual(PlayerProfile.canonicalAvatarID(fallback.equippedAvatar), "avatar_default",
                       "an avatar the account does not own is never adopted")
    }

    func testAvatarRowSizesAreTheLegibleOnes() {
        // Rows (Friends, history, requests, invites, leaderboard) use .s = 32 pt;
        // cards, lobby and results .m = 44 pt; the emoji fallback is 60 % of the side.
        XCTAssertEqual(AvatarSize.s.points, 32)
        XCTAssertEqual(AvatarSize.m.points, 44)
        for size in [AvatarSize.s, .m] {
            _ = AvatarView(id: nil, size: size, state: .unselected).body
            _ = AvatarView(id: "avatar_ninja", size: size, state: .locked).body
        }
    }

    // MARK: Personal best (plan §10)

    func testPersonalBestShowsTheStoredValueWithItsMode() {
        XCTAssertTrue(PersonalBestPresentation.shouldShow(isNewBest: true, mode: .classic, storedBest: 4070))
        XCTAssertFalse(PersonalBestPresentation.shouldShow(isNewBest: false, mode: .classic, storedBest: 4070))
        XCTAssertFalse(PersonalBestPresentation.shouldShow(isNewBest: true, mode: .zen, storedBest: 10),
                       "no-score modes never claim a best")
        XCTAssertFalse(PersonalBestPresentation.shouldShow(isNewBest: true, mode: .classic, storedBest: 0))

        XCTAssertEqual(PersonalBestPresentation.badgeTitle(mode: .timed), "NEW \(GameMode.timed.displayName.uppercased()) BEST")
        XCTAssertEqual(PersonalBestPresentation.valueText(4070), "4070")
        XCTAssertEqual(PersonalBestPresentation.accessibilityLabel(mode: .classic, storedBest: 4070),
                       "New personal best in \(GameMode.classic.displayName): 4070")

        let model = PersonalBestPresentation.celebration(mode: .endless, storedBest: 455)
        XCTAssertEqual(model.value, "455")
        XCTAssertTrue(model.title.contains(GameMode.endless.displayName))
        XCTAssertEqual(model.systemImage, "trophy.fill", "fallback while crown art is unapproved")
        XCTAssertNil(model.artImageName, "no crown art until approved")
    }

    func testPersonalBestValueComesFromTheStoredProfileForThatMode() {
        var profile = PlayerProfile()
        profile.updateBestScore(900, for: .classic)
        profile.updateBestScore(455, for: .endless)
        XCTAssertEqual(profile.bestScore(for: .classic), 900)
        XCTAssertEqual(PersonalBestPresentation.valueText(profile.bestScore(for: .endless)), "455",
                       "each mode shows its own stored best")
        XCTAssertNotEqual(PersonalBestPresentation.key(resultID: UUID()), PersonalBestPresentation.key(resultID: UUID()))
    }

    // MARK: DEBUG review samples (owner screenshots, offline)

    #if DEBUG
    func testReviewSamplesNeedTheOfflineBackendArgument() {
        XCTAssertNil(PresentationReviewSamples.requestedSample(["-PTUITestPresentationSample", "invite"]))
        XCTAssertEqual(PresentationReviewSamples.requestedSample(
            ["-PTUITestOfflineBackend", "-PTUITestPresentationSample", "invite"]), .invite)
        XCTAssertNil(PresentationReviewSamples.requestedSample(
            ["-PTUITestOfflineBackend", "-PTUITestPresentationSample", "nope"]))
        XCTAssertNil(PresentationReviewSamples.requestedSample(["-PTUITestOfflineBackend"]))
    }

    func testReviewSamplesUseTheRealPresentationModels() {
        let stamp = AccountStamp(accountID: "user-a", epoch: 1)
        for sample in PresentationReviewSamples.Sample.allCases {
            let request = PresentationReviewSamples.request(sample, stamp: stamp)
            XCTAssertEqual(request.stamp, stamp)
            switch (sample, request.content) {
            case (.invite, .actionCard(let card)):
                XCTAssertEqual(card.avatarID, "avatar_ninja")
                XCTAssertEqual(card.primary.title, "Accept")
                XCTAssertEqual(card.secondary?.title, "Decline")
                XCTAssertNotNil(card.dismiss)
                XCTAssertTrue(card.subtitle?.contains(GameMode.classic.displayName) == true)
            case (.playNow, .actionCard(let card)):
                XCTAssertEqual(card.primary.title, "Play Now")
            case (.personalBest, .celebration(let model)):
                XCTAssertEqual(model.value, "4070")
            case (.rewardToast, .toast(let toast)):
                XCTAssertEqual(toast.tone, .success)
            case (.offlineError, .banner(let banner)):
                XCTAssertEqual(banner.tone, .error)
                XCTAssertEqual(banner.action?.title, "Retry")
            default:
                XCTFail("unexpected content for \(sample)")
            }
        }
    }
    #endif

    // MARK: Art display fixes found in the 2026-12-18 screenshot review

    func testSeasonThemeRewardsDrawTheShopSwatchNotAnEmoji() {
        let themes = SeasonTier.season1Tiers.compactMap(\.premiumReward).filter {
            if case .theme = $0.type { return true } else { return false }
        }
        XCTAssertFalse(themes.isEmpty)
        for reward in themes {
            guard let item = reward.themeItem else { XCTFail("no shop theme for \(reward.label)"); continue }
            guard case .swatch = ShopItemIcon.rendering(for: item) else { XCTFail("\(reward.label) is not a swatch"); continue }
        }
        XCTAssertNil(SeasonReward(type: .coins(50), label: "50 Coins", icon: "🪙").themeItem)
    }

    func testDailyRewardCoinArtGrowsWithTheReward() {
        XCTAssertEqual((0..<7).map(DailyRewardsView.coinArt(day:)),
                       [.coinSingle, .coinSingle, .coinSingle, .coinStack, .coinStack, .coinStack, .coinPile])
    }

    func testCoinLabelIsUnchangedWhileTheCoinIsNotApproved() {
        let label = "175 🪙"   // a String, as at the call site (a literal would be a localized key)
        XCTAssertEqual(ArtText.withCoinGlyph(label, size: 12), Text(label))
    }
}
