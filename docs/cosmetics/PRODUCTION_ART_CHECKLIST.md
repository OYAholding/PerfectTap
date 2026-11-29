# Production Art Checklist — Cosmetic Studio (13 graphics)

## סיכום לבעלים (עברית)

- **מה צריך:** 13 קובצי PNG שקופים, **1024×1024 פיקסלים**, אחד לכל מזהה בטבלה למטה. שם הקובץ הוא המזהה בדיוק (למשל `cos_quack_emblem.png`).
- **סגנון:** לשמור על הכיוון האמנותי הקיים — קרטון תלת־ממדי מבריק (premium glossy 3D cartoon), תאורה מלמעלה־שמאל, הבזקי ברק (highlights), קו מתאר כהה בעובי אחיד. בלי טקסט, בלי רקע, בלי פאנל או מסגרת, בלי צל נפילה אפוי.
- **זוגות חיים:** האייקון "פעיל" והאייקון "אבוד" של אותה קולקציה חייבים לחלוק אותו צללית, אותו מיקום ואותו גודל על הקנבס. האבוד: אפור/דהוי ועמום, ורצוי גם סדק — לא רק שינוי צבע.
- **מסירה:** לשים את כל הקבצים בתיקייה `design/cosmetics/masters/` ולהריץ בדיקה:
  `swift scripts/cosmetics/import_masters.swift --source design/cosmetics/masters --check`.
  הבדיקה לא משנה שום דבר באפליקציה; היא רק מדווחת אם משהו חורג (גודל, שקיפות, שוליים, חיתוך, התאמת זוגות).
- **אישור:** אף גרפיקה אינה סופית עד שאתה מאשר. ייבוא כ־`final` דורש את אישורך המפורש (`--owner-approved`). לא נוצר תג RC עם אמנות זמנית ללא אישורך.
- **מצב היום:** האפליקציה משתמשת בגזירים זמניים מגיליון הקונספט (רכים ב־@3x). קיימות 13 חלופות SVG מקוריות לפיתוח/בדיקות בלבד — הן לא באפליקציה. דף הסקירה (`design/cosmetics/review/index.html`) מציג את שלושתם זה לצד זה.

## Delivery

1. Export each graphic as **`<id>.png`**: RGBA PNG, sRGB, **1024 × 1024 px** (larger squares are accepted; 1024 is expected), fully transparent background.
2. Drop all 13 files into **`design/cosmetics/masters/`** (create the folder). Nothing else goes in it: an unknown file name fails the check.
3. Validate (writes only a report, `design/cosmetics/import_report.md`):
   ```sh
   swift scripts/cosmetics/import_masters.swift --source design/cosmetics/masters --check
   ```
4. Look at the result: `python3 scripts/cosmetics/build_review_page.py --no-wav`, then open `design/cosmetics/review/index.html`. The masters appear in the *Final master* column next to the current asset and the SVG fallback.
5. Only after the owner approves, import into the asset catalog (the Lead runs this; it rewrites the @2x/@3x PNGs and the manifest):
   ```sh
   swift scripts/cosmetics/import_masters.swift --source design/cosmetics/masters \
     --status final --owner-approved "<name>, <date>"
   ```
   Without approval, `--status provisional` imports for QA only. Then run the asset tests (ART_REPLACEMENT_SPEC.md, drop-in step 5).
6. Masters may be delivered in batches with `--allow-partial`; an active/lost pair must always come together.

## What the pipeline checks (fails the import)

| Check | Rule |
|---|---|
| File set | exactly the 13 ids below (no missing, no extra), or a pair-complete subset with `--allow-partial` |
| Canvas | square, ≥ 1024 px (1024 expected) |
| Alpha | RGBA with real transparency; corners (2 % squares) fully transparent — no panel, card or vignette |
| Clipping | nothing visible in the outer 2 px — the art must not touch the edge |
| Background | ≤ 85 % of the canvas opaque; > 25 % faint haze (alpha 1–32) is a warning (baked glow) |
| Safe area | content bounding box padding per slot (table below) |
| Fill | the largest bbox side covers at least the per-slot minimum (art not too small) |
| Pairs | active/lost: same canvas, bbox IoU ≥ 0.85, alpha centroid shift ≤ 3 % |
| File size | per exported PNG (warning): life ≤ 12 KB, emblem ≤ 80 KB, feather ≤ 25 KB, Game Over ≤ 150 KB |
| Emblem | visual centre x ≤ 62 % (warning): keep weight in the left 75 % so TAP! stays clear (QA-10) |
| Feather | visual centre within 10 % of the canvas centre (warning): it rotates around the centre |

Exports are written with ImageIO (high-quality progressive downscale, premultiplied, metadata chunks stripped, sRGB chunk kept).

## Per-asset sheet

Content padding is measured on the 1024 master (bbox of pixels with alpha > 8). Point sizes are the exported canvas; the app draws them `scaledToFit` at the sizes in the *Where* column.

| Asset id | Slot (field) | Master | Export canvas | @2x / @3x px | Safe padding (T/R/B/L) | Min fill | Pair | Where it appears in gameplay | Subject and style notes |
|---|---|---|---|---|---|---|---|---|---|
| `cos_quack_emblem` | tapButton (`emblemImageName`) | 1024², transparent | 96 pt | 192 / 288 | ≥ 2 / 6 / **10** / 6 % | 60 % | — | Tap button every tap: left of TAP!, 84 pt on the 80 pt button, lifted 8 pt; Studio cards, Preview Studio | Glossy yellow rubber duck, side view facing right, whole body including the bottom (QA-09); orange bill; reads on yellow `#FFD129` |
| `cos_paw_emblem` | tapButton (`emblemImageName`) | 1024², transparent | 96 pt | 192 / 288 | ≥ 2 / 6 / **10** / 6 % | 60 % | — | same | Pink & cream cat paw, pink toe beans and pad; cream must stay visible on pink `#FF6BB3` (outline) |
| `cos_boom_emblem` | tapButton (`emblemImageName`) | 1024², transparent | 96 pt | 192 / 288 | ≥ 2 / 6 / **10** / 6 % | 60 % | — | same | Dark glossy metallic cartoon bomb, gold-rimmed cap, lit glowing fuse; reads on steel `#38384D` (rim light) |
| `cos_quack_life` | lifeIcon (`imageName`) | 1024², transparent | 32 pt | 64 / 96 | ≥ 4 % all sides (aim 5 %) | 70 % | `cos_quack_life_lost` | Lives HUD, one per remaining life, 22 pt (≈19 pt with 5 lives); Studio cards | The emblem duck simplified for 19 pt: strong silhouette, bold outline |
| `cos_quack_life_lost` | lifeIcon (`secondaryImageName`) | 1024², transparent | 32 pt | 64 / 96 | ≥ 4 % | 70 % | `cos_quack_life` | Lives HUD: a lost life slot | Same silhouette/outline/position; grey/desaturated, dimmed, cracked or deflated — not dead, not colour-only |
| `cos_paw_life` | lifeIcon (`imageName`) | 1024², transparent | 32 pt | 64 / 96 | ≥ 4 % | 70 % | `cos_paw_life_lost` | Lives HUD | Paw, as emblem |
| `cos_paw_life_lost` | lifeIcon (`secondaryImageName`) | 1024², transparent | 32 pt | 64 / 96 | ≥ 4 % | 70 % | `cos_paw_life` | Lives HUD: lost slot | Same silhouette; grey, dimmed, cracked |
| `cos_boom_life` | lifeIcon (`imageName`) | 1024², transparent | 32 pt | 64 / 96 | ≥ 4 % | 70 % | `cos_boom_life_lost` | Lives HUD | Bomb with lit fuse |
| `cos_boom_life_lost` | lifeIcon (`secondaryImageName`) | 1024², transparent | 32 pt | 64 / 96 | ≥ 4 % | 70 % | `cos_boom_life` | Lives HUD: lost slot | Same silhouette (keep the spark's footprint, burnt out/grey), dimmed, cracked |
| `cos_quack_feather` | lifeLostEffect (`imageName`) | 1024², transparent | 56 pt | 112 / 168 | ≥ 6 % | 60 % | — | Life Lost: 4–6 copies burst from the lives HUD, rotating, ≈35–43 pt, fade within ~1 s | Soft cream/white duck feather with quill; balanced around the centre |
| `cos_quack_gameover` | gameOverEffect (`imageName`) | 1024², transparent | 168 pt | 336 / 504 | ≥ 6 % | 60 % | — | Game Over screen once per round, ≈135 pt (≤ 165 pt iPad), droops down | Sad rubber duck (drooping head, tear); no rain or puddle (native) |
| `cos_paw_gameover` | gameOverEffect (`imageName`) | 1024², transparent | 168 pt | 336 / 504 | ≥ 6 % | 60 % | — | same | Dizzy pink & cream cat (spiral eyes); no dizzy dashes or stars (native) |
| `cos_boom_gameover` | gameOverEffect (`imageName`) | 1024², transparent | 168 pt | 336 / 504 | ≥ 6 % | 60 % | — | Game Over, pops in with ease-out-back | Friendly cartoon explosion / bomb burst, all-ages; no smoke, sparks or text (native) |

## Style rules (all 13)

- **Direction:** premium glossy 3D cartoon, as in the concept sheet — rounded volumes, smooth gradients, crisp specular highlights, soft rim light on the shadow side.
- **Lighting:** one key light from the **top-left** for every asset; highlights upper-left, shading and rim lower-right.
- **Outline:** a darker, hue-matched outline of similar weight across collections (≈ 1–2 px at @3x for life icons).
- **No:** text, numbers, backgrounds, panels, frames, baked drop shadows, baked glow halos (the renderer adds glow/shadow), rain/sparkles/smoke (drawn natively). A very faint contact shadow inside the safe area is tolerated on emblems and Game Over sprites.
- **Likeness:** no resemblance to existing characters, mascots or brands (see ART_PROVENANCE.md).

## Current state (2026-11-29)

| Source | Where | Status |
|---|---|---|
| Concept-sheet cut-outs | `ios/PerfectTap/Assets.xcassets/Cosmetics/**` (in the app) | provisional, soft at @3x |
| Original SVG fallbacks | `design/cosmetics/fallback-svg/` → masters `design/cosmetics/fallback-masters/` → exports `design/cosmetics/fallback-exports/` | fallback, dev/QA only, all 13 pass `--check` (`fallback-exports/check_report.md`) |
| Final masters | `design/cosmetics/masters/` | not delivered |

The SVG fallbacks are rendered with `sh scripts/cosmetics/render_fallback_svgs.sh` (headless Chrome, transparent background). The lost-life SVGs reuse the active artwork inside a desaturate/dim filter plus a crack stroke, so the silhouettes match by construction. To switch the app to the fallbacks (only on owner request): `swift scripts/cosmetics/import_masters.swift --source design/cosmetics/fallback-masters --status fallback --svg-dir design/cosmetics/fallback-svg`.

`swift scripts/cosmetics/extract_assets.swift` refuses to run once any catalog asset was imported, unless `--overwrite-imported-art` is passed.
