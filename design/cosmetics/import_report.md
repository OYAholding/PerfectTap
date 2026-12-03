# Cosmetic master import report

- Generator: `swift scripts/cosmetics/import_masters.swift`
- Source: `design/cosmetics/fallback-masters`
- Mode: export to `ios/PerfectTap/Assets.xcassets/Cosmetics` with status `fallback`
- Result: **PASSED** (13 of 13 masters)

## Per master

| Asset | Slot | Canvas | Pad T/R/B/L % | Fill % | Centroid % | @2x / @3x bytes | Result |
|---|---|---|---|---|---|---|---|
| `cos_quack_emblem` | tapButton | 1024×1024 | 20.4 / 8.6 / 10.6 / 15.0 | 76 | 53, 58 | 24674 / 46449 | pass |
| `cos_paw_emblem` | tapButton | 1024×1024 | 13.9 / 21.1 / 10.6 / 11.9 | 75 | 47, 50 | 27993 / 52488 | pass |
| `cos_boom_emblem` | tapButton | 1024×1024 | 3.0 / 8.6 / 10.4 / 14.0 | 87 | 46, 55 | 21690 / 40600 | pass |
| `cos_quack_life` | lifeIcon | 1024×1024 | 12.5 / 6.8 / 11.3 / 5.4 | 88 | 49, 56 | 5389 / 10003 | pass |
| `cos_quack_life_lost` | lifeIcon | 1024×1024 | 12.5 / 6.7 / 11.3 / 5.4 | 88 | 49, 56 | 5377 / 10088 | pass |
| `cos_paw_life` | lifeIcon | 1024×1024 | 8.4 / 11.1 / 8.4 / 11.2 | 83 | 52, 50 | 6201 / 11569 | pass |
| `cos_paw_life_lost` | lifeIcon | 1024×1024 | 8.4 / 11.0 / 8.4 / 11.1 | 83 | 52, 50 | 6056 / 11310 | pass |
| `cos_boom_life` | lifeIcon | 1024×1024 | 7.7 / 11.2 / 7.7 / 11.3 | 85 | 43, 60 | 3784 / 6975 | pass |
| `cos_boom_life_lost` | lifeIcon | 1024×1024 | 7.9 / 11.4 / 7.7 / 11.3 | 84 | 43, 60 | 3955 / 7431 | pass |
| `cos_quack_gameover` | gameOverEffect | 1024×1024 | 16.0 / 8.3 / 10.4 / 9.4 | 82 | 50, 55 | 63049 / 119894 | pass |
| `cos_paw_gameover` | gameOverEffect | 1024×1024 | 9.6 / 9.7 / 12.1 / 13.0 | 78 | 49, 50 | 71059 / 133897 | pass |
| `cos_boom_gameover` | gameOverEffect | 1024×1024 | 7.7 / 9.7 / 8.9 / 8.0 | 83 | 50, 50 | 78577 / 143089 | pass |
| `cos_quack_feather` | lifeLostEffect | 1024×1024 | 13.2 / 19.0 / 11.0 / 19.7 | 76 | 48, 48 | 9041 / 17079 | pass |

## Active / lost pairs

- cos_quack_life ↔ cos_quack_life_lost: bbox IoU 0.999, centroid shift 0.0 %
- cos_paw_life ↔ cos_paw_life_lost: bbox IoU 0.997, centroid shift 0.0 %
- cos_boom_life ↔ cos_boom_life_lost: bbox IoU 0.995, centroid shift 0.0 %

## Export sizes

Life icons 32 pt (64 / 96 px), emblems 96 pt (192 / 288 px), feather 56 pt (112 / 168 px), Game Over 168 pt (336 / 504 px).
