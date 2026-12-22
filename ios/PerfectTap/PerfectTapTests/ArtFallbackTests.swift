import XCTest
@testable import PerfectTap

/// B3 art fallback rule (plan §3.2 / §4 / §16.1 / §16.4, F B3-01/02/03/05):
/// approved + bundled → art; unapproved → today's fallback; group B → never;
/// unknown / missing → avatar_default. No network, no rendering.
final class ArtFallbackTests: XCTestCase {

    private let allImages: ArtCatalog.ImageLookup = { _ in true }
    private let noImages: ArtCatalog.ImageLookup = { _ in false }

    /// The real table, with exactly the given ids approved (everything else only delivered).
    private func approving(_ ids: Set<ArtID>) -> ArtCatalog.EntryLookup {
        { id in
            guard let e = ArtCatalog.entry(id) else { return nil }
            return ArtEntry(e.id, e.group, e.subgroup, e.kind, ids.contains(id) ? .approved : .masterReceived, e.accessibilityLabel)
        }
    }

    private var groupB: [ArtID] { ArtCatalog.entries.filter { $0.group == .b }.map(\.id) }
    private var groupC: [ArtID] { ArtCatalog.entries.filter { $0.group == .c }.map(\.id) }

    // MARK: ArtResolver (ArtImage / ArtText)

    func testApprovedAndBundledResolvesToArt() {
        let lookup = approving([.trophyGold, .modeClassic, .coinSingle])
        XCTAssertEqual(ArtResolver.imageName(.trophyGold, imageExists: allImages, entryFor: lookup), "trophy_gold")
        XCTAssertEqual(ArtResolver.imageName(.modeClassic, imageExists: allImages, entryFor: lookup), "mode_classic")
        XCTAssertEqual(ArtResolver.imageName(.coinSingle, imageExists: allImages, entryFor: lookup), "coin_single")
    }

    func testApprovedButMissingImageFallsBack() {
        let lookup = approving([.trophyGold])
        XCTAssertNil(ArtResolver.imageName(.trophyGold, imageExists: noImages, entryFor: lookup))
    }

    func testUnapprovedFallsBackEvenWithImage() {
        for entry in ArtCatalog.entries {
            XCTAssertNil(ArtResolver.imageName(entry.id, imageExists: allImages, entryFor: approving([])), entry.id.rawValue)
        }
        for status in [ArtStatus.notStarted, .conceptOnly, .masterReceived] {
            let lookup: ArtCatalog.EntryLookup = { id in
                ArtCatalog.entry(id).map { ArtEntry($0.id, $0.group, $0.subgroup, $0.kind, status, $0.accessibilityLabel) }
            }
            XCTAssertNil(ArtResolver.imageName(.resultVictory, imageExists: allImages, entryFor: lookup), status.rawValue)
        }
    }

    func testGroupBAndCNeverResolveEvenWhenApproved() {
        let lookup = approving(Set(groupB + groupC))
        for id in groupB + groupC {
            XCTAssertNil(ArtResolver.imageName(id, imageExists: allImages, entryFor: lookup), id.rawValue)
        }
    }

    func testNilAndUnknownRawIDsFallBack() {
        let lookup = approving(Set(ArtID.allCases))
        XCTAssertNil(ArtResolver.imageName(nil, imageExists: allImages, entryFor: lookup))
        XCTAssertNil(ArtResolver.imageName(rawID: nil, imageExists: allImages))
        XCTAssertNil(ArtResolver.imageName(rawID: "", imageExists: allImages))
        XCTAssertNil(ArtResolver.imageName(rawID: "trophy_platinum", imageExists: allImages))
        XCTAssertNil(ArtResolver.imageName(rawID: "avatar_knight", imageExists: allImages))
    }

    func testShippedTableResolvesOnlyApprovedArt() {
        // B3-02 / C-16: whatever the bundle holds, only owner-approved art resolves.
        for entry in ArtCatalog.entries {
            XCTAssertEqual(ArtResolver.imageName(entry.id, imageExists: allImages) != nil,
                           entry.status.isApproved, entry.id.rawValue)
        }
        XCTAssertNotNil(ArtResolver.imageName(.reviveSecondChance, imageExists: allImages), "approved by O4")
    }

    // MARK: AvatarView (avatars → AvatarView.orLegacy)

    func testAvatarApprovedResolvesToOwnArt() {
        let lookup = approving([.avatarNinja, .avatarDefault])
        XCTAssertEqual(AvatarView.resolve(id: "avatar_ninja", imageExists: allImages, entryFor: lookup),
                       .art(imageName: "avatar_ninja", label: "Ninja avatar"))
    }

    func testAvatarUnapprovedFallsBackToDefaultArtWhenApproved() {
        let lookup = approving([.avatarDefault])
        XCTAssertEqual(AvatarView.resolve(id: "avatar_ninja", imageExists: allImages, entryFor: lookup),
                       .art(imageName: "avatar_default", label: "PerfectTap Rookie avatar"))
    }

    func testAvatarNothingApprovedKeepsTodaysEmoji() {
        XCTAssertEqual(AvatarView.resolve(id: "avatar_ninja", imageExists: allImages, entryFor: approving([])),
                       .emoji(ShopItem.avatarEmoji(for: "avatar_ninja"), label: "Ninja avatar"))
    }

    func testAvatarGroupBNeverRendersItsArt() {
        let lookup = approving(Set(groupB).union([.avatarDefault]))
        for id in groupB {
            XCTAssertEqual(AvatarView.resolve(id: id.rawValue, imageExists: allImages, entryFor: lookup),
                           .art(imageName: "avatar_default", label: "PerfectTap Rookie avatar"), id.rawValue)
            // Without default art: legacy emoji, never the group-B image.
            if case .art(let name, _) = AvatarView.resolve(id: id.rawValue, imageExists: allImages,
                                                           entryFor: approving(Set(groupB))) {
                XCTFail("group B \(id.rawValue) resolved to art \(name)")
            }
        }
    }

    func testAvatarUnknownMissingAndLegacyIDsResolveToDefault() {
        let lookup = approving([.avatarDefault, .avatarCool])
        for raw in [nil, "", "default", "  ", "avatar_unknown", "junk!!", "avatar_cool_v2"] as [String?] {
            XCTAssertEqual(AvatarView.resolve(id: raw, imageExists: allImages, entryFor: lookup),
                           .art(imageName: "avatar_default", label: "PerfectTap Rookie avatar"), String(describing: raw))
        }
        // Approved but image missing → default art.
        let missingCool: ArtCatalog.ImageLookup = { $0 != "avatar_cool" }
        XCTAssertEqual(AvatarView.resolve(id: "avatar_cool", imageExists: missingCool, entryFor: lookup),
                       .art(imageName: "avatar_default", label: "PerfectTap Rookie avatar"))
    }

    // MARK: Mapping only (ids untouched, F B3-05)

    func testEveryModeMapsToItsOwnA10Art() {
        let ids = GameMode.allCases.map(\.artID)
        XCTAssertEqual(Set(ids).count, GameMode.allCases.count)
        for id in ids { XCTAssertEqual(ArtCatalog.entry(id)?.subgroup, "A10", id.rawValue) }
    }

    func testModelGlyphsMapOnlyToGroupA() {
        let quests = (0..<50).flatMap { DailyQuest.generate(seed: $0) }
        let icons = Achievement.all.map(\.icon) + quests.map(\.icon) + Challenge.all.map(\.icon)
        for icon in icons {
            guard let id = ArtCatalog.glyphArtID(forEmoji: icon) else { XCTFail("no art for \(icon)"); continue }
            XCTAssertEqual(ArtCatalog.entry(id)?.group, .a, icon)
        }
        XCTAssertEqual(ArtCatalog.glyphArtID(forEmoji: "⏱️"), .glyphTimer)   // with VS16
        XCTAssertEqual(ArtCatalog.glyphArtID(forEmoji: "⏱"), .glyphTimer)    // without
        XCTAssertEqual(ArtCatalog.glyphArtID(forEmoji: "🪙"), .coinSingle)
        XCTAssertEqual(ArtCatalog.glyphArtID(forEmoji: "🏆"), .trophyGold)
        XCTAssertEqual(ArtCatalog.glyphArtID(forEmoji: "👑"), .crownBest)
        XCTAssertNil(ArtCatalog.glyphArtID(forEmoji: "🌈"))
    }

    func testSeasonRewardsAndPacksMapping() {
        XCTAssertEqual(SeasonReward(type: .coins(50), label: "50 Coins", icon: "🪙").artID, .coinSingle)
        XCTAssertNil(SeasonReward(type: .theme("neon"), label: "Neon Theme", icon: "🌈").artID)
        let avatar = SeasonReward(type: .avatar("avatar_cool"), label: "Cool Avatar", icon: "😎")
        XCTAssertNil(avatar.artID)
        XCTAssertEqual(avatar.avatarID, "avatar_cool")
        XCTAssertEqual(Set(CoinPackID.allCases.map(\.artID)),
                       [.iapCoins500, .iapCoins1200, .iapCoins3000, .iapCoins8000])
        XCTAssertEqual(ArtCatalog.trophyArtID(forRank: 1), .trophyGold)
        XCTAssertEqual(ArtCatalog.trophyArtID(forRank: 3), .trophyBronze)
        XCTAssertNil(ArtCatalog.trophyArtID(forRank: 4))
        XCTAssertEqual(ArtCatalog.tutorialArtIDs.count, 5)
        XCTAssertNil(ArtCatalog.tutorialArtID(page: 5))
    }

    func testShopAvatarIDsUnchanged() {
        XCTAssertEqual(ShopItem.avatars.map(\.id), [
            "avatar_default", "avatar_cool", "avatar_ninja", "avatar_robot", "avatar_alien",
            "avatar_wizard", "avatar_king", "avatar_devil", "avatar_unicorn", "avatar_dragon",
        ])
        for item in ShopItem.avatars {
            XCTAssertEqual(ArtCatalog.avatarArtID(for: item.id).rawValue, item.id)
        }
    }
}
