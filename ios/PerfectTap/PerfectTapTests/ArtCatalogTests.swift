import XCTest
@testable import PerfectTap

/// ArtCatalog ↔ docs/art/manifest.json (plan §3.2, §6). The manifest is read from
/// the source tree (simulator tests can see the host file system); it never ships.
final class ArtCatalogTests: XCTestCase {

    private struct Manifest: Decodable {
        struct Asset: Decodable {
            let id: String
            let group: String
            let subgroup: String
            let kind: String
            let status: String
            let accessibility_label: String
        }
        let assets: [Asset]
    }

    private func loadManifest() throws -> Manifest {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // PerfectTapTests
            .deletingLastPathComponent()   // PerfectTap
            .deletingLastPathComponent()   // ios
            .deletingLastPathComponent()   // repo root
            .appendingPathComponent("docs/art/manifest.json")
        return try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: url))
    }

    func testManifestIsNotShipped() {
        XCTAssertNil(Bundle.main.url(forResource: "manifest", withExtension: "json"),
                     "docs/art/manifest.json must not ship in the app")
    }

    func testManifestMatchesSwiftCatalog() throws {
        let manifest = try loadManifest()
        let manifestIDs = manifest.assets.map(\.id)
        XCTAssertEqual(manifestIDs.count, 111)
        XCTAssertEqual(Set(manifestIDs).count, manifestIDs.count, "duplicate manifest ids")
        XCTAssertEqual(Set(manifestIDs), Set(ArtID.allCases.map(\.rawValue)), "manifest and ArtID disagree")
        XCTAssertEqual(ArtCatalog.entries.count, ArtID.allCases.count, "ArtCatalog.entries must list every ArtID once")
        XCTAssertEqual(Set(ArtCatalog.entries.map(\.id)).count, ArtCatalog.entries.count, "duplicate ArtCatalog entries")

        for asset in manifest.assets {
            let entry = try XCTUnwrap(ArtCatalog.entry(rawID: asset.id), asset.id)
            XCTAssertEqual(entry.group.rawValue, asset.group, asset.id)
            XCTAssertEqual(entry.subgroup, asset.subgroup, asset.id)
            XCTAssertEqual(entry.kind.rawValue, asset.kind, asset.id)
            XCTAssertEqual(entry.status.rawValue, asset.status, asset.id)
            XCTAssertEqual(entry.accessibilityLabel, asset.accessibility_label, asset.id)
        }
    }

    func testGroupCounts() {
        let byGroup = Dictionary(grouping: ArtCatalog.entries, by: \.group).mapValues(\.count)
        XCTAssertEqual(byGroup[.a], 89)
        XCTAssertEqual(byGroup[.b], 10)
        XCTAssertEqual(byGroup[.c], 12)
        let groupA = ArtCatalog.entries.filter { $0.group == .a }
        XCTAssertEqual(groupA.filter { $0.kind == .raster }.count, 43)
        XCTAssertEqual(groupA.filter { $0.kind == .vector }.count, 46)
    }

    func testOnlyTheOwnerApprovedAssetsAreApproved() {
        // Owner approval of 2026-12-19 (docs/art/ART_PROVENANCE.md): all of group A except
        // the Revive heart, which waits for its own game-screen approval (O4).
        let approved = Set(ArtCatalog.entries.filter { $0.status.isApproved }.map(\.id))
        let groupA = Set(ArtCatalog.entries.filter { $0.group == .a }.map(\.id))
        XCTAssertEqual(approved, groupA.subtracting([.reviveSecondChance]))
        XCTAssertEqual(approved.count, 88)
        XCTAssertEqual(ArtCatalog.entry(.reviveSecondChance)?.status, .masterReceived)
    }

    func testEveryApprovedAssetIsInTheBundle() {
        for entry in ArtCatalog.entries where entry.status.isApproved {
            XCTAssertTrue(ArtCatalog.isDisplayable(entry.id), "\(entry.id.rawValue) is approved but has no image")
        }
        XCTAssertFalse(ArtCatalog.isDisplayable(.reviveSecondChance))
    }

    func testDisplayableRequiresApprovalAndImage() {
        let always: ArtCatalog.ImageLookup = { _ in true }
        let never: ArtCatalog.ImageLookup = { _ in false }
        // Not approved: an image in the bundle is not enough.
        XCTAssertFalse(ArtCatalog.isDisplayable(.reviveSecondChance, imageExists: always))
        XCTAssertNil(ArtCatalog.displayableImageName(.reviveSecondChance, imageExists: always))
        // Approved: the image must also be there.
        XCTAssertTrue(ArtCatalog.isDisplayable(.trophyGold, imageExists: always))
        XCTAssertFalse(ArtCatalog.isDisplayable(.trophyGold, imageExists: never))
        XCTAssertEqual(ArtCatalog.imageName(.trophyGold), "trophy_gold")
    }

    func testGroupBIsNeverDisplayable() {
        let groupB = ArtCatalog.entries.filter { $0.group == .b }
        XCTAssertEqual(groupB.count, 10)
        for entry in groupB {
            XCTAssertFalse(ArtCatalog.isDisplayable(entry.id, imageExists: { _ in true }), entry.id.rawValue)
            // Inactive avatars resolve to the default avatar, never to themselves.
            XCTAssertEqual(ArtCatalog.avatarArtID(for: entry.id.rawValue), .avatarDefault)
        }
        // Group B is art + manifest only: not sold, not in the legacy catalog.
        for entry in groupB {
            XCTAssertNil(ShopItem.item(id: entry.id.rawValue), entry.id.rawValue)
        }
    }

    func testUnknownIDsFallBackWithoutCrash() {
        XCTAssertNil(ArtCatalog.entry(rawID: "not_an_asset"))
        XCTAssertNil(ArtID(rawValue: "avatar_unknown"))
        XCTAssertEqual(ArtCatalog.avatarArtID(for: "avatar_unknown"), .avatarDefault)
        XCTAssertEqual(ArtCatalog.avatarArtID(for: nil), .avatarDefault)
        XCTAssertEqual(ArtCatalog.avatarArtID(for: ""), .avatarDefault)
        XCTAssertEqual(ArtCatalog.avatarArtID(for: "default"), .avatarDefault)
        // A non-avatar art id is not an avatar.
        XCTAssertEqual(ArtCatalog.avatarArtID(for: "trophy_gold"), .avatarDefault)
    }
}
