# PerfectTap art asset manifest

<!-- GENERATED from docs/art/manifest.json by scripts/art/validate_manifest.py --write-md. Do not edit by hand; CI fails if this file is stale. -->

Release 1.2.1. Source of truth: `docs/art/manifest.json`. Pipeline: `scripts/art/export.sh`. Approvals: `docs/art/ART_PROVENANCE.md`.

Release gate: an asset is release-required when the app's `MARKETING_VERSION` (`ios/PerfectTap/project.yml`) is at or above its group's `required_from_version` (`never` = not release-required). Policy: `docs/art/CI_GATE.md`.

## Summary

| Group | Meaning | Release-required from | Assets | Raster | Vector | Approved or active |
|---|---|---|---:|---:|---:|---:|
| A | Active in 1.2.1, release-blocking | 1.2.1 | 89 | 43 | 46 | 0 |
| B | Extended avatars, inactive, not blocking; never displayed in UI | never | 10 | 10 | 0 | 0 |
| C | Optional / future, not blocking | never | 12 | 12 | 0 | 0 |
| **Total** | | | **111** | | | **0** |

## A1 Avatars (10)

| id | kind | status | display pt | export | replaces | accessibility label |
|---|---|---|---:|---|---|---|
| `avatar_default` | raster | master-received | 120 | @2x 256, @3x 384 | 😊 👤 (4 files) | PerfectTap Rookie avatar |
| `avatar_cool` | raster | master-received | 120 | @2x 256, @3x 384 | 😎 (1 file) | Cool avatar with sunglasses |
| `avatar_ninja` | raster | master-received | 120 | @2x 256, @3x 384 | 🥷 (1 file) | Ninja avatar |
| `avatar_alien` | raster | master-received | 120 | @2x 256, @3x 384 | 👽 (1 file) | Alien avatar |
| `avatar_robot` | raster | master-received | 120 | @2x 256, @3x 384 | 🤖 (1 file) | Robot avatar |
| `avatar_wizard` | raster | master-received | 120 | @2x 256, @3x 384 | 🧙 (1 file) | Wizard avatar |
| `avatar_dragon` | raster | master-received | 120 | @2x 256, @3x 384 | 🐉 (1 file) | Dragon avatar |
| `avatar_unicorn` | raster | master-received | 120 | @2x 256, @3x 384 | 🦄 (1 file) | Unicorn avatar |
| `avatar_king` | raster | master-received | 120 | @2x 256, @3x 384 | 🤴 (1 file) | King avatar |
| `avatar_devil` | raster | master-received | 120 | @2x 256, @3x 384 | 😈 (1 file) | Devil avatar |

## A2 Coins (3)

| id | kind | status | display pt | export | replaces | accessibility label |
|---|---|---|---:|---|---|---|
| `coin_single` | raster | master-received | 24 | @2x 48, @3x 72 | 🪙 (11 files) | Coin |
| `coin_stack` | raster | master-received | 64 | @2x 128, @3x 192 | (1 file) | Stack of coins |
| `coin_pile` | raster | master-received | 96 | @2x 192, @3x 288 | (1 file) | Pile of coins |

## A3 IAP shop (5)

| id | kind | status | display pt | export | replaces | accessibility label |
|---|---|---|---:|---|---|---|
| `iap_coins_500` | raster | master-received | 96 | @2x 192, @3x 288 | (1 file) | 500 coins pack |
| `iap_coins_1200` | raster | master-received | 96 | @2x 192, @3x 288 | (1 file) | 1,200 coins pack |
| `iap_coins_3000` | raster | master-received | 96 | @2x 192, @3x 288 | (1 file) | 3,000 coins pack |
| `iap_coins_8000` | raster | master-received | 96 | @2x 192, @3x 288 | (1 file) | 8,000 coins pack |
| `iap_remove_ads` | raster | master-received | 96 | @2x 192, @3x 288 | (1 file) | Remove ads |

## A4 Trophies (4)

| id | kind | status | display pt | export | replaces | accessibility label |
|---|---|---|---:|---|---|---|
| `trophy_gold` | raster | master-received | 64 | @2x 128, @3x 192 | 🥇 🏆 (3 files) | Gold trophy |
| `trophy_silver` | raster | master-received | 64 | @2x 128, @3x 192 | 🥈 (1 file) | Silver trophy |
| `trophy_bronze` | raster | master-received | 64 | @2x 128, @3x 192 | 🥉 (1 file) | Bronze trophy |
| `crown_best` | raster | master-received | 32 | @2x 64, @3x 96 | 👑 (3 files) | Best score crown |

## A5 Duel (4)

| id | kind | status | display pt | export | replaces | accessibility label |
|---|---|---|---:|---|---|---|
| `result_victory` | raster | master-received | 160 | @2x 320, @3x 480 | 🏆 (2 files) | Victory |
| `result_defeat` | raster | master-received | 160 | @2x 320, @3x 480 | 😔 (1 file) | Defeat |
| `result_draw` | raster | master-received | 160 | @2x 320, @3x 480 | 🤝 (1 file) | Draw |
| `duel_invite_swords` | raster | master-received | 64 | @2x 128, @3x 192 | (2 files) | Duel invite |

## A6 Rewards and celebrations (5)

| id | kind | status | display pt | export | replaces | accessibility label |
|---|---|---|---:|---|---|---|
| `reward_daily_gift` | raster | master-received | 120 | @2x 240, @3x 360 | (1 file) | Daily gift |
| `season_crown` | raster | master-received | 120 | @2x 240, @3x 360 | (1 file) | Season crown |
| `celebrate_level_up` | raster | master-received | 160 | @2x 320, @3x 480 | 🎉 (3 files) | Level up |
| `celebrate_collection` | raster | master-received | 160 | @2x 320, @3x 480 | - | Collection complete |
| `revive_second_chance` | raster | master-received | 120 | @2x 240, @3x 360 | 💀 (6 files) | Second chance |

## A7 Empty states (6)

| id | kind | status | display pt | export | replaces | accessibility label |
|---|---|---|---:|---|---|---|
| `empty_friends` | raster | master-received | 160 | @2x 320, @3x 480 | (1 file) | No friends yet |
| `empty_leaderboard` | raster | master-received | 160 | @2x 320, @3x 480 | (1 file) | Leaderboard is empty |
| `empty_history` | raster | master-received | 160 | @2x 320, @3x 480 | (1 file) | No history yet |
| `empty_blocked` | raster | master-received | 160 | @2x 320, @3x 480 | (1 file) | No blocked players |
| `empty_search` | raster | master-received | 160 | @2x 320, @3x 480 | (1 file) | No search results |
| `empty_offline` | raster | master-received | 160 | @2x 320, @3x 480 | - | You are offline |

## A8 Tutorial (5)

| id | kind | status | display pt | export | replaces | accessibility label |
|---|---|---|---:|---|---|---|
| `tutorial_target` | raster | master-received | 200 | @2x 400, @3x 600 | 🎯 (1 file) | Tap the target |
| `tutorial_perfect` | raster | master-received | 200 | @2x 400, @3x 600 | 💜 (1 file) | Accuracy zones |
| `tutorial_combo` | raster | master-received | 200 | @2x 400, @3x 600 | 🔗 (1 file) | Build combos |
| `tutorial_coins` | raster | master-received | 200 | @2x 400, @3x 600 | 🪙 (1 file) | Earn coins |
| `tutorial_modes` | raster | master-received | 200 | @2x 400, @3x 600 | 🎮 (1 file) | Game modes |

## A9 Brand (1)

| id | kind | status | display pt | export | replaces | accessibility label |
|---|---|---|---:|---|---|---|
| `brand_logo_mark` | raster | master-received | 120 | @2x 240, @3x 360 | 🎯 (1 file) | PerfectTap |

## A10 Game modes (16)

| id | kind | status | display pt | export | replaces | accessibility label |
|---|---|---|---:|---|---|---|
| `mode_classic` | vector | master-received | 44 | universal | 🎯 (2 files) | Classic mode |
| `mode_endless` | vector | master-received | 44 | universal | 🔄 (2 files) | Endless mode |
| `mode_timed` | vector | master-received | 44 | universal | ⏱️ (2 files) | Timed mode |
| `mode_sudden_death` | vector | master-received | 44 | universal | 💀 (2 files) | Sudden Death mode |
| `mode_combo_frenzy` | vector | master-received | 44 | universal | 🔗 (2 files) | Combo Frenzy mode |
| `mode_zen` | vector | master-received | 44 | universal | 🍃 (2 files) | Zen mode |
| `mode_duel` | vector | master-received | 44 | universal | ⚔️ (2 files) | Duel mode |
| `mode_precision` | vector | master-received | 44 | universal | 🔬 (2 files) | Precision mode |
| `mode_chaos` | vector | master-received | 44 | universal | 🌀 (2 files) | Chaos mode |
| `mode_mirror` | vector | master-received | 44 | universal | 🪞 (2 files) | Mirror mode |
| `mode_invisible_zone` | vector | master-received | 44 | universal | 👁️ (2 files) | Invisible Zone mode |
| `mode_rush` | vector | master-received | 44 | universal | ⚡ (2 files) | Rush mode |
| `mode_hardcore_combo` | vector | master-received | 44 | universal | 🔥 (2 files) | Hardcore Combo mode |
| `mode_tiny_window` | vector | master-received | 44 | universal | 🪡 (2 files) | Tiny Window mode |
| `mode_focus` | vector | master-received | 44 | universal | 🧘 (2 files) | Focus mode |
| `mode_practice` | vector | master-received | 44 | universal | 📈 (2 files) | Practice mode |

## A11 Glyphs (achievements, quests, challenges, season) (27)

| id | kind | status | display pt | export | replaces | accessibility label |
|---|---|---|---:|---|---|---|
| `glyph_timer` | vector | master-received | 20 | universal | ⏱️ (3 files) | Timer |
| `glyph_skull_crossbones` | vector | master-received | 20 | universal | ☠️ (1 file) | Skull and crossbones |
| `glyph_infinity` | vector | master-received | 20 | universal | ♾️ (1 file) | Infinity |
| `glyph_swords` | vector | master-received | 20 | universal | ⚔️ (2 files) | Crossed swords |
| `glyph_chain` | vector | master-received | 20 | universal | ⛓️ (3 files) | Chain |
| `glyph_star` | vector | master-received | 20 | universal | ⭐ ★ (4 files) | Star |
| `glyph_star_glow` | vector | master-received | 20 | universal | 🌟 (3 files) | Glowing star |
| `glyph_military_medal` | vector | master-received | 20 | universal | 🎖️ (1 file) | Military medal |
| `glyph_gamepad` | vector | master-received | 20 | universal | 🎮 (2 files) | Gamepad |
| `glyph_target` | vector | master-received | 20 | universal | 🎯 (4 files) | Target |
| `glyph_medal` | vector | master-received | 20 | universal | 🏅 (1 file) | Medal |
| `glyph_fist` | vector | master-received | 20 | universal | 👊 (1 file) | Fist |
| `glyph_skull` | vector | master-received | 20 | universal | 💀 (3 files) | Skull |
| `glyph_burst` | vector | master-received | 20 | universal | 💥 (2 files) | Burst |
| `glyph_sparkle` | vector | master-received | 20 | universal | 💫 (2 files) | Sparkle |
| `glyph_money_bag` | vector | master-received | 20 | universal | 💰 (1 file) | Money bag |
| `glyph_link` | vector | master-received | 20 | universal | 🔗 (4 files) | Link |
| `glyph_fire` | vector | master-received | 20 | universal | 🔥 (3 files) | Fire |
| `glyph_trident` | vector | master-received | 20 | universal | 🔱 (2 files) | Trident |
| `glyph_joystick` | vector | master-received | 20 | universal | 🕹️ (2 files) | Joystick |
| `glyph_coin_rain` | vector | master-received | 20 | universal | 🤑 (1 file) | Coin rain |
| `glyph_eagle` | vector | master-received | 20 | universal | 🦅 (1 file) | Eagle |
| `glyph_speed` | vector | master-received | 20 | universal | 💨 (1 file) | Speed |
| `glyph_hundred` | vector | master-received | 20 | universal | 💯 (1 file) | Hundred |
| `glyph_shield` | vector | master-received | 20 | universal | 🛡️ (1 file) | Shield |
| `glyph_bolt` | vector | master-received | 20 | universal | ⚡ (2 files) | Lightning bolt |
| `glyph_trend` | vector | master-received | 20 | universal | 📈 (1 file) | Trend |

## A12 Frames and badges (3)

| id | kind | status | display pt | export | replaces | accessibility label |
|---|---|---|---:|---|---|---|
| `ach_frame_unlocked` | vector | master-received | 64 | universal | (1 file) | Achievement unlocked |
| `ach_frame_locked` | vector | master-received | 64 | universal | (1 file) | Achievement locked |
| `badge_h2h` | vector | master-received | 32 | universal | - | Head to head badge |

## B1 Inactive avatars (10)

| id | kind | status | display pt | export | replaces | accessibility label |
|---|---|---|---:|---|---|---|
| `avatar_knight` | raster | not-started | 120 | @2x 256, @3x 384 | - | Knight avatar |
| `avatar_pirate` | raster | not-started | 120 | @2x 256, @3x 384 | - | Pirate avatar |
| `avatar_samurai` | raster | not-started | 120 | @2x 256, @3x 384 | - | Samurai avatar |
| `avatar_viking` | raster | not-started | 120 | @2x 256, @3x 384 | - | Viking avatar |
| `avatar_astronaut` | raster | not-started | 120 | @2x 256, @3x 384 | - | Astronaut avatar |
| `avatar_racing_pilot` | raster | not-started | 120 | @2x 256, @3x 384 | - | Racing pilot avatar |
| `avatar_cyberpunk` | raster | not-started | 120 | @2x 256, @3x 384 | - | Cyberpunk avatar |
| `avatar_werewolf` | raster | not-started | 120 | @2x 256, @3x 384 | - | Werewolf avatar |
| `avatar_phoenix` | raster | not-started | 120 | @2x 256, @3x 384 | - | Phoenix avatar |
| `avatar_ghost` | raster | not-started | 120 | @2x 256, @3x 384 | - | Ghost avatar |

## C1 Studio collection cards (3)

| id | kind | status | display pt | export | replaces | accessibility label |
|---|---|---|---:|---|---|---|
| `studio_collection_quack_attack` | raster | not-started | 160 | @2x 320, @3x 480 | - | Quack Attack collection |
| `studio_collection_purrfect_tap` | raster | not-started | 160 | @2x 320, @3x 480 | - | Purrfect Tap collection |
| `studio_collection_boom_mode` | raster | not-started | 160 | @2x 320, @3x 480 | - | Boom Mode collection |

## C2 Studio bundle cards (3)

| id | kind | status | display pt | export | replaces | accessibility label |
|---|---|---|---:|---|---|---|
| `studio_bundle_quack_attack` | raster | not-started | 160 | @2x 320, @3x 480 | - | Quack Attack bundle |
| `studio_bundle_purrfect_tap` | raster | not-started | 160 | @2x 320, @3x 480 | - | Purrfect Tap bundle |
| `studio_bundle_boom_mode` | raster | not-started | 160 | @2x 320, @3x 480 | - | Boom Mode bundle |

## C3 Studio TAP buttons (6)

| id | kind | status | display pt | export | replaces | accessibility label |
|---|---|---|---:|---|---|---|
| `cos_quack_button` | raster | not-started | 160 | @2x 320, @3x 480 | - | Quack TAP button |
| `cos_quack_button_pressed` | raster | not-started | 160 | @2x 320, @3x 480 | - | Quack TAP button pressed |
| `cos_paw_button` | raster | not-started | 160 | @2x 320, @3x 480 | - | Paw TAP button |
| `cos_paw_button_pressed` | raster | not-started | 160 | @2x 320, @3x 480 | - | Paw TAP button pressed |
| `cos_boom_button` | raster | not-started | 160 | @2x 320, @3x 480 | - | Boom TAP button |
| `cos_boom_button_pressed` | raster | not-started | 160 | @2x 320, @3x 480 | - | Boom TAP button pressed |
