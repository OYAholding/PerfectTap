import SwiftUI
import UIKit

// MARK: - ArtImage / ArtText (PerfectTap 1.2.1 B3, plan §3.2 / §6)
//
// The only way UI code shows manifest art. Rendering rule (same as AvatarView):
//   * group A id, status `approved`/`active`, image in the bundle → the art;
//   * anything else (unapproved, missing image, nil / unknown id, group B or C)
//     → the call site's current emoji / SF rendering, unchanged.
// So until the owner approves masters (O3) every screen looks exactly as today.
// No `#if DEBUG` override exists: Debug and Release resolve identically (C-16).
// scripts/art/validate_manifest.py rejects UI code that bypasses this gate
// (`Image("<art id>")`, `UIImage(named: "<art id>")`, `ArtCatalog.imageName`).

enum ArtResolver {

    /// Image name to draw for `id`, or nil when the caller must keep its fallback.
    static func imageName(_ id: ArtID?,
                          imageExists: ArtCatalog.ImageLookup = ArtCatalog.bundleHasImage,
                          entryFor: ArtCatalog.EntryLookup = { ArtCatalog.entry($0) }) -> String? {
        guard let id, let entry = entryFor(id), entry.group == .a else { return nil }
        return ArtCatalog.displayableImageName(id, imageExists: imageExists, entryFor: entryFor)
    }

    /// Same rule for a raw asset name (e.g. `CelebrationModel.artImageName`).
    static func imageName(rawID: String?,
                          imageExists: ArtCatalog.ImageLookup = ArtCatalog.bundleHasImage) -> String? {
        imageName(rawID.flatMap { ArtID(rawValue: $0) }, imageExists: imageExists)
    }

    static func accessibilityLabel(_ id: ArtID) -> String {
        ArtCatalog.entry(id)?.accessibilityLabel ?? ""
    }
}

/// Block-level art: `ArtImage(.trophyGold, size: 22) { Text("🥇")... }`.
struct ArtImage<Fallback: View>: View {
    let id: ArtID?
    let size: CGFloat
    let decorative: Bool
    let fallback: Fallback

    init(_ id: ArtID?, size: CGFloat, decorative: Bool = false, @ViewBuilder fallback: () -> Fallback) {
        self.id = id
        self.size = size
        self.decorative = decorative
        self.fallback = fallback()
    }

    var body: some View {
        if let id, let name = ArtResolver.imageName(id) {
            Image(name)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
                .accessibilityLabel(ArtResolver.accessibilityLabel(id))
                .accessibilityHidden(decorative)
        } else {
            fallback
        }
    }
}

/// Inline art as `Text`, so it keeps composing with Text interpolation and the
/// call site's Text-only modifiers: `Text("\(ArtText.glyph(.resultVictory, fallback: "🏆")) YOU WIN!")`.
enum ArtText {

    static func glyph(_ id: ArtID?, fallback: String, size: CGFloat = 18, circular: Bool = false,
                      imageExists: ArtCatalog.ImageLookup = ArtCatalog.bundleHasImage) -> Text {
        guard let id, let name = ArtResolver.imageName(id, imageExists: imageExists),
              let image = scaledImage(named: name, side: size, circular: circular) else {
            return Text(fallback)
        }
        // Images sit on the text baseline; lower them so they centre on the capitals.
        return Text(Image(uiImage: image)).baselineOffset(-size * 0.2)
            .accessibilityLabel(ArtResolver.accessibilityLabel(id))
    }

    /// A label whose 🪙 (data, e.g. `Challenge.rewardLabel`) becomes coin art when
    /// approved. Without approved art the label renders byte-identical.
    static func withCoinGlyph(_ label: String, size: CGFloat = 14,
                              imageExists: ArtCatalog.ImageLookup = ArtCatalog.bundleHasImage) -> Text {
        let coin = "🪙"
        guard label.contains(coin), ArtResolver.imageName(.coinSingle, imageExists: imageExists) != nil else {
            return Text(label)
        }
        let parts = label.components(separatedBy: coin)
        var text = Text(parts[0])
        for part in parts.dropFirst() {
            text = Text("\(text)\(glyph(.coinSingle, fallback: coin, size: size, imageExists: imageExists))\(Text(part))")
        }
        return text
    }

    private static let cache = NSCache<NSString, UIImage>()

    private static func scaledImage(named name: String, side: CGFloat, circular: Bool) -> UIImage? {
        let key = "\(name)@\(side)\(circular ? "c" : "")" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let source = UIImage(named: name) else { return nil }
        let target = CGSize(width: side, height: side)
        let image = UIGraphicsImageRenderer(size: target).image { _ in
            let rect = CGRect(origin: .zero, size: target)
            if circular { UIBezierPath(ovalIn: rect).addClip() }
            source.draw(in: rect)
        }
        cache.setObject(image, forKey: key)
        return image
    }
}

extension AvatarView {

    /// B3 call-site wrapper. Approved avatar art (or `avatar_default` art for an
    /// unknown / inactive / missing id) → `AvatarView`; nothing displayable → the
    /// site's current rendering, unchanged until O3.
    @ViewBuilder
    static func orLegacy<Legacy: View>(id: String?, size: AvatarSize, state: AvatarState = .unselected,
                                       @ViewBuilder legacy: () -> Legacy) -> some View {
        if case .art = resolve(id: id) {
            AvatarView(id: id, size: size, state: state)
        } else {
            legacy()
        }
    }

    /// Inline variant for avatars embedded in a line of text (Home header).
    static func inlineText(id: String?, size: CGFloat = 18,
                           imageExists: ArtCatalog.ImageLookup = ArtCatalog.bundleHasImage) -> Text {
        switch resolve(id: id, imageExists: imageExists) {
        case .art(let name, _):
            return ArtText.glyph(ArtID(rawValue: name), fallback: ShopItem.avatarEmoji(for: id), size: size, circular: true,
                                 imageExists: imageExists)
        case .emoji(let emoji, _):
            return Text(emoji)
        }
    }
}
