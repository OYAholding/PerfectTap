import UIKit

// MARK: - Art catalog (PerfectTap 1.2.1, plan §3.2 / §4 / §6)
//
// Typed mirror of docs/art/manifest.json. The manifest is the source of truth;
// scripts/art/validate_manifest.py (CI: release-guards) fails if this file and
// the manifest disagree on ids, group, subgroup, kind or status, so a status is
// changed in BOTH places in the same commit (approval is recorded in
// docs/art/ART_PROVENANCE.md first).
//
// Display rule: an asset is shown only when its status is `approved` (or
// `active`) AND its image is in the bundle. Group B (inactive avatars) is never
// displayable. Everything else falls back to today's rendering.

/// Lifecycle: not-started → concept-only → master-received → approved → active.
enum ArtStatus: String, CaseIterable {
    case notStarted = "not-started"
    case conceptOnly = "concept-only"
    case masterReceived = "master-received"
    case approved
    case active

    /// Approved for display (`active` is approved and wired).
    var isApproved: Bool { self == .approved || self == .active }
}

enum ArtGroup: String, CaseIterable {
    /// Active in 1.2.1, release-blocking.
    case a = "A"
    /// Extended avatars: inactive, art and manifest only, never in UI.
    case b = "B"
    /// Optional / future, not blocking.
    case c = "C"
}

enum ArtKind: String, CaseIterable {
    case raster
    case vector
    case proceduralExcluded = "procedural-excluded"
}

/// Every art id in the manifest (111: A 89, B 10, C 12). Raw value == manifest id
/// == asset catalog image name (Art/<group> folders do not provide a namespace).
enum ArtID: String, CaseIterable {
    // A / A1: Avatars
    case avatarDefault = "avatar_default"
    case avatarCool = "avatar_cool"
    case avatarNinja = "avatar_ninja"
    case avatarAlien = "avatar_alien"
    case avatarRobot = "avatar_robot"
    case avatarWizard = "avatar_wizard"
    case avatarDragon = "avatar_dragon"
    case avatarUnicorn = "avatar_unicorn"
    case avatarKing = "avatar_king"
    case avatarDevil = "avatar_devil"
    // A / A2: Coins
    case coinSingle = "coin_single"
    case coinStack = "coin_stack"
    case coinPile = "coin_pile"
    // A / A3: IAP shop
    case iapCoins500 = "iap_coins_500"
    case iapCoins1200 = "iap_coins_1200"
    case iapCoins3000 = "iap_coins_3000"
    case iapCoins8000 = "iap_coins_8000"
    case iapRemoveAds = "iap_remove_ads"
    // A / A4: Trophies
    case trophyGold = "trophy_gold"
    case trophySilver = "trophy_silver"
    case trophyBronze = "trophy_bronze"
    case crownBest = "crown_best"
    // A / A5: Duel
    case resultVictory = "result_victory"
    case resultDefeat = "result_defeat"
    case resultDraw = "result_draw"
    case duelInviteSwords = "duel_invite_swords"
    // A / A6: Rewards and celebrations
    case rewardDailyGift = "reward_daily_gift"
    case seasonCrown = "season_crown"
    case celebrateLevelUp = "celebrate_level_up"
    case celebrateCollection = "celebrate_collection"
    case reviveSecondChance = "revive_second_chance"
    // A / A7: Empty states
    case emptyFriends = "empty_friends"
    case emptyLeaderboard = "empty_leaderboard"
    case emptyHistory = "empty_history"
    case emptyBlocked = "empty_blocked"
    case emptySearch = "empty_search"
    case emptyOffline = "empty_offline"
    // A / A8: Tutorial
    case tutorialTarget = "tutorial_target"
    case tutorialPerfect = "tutorial_perfect"
    case tutorialCombo = "tutorial_combo"
    case tutorialCoins = "tutorial_coins"
    case tutorialModes = "tutorial_modes"
    // A / A9: Brand
    case brandLogoMark = "brand_logo_mark"
    // A / A10: Game modes
    case modeClassic = "mode_classic"
    case modeEndless = "mode_endless"
    case modeTimed = "mode_timed"
    case modeSuddenDeath = "mode_sudden_death"
    case modeComboFrenzy = "mode_combo_frenzy"
    case modeZen = "mode_zen"
    case modeDuel = "mode_duel"
    case modePrecision = "mode_precision"
    case modeChaos = "mode_chaos"
    case modeMirror = "mode_mirror"
    case modeInvisibleZone = "mode_invisible_zone"
    case modeRush = "mode_rush"
    case modeHardcoreCombo = "mode_hardcore_combo"
    case modeTinyWindow = "mode_tiny_window"
    case modeFocus = "mode_focus"
    case modePractice = "mode_practice"
    // A / A11: Glyphs (achievements, quests, challenges, season)
    case glyphTimer = "glyph_timer"
    case glyphSkullCrossbones = "glyph_skull_crossbones"
    case glyphInfinity = "glyph_infinity"
    case glyphSwords = "glyph_swords"
    case glyphChain = "glyph_chain"
    case glyphStar = "glyph_star"
    case glyphStarGlow = "glyph_star_glow"
    case glyphMilitaryMedal = "glyph_military_medal"
    case glyphGamepad = "glyph_gamepad"
    case glyphTarget = "glyph_target"
    case glyphMedal = "glyph_medal"
    case glyphFist = "glyph_fist"
    case glyphSkull = "glyph_skull"
    case glyphBurst = "glyph_burst"
    case glyphSparkle = "glyph_sparkle"
    case glyphMoneyBag = "glyph_money_bag"
    case glyphLink = "glyph_link"
    case glyphFire = "glyph_fire"
    case glyphTrident = "glyph_trident"
    case glyphJoystick = "glyph_joystick"
    case glyphCoinRain = "glyph_coin_rain"
    case glyphEagle = "glyph_eagle"
    case glyphSpeed = "glyph_speed"
    case glyphHundred = "glyph_hundred"
    case glyphShield = "glyph_shield"
    case glyphBolt = "glyph_bolt"
    case glyphTrend = "glyph_trend"
    // A / A12: Frames and badges
    case achFrameUnlocked = "ach_frame_unlocked"
    case achFrameLocked = "ach_frame_locked"
    case badgeH2h = "badge_h2h"
    // B / B1: Inactive avatars
    case avatarKnight = "avatar_knight"
    case avatarPirate = "avatar_pirate"
    case avatarSamurai = "avatar_samurai"
    case avatarViking = "avatar_viking"
    case avatarAstronaut = "avatar_astronaut"
    case avatarRacingPilot = "avatar_racing_pilot"
    case avatarCyberpunk = "avatar_cyberpunk"
    case avatarWerewolf = "avatar_werewolf"
    case avatarPhoenix = "avatar_phoenix"
    case avatarGhost = "avatar_ghost"
    // C / C1: Studio collection cards
    case studioCollectionQuackAttack = "studio_collection_quack_attack"
    case studioCollectionPurrfectTap = "studio_collection_purrfect_tap"
    case studioCollectionBoomMode = "studio_collection_boom_mode"
    // C / C2: Studio bundle cards
    case studioBundleQuackAttack = "studio_bundle_quack_attack"
    case studioBundlePurrfectTap = "studio_bundle_purrfect_tap"
    case studioBundleBoomMode = "studio_bundle_boom_mode"
    // C / C3: Studio TAP buttons
    case cosQuackButton = "cos_quack_button"
    case cosQuackButtonPressed = "cos_quack_button_pressed"
    case cosPawButton = "cos_paw_button"
    case cosPawButtonPressed = "cos_paw_button_pressed"
    case cosBoomButton = "cos_boom_button"
    case cosBoomButtonPressed = "cos_boom_button_pressed"
}

struct ArtEntry {
    let id: ArtID
    let group: ArtGroup
    let subgroup: String
    let kind: ArtKind
    let status: ArtStatus
    let accessibilityLabel: String

    init(_ id: ArtID, _ group: ArtGroup, _ subgroup: String, _ kind: ArtKind,
         _ status: ArtStatus, _ accessibilityLabel: String) {
        self.id = id
        self.group = group
        self.subgroup = subgroup
        self.kind = kind
        self.status = status
        self.accessibilityLabel = accessibilityLabel
    }
}

enum ArtCatalog {

    /// Bundle image lookup. Injectable in tests; the default asks the asset catalog.
    typealias ImageLookup = (String) -> Bool
    /// Entry lookup. Injectable in tests (to simulate an approved status); the default is the table below.
    typealias EntryLookup = (ArtID) -> ArtEntry?

    static let bundleHasImage: ImageLookup = { UIImage(named: $0) != nil }

    static func entry(_ id: ArtID) -> ArtEntry? { byID[id] }

    static func entry(rawID: String) -> ArtEntry? {
        ArtID(rawValue: rawID).flatMap { byID[$0] }
    }

    /// Asset catalog image name for an id.
    static func imageName(_ id: ArtID) -> String { id.rawValue }

    /// True only when the asset is approved AND its image exists in the bundle.
    /// Group B is never displayable, whatever its status.
    static func isDisplayable(_ id: ArtID, imageExists: ImageLookup = bundleHasImage,
                              entryFor: EntryLookup = { ArtCatalog.entry($0) }) -> Bool {
        guard let entry = entryFor(id), entry.id == id, entry.group != .b, entry.status.isApproved else { return false }
        return imageExists(imageName(id))
    }

    /// Image name to render, or nil when the caller must keep its current fallback.
    static func displayableImageName(_ id: ArtID, imageExists: ImageLookup = bundleHasImage,
                                     entryFor: EntryLookup = { ArtCatalog.entry($0) }) -> String? {
        isDisplayable(id, imageExists: imageExists, entryFor: entryFor) ? imageName(id) : nil
    }

    // MARK: Avatars

    /// Art id for a stored avatar id (ShopItem / PlayerProfile ids are unchanged).
    /// Active avatars (A1) map to themselves; empty, legacy "default", unknown and
    /// inactive (group B) ids map to `avatar_default`.
    static func avatarArtID(for avatarID: String?) -> ArtID {
        let canonical = PlayerProfile.canonicalAvatarID(avatarID ?? "")
        guard let entry = entry(rawID: canonical), entry.group == .a, entry.subgroup == "A1" else {
            return .avatarDefault
        }
        return entry.id
    }

    // MARK: Table (mirrors docs/art/manifest.json; validated in CI)

    static let entries: [ArtEntry] = [
        // A1
        ArtEntry(.avatarDefault, .a, "A1", .raster, .masterReceived, "PerfectTap Rookie avatar"),
        ArtEntry(.avatarCool, .a, "A1", .raster, .masterReceived, "Cool avatar with sunglasses"),
        ArtEntry(.avatarNinja, .a, "A1", .raster, .masterReceived, "Ninja avatar"),
        ArtEntry(.avatarAlien, .a, "A1", .raster, .masterReceived, "Alien avatar"),
        ArtEntry(.avatarRobot, .a, "A1", .raster, .masterReceived, "Robot avatar"),
        ArtEntry(.avatarWizard, .a, "A1", .raster, .masterReceived, "Wizard avatar"),
        ArtEntry(.avatarDragon, .a, "A1", .raster, .masterReceived, "Dragon avatar"),
        ArtEntry(.avatarUnicorn, .a, "A1", .raster, .masterReceived, "Unicorn avatar"),
        ArtEntry(.avatarKing, .a, "A1", .raster, .masterReceived, "King avatar"),
        ArtEntry(.avatarDevil, .a, "A1", .raster, .masterReceived, "Devil avatar"),
        // A2
        ArtEntry(.coinSingle, .a, "A2", .raster, .masterReceived, "Coin"),
        ArtEntry(.coinStack, .a, "A2", .raster, .masterReceived, "Stack of coins"),
        ArtEntry(.coinPile, .a, "A2", .raster, .masterReceived, "Pile of coins"),
        // A3
        ArtEntry(.iapCoins500, .a, "A3", .raster, .masterReceived, "500 coins pack"),
        ArtEntry(.iapCoins1200, .a, "A3", .raster, .masterReceived, "1,200 coins pack"),
        ArtEntry(.iapCoins3000, .a, "A3", .raster, .masterReceived, "3,000 coins pack"),
        ArtEntry(.iapCoins8000, .a, "A3", .raster, .masterReceived, "8,000 coins pack"),
        ArtEntry(.iapRemoveAds, .a, "A3", .raster, .masterReceived, "Remove ads"),
        // A4
        ArtEntry(.trophyGold, .a, "A4", .raster, .masterReceived, "Gold trophy"),
        ArtEntry(.trophySilver, .a, "A4", .raster, .masterReceived, "Silver trophy"),
        ArtEntry(.trophyBronze, .a, "A4", .raster, .masterReceived, "Bronze trophy"),
        ArtEntry(.crownBest, .a, "A4", .raster, .masterReceived, "Best score crown"),
        // A5
        ArtEntry(.resultVictory, .a, "A5", .raster, .masterReceived, "Victory"),
        ArtEntry(.resultDefeat, .a, "A5", .raster, .masterReceived, "Defeat"),
        ArtEntry(.resultDraw, .a, "A5", .raster, .masterReceived, "Draw"),
        ArtEntry(.duelInviteSwords, .a, "A5", .raster, .masterReceived, "Duel invite"),
        // A6
        ArtEntry(.rewardDailyGift, .a, "A6", .raster, .masterReceived, "Daily gift"),
        ArtEntry(.seasonCrown, .a, "A6", .raster, .masterReceived, "Season crown"),
        ArtEntry(.celebrateLevelUp, .a, "A6", .raster, .masterReceived, "Level up"),
        ArtEntry(.celebrateCollection, .a, "A6", .raster, .masterReceived, "Collection complete"),
        ArtEntry(.reviveSecondChance, .a, "A6", .raster, .masterReceived, "Second chance"),
        // A7
        ArtEntry(.emptyFriends, .a, "A7", .raster, .masterReceived, "No friends yet"),
        ArtEntry(.emptyLeaderboard, .a, "A7", .raster, .masterReceived, "Leaderboard is empty"),
        ArtEntry(.emptyHistory, .a, "A7", .raster, .masterReceived, "No history yet"),
        ArtEntry(.emptyBlocked, .a, "A7", .raster, .masterReceived, "No blocked players"),
        ArtEntry(.emptySearch, .a, "A7", .raster, .masterReceived, "No search results"),
        ArtEntry(.emptyOffline, .a, "A7", .raster, .masterReceived, "You are offline"),
        // A8
        ArtEntry(.tutorialTarget, .a, "A8", .raster, .masterReceived, "Tap the target"),
        ArtEntry(.tutorialPerfect, .a, "A8", .raster, .masterReceived, "Accuracy zones"),
        ArtEntry(.tutorialCombo, .a, "A8", .raster, .masterReceived, "Build combos"),
        ArtEntry(.tutorialCoins, .a, "A8", .raster, .masterReceived, "Earn coins"),
        ArtEntry(.tutorialModes, .a, "A8", .raster, .masterReceived, "Game modes"),
        // A9
        ArtEntry(.brandLogoMark, .a, "A9", .raster, .masterReceived, "PerfectTap"),
        // A10
        ArtEntry(.modeClassic, .a, "A10", .vector, .masterReceived, "Classic mode"),
        ArtEntry(.modeEndless, .a, "A10", .vector, .masterReceived, "Endless mode"),
        ArtEntry(.modeTimed, .a, "A10", .vector, .masterReceived, "Timed mode"),
        ArtEntry(.modeSuddenDeath, .a, "A10", .vector, .masterReceived, "Sudden Death mode"),
        ArtEntry(.modeComboFrenzy, .a, "A10", .vector, .masterReceived, "Combo Frenzy mode"),
        ArtEntry(.modeZen, .a, "A10", .vector, .masterReceived, "Zen mode"),
        ArtEntry(.modeDuel, .a, "A10", .vector, .masterReceived, "Duel mode"),
        ArtEntry(.modePrecision, .a, "A10", .vector, .masterReceived, "Precision mode"),
        ArtEntry(.modeChaos, .a, "A10", .vector, .masterReceived, "Chaos mode"),
        ArtEntry(.modeMirror, .a, "A10", .vector, .masterReceived, "Mirror mode"),
        ArtEntry(.modeInvisibleZone, .a, "A10", .vector, .masterReceived, "Invisible Zone mode"),
        ArtEntry(.modeRush, .a, "A10", .vector, .masterReceived, "Rush mode"),
        ArtEntry(.modeHardcoreCombo, .a, "A10", .vector, .masterReceived, "Hardcore Combo mode"),
        ArtEntry(.modeTinyWindow, .a, "A10", .vector, .masterReceived, "Tiny Window mode"),
        ArtEntry(.modeFocus, .a, "A10", .vector, .masterReceived, "Focus mode"),
        ArtEntry(.modePractice, .a, "A10", .vector, .masterReceived, "Practice mode"),
        // A11
        ArtEntry(.glyphTimer, .a, "A11", .vector, .masterReceived, "Timer"),
        ArtEntry(.glyphSkullCrossbones, .a, "A11", .vector, .masterReceived, "Skull and crossbones"),
        ArtEntry(.glyphInfinity, .a, "A11", .vector, .masterReceived, "Infinity"),
        ArtEntry(.glyphSwords, .a, "A11", .vector, .masterReceived, "Crossed swords"),
        ArtEntry(.glyphChain, .a, "A11", .vector, .masterReceived, "Chain"),
        ArtEntry(.glyphStar, .a, "A11", .vector, .masterReceived, "Star"),
        ArtEntry(.glyphStarGlow, .a, "A11", .vector, .masterReceived, "Glowing star"),
        ArtEntry(.glyphMilitaryMedal, .a, "A11", .vector, .masterReceived, "Military medal"),
        ArtEntry(.glyphGamepad, .a, "A11", .vector, .masterReceived, "Gamepad"),
        ArtEntry(.glyphTarget, .a, "A11", .vector, .masterReceived, "Target"),
        ArtEntry(.glyphMedal, .a, "A11", .vector, .masterReceived, "Medal"),
        ArtEntry(.glyphFist, .a, "A11", .vector, .masterReceived, "Fist"),
        ArtEntry(.glyphSkull, .a, "A11", .vector, .masterReceived, "Skull"),
        ArtEntry(.glyphBurst, .a, "A11", .vector, .masterReceived, "Burst"),
        ArtEntry(.glyphSparkle, .a, "A11", .vector, .masterReceived, "Sparkle"),
        ArtEntry(.glyphMoneyBag, .a, "A11", .vector, .masterReceived, "Money bag"),
        ArtEntry(.glyphLink, .a, "A11", .vector, .masterReceived, "Link"),
        ArtEntry(.glyphFire, .a, "A11", .vector, .masterReceived, "Fire"),
        ArtEntry(.glyphTrident, .a, "A11", .vector, .masterReceived, "Trident"),
        ArtEntry(.glyphJoystick, .a, "A11", .vector, .masterReceived, "Joystick"),
        ArtEntry(.glyphCoinRain, .a, "A11", .vector, .masterReceived, "Coin rain"),
        ArtEntry(.glyphEagle, .a, "A11", .vector, .masterReceived, "Eagle"),
        ArtEntry(.glyphSpeed, .a, "A11", .vector, .masterReceived, "Speed"),
        ArtEntry(.glyphHundred, .a, "A11", .vector, .masterReceived, "Hundred"),
        ArtEntry(.glyphShield, .a, "A11", .vector, .masterReceived, "Shield"),
        ArtEntry(.glyphBolt, .a, "A11", .vector, .masterReceived, "Lightning bolt"),
        ArtEntry(.glyphTrend, .a, "A11", .vector, .masterReceived, "Trend"),
        // A12
        ArtEntry(.achFrameUnlocked, .a, "A12", .vector, .masterReceived, "Achievement unlocked"),
        ArtEntry(.achFrameLocked, .a, "A12", .vector, .masterReceived, "Achievement locked"),
        ArtEntry(.badgeH2h, .a, "A12", .vector, .masterReceived, "Head to head badge"),
        // B1
        ArtEntry(.avatarKnight, .b, "B1", .raster, .notStarted, "Knight avatar"),
        ArtEntry(.avatarPirate, .b, "B1", .raster, .notStarted, "Pirate avatar"),
        ArtEntry(.avatarSamurai, .b, "B1", .raster, .notStarted, "Samurai avatar"),
        ArtEntry(.avatarViking, .b, "B1", .raster, .notStarted, "Viking avatar"),
        ArtEntry(.avatarAstronaut, .b, "B1", .raster, .notStarted, "Astronaut avatar"),
        ArtEntry(.avatarRacingPilot, .b, "B1", .raster, .notStarted, "Racing pilot avatar"),
        ArtEntry(.avatarCyberpunk, .b, "B1", .raster, .notStarted, "Cyberpunk avatar"),
        ArtEntry(.avatarWerewolf, .b, "B1", .raster, .notStarted, "Werewolf avatar"),
        ArtEntry(.avatarPhoenix, .b, "B1", .raster, .notStarted, "Phoenix avatar"),
        ArtEntry(.avatarGhost, .b, "B1", .raster, .notStarted, "Ghost avatar"),
        // C1
        ArtEntry(.studioCollectionQuackAttack, .c, "C1", .raster, .notStarted, "Quack Attack collection"),
        ArtEntry(.studioCollectionPurrfectTap, .c, "C1", .raster, .notStarted, "Purrfect Tap collection"),
        ArtEntry(.studioCollectionBoomMode, .c, "C1", .raster, .notStarted, "Boom Mode collection"),
        // C2
        ArtEntry(.studioBundleQuackAttack, .c, "C2", .raster, .notStarted, "Quack Attack bundle"),
        ArtEntry(.studioBundlePurrfectTap, .c, "C2", .raster, .notStarted, "Purrfect Tap bundle"),
        ArtEntry(.studioBundleBoomMode, .c, "C2", .raster, .notStarted, "Boom Mode bundle"),
        // C3
        ArtEntry(.cosQuackButton, .c, "C3", .raster, .notStarted, "Quack TAP button"),
        ArtEntry(.cosQuackButtonPressed, .c, "C3", .raster, .notStarted, "Quack TAP button pressed"),
        ArtEntry(.cosPawButton, .c, "C3", .raster, .notStarted, "Paw TAP button"),
        ArtEntry(.cosPawButtonPressed, .c, "C3", .raster, .notStarted, "Paw TAP button pressed"),
        ArtEntry(.cosBoomButton, .c, "C3", .raster, .notStarted, "Boom TAP button"),
        ArtEntry(.cosBoomButtonPressed, .c, "C3", .raster, .notStarted, "Boom TAP button pressed"),
    ]

    private static let byID: [ArtID: ArtEntry] = {
        var map: [ArtID: ArtEntry] = [:]
        for entry in entries where map[entry.id] == nil { map[entry.id] = entry }
        return map
    }()
}
