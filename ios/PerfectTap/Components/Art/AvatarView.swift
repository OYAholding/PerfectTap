import SwiftUI

// MARK: - AvatarView (PerfectTap 1.2.1, plan §4)
//
// One avatar renderer for every screen. B3 call sites use
// `AvatarView.orLegacy` (Components/Art/ArtImage.swift), which keeps today's
// emoji rendering until avatar art is approved (O3). Avatar ids, ownership and equip state are unchanged: this view only
// decides what to draw for an id.
//
// Resolution order:
//   1. The avatar's own art, if displayable (approved + in bundle).
//   2. Unknown, inactive (group B) or missing art → `avatar_default` art, if displayable.
//   3. Nothing displayable → today's emoji via `ShopItem.avatarEmoji(for:)`.
// The ring/frame and state decorations are drawn in code (masters are character +
// square background only, §3.2).

enum AvatarSize: CGFloat, CaseIterable {
    case xs = 24
    case s = 32
    case m = 44
    case l = 64
    case xl = 120

    var points: CGFloat { rawValue }
}

enum AvatarState: CaseIterable {
    case selected
    case unselected
    case locked
    case equipped
}

struct AvatarView: View {

    /// What the view draws for an id. Pure, so it is unit-testable without rendering.
    enum Content: Equatable {
        case art(imageName: String, label: String)
        case emoji(String, label: String)

        var label: String {
            switch self {
            case .art(_, let label), .emoji(_, let label): return label
            }
        }
    }

    static func resolve(id: String?,
                        imageExists: ArtCatalog.ImageLookup = ArtCatalog.bundleHasImage,
                        entryFor: ArtCatalog.EntryLookup = { ArtCatalog.entry($0) }) -> Content {
        let target = ArtCatalog.avatarArtID(for: id)
        for candidate in [target, ArtID.avatarDefault] {
            if let name = ArtCatalog.displayableImageName(candidate, imageExists: imageExists, entryFor: entryFor) {
                return .art(imageName: name, label: label(for: candidate))
            }
        }
        return .emoji(ShopItem.avatarEmoji(for: id), label: label(for: target))
    }

    static func accessibilityLabel(for content: Content, state: AvatarState) -> String {
        switch state {
        case .selected:   return "\(content.label), selected"
        case .unselected: return content.label
        case .locked:     return "\(content.label), locked"
        case .equipped:   return "\(content.label), equipped"
        }
    }

    private static func label(for id: ArtID) -> String {
        ArtCatalog.entry(id)?.accessibilityLabel ?? "Avatar"
    }

    // MARK: View

    let id: String?
    var size: AvatarSize = .m
    var state: AvatarState = .unselected

    init(id: String?, size: AvatarSize = .m, state: AvatarState = .unselected) {
        self.id = id
        self.size = size
        self.state = state
    }

    private static let gold = Color(red: 0.98, green: 0.73, blue: 0.26) // #FABA42
    static let lockedDimming = 0.24

    var body: some View {
        let content = Self.resolve(id: id)
        let side = size.points
        ZStack {
            Circle().fill(Color.white.opacity(0.08))
            switch content {
            case .art(let imageName, _):
                Image(imageName)
                    .resizable()
                    .scaledToFill()
                    .frame(width: side, height: side)
                    .clipShape(Circle())
            case .emoji(let emoji, _):
                Text(emoji)
                    .font(.system(size: side * 0.6))
                    .minimumScaleFactor(0.5)
            }
            // Locked (REVISE 2026-12-18): full colour and detail, gently dimmed.
            if state == .locked { Circle().fill(Color.black.opacity(Self.lockedDimming)) }
            Circle().strokeBorder(ringColor, lineWidth: ringWidth)
        }
        .frame(width: side, height: side)
        .overlay(alignment: .bottomTrailing) { badge }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.accessibilityLabel(for: content, state: state))
        .accessibilityAddTraits(state == .selected || state == .equipped ? .isSelected : [])
    }

    private var ringColor: Color {
        switch state {
        case .selected, .equipped: return Self.gold
        case .unselected: return Color.white.opacity(0.15)
        case .locked: return Self.gold.opacity(0.45)
        }
    }

    private var ringWidth: CGFloat { max(1, size.points / (state == .selected || state == .equipped ? 16 : 32)) }

    /// Badges are skipped at 24pt, where they would cover the face.
    @ViewBuilder private var badge: some View {
        let badgeSide = max(12, size.points * 0.3)
        if size != .xs {
            switch state {
            case .locked:
                // Gold-rimmed lock just outside the circle, so it clears the face.
                Image(systemName: "lock.fill")
                    .font(.system(size: badgeSide * 0.5, weight: .bold))
                    .foregroundStyle(PTTokens.ColorToken.goldOrangeGradient)
                    .frame(width: badgeSide, height: badgeSide)
                    .background(Circle().fill(Color(red: 0.08, green: 0.07, blue: 0.11)))
                    .overlay(Circle().strokeBorder(PTTokens.ColorToken.goldOrangeGradient, lineWidth: max(1, badgeSide * 0.09)))
                    .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
                    .offset(x: badgeSide * 0.2, y: badgeSide * 0.2)
            case .equipped:
                Image(systemName: "checkmark")
                    .font(.system(size: badgeSide * 0.55, weight: .bold))
                    .foregroundColor(.black)
                    .frame(width: badgeSide, height: badgeSide)
                    .background(Circle().fill(Self.gold))
            case .selected, .unselected:
                EmptyView()
            }
        }
    }
}
