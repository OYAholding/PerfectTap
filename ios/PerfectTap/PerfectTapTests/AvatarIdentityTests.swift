import XCTest
@testable import PerfectTap

/// Avatar identity is preserved (plan §4): the 10 stored ShopItem avatar ids map
/// 1:1 to A1 art ids; anything else falls back to `avatar_default`; with no
/// displayable art, AvatarView renders exactly today's emoji.
final class AvatarIdentityTests: XCTestCase {

    private let existingIDs = ["avatar_default", "avatar_cool", "avatar_ninja", "avatar_alien", "avatar_robot",
                               "avatar_wizard", "avatar_dragon", "avatar_unicorn", "avatar_king", "avatar_devil"]

    func testShopAvatarIDsAreUnchanged() {
        XCTAssertEqual(Set(ShopItem.avatars.map(\.id)), Set(existingIDs))
        XCTAssertEqual(ShopItem.avatars.count, 10)
    }

    func testAllExistingAvatarIDsMapToTheirOwnArt() throws {
        for id in existingIDs {
            let art = ArtCatalog.avatarArtID(for: id)
            XCTAssertEqual(art.rawValue, id)
            let entry = try XCTUnwrap(ArtCatalog.entry(art), id)
            XCTAssertEqual(entry.group, .a, id)
            XCTAssertEqual(entry.subgroup, "A1", id)
            XCTAssertEqual(entry.kind, .raster, id)
        }
        let a1 = ArtCatalog.entries.filter { $0.subgroup == "A1" }.map(\.id.rawValue)
        XCTAssertEqual(Set(a1), Set(existingIDs))
    }

    func testUnknownIDFallsBackToDefault() {
        XCTAssertEqual(ArtCatalog.avatarArtID(for: "avatar_does_not_exist"), .avatarDefault)
        XCTAssertEqual(ArtCatalog.avatarArtID(for: "  "), .avatarDefault)
    }

    func testNoDisplayableArtKeepsTodaysEmoji() {
        // Without approval, or without images, the view must render exactly what
        // ShopItem.avatarEmoji(for:) renders.
        let unapproved: ArtCatalog.EntryLookup = { id in
            ArtCatalog.entry(id).map { ArtEntry($0.id, $0.group, $0.subgroup, $0.kind, .masterReceived, $0.accessibilityLabel) }
        }
        let cases: [(ArtCatalog.ImageLookup, ArtCatalog.EntryLookup)] = [
            ({ _ in true }, unapproved), ({ _ in false }, unapproved), ({ _ in false }, { ArtCatalog.entry($0) })
        ]
        for (lookup, entries) in cases {
            for id in existingIDs + ["avatar_knight", "avatar_unknown", ""] {
                guard case .emoji(let emoji, _) = AvatarView.resolve(id: id, imageExists: lookup, entryFor: entries) else {
                    return XCTFail("\(id) should render emoji without displayable art")
                }
                XCTAssertEqual(emoji, ShopItem.avatarEmoji(for: id), id)
            }
        }
        XCTAssertEqual(AvatarView.resolve(id: nil, imageExists: { _ in true }, entryFor: unapproved),
                       .emoji(ShopItem.avatarEmoji(for: nil), label: "PerfectTap Rookie avatar"))
    }

    func testAccessibilityLabels() {
        let ninja = AvatarView.resolve(id: "avatar_ninja", imageExists: { _ in false })
        XCTAssertEqual(ninja.label, "Ninja avatar")
        XCTAssertEqual(AvatarView.accessibilityLabel(for: ninja, state: .unselected), "Ninja avatar")
        XCTAssertEqual(AvatarView.accessibilityLabel(for: ninja, state: .selected), "Ninja avatar, selected")
        XCTAssertEqual(AvatarView.accessibilityLabel(for: ninja, state: .locked), "Ninja avatar, locked")
        XCTAssertEqual(AvatarView.accessibilityLabel(for: ninja, state: .equipped), "Ninja avatar, equipped")
        // Inactive / unknown ids are labelled as the default avatar they render as.
        XCTAssertEqual(AvatarView.resolve(id: "avatar_ghost", imageExists: { _ in false }).label,
                       "PerfectTap Rookie avatar")
    }

    func testSizes() {
        XCTAssertEqual(AvatarSize.allCases.map(\.points), [24, 32, 44, 64, 120])
        XCTAssertEqual(AvatarState.allCases.count, 4)
    }

    func testViewBuildsForEveryIDSizeAndState() {
        for id in existingIDs + ["avatar_phoenix", "nope", ""] {
            for size in AvatarSize.allCases {
                for state in AvatarState.allCases {
                    _ = AvatarView(id: id, size: size, state: state).body
                }
            }
        }
    }
}
