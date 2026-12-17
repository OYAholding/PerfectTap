import SwiftUI

// MARK: - ShopItemIcon (PerfectTap 1.2.1 G, plan §6)
//
// One renderer for a NON-avatar cosmetic's icon (Shop grid, Tutorial starter
// picker, Friend profile). Avatars keep `AvatarView.orLegacy` at their call
// sites (they need the equip/lock state).
//
//   themes   → procedural swatch (P, no art) from the theme's own colours
//   Tap FX   → procedural swatch (P, no art) from the FX's PERFECT palette
//   others   → `ArtImage` of the §6 glyph for the item's emoji (badges: 🏅 ⭐ 👑
//              🔥 ⚡ 💀 🔗 …); the emoji stays the fallback until that art is
//              approved (O3), and items with no glyph keep the emoji.
//
// Ids, prices, ownership and the card's hit area are untouched: this only
// decides what to draw inside the existing frame. Decorative (the card has its
// own accessibility label).

struct ShopItemIcon: View {
    let item: ShopItem
    /// Side of the icon box (points). The emoji fallback uses it as font size.
    let size: CGFloat

    var body: some View {
        switch Self.rendering(for: item) {
        case .swatch(let colors, let background):
            ShopSwatch(colors: colors, background: background, side: size * 1.1)
                .accessibilityHidden(true)
        case .glyph(let artID):
            ArtImage(artID, size: size, decorative: true) { Text(item.icon).font(.system(size: size)) }
                .accessibilityHidden(true)
        }
    }

    // MARK: Pure (unit-tested)

    enum Rendering: Equatable {
        case swatch(colors: [Color], background: Color?)
        case glyph(ArtID?)
    }

    static func rendering(for item: ShopItem) -> Rendering {
        switch item.category {
        case .themes:
            let theme = AppTheme.named(ShopItem.themeName(forID: item.id))
            return .swatch(colors: [theme.barGradient.0, theme.barGradient.1, theme.accentColor],
                           background: theme.backgroundColor)
        case .tapFX:
            return .swatch(colors: Array(ParticleEffectView.previewColors(for: item.id).prefix(3)), background: nil)
        case .badges, .trails, .avatars, .cosmetics:
            return .glyph(ArtCatalog.glyphArtID(forEmoji: item.icon))
        }
    }
}

/// Procedural colour swatch: a disc split into the given colours, drawn in code.
private struct ShopSwatch: View {
    let colors: [Color]
    let background: Color?
    let side: CGFloat

    var body: some View {
        ZStack {
            Circle().fill(background ?? Color.white.opacity(0.06))
            Circle()
                .fill(AngularGradient(gradient: Gradient(colors: colors + colors.prefix(1)), center: .center))
                .padding(side * 0.14)
            Circle().strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
        }
        .frame(width: side, height: side)
    }
}
