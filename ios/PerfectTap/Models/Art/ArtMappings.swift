import Foundation

// MARK: - Art id mapping (PerfectTap 1.2.1 B3, plan §2 / §6)
//
// Presentation-only mapping from existing model values to manifest art ids.
// Model ids, ownership, economy and persistence are untouched: the emoji /
// `icon` fields stay as data and remain the rendering fallback until the art is
// approved (O3). Only group A ids appear here; group B and C are never mapped.

extension ArtCatalog {

    /// Glyph table for the decorative emoji used by achievements, quests,
    /// challenges and season rewards (§6 A11). 🪙, 🏆 and 👑 map to the coin /
    /// trophy / crown art (§6: no separate glyph). Variation selectors are ignored.
    static func glyphArtID(forEmoji emoji: String) -> ArtID? {
        glyphTable[normalizedEmoji(emoji)]
    }

    static func normalizedEmoji(_ emoji: String) -> String {
        String(String.UnicodeScalarView(emoji.unicodeScalars.filter { $0.value != 0xFE0F }))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let glyphTable: [String: ArtID] = {
        let pairs: [(String, ArtID)] = [
            ("⏱", .glyphTimer), ("☠", .glyphSkullCrossbones), ("♾", .glyphInfinity),
            ("⚔", .glyphSwords), ("⛓", .glyphChain), ("⭐", .glyphStar), ("★", .glyphStar),
            ("🌟", .glyphStarGlow), ("🎖", .glyphMilitaryMedal), ("🎮", .glyphGamepad),
            ("🎯", .glyphTarget), ("🏅", .glyphMedal), ("👊", .glyphFist), ("💀", .glyphSkull),
            ("💥", .glyphBurst), ("💫", .glyphSparkle), ("💰", .glyphMoneyBag), ("🔗", .glyphLink),
            ("🔥", .glyphFire), ("🔱", .glyphTrident), ("🕹", .glyphJoystick), ("🤑", .glyphCoinRain),
            ("🦅", .glyphEagle), ("💨", .glyphSpeed), ("💯", .glyphHundred), ("🛡", .glyphShield),
            ("⚡", .glyphBolt), ("📈", .glyphTrend),
            ("🪙", .coinSingle), ("🏆", .trophyGold), ("👑", .crownBest),
        ]
        return Dictionary(pairs.map { (normalizedEmoji($0.0), $0.1) }, uniquingKeysWith: { first, _ in first })
    }()

    /// Rank 1–3 trophies (leaderboard).
    static func trophyArtID(forRank rank: Int) -> ArtID? {
        switch rank {
        case 1: return .trophyGold
        case 2: return .trophySilver
        case 3: return .trophyBronze
        default: return nil
        }
    }

    /// Tutorial pages in order (TutorialView pages 0–4).
    static let tutorialArtIDs: [ArtID] = [
        .tutorialTarget, .tutorialPerfect, .tutorialCombo, .tutorialCoins, .tutorialModes,
    ]

    static func tutorialArtID(page: Int) -> ArtID? {
        tutorialArtIDs.indices.contains(page) ? tutorialArtIDs[page] : nil
    }
}

extension GameMode {
    /// §6 A10. One art id per mode; the `emoji` property stays as the fallback.
    var artID: ArtID {
        switch self {
        case .classic:       return .modeClassic
        case .endless:       return .modeEndless
        case .timed:         return .modeTimed
        case .suddenDeath:   return .modeSuddenDeath
        case .comboFrenzy:   return .modeComboFrenzy
        case .zen:           return .modeZen
        case .duel:          return .modeDuel
        case .precision:     return .modePrecision
        case .chaos:         return .modeChaos
        case .mirror:        return .modeMirror
        case .invisibleZone: return .modeInvisibleZone
        case .rush:          return .modeRush
        case .hardcoreCombo: return .modeHardcoreCombo
        case .tinyWindow:    return .modeTinyWindow
        case .focus:         return .modeFocus
        case .practice:      return .modePractice
        }
    }
}

extension CoinPackID {
    /// §6 A3 shop pack art (product ids unchanged).
    var artID: ArtID {
        switch self {
        case .small:  return .iapCoins500
        case .medium: return .iapCoins1200
        case .large:  return .iapCoins3000
        case .mega:   return .iapCoins8000
        }
    }
}

extension Achievement {
    var artID: ArtID? { ArtCatalog.glyphArtID(forEmoji: icon) }
}

extension Challenge {
    var artID: ArtID? { ArtCatalog.glyphArtID(forEmoji: icon) }
}

extension DailyQuest {
    var artID: ArtID? { ArtCatalog.glyphArtID(forEmoji: icon) }
}

extension SeasonReward {
    /// Coins → coin art; badges → glyph table. Themes are procedural swatches (P,
    /// no art) and avatars render through `AvatarView` (`avatarID`), so both are nil.
    var artID: ArtID? {
        switch type {
        case .coins: return .coinSingle
        case .badge: return ArtCatalog.glyphArtID(forEmoji: icon)
        case .avatar, .theme: return nil
        }
    }

    /// Theme rewards draw the shop's procedural swatch (same item, no art, no emoji).
    var themeItem: ShopItem? {
        guard case .theme(let name) = type else { return nil }
        return ShopItem.item(id: ShopItem.themeID(forName: name))
    }

    /// Avatar id for avatar rewards (rendered through `AvatarView`).
    var avatarID: String? {
        if case .avatar(let id) = type { return id }
        return nil
    }
}
