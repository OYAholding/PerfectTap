# PerfectTap 1.2.1: מסירת ארט על ידי הבעלים

המסמך מסביר מה צריך לספק כדי לשחרר את גרסה 1.2.1, איפה לשים את הקבצים, איך בודקים אותם ואיך מאשרים אותם.
מקור האמת לרשימת הנכסים הוא `docs/art/manifest.json`. התצוגה הקריאה שלו היא `docs/art/ASSET_MANIFEST.md`.

## מצב נוכחי (2026-12-19)

- כל 89 הנכסים של קבוצה A נמסרו. **88 אושרו על ידי הבעלים ב־2026-12-19** ויוצאו ל־`Assets.xcassets`.
- `revive_second_chance` עדיין לא מאושר, ומחכה לאישור נפרד למסך המשחק (O4). עד אז שער השחרור של 1.2.1 נכשל בכוונה.

## המצב בתחילת הדרך (2026-12-10, לתיעוד)

- קבוצה A כוללת 89 נכסים, והיא חוסמת את השחרור. 43 מהם רסטר (PNG) ו־46 וקטור (SVG).
- 46 נכסי הווקטור (A10, A11, A12) צוירו כמועמדים מקוריים ונמצאים ב־`design/art/vector/`.
  הסטטוס שלהם הוא `master-received`. **הם עדיין לא מאושרים.** גם הם מחכים לסקירה ולאישור שלך.
- 43 נכסי הרסטר (A1 עד A9) עדיין לא נמסרו. אותם צריך לייצר ב־ChatGPT Image Generation לפי ההנחיות שבהמשך.
- קבוצה B (10 אווטרים לא פעילים) וקבוצה C (12 נכסים אופציונליים) לא חוסמות את 1.2.1. קבוצה B לא מוצגת באפליקציה אף פעם.
- שום נכס לא מאושר, ושום imageset לא יוצא ל־`Assets.xcassets`.

## כללים קשיחים

1. **אין טקסט בתמונה.** בלי אותיות, בלי ספרות, בלי לוגואים ובלי סימני מים. מספרים כמו "500" או "100" מוצגים בקוד, לא בתמונה.
2. **ארט מקורי בלבד.** בלי אימוג'י, בלי קליפ־ארט, בלי סטוק ובלי דמויות או סגנון של מותג או זיכיון קיים.
3. **שם הקובץ זהה ל־id.** לדוגמה `avatar_king.png`. שם אחר נדחה בבדיקה.
4. **PNG בגודל 1024×1024 בדיוק.**
5. **רקע:**
   - אווטרים (A1): דמות על רקע מרובע מלא שממלא את כל התמונה. הטבעת והמסגרת מצוירות בקוד, ולכן לא מציירים מסגרת או עיגול.
   - כל השאר: רקע שקוף (Transparent background).
6. **אין נכסים זמניים.** אף נכס לא נכנס לאפליקציה לפני האישור המפורש שלך.
7. **לא נוגעים במשחק עצמו.** ה־HUD, כפתור TAP, פס התזמון, נקודות החיים האדומות וה־Cosmetic Studio נשארים כמו שהם.
8. **שפה חזותית:** 3D מסוגנן (stylised 3D) לרסטר, ווקטור לאייקונים פונקציונליים. צבעי המותג הם שחור `#0A0A0F`, זהב `#FABA42` וכתום `#FF8A1F`.

## איפה לשים את הקבצים

```
design/art/masters/<id>.png     ← 43 קובצי הרסטר שלך
design/art/vector/<id>.svg      ← 46 המועמדים הווקטוריים (כבר שם)
```

הנתיב המלא בעותק העבודה הזה:
`/Users/ohavasus/Desktop/PerfectTap!/Xcode/perfect-tap-121-b/design/art/masters/`

אם ChatGPT החזיר תמונה בגודל אחר, אפשר לשנות את הגודל כך (macOS):

```bash
sips -z 1024 1024 design/art/masters/coin_single.png
```

עדיף לבקש מראש תמונה ריבועית 1024×1024, כי שינוי פרופורציות מעוות את התמונה.

## איך בודקים ופותחים את דף הסקירה

מתיקיית הריפו:

```bash
python3 scripts/art/intake.py            # בדיקה בלבד, בלי שינוי בסטטוסים
python3 scripts/art/intake.py --mark     # מעביר קבצים תקינים ל־master-received (לא יותר מזה)
open design/art/review/index.html        # דף הסקירה
```

`intake.py` בודק את הדברים הבאים:
- שם הקובץ הוא id שקיים במניפסט, והסוג מתאים (רסטר ל־`.png`, וקטור ל־`.svg`);
- קובץ PNG אמיתי בגודל 1024×1024;
- קובץ SVG תקין עם viewBox ריבועי, בלי `<text>` או `<image>`, בלי סקריפטים ובלי קישורים חיצוניים;
- קבצים לא מוכרים, נכסים חסרים, ונכסים שהסטטוס שלהם לא תואם לקובץ.

הוא לא בודק "אין טקסט" בתוך תמונת רסטר. את זה בודקים בעין.

דף הסקירה (`design/art/review/index.html`) מציג כל נכס שנמסר לפי תת־קבוצה, A1 עד A12.
כל נכס מוצג ב־24, 32, 64 ו־120 נקודות, פעם על הרקע השחור של האפליקציה ופעם על כרטיס.
אווטרים מוצגים גם בחיתוך עגול. ליד כל נכס יש id, תווית וסטטוס, ולכל תת־קבוצה יש רשימת בדיקה.
הדף סטטי לגמרי: אין בו JavaScript ואין בו פניות לרשת.

## איך מאשרים

- **אישור נעשה רק בהודעה מפורשת שלך בצ'אט, לפי תת־קבוצה.** דף הסקירה, סקריפט, CI או סוכן לא מאשרים ארט.
- כדי לאשר תת־קבוצה, כל הנכסים שלה צריכים להיות מסופקים ועוברים את intake.
- נוסח מומלץ להודעה (הוא מופיע גם בתחתית כל תת־קבוצה בדף הסקירה):

  ```
  I approve A10 (16): mode_classic, mode_endless, ... | name: <השם שלך> | date: YYYY-MM-DD
  ```

- רק אחרי ההודעה הזו מריצים את `scripts/art/approve.py` עם השם, התאריך והציטוט המילולי של ההודעה:

  ```bash
  python3 scripts/art/approve.py --approver "<השם שלך>" --date YYYY-MM-DD \
      --owner-message "<ההודעה שלך, מילה במילה>" --subgroup A10
  ```

  הכלי מסרב אם נכס לא נמצא ב־`master-received`, אם הקובץ נכשל ב־intake, או אם הקובץ השתנה מאז שנבדק.
  הוא גם מסרב לכל נכס מקבוצה B. הכלי עובד בשיטת הכול או כלום, ובמקרה של כשל הוא מחזיר כל שינוי.
  אם הכול תקין הוא מבצע את השלבים האלה:
  1. כותב רשומת provenance ב־`docs/art/ART_PROVENANCE.md`;
  2. מעדכן את `manifest.json`, את `ArtCatalog.swift` ואת `ASSET_MANIFEST.md`;
  3. מייצא את ה־imagesets עם `scripts/art/export.sh`.

- אחרי האישור הראשון צריך לעדכן את בדיקות ה־Swift שמוודאות ש"שום דבר לא מאושר", ולהריץ build ובדיקות של Xcode.
- שער השחרור: כש־`MARKETING_VERSION` יעלה ל־1.2.1, הפקודה `validate_manifest.py --release` תיכשל עד שכל 89 הנכסים של קבוצה A יאושרו.
  זה מכוון. ראו `docs/art/CI_GATE.md`.

### O4: revive_second_chance (החלטה נפרדת)

`revive_second_chance` מחליף את אימוג'י הגולגולת (💀) בחלון ה־Revive, שנמצא במסך המשחק.
לכן הוא צריך **אישור חזותי נפרד** למסך המשחק, בנוסף לאישור של תת־קבוצה A6.
עד שהאישור הזה יינתן, הנכס לא מחובר לחלון ה־Revive.

### 46 המועמדים הווקטוריים (A10, A11, A12)

המועמדים צוירו כגיאומטריה מקורית ברשת של 64×64, בזהב וכתום על רקע שקוף, בלי טקסט ובלי פונטים או ספריות אייקונים.
הקוד שמייצר אותם נמצא ב־`design/art/source/build_vector_candidates.py`.
בסקירה כדאי לבדוק קודם כול את עמודת ה־24 pt, כי הגליפים מוצגים באפליקציה ב־20 pt.
אם אייקון לא מתאים, כתוב מה לשנות. אחרי התיקון מריצים שוב את `intake.py --mark` (הוא רושם את הקובץ החדש לסקירה חוזרת), ואז אתה מאשר.

## 43 נכסי הרסטר והפרומפטים המוצעים

כל פרומפט באנגלית, ואפשר להדביק אותו כמו שהוא ב־ChatGPT Image Generation.
כדאי לייצר כל תת־קבוצה באותה שיחה כדי לשמור על סגנון אחיד, ולבקש "same style as the previous image".
אם מתקבל טקסט או אות בתמונה, מבקשים: "remove all text and letters".

### A1: אווטרים (10). דמות + רקע מרובע מלא, מוצג ב־120 pt

#### avatar_default
```
Stylised 3D character portrait of an original cheerful rookie player: a friendly young person with a warm smile, short tousled hair, wearing a simple sporty jacket in gold #FABA42 with orange #FF8A1F details. Head and shoulders, centred, facing the viewer, composed so it reads inside a circular crop. Soft studio lighting with a warm gold rim light. Solid square background in deep charcoal #16161B with a subtle warm glow, filling the whole image edge to edge. No frame, no ring, no border, no text, no letters, no logos. Original character, not based on any existing franchise. Square 1024x1024.
```

#### avatar_cool
```
Stylised 3D character portrait of an original cool, confident character wearing sleek dark sunglasses with a gold #FABA42 reflection, relaxed smirk, stylish swept hair, dark jacket with an orange #FF8A1F collar. Head and shoulders, centred, facing the viewer, composed so it reads inside a circular crop. Soft studio lighting with a warm gold rim light. Solid square background in deep teal, filling the whole image edge to edge. No frame, no ring, no border, no text, no letters, no logos. Original character, not based on any existing franchise. Square 1024x1024.
```

#### avatar_ninja
```
Stylised 3D character portrait of an original ninja: dark navy hood and face wrap showing only focused, determined eyes, a plain gold #FABA42 headband plate with no symbols, a thin orange #FF8A1F scarf edge. Head and shoulders, centred, facing the viewer, composed so it reads inside a circular crop. Soft studio lighting with a warm gold rim light. Solid square background in deep indigo, filling the whole image edge to edge. No frame, no ring, no border, no text, no letters, no symbols, no logos. Original character, not based on any existing franchise. Square 1024x1024.
```

#### avatar_alien
```
Stylised 3D character portrait of an original friendly alien: smooth mint-green skin, large glossy dark eyes, a gentle smile, two short antennae tipped with glowing orange #FF8A1F orbs, a small gold #FABA42 collar. Head and shoulders, centred, facing the viewer, composed so it reads inside a circular crop. Soft studio lighting with a warm gold rim light. Solid square background in deep purple, filling the whole image edge to edge. No frame, no ring, no border, no text, no letters, no logos. Original character, not based on any existing franchise. Square 1024x1024.
```

#### avatar_robot
```
Stylised 3D character portrait of an original cute robot: rounded head with glossy white and gold #FABA42 plating, a glowing orange #FF8A1F visor with friendly eye shapes, one small antenna with a light on top, visible panel seams and rivets. Head and shoulders, centred, facing the viewer, composed so it reads inside a circular crop. Soft studio lighting with a warm gold rim light. Solid square background in steel blue, filling the whole image edge to edge. No frame, no ring, no border, no text, no letters, no logos. Original character, not based on any existing franchise. Square 1024x1024.
```

#### avatar_wizard
```
Stylised 3D character portrait of an original wise wizard: kind eyes, long silver beard, a deep blue pointed hat with a gold #FABA42 band and a few small plain star shapes, a robe with orange #FF8A1F trim. Head and shoulders, centred, facing the viewer, composed so it reads inside a circular crop. Soft studio lighting with a warm gold rim light. Solid square background in midnight blue, filling the whole image edge to edge. No frame, no ring, no border, no text, no letters, no runes, no logos. Original character, not based on any existing franchise or famous wizard. Square 1024x1024.
```

#### avatar_dragon
```
Stylised 3D character portrait of an original friendly young dragon: emerald-green scales, two small curved horns, bright gold #FABA42 eyes, a confident grin, a tiny wisp of orange #FF8A1F flame from one nostril. Head and neck, centred, facing the viewer, composed so it reads inside a circular crop. Soft studio lighting with a warm gold rim light. Solid square background in dark forest green, filling the whole image edge to edge. No frame, no ring, no border, no text, no letters, no logos. Original character, not based on any existing franchise. Square 1024x1024.
```

#### avatar_unicorn
```
Stylised 3D character portrait of an original elegant unicorn: white coat, soft flowing mane in pastel pink and lavender, a spiral gold #FABA42 horn, gentle expressive eyes, a small orange #FF8A1F sparkle near the horn. Head and neck, centred, facing the viewer, composed so it reads inside a circular crop. Soft studio lighting with a warm gold rim light. Solid square background in soft violet, filling the whole image edge to edge. No frame, no ring, no border, no text, no letters, no logos. Original character, not based on any existing franchise. Square 1024x1024.
```

#### avatar_king
```
Stylised 3D character portrait of an original real human king: a dignified middle-aged man with a neatly trimmed beard and a calm, confident expression, wearing a golden #FABA42 crown set with red gems and a red velvet royal cloak with a white fur collar and a gold chain. A real European-style king, not a pharaoh, not a cartoon prince, not a playing-card king. Head and shoulders, centred, facing the viewer, composed so it reads inside a circular crop. Soft studio lighting with a warm gold rim light. Solid square background in royal burgundy, filling the whole image edge to edge. No frame, no ring, no border, no text, no letters, no logos. Original character, not based on any real or fictional person. Square 1024x1024.
```

#### avatar_devil
```
Stylised 3D character portrait of an original stylised devil, playful and mischievous rather than scary: red skin, two small curved horns, pointed ears, a sly confident grin, glowing orange #FF8A1F eyes, a hint of a gold #FABA42 earring. Not a vampire, no fangs dripping, no blood, no gore. Head and shoulders, centred, facing the viewer, composed so it reads inside a circular crop. Soft studio lighting with a warm gold rim light. Solid square background in deep crimson fading to near-black, filling the whole image edge to edge. No frame, no ring, no border, no text, no letters, no symbols, no logos. Original character, not based on any existing franchise. Square 1024x1024.
```

### A2: מטבעות (3). רקע שקוף

#### coin_single
```
Stylised 3D game icon of a single original game coin, seen slightly from the front: thick polished gold #FABA42 rim, smooth face embossed with a simple target motif of concentric rings, warm orange #FF8A1F highlights. Bold, simple, chunky silhouette that stays readable at 24 points. Centred with about 10% padding. Soft studio lighting. Transparent background. No text, no letters, no numbers, no currency symbols, no logos, no watermark. Square 1024x1024.
```

#### coin_stack
```
Stylised 3D game icon of a neat stack of five identical original gold #FABA42 coins, slightly offset, each embossed with the same simple concentric-ring target motif, warm orange #FF8A1F highlights on the edges. Same coin design and lighting as the single coin. Centred with about 10% padding. Soft studio lighting. Transparent background. No text, no letters, no numbers, no currency symbols, no logos, no watermark. Square 1024x1024.
```

#### coin_pile
```
Stylised 3D game icon of a generous pile of about twenty identical original gold #FABA42 coins with the same concentric-ring target emboss, a few coins standing on edge, small orange #FF8A1F sparkles. Same coin design and lighting as the single coin. Centred with about 10% padding. Soft studio lighting. Transparent background. No text, no letters, no numbers, no currency symbols, no logos, no watermark. Square 1024x1024.
```

### A3: חנות (5). רקע שקוף, סדרה שגדלה בהדרגה

#### iap_coins_500
```
Stylised 3D shop icon: a small open leather pouch with a handful of the same original gold #FABA42 target-emboss coins spilling out, warm orange #FF8A1F rim light. The smallest pack in a series of four that grows in size. Centred with about 10% padding. Soft studio lighting. Transparent background. No text, no letters, no numbers, no price tags, no logos, no watermark. Square 1024x1024.
```

#### iap_coins_1200
```
Stylised 3D shop icon: a small wooden chest with gold #FABA42 corners, lid open, filled to the top with the same original gold target-emboss coins, warm orange #FF8A1F glow from inside. The second pack in a series of four that grows in size; clearly bigger than a coin pouch. Centred with about 10% padding. Soft studio lighting. Transparent background. No text, no letters, no numbers, no price tags, no logos, no watermark. Square 1024x1024.
```

#### iap_coins_3000
```
Stylised 3D shop icon: a large ornate treasure chest with gold #FABA42 trim, lid open and overflowing with the same original gold target-emboss coins, coins spilling onto the ground, orange #FF8A1F glow and sparkles. The third pack in a series of four; clearly bigger and richer than the small chest. Centred with about 10% padding. Soft studio lighting. Transparent background. No text, no letters, no numbers, no price tags, no logos, no watermark. Square 1024x1024.
```

#### iap_coins_8000
```
Stylised 3D shop icon: a huge mound of the same original gold #FABA42 target-emboss coins with a big open treasure chest on top, bright orange #FF8A1F light rays bursting from behind, many sparkles. The largest, most impressive pack in a series of four. Centred with about 8% padding. Soft studio lighting. Transparent background. No text, no letters, no numbers, no price tags, no logos, no watermark. Square 1024x1024.
```

#### iap_remove_ads
```
Stylised 3D shop icon meaning "no more ads": a blank floating rounded rectangle panel (like an empty pop-up banner, completely blank) crossed by a bold rounded orange #FF8A1F prohibition circle-and-slash, with a small polished gold #FABA42 shield in front. Clean and friendly. Centred with about 10% padding. Soft studio lighting. Transparent background. No text, no letters, no numbers, no "AD" lettering, no logos, no watermark. Square 1024x1024.
```

### A4: גביעים (4). רקע שקוף

#### trophy_gold
```
Stylised 3D game icon of a classic trophy cup with two handles on a short dark graphite base, polished gold #FABA42 with warm orange #FF8A1F reflections, plain smooth surfaces with no engraving. Bold readable silhouette at 32 points. Part of a gold / silver / bronze set with identical shape. Centred with about 10% padding. Soft studio lighting. Transparent background. No text, no letters, no numbers, no logos, no watermark. Square 1024x1024.
```

#### trophy_silver
```
Stylised 3D game icon of the same classic trophy cup with two handles on a short dark graphite base, in polished cool silver with soft white reflections, plain smooth surfaces with no engraving. Identical shape and lighting to the gold trophy; only the metal changes. Centred with about 10% padding. Soft studio lighting. Transparent background. No text, no letters, no numbers, no logos, no watermark. Square 1024x1024.
```

#### trophy_bronze
```
Stylised 3D game icon of the same classic trophy cup with two handles on a short dark graphite base, in warm polished bronze with copper reflections, plain smooth surfaces with no engraving. Identical shape and lighting to the gold trophy; only the metal changes. Centred with about 10% padding. Soft studio lighting. Transparent background. No text, no letters, no numbers, no logos, no watermark. Square 1024x1024.
```

#### crown_best
```
Stylised 3D game icon of a small bold golden #FABA42 crown with three rounded points, each tipped with an orange #FF8A1F gem, chunky simple silhouette designed to read at 32 points. Centred with about 10% padding. Soft studio lighting. Transparent background. No text, no letters, no numbers, no logos, no watermark. Square 1024x1024.
```

### A5: דו־קרב (4). רקע שקוף

#### result_victory
```
Stylised 3D celebration illustration for winning a duel: a polished gold #FABA42 trophy raised high in a burst of warm light, orange #FF8A1F and gold confetti and sparkles around it. Joyful and energetic. Centred with about 10% padding. Soft studio lighting. Transparent background. No text, no letters, no numbers, no logos, no watermark. Square 1024x1024.
```

#### result_defeat
```
Stylised 3D illustration for losing a duel, gentle and encouraging rather than sad or mocking: a dimmed gold #FABA42 target board slightly tilted, a small soft grey cloud above it, and one small warm orange #FF8A1F sparkle of hope on the target. Calm mood, muted tones with a warm accent. Centred with about 10% padding. Soft studio lighting. Transparent background. No faces, no text, no letters, no numbers, no logos, no watermark. Square 1024x1024.
```

#### result_draw
```
Stylised 3D illustration for a draw in a duel: two stylised rounded fists bumping together in a friendly fist bump, one in gold #FABA42 and one in orange #FF8A1F, a small balanced spark where they meet. Respectful, even and friendly. Centred with about 10% padding. Soft studio lighting. Transparent background. No text, no letters, no numbers, no logos, no watermark. Square 1024x1024.
```

#### duel_invite_swords
```
Stylised 3D game icon of two crossed original swords with gold #FABA42 hilts and cross-guards and glowing orange #FF8A1F blade edges, a small spark at the crossing point. Bold silhouette that reads at 64 points. Centred with about 10% padding. Soft studio lighting. Transparent background. No text, no letters, no numbers, no logos, no watermark. Square 1024x1024.
```

### A6: תגמולים וחגיגות (5). רקע שקוף

#### reward_daily_gift
```
Stylised 3D game icon of a gift box wrapped in orange #FF8A1F with a shiny gold #FABA42 ribbon and bow, the lid lifting slightly with warm light glowing out of the box. Centred with about 10% padding. Soft studio lighting. Transparent background. No text, no letters, no numbers, no logos, no watermark. Square 1024x1024.
```

#### season_crown
```
Stylised 3D illustration of a majestic ornate golden #FABA42 crown with orange #FF8A1F gems and small laurel details, resting on a floating dark velvet cushion, soft glow around it. Grander and more detailed than a simple score crown. Centred with about 10% padding. Soft studio lighting. Transparent background. No text, no letters, no numbers, no logos, no watermark. Square 1024x1024.
```

#### celebrate_level_up
```
Stylised 3D celebration illustration for levelling up: a bold glossy gold #FABA42 upward chevron arrow bursting upward through a ring of orange #FF8A1F confetti, sparkles and light streaks. Energetic and joyful. Centred with about 10% padding. Soft studio lighting. Transparent background. No text, no letters, no numbers, no logos, no watermark. Square 1024x1024.
```

#### celebrate_collection
```
Stylised 3D celebration illustration for completing a collection: an open dark box or album with a fan of completely blank glowing cards rising out of it, gold #FABA42 edges, orange #FF8A1F sparkles and a soft burst of light. Centred with about 10% padding. Soft studio lighting. Transparent background. No text, no letters, no numbers, no pictures on the cards, no logos, no watermark. Square 1024x1024.
```

#### revive_second_chance
```
Stylised 3D illustration for a second chance / revive: a glowing golden #FABA42 heart with a curved orange #FF8A1F arrow circling around it, soft rays of light, hopeful and uplifting. No skull, nothing dark or scary. Centred with about 10% padding. Soft studio lighting. Transparent background. No text, no letters, no numbers, no logos, no watermark. Square 1024x1024.
```
(O4: הנכס הזה צריך גם אישור חזותי נפרד למסך המשחק. ראו למעלה.)

### A7: מצבים ריקים (6). רקע שקוף, רגוע וידידותי

#### empty_friends
```
Stylised 3D empty-state illustration for "no friends yet": a simple rounded gold #FABA42 person silhouette standing next to an empty dashed-outline silhouette, with a small orange #FF8A1F plus-sign sparkle between them. Calm, friendly and inviting. Centred with about 12% padding. Soft studio lighting. Transparent background. No text, no letters, no numbers, no logos, no watermark. Square 1024x1024.
```

#### empty_leaderboard
```
Stylised 3D empty-state illustration for an empty leaderboard: an empty three-step winners podium in dark graphite with gold #FABA42 edges, a soft spotlight from above with a gentle orange #FF8A1F glow. Calm, waiting for players. Centred with about 12% padding. Soft studio lighting. Transparent background. No text, no letters, no numbers on the podium, no logos, no watermark. Square 1024x1024.
```

#### empty_history
```
Stylised 3D empty-state illustration for "no history yet": an hourglass with a gold #FABA42 frame and warm orange #FF8A1F sand resting at the bottom, a few faint sparkles. Calm and patient. Centred with about 12% padding. Soft studio lighting. Transparent background. No text, no letters, no numbers, no logos, no watermark. Square 1024x1024.
```

#### empty_blocked
```
Stylised 3D empty-state illustration for "no blocked players": a calm polished gold #FABA42 shield with a soft orange #FF8A1F inner glow and a tiny sparkle, conveying everything is peaceful. Friendly, not alarming. Centred with about 12% padding. Soft studio lighting. Transparent background. No text, no letters, no numbers, no logos, no watermark. Square 1024x1024.
```

#### empty_search
```
Stylised 3D empty-state illustration for "no search results": a gold #FABA42 magnifying glass hovering over an empty soft surface, a few small orange #FF8A1F dust sparkles under the lens. Calm and friendly. Centred with about 12% padding. Soft studio lighting. Transparent background. No text, no letters, no question marks, no numbers, no logos, no watermark. Square 1024x1024.
```

#### empty_offline
```
Stylised 3D empty-state illustration for "you are offline": an unplugged cable with a gold #FABA42 plug and socket slightly apart, a small orange #FF8A1F spark in the gap. Clear but calm, not alarming. Centred with about 12% padding. Soft studio lighting. Transparent background. No text, no letters, no numbers, no logos, no watermark. Square 1024x1024.
```

### A8: הדרכה (5). רקע שקוף, מוצג ב־200 pt

#### tutorial_target
```
Stylised 3D tutorial illustration for "tap the target": a floating gold #FABA42 target with concentric rings, a soft fingertip tap ripple in orange #FF8A1F touching the exact centre, small sparkles. Clear and inviting. Centred with about 10% padding. Soft studio lighting. Transparent background. No text, no letters, no numbers, no logos, no watermark. Square 1024x1024.
```

#### tutorial_perfect
```
Stylised 3D tutorial illustration explaining accuracy zones: a short horizontal bar split into zones (dim red at both ends, green in the middle, and a narrow bright gold #FABA42 centre zone), a glowing orange #FF8A1F marker landing exactly in the gold centre with a small burst of sparkles. Illustration only, simplified, not a screenshot. Centred with about 10% padding. Soft studio lighting. Transparent background. No text, no letters, no numbers, no logos, no watermark. Square 1024x1024.
```
(זה איור הדרכה בלבד. פס התזמון האמיתי במשחק לא משתנה.)

#### tutorial_combo
```
Stylised 3D tutorial illustration for building combos: three glossy gold #FABA42 chain links connected in a rising arc, with orange #FF8A1F energy flowing through them and growing brighter from left to right. Centred with about 10% padding. Soft studio lighting. Transparent background. No text, no letters, no numbers, no multiplier signs, no logos, no watermark. Square 1024x1024.
```

#### tutorial_coins
```
Stylised 3D tutorial illustration for earning coins: the same original gold #FABA42 target-emboss coins popping upward out of a freshly tapped target, with orange #FF8A1F sparkles and motion trails. Centred with about 10% padding. Soft studio lighting. Transparent background. No text, no letters, no numbers, no currency symbols, no logos, no watermark. Square 1024x1024.
```

#### tutorial_modes
```
Stylised 3D tutorial illustration for game modes: a fan of four small floating rounded tiles, each showing one simple shape in gold #FABA42 and orange #FF8A1F (a stopwatch, a flame, two crossed swords, a leaf), arranged in a gentle arc. Centred with about 10% padding. Soft studio lighting. Transparent background. No text, no letters, no numbers, no logos, no watermark. Square 1024x1024.
```

### A9: מותג (1). רקע שקוף

#### brand_logo_mark
יש לצרף לשיחה את הלוגו הקיים, `ios/PerfectTap/Assets.xcassets/Logo.imageset/Logo.png`, כתמונת ייחוס.
```
Using the attached PerfectTap logo image as the exact reference, recreate only its central mark as a clean stylised 3D app mark: the glowing orange-to-gold #FF8A1F / #FABA42 centre zone with the thin white vertical line and the gold diamond pointer on top, flanked by the narrower green and dark red zone bands, all with rounded corners. Keep the same shapes, proportions and colours as the reference; do not add new elements. Centred with about 10% padding. Transparent background (remove the dark background completely). No text, no wordmark, no letters, no watermark. Square 1024x1024.
```
(מסך הפתיחה וה־Logo הקיים לא משתנים. זו גרסה שקופה למסך הבית בלבד.)

## סיכום התהליך

1. מייצרים את 43 ה־PNG לפי הפרומפטים ושומרים אותם ב־`design/art/masters/<id>.png`.
2. מריצים `python3 scripts/art/intake.py --mark` ופותחים את `design/art/review/index.html`.
3. סוקרים כל תת־קבוצה, כולל 46 המועמדים הווקטוריים, לפי רשימת הבדיקה.
4. שולחים הודעת אישור מפורשת לכל תת־קבוצה. רק אז מריצים את `scripts/art/approve.py`.
5. מאשרים בנפרד את O4 (revive_second_chance בחלון ה־Revive).
6. מעדכנים את בדיקות ה־Swift, מריצים build ובדיקות, ומבצעים commit.
