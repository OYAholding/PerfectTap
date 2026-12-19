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

    func testCosmeticIconsDrawApprovedArtAndKeepTheEmojiWithoutAnImage() {
        for item in ShopItem.badges + ShopItem.trails {
            guard case .glyph(let art) = ShopItemIcon.rendering(for: item) else { continue }
            XCTAssertEqual(ArtResolver.imageName(art), art?.rawValue, "\(item.id): approved art, or nil = emoji")
            XCTAssertNil(ArtResolver.imageName(art, imageExists: { _ in false }), "\(item.id): emoji fallback")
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
        XCTAssertEqual(PersonalBestPresentation.valueText(4070), 4070.formatted())
        XCTAssertEqual(PersonalBestPresentation.accessibilityLabel(mode: .classic, storedBest: 4070),
                       "New personal best in \(GameMode.classic.displayName): 4070")

        let model = PersonalBestPresentation.celebration(mode: .endless, storedBest: 455, previousBest: 340)
        XCTAssertEqual(model.value, "455")
        XCTAssertTrue(model.title.contains(GameMode.endless.displayName))
        XCTAssertEqual(model.systemImage, "crown.fill", "fallback when the crown image is missing")
        XCTAssertEqual(model.artImageName, "crown_best")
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

    // MARK: Personal-best celebration (REVISE 2026-12-18)

    private func round(_ score: Int, previous: Int, isNewBest: Bool = true, mode: GameMode = .classic) -> GameResult {
        GameResult(score: score, maxCombo: 0, mode: mode, coinsEarned: 0, xpEarned: 0, leveledUp: nil,
                   newAchievements: [], isNewBest: isNewBest, previousBest: previous)
    }

    @MainActor
    func testCelebrationOnlyForARealRecord() throws {
        let stamp = AccountStamp(accountID: "user-a", epoch: 1)
        func request(_ result: GameResult, stored: Int) -> PresentationRequest? {
            PersonalBestPresentation.request(for: result, storedBest: stored, stamp: stamp)
        }
        let shown = try XCTUnwrap(request(round(570, previous: 455), stored: 570))
        guard case .celebration(let model) = shown.content else { return XCTFail("not a celebration") }
        XCTAssertEqual(model.value, "570")
        XCTAssertEqual(model.countUp?.lowerBound, 455)
        XCTAssertEqual(model.countUp?.upperBound.formatted(), model.value, "the count ends on the shown value")
        XCTAssertEqual(model.highlight, "+115 over your previous best")
        XCTAssertTrue(model.particles)
        XCTAssertTrue(model.dismissOnTap)
        XCTAssertEqual(shown.feedback, .personalBest)

        XCTAssertNil(request(round(570, previous: 0), stored: 570), "first score ever: badge only")
        XCTAssertNil(request(round(455, previous: 455, isNewBest: false), stored: 455), "equal is not a record")
        XCTAssertNil(request(round(300, previous: 900), stored: 300), "below the server copy of the best")
        XCTAssertNil(request(round(570, previous: 455, mode: .zen), stored: 570), "no-score mode")
    }

    @MainActor
    func testCelebrationIsShownOncePerRound() throws {
        let safety = GameplaySafety(), session = AccountSession()
        var shown = 0
        let center = PresentationCenter(safety: safety, session: session)
        center.onPresent = { _ in shown += 1 }
        let result = round(570, previous: 455)
        for _ in 0..<3 {
            center.enqueue(try XCTUnwrap(PersonalBestPresentation.request(for: result, storedBest: 570, stamp: session.stamp)))
        }
        center.dismissCurrent()
        center.enqueue(try XCTUnwrap(PersonalBestPresentation.request(for: result, storedBest: 570, stamp: session.stamp)))
        XCTAssertEqual(shown, 1)
        XCTAssertNil(center.current)
    }

    @MainActor
    func testPreviousBestUsesTheHigherServerCopyOfTheSameAccountOnly() {
        let suite = "pt-known-bests-tests"
        KnownServerBests.defaults = UserDefaults(suiteName: suite)!
        defer {
            UserDefaults().removePersistentDomain(forName: suite)
            KnownServerBests.defaults = .standard
        }
        func best(_ local: Int, _ uid: String?) -> Int { KnownServerBests.bestToBeat(for: .classic, local: local, uid: uid) }
        XCTAssertEqual(best(100, "user-a"), 0, "reinstall before the first load: the record is unknown")
        let key = GameMode.classic.bestScoreKey
        KnownServerBests.record(PlayerBests(personal: [key: 400], verified: [key: 900], legacy: [key: 20]), uid: "user-a")
        XCTAssertEqual(best(100, "user-a"), 900)
        XCTAssertEqual(best(950, "user-a"), 950)
        XCTAssertEqual(best(100, "user-b"), 0, "never another account's record")
        XCTAssertEqual(best(100, nil), 100)
    }

    @MainActor
    func testPersonalBestFeedbackIsGentleAndHonoursSettings() {
        XCTAssertEqual(FeedbackEngine.haptic(for: .personalBest), .impact(.soft))
        func played(haptics hapticsOn: Bool, effects: EffectsLevel, protected: Bool = false) -> [Int] {
            var haptics = 0, sounds = 0
            FeedbackEngine(isProtected: { protected }, effectsLevel: { effects }, hapticsEnabled: { hapticsOn },
                           playHaptic: { _ in haptics += 1 }, playSound: { _ in sounds += 1 }).play(.personalBest)
            return [haptics, sounds]
        }
        XCTAssertEqual(played(haptics: true, effects: .full), [1, 1])
        XCTAssertEqual(played(haptics: false, effects: .full), [0, 1])
        XCTAssertEqual(played(haptics: true, effects: .off), [1, 0])
        XCTAssertEqual(played(haptics: true, effects: .full, protected: true), [0, 0])
    }

    // MARK: Collection complete

    @MainActor
    func testCollectionCelebrationNeedsTheLastMissingItem() throws {
        let bundle = try XCTUnwrap(CosmeticCatalog.bundles.first)
        let last = try XCTUnwrap(bundle.itemIDs.last)
        func completed(before: [String], now: [String]) -> [String] {
            CollectionCelebration.completed(isOwnedBefore: before.contains, isOwnedNow: now.contains).map { "\($0.id)" }
        }
        let all = bundle.itemIDs, rest = all.filter { $0 != last }
        XCTAssertEqual(completed(before: rest, now: all), ["\(bundle.collectionID)"])
        XCTAssertEqual(completed(before: [], now: all), ["\(bundle.collectionID)"])
        XCTAssertEqual(completed(before: [], now: rest), [], "one item still missing")
        XCTAssertEqual(completed(before: all, now: all), [], "already complete")

        let collection = try XCTUnwrap(CosmeticCatalog.collection(id: bundle.collectionID))
        let request = CollectionCelebration.request(for: collection, stamp: AccountStamp(accountID: "user-a", epoch: 1))
        XCTAssertEqual(request.persistentKey, "collection-complete:\(bundle.collectionID)")
        guard case .celebration(let model) = request.content else { return XCTFail("not a celebration") }
        XCTAssertNil(model.value, "no reward is claimed")
        XCTAssertEqual(model.artImageName, "celebrate_collection")
    }

    // MARK: Revive stays as it is until O4

    func testReviveHeartIsOffWithoutTheSeparateScreenApproval() {
        XCTAssertFalse(ReviveHeart.isScreenApproved)
        XCTAssertFalse(ReviveHeart.isShown)
        XCTAssertFalse(ReviveHeart.isShown(hasArt: true, arguments: []), "art approval alone is not enough")
        XCTAssertFalse(ReviveHeart.isShown(hasArt: true, arguments: ["-PTUITestReviveHeart"]))
        XCTAssertTrue(ReviveHeart.isShown(hasArt: true, arguments: ["-PTUITestOfflineBackend", "-PTUITestReviveHeart"]))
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
                XCTAssertEqual(model.value, 4070.formatted())
            case (.collectionComplete, .celebration(let model)):
                XCTAssertEqual(model.eyebrow, "Collection complete")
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

    func testCoinLabelUsesCoinArtAndIsUnchangedWithoutIt() {
        let label = "175 🪙"   // a String, as at the call site (a literal would be a localized key)
        XCTAssertEqual(ArtText.withCoinGlyph(label, size: 12, imageExists: { _ in false }), Text(label))
        XCTAssertNotEqual(ArtText.withCoinGlyph(label, size: 12), Text(label), "the approved coin replaces the emoji")
    }
}
