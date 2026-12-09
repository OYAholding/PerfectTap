# PerfectTap 1.2.1 — מלאי UX וצילומי בסיס (Wave 1 / A1)

> **בסיס:** `develop/1.2.1` = `main` @ `5288d1f` (ענף עבודה `wave1/a-design`).
> **היקף:** תיעוד בלבד. אין שינוי UI, משחקיות, כלכלה או StoreKit.
> **מקור המספרים:** כל הספירות כאן הופקו מפקודות שמופיעות ב-§0. מספרים מהתוכנית (V3 §1–§2) שלא שוחזרו מסומנים ⚠️ ומתוקנים.
> **צילומים:** `docs/ux/screens/1.2.1-baseline/` (iPhone 17 Pro, ‏iOS 26.5; ‏iPad Pro 11-inch (M5) ל-3 מסכים). הופקו מ-`PerfectTapUITests/DesignBaselineScreenshotTests.swift` עם `-PTUITestOfflineBackend -PTUITestNoAds` בלבד: בלי Supabase, בלי פרסומות, בלי התחברות, בלי רכישה, בלי claim ובלי סיבוב גלגל.

---

## 0. איך הופקו המספרים

```sh
# כל הספירות (אימוג'י, גופנים, צבעים, נגישות, alerts) — סקריפט קריאה בלבד:
python3 scripts/design/ux_audit_counts.py           # סיכום + טבלה לפי מסך
python3 scripts/design/ux_audit_counts.py --emoji   # כל שורת אימוג'י עם file:line

# בדיקות צולבות שהוזכרו בטקסט:
grep -rho 'Color(red:' --include=*.swift ios/PerfectTap/Views | wc -l                       # 322
grep -rho 'accessibilityLabel' --include=*.swift ios/PerfectTap \
  --exclude-dir=PerfectTapTests --exclude-dir=PerfectTapUITests --exclude-dir=PerfectTapStoreKitTests | wc -l   # 69
grep -rhoE "foreground(Color|Style)\((Color)?\.white\.opacity\(0?\.[0-9]+\)" --include=*.swift \
  ios/PerfectTap/{Views,Components,Utils,Models} ios/PerfectTap/PerfectTapApp.swift \
  | grep -oE "0?\.[0-9]+\)$" | sort | uniq -c                                              # התפלגות שקיפות טקסט לבן

# ניגודיות (A2):
python3 scripts/design/contrast.py
```

**כללי הסקריפט:** סורק את `ios/PerfectTap/**/*.swift` בלי שלושת יעדי הבדיקות ובלי `Utils/DesignSystem` (המראה החדש של ה-tokens, כדי שהבסיס יישאר בר-השוואה). שורת אימוג'י = שורת קוד (לא הערה ולא `print`/log) שמכילה תו בטווחי Extended Pictographic. חצים וסימני פיסוק טיפוגרפיים לא נספרים. ‏✓ ו-★ נספרים בנפרד כ"גליפים טקסטואליים".

### 0.1 סיכום אפליקציה (פלט הסקריפט)

| מדד | ערך | מול התוכנית |
|---|---|---|
| שורות אימוג'י (קוד, לא הערה/לוג) | **167** ב-23 קבצים | תוכנית: "כ-166 גלויות". ‏167 פחות טקסט השיתוף `GameOverView.swift:413` = **166** ✅. מתוכן 17 (Trails ו-Badges) לא מוצגות היום, כך שבפועל **149** שורות גלויות |
| גליפים טקסטואליים ✓ ★ | 3 | ✅ ‏(`SetUsernameView.swift:72`, ‏`DailyQuestsView.swift:85`, ‏`SeasonPassView.swift:412`) |
| `Color(red:` | **450** (כל קוד האפליקציה); 322 ב-`Views/` בלבד | ⚠️ תוכנית: 362. לא שוחזר; הערך הנכון לבסיס הנוכחי הוא 450 |
| `.font(.system(size:` | **436** | ✅ תואם |
| גופן קבוע מתחת ל-11pt (8/9/10) | **66** | חדש |
| טקסט לבן בשקיפות ≤0.45 (נכשל AA על `#0A0A0F`) | **107** (0.2×6, ‏0.25×2, ‏0.3×34, ‏0.35×6, ‏0.4×46, ‏0.45×13) | חדש. ראו טבלת ניגודיות ב-§4 |
| `.accessibilityLabel(` | **48** (69 בכל צורה, כולל פרמטרים בשם זה) | ⚠️ תוכנית: 64. לא שוחזר בדיוק; שני הערכים מוצגים |
| `.accessibilityHidden(` / `.accessibilityHint(` | 20 / 5 | — |
| הכרזות VoiceOver (`UIAccessibility.post` / `AccessibilityNotification`) | **0** | ✅ "בלי הכרזות" |
| `accessibilityReduceMotion` | **3** (‏`EffectsSettings.swift:63`, ‏`GameSettingsView.swift:15`, ‏`CosmeticEffectLayer.swift:36`) | ✅ הגלגל ו-Game Over לא מכבדים |
| `dynamicTypeSize` / `@ScaledMetric` | 15, כולם בסטודיו | — |
| `.alert(` / `.sheet(` / `.fullScreenCover(` / `.confirmationDialog(` | 10 / 6 / 1 / 3 = **20** | ⚠️ תוכנית: 21. נספרו 20 מופעים (רשימה ב-§3) |
| מחוללי הפטיקה | 7, כולם ב-`Services/HapticsEngine.swift` (משחקיות) | ✅ "אין הפטיקה ב-UI" |

### 0.2 טבלה לפי מסך (פלט הסקריפט)

| מסך | אימוג'י | גליף | `Color(red:` | `font(size:)` | <11pt | טקסט ≤0.45 | a11yLabel | ReduceMotion | alert | sheet | fullScreen | confDialog |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| Home | 1 | 0 | 29 | 27 | 5 | 3 | 3 | 0 | 1 | 2 | 1 | 0 |
| Mode select | 17 | 0 | 20 | 15 | 10 | 1 | 1 | 0 | 0 | 0 | 0 | 0 |
| Game HUD | 0 | 0 | 50 | 22 | 7 | 9 | 0 | 0 | 1 | 0 | 0 | 0 |
| Revive | 1 | 0 | 3 | 7 | 0 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| Game Over | 3 | 0 | 28 | 37 | 3 | 6 | 0 | 0 | 0 | 0 | 0 | 0 |
| Shop | 48 | 0 | 23 | 31 | 3 | 7 | 1 | 0 | 1 | 0 | 0 | 1 |
| Studio | 0 | 0 | 8 | 3 | 1 | 6 | 15 | 0 | 3 | 1 | 0 | 0 |
| Profile | 6 | 0 | 7 | 17 | 5 | 6 | 0 | 0 | 0 | 0 | 0 | 0 |
| Social/Friends | 6 | 0 | 43 | 133 | 15 | 35 | 24 | 0 | 0 | 0 | 0 | 2 |
| Leaderboard | 1 | 0 | 4 | 6 | 0 | 1 | 0 | 0 | 0 | 0 | 0 | 0 |
| Progression | 79 | 2 | 75 | 71 | 14 | 15 | 2 | 0 | 1 | 0 | 0 | 0 |
| Tutorial | 5 | 0 | 3 | 8 | 1 | 1 | 1 | 0 | 0 | 0 | 0 | 0 |
| Settings | 0 | 0 | 8 | 30 | 2 | 12 | 0 | 1 | 3 | 3 | 0 | 0 |
| Auth/Onboarding | 0 | 1 | 16 | 24 | 0 | 4 | 0 | 0 | 0 | 0 | 0 | 0 |

קבצים לכל מסך: מוגדרים ב-`SCREENS` בסקריפט (למשל Shop כולל `Models/ShopItem.swift`, ‏Progression כולל `Models/Achievement.swift`, ‏`Quest.swift`, ‏`SeasonPass.swift`). **Progression = 79** כאן מול "67" בתוכנית: ההבדל הוא בקיבוץ (התוכנית לא כללה את כל `Achievement.swift`, ‏36 שורות). ⚠️

---

## 1. תיקונים למלאי האימוג'י בתוכנית (§2)

| שורה בתוכנית | נמצא בפועל | תיקון |
|---|---|---|
| אוואטרים `ShopItem.swift:143-152, 61-64` | 143–152 (10) ו-**64** (😊 fallback). ‏61–63 בלי אימוג'י | ‏`:64` בלבד |
| ערכות נושא (13) ו-Tap FX (7) `:78-113` | 13 (78–86, 93, 95, 97, 99) ו-7 (107–113) | ✅ |
| Trails ו-Badges (17) `:118-138` | 7 (118–124) ו-10 (129–138) | ✅ |
| מצבים (16 ו-📈 ⏱️) | ‏`GameMode.swift:73-88` (16), ‏`ModeSelectView.swift:200` (📈), ‏`ProfileView.swift:53-57` (5, כולל ⏱️) | הטווח ב-GameMode הוא **73–88** (לא 71–88) |
| הישגים `Achievement.swift:25-88` | 36 שורות | ✅ (נספר מדויק: 36) |
| `Quest.swift:44-55` | 12 | ✅ |
| `ChallengesView.swift:58-67` | 10 (9 מהן גם 🪙 בתווית הפרס) | ✅ |
| `SeasonPass.swift:32-42` | 10 (32, 34–42) | ✅ |
| `SeasonPassView.swift:88,158,412` | 88 (⚡), ‏158 (👑), ‏412 (★ גליף) | ✅ |
| מטבעות 🪙: "`GameOverView.swift:326` ועוד כ-11" | 🪙 מופיע ב-**19** שורות: 9 בתוויות פרס של Challenges (`ChallengesView.swift:58-65, 67`), ‏`GameOverView.swift:326`, ‏`Quest.swift:52`, ‏`SeasonPass.swift:32`, ‏`ProfileView.swift:28`, ‏`AchievementsView.swift:71`, ‏`DailyQuestsView.swift:66`, ‏`DailyRewardsView.swift:115`, ‏`LuckyWheelView.swift:27`, ‏`Achievement.swift:49`, ‏`TutorialView.swift:19` | ⚠️ "326 ועוד כ-11" (12) נמוך; בפועל 19 שורות. בנוסף `dollarsign.circle.fill` (SF, לא אימוג'י) |
| `HomeView.swift:186` לוגו 🎯 | ✅ ‏186 | — |
| ‏"+N COINS!" ב-`HomeView.swift:325` (§1) | **`HomeView.swift:339`** | ⚠️ מספר שורה מעודכן |
| `TutorialView.swift:13-21` | 13, 15, 17, 19, 21 (5) | ✅ |
| `DuelResultsView.swift:123-131` | 123, 127, 131 | ✅ |
| `ReviveModalView.swift:22` | ✅ | — |
| `LeaderboardView.swift:136` | ✅ 🥇🥈🥉 | — |
| `DailyRewardsView.swift:46,83` | 46, 83 ו-**115** (🪙) | נוספה 115 |
| `LuckyWheelView.swift:79` | 79 ו-**27** (🪙 בתוויות הפלחים) | נוספה 27 |
| — (לא בתוכנית) | `AchievementsView.swift:23` (🏅), ‏`TimingProgressView.swift:92` (📈 בגודל 40) | **חסר בתוכנית** |
| נשאר: טקסט שיתוף `GameOverView.swift:413` | ✅ | — |

---

## 2. מסכים

לכל מסך: מצב נוכחי · אימוג'י דקורטיביים גלויים (file:line) · alerts/sheets · גופנים וצבעים קבועים · פערי נגישות · צילום.
"קבוע" = הערכים מטבלה §0.2. כל הצבעים במסכים האלה הם `Color(red:)` מקומיים; אין tokens. כל הגופנים הם `.system(size:)` שלא מתרחבים עם Dynamic Type, למעט הסטודיו.

### 2.1 Home — `Views/Home/HomeView.swift`
- **היום:** לוגו (ריבוע גרדיאנט סגול-ציאן עם 🎯), ‏PERFECT/TAP בגרדיאנט סגול-ציאן, שם ורמה, באנר סנכרון, תג Best, מטבעות, שורת 5 פעולות מהירות (DAILY/WHEEL/DUEL/FRIENDS/CHALLENGE), ‏PLAY, ‏4 שורות כפתורים משניים, ‏HOW TO PLAY, כפתור פרסומת, תגית.
- **אימוג'י:** `:186` 🎯 (לוגו); ‏`:201-202` (דרך `ShopItem.avatarEmoji`, אוואטר אימוג'י ליד השם; לא נספר בסקריפט כי האימוג'י מגיע מ-`ShopItem.swift`).
- **Alerts/sheets:** ‏`:118` ‏fullScreenCover Tutorial; ‏`:122` ‏sheet Best Scores; ‏`:125` ‏sheet עדכון גרסה; ‏`PurchaseEnvironmentAlert` (`BestScoresCard.swift:156`) מחובר לשורש (`PerfectTapApp.swift:36`) ולכן יכול לקפוץ מעל כל מסך, כולל סיבוב.
- **קבוע:** 27 גופנים, 29 צבעים. תוויות הפעולות המהירות 8pt (‏`:257`, ‏`:367`), תג 9pt.
- **נגישות:** 3 תוויות בלבד. ‏"+N COINS!" (`:339`) מוצג לפני אישור שרת (אופטימי). תוויות 8pt לא קריאות ב-AX (ראו `home-a11y-xxxl.png`: הגופנים לא גדלים).
- **צילום:** `home-top.png`, ‏`home-scrolled.png`, ‏`home-a11y-xxxl.png`; ‏iPad: `ipad-home-top.png`.

### 2.2 Mode select — `Views/Modes/ModeSelectView.swift`, ‏`Models/GameMode.swift`
- **היום:** רשימת 15 מצבים בכרטיסים עם אימוג'י, תיאור וצ'יפים; ‏Practice עם בורר אורך.
- **אימוג'י:** `GameMode.swift:73-88` (16), ‏`ModeSelectView.swift:200` 📈.
- **Alerts/sheets:** אין.
- **קבוע:** 10 גופנים מתחת ל-11pt (צ'יפים 8pt ב-`:83`, ‏`:93`).
- **נגישות:** תווית אחת; האימוג'י נקרא בקול כחלק מהכרטיס.
- **צילום:** `mode-select.png`; ‏iPad: `ipad-mode-select.png`.

### 2.3 Game (HUD בלבד: ספירה לאחור ומצב סרק) — `Views/Game/GameView.swift`, ‏`TapBarView.swift`
- **היום:** HUD (ניקוד, קומבו, חיים אדומים), בר תזמון, כפתור TAP, אפקטי CA. **נשאר ללא שינוי ב-1.2.1** (§3.1, §8).
- **אימוג'י:** אין.
- **Alerts:** ‏`GameView.swift:152` "Quit Game?". ‏`PurchaseEnvironmentAlert` הגלובלי יכול להופיע מעל סיבוב (פער §8/§10 בתוכנית).
- **קבוע:** 50 צבעים (צבעי שיפוט — קפואים), 7 גופנים <11pt (תוויות HUD 9pt ב-`GameView.swift:262`, ‏`:280`), ‏9 טקסטים לבנים ≤0.45.
- **נגישות:** ‏`Lives` עם ערך (`CosmeticGameplayViews.swift:284-286`), ‏TAP עם תווית; ה-HUD מוסתר בזמן ספירה (`:38`). לא נבחנו שינויים — מחוץ להיקף.
- **צילום:** `game-countdown.png`, ‏`game-idle-hud.png`.

### 2.4 Revive — `Views/Game/ReviveModalView.swift`
- **היום:** שכבה שחורה 70%, ‏💀 בגודל 64, ‏"CONTINUE?", כפתור פרסומת, ‏Give Up.
- **אימוג'י:** `:22` 💀 (→ `revive_second_chance`, שער O4 🔒).
- **קבוע:** 7 גופנים, 3 צבעים.
- **נגישות:** אין תוויות; ה-💀 נקרא "skull" (פנים מת) בקול.
- **הערה:** שינוי כאן הוא שינוי במסך המשחק → שער נפרד (O4). לא נכלל בגיליון הקונספט.
- **צילום:** `revive-modal.png` (נלכד ב-Classic אחרי החטאות, offline, בלי פרסומת).

### 2.5 Game Over — `Views/GameOver/GameOverView.swift`
- **היום:** כותרת, ניקוד, ‏NEW BEST, סטטיסטיקות, ‏XP ורמה, הישגים חדשים, כפתורי HOME/שוב/שיתוף.
- **אימוג'י:** `:292` 🎉 ‏(LEVEL UP), ‏`:326` 🪙. ‏`:413` טקסט שיתוף — **נשאר**.
- **קבוע:** 37 גופנים, 28 צבעים, תוויות 9pt (`:211`, ‏`:246`).
- **נגישות:** אין תוויות; אנימציית XP ‏0.8 שנ' (`:99`, ‏`:286`) בלי בדיקת Reduce Motion. משימות, אתגרים ועונה מחושבים ב-`GameViewModel` ולא מוצגים כאן (ממצא התוכנית §1, אומת חלקית: החישוב קיים ב-`GameViewModel.swift:797-830`).
- **צילום:** `game-over-top.png`, ‏`game-over-scrolled.png`; ‏iPad: `ipad-game-over-top.png`.

### 2.6 Shop — `Views/Profile/ShopView.swift`, ‏`Models/ShopItem.swift`
- **היום:** יתרה, קטגוריות (ערכות נושא, Tap FX, אוואטרים; Trails ו-Badges מוסתרים), חבילות IAP, לשונית Studio.
- **אימוג'י:** `ShopItem.swift:64, 78-86, 93, 95, 97, 99, 107-113, 143-152` (31 גלויות) ו-`118-124, 129-138` (17 מוסתרות, נשמרות בקטלוג).
- **Alerts:** ‏`ShopView.swift:152` alert אחד לכל תוצאה; ‏`:160` confirmationDialog. ‏"is yours" (`:371`, ‏`:397`, ‏`:412`) גם כשהמצב provisional (ממצא §1).
- **קבוע:** 31 גופנים, 23 צבעים.
- **נגישות:** תווית אחת. אימוג'י הם התמונה היחידה של כל פריט.
- **הערת בטיחות:** פתיחת החנות במצב offline לא מפעילה רכישה. ‏`PurchaseManager` טוען מוצרים בעליית האפליקציה (קיים, לא שונה).
- **צילום:** `shop.png`.

### 2.7 Studio — `Views/Profile/CosmeticStudio/*`
- **היום:** קולקציות, גריד פריטים, סרגל פעולה, Preview Studio. המסך המונגש ביותר באפליקציה.
- **אימוג'י:** אין (13 נכסי `cos_*` אמיתיים, נשמרים).
- **Alerts/sheets:** ‏`CosmeticPurchaseFlow.swift:217`, ‏`:227`; ‏`CosmeticPreviewStudioView.swift:263`; sheet ‏`CosmeticStudioShopSection.swift:190`.
- **קבוע:** 8 צבעים, 3 גופנים קבועים (השאר סגנונות טקסט).
- **נגישות:** 15 תוויות, ‏`dynamicTypeSize` (15 מופעים), פריסה מותאמת ל-AX. מודל לשאר האפליקציה.
- **צילום:** `studio.png`.

### 2.8 Profile — `Views/Profile/ProfileView.swift`
- **היום:** רמה ומטבעות, שיאים ל-5 מצבים, סטטיסטיקות, משחקים אחרונים.
- **אימוג'י:** `:28` 🪙, ‏`:53-57` (🎯 🔄 ⏱️ 💀 🔗).
- **קבוע:** 17 גופנים; כותרות 10pt בשקיפות 0.4 (`:51`, ‏`:63`, ‏`:74`) — נכשלות AA (3.77:1).
- **נגישות:** אין תוויות.
- **צילום:** `profile.png`.

### 2.9 Social / Friends — `Views/Social/*`
- **היום:** חברים, בקשות, קוד חבר, היסטוריה, Duel lobby, תוצאות דו-קרב, חסומים.
- **אימוג'י:** `SocialComponents.swift:67` (👤 ואוואטר אימוג'י), ‏`FriendDetailView.swift:43` 👤, ‏`FriendsView.swift:815` 👤/אוואטר, ‏`DuelResultsView.swift:123, 127, 131` (🏆 😔 🤝).
- **Alerts:** ‏`FriendDetailView.swift:103` (Remove), ‏`:107` (Block) — confirmationDialog.
- **קבוע:** 133 גופנים (הגבוה באפליקציה), 15 מתחת ל-11pt, ‏35 טקסטים ≤0.45.
- **נגישות:** 24 תוויות (טוב יחסית); התראות נכנסות מוצגות רק בתוך המסך החברתי (ממצא §1).
- **Offline:** ב-`-PTUITestOfflineBackend` אין חברים ואין דו-קרבות, לכן נלכדו מצבים ריקים בלבד. **רשימה מלאה, בקשה נכנסת, lobby פעיל ותוצאות דו-קרב: לא נלכדו (needs backend).**
- **צילום:** `social-friends.png`, ‏`social-duel-lobby.png`.

### 2.10 Leaderboard — `Views/Social/LeaderboardView.swift`
- **היום:** רשימת דירוג עם 🥇🥈🥉; אין אוואטרים.
- **אימוג'י:** `:136`.
- **קבוע:** 6 גופנים; טקסט ריק "No scores yet. Be the first!" ב-13pt ושקיפות 0.3 (`:66-67`; ‏2.62:1, נכשל AA).
- **נגישות:** אין תוויות. **כשל טעינה מוצג כמו רשימה ריקה** (`:63-67`: רק `isLoading` / `entries.isEmpty`, בלי מצב שגיאה) — אומת בקוד.
- **צילום:** `leaderboard.png` (offline: מצב ריק). **רשימה מלאה: לא נלכדה (needs backend).**

### 2.11 Progression
| תת-מסך | קובץ | אימוג'י (file:line) | הערות | צילום |
|---|---|---|---|---|
| Quests | `DailyQuestsView.swift`, ‏`Quest.swift` | `Quest.swift:44-55` (12), ‏`DailyQuestsView.swift:66` 🪙; ✓ ב-`:85` | — | `progression-quests.png` |
| Challenges | `ChallengesView.swift` | `:58-67` (10) | — | `progression-challenges.png` |
| Season | `SeasonPassView.swift`, ‏`SeasonPass.swift` | `SeasonPass.swift:32, 34-42` (10); ‏`SeasonPassView.swift:88` ⚡, ‏`:158` 👑; ★ ב-`:412` | alert ‏`:76` "Reward Temporarily Unavailable" | `progression-season.png` |
| Daily | `DailyRewardsView.swift` | `:46` 🔥, ‏`:83` 🎉, ‏`:115` 🪙 | לא בוצע claim | `progression-daily.png` |
| Wheel | `LuckyWheelView.swift` | `:27` 🪙, ‏`:79` 🎉 | סיבוב 3.5 שנ' (`:67`) בלי Reduce Motion; לא סובב | `progression-wheel.png` |
| Achievements | `AchievementsView.swift`, ‏`Achievement.swift` | `Achievement.swift:25-88` (36); ‏`AchievementsView.swift:23` 🏅, ‏`:71` 🪙 | — | `progression-achievements.png` |
| Timing progress | `TimingProgressView.swift` | `:92` 📈 (גודל 40) | כפתור Back עם תווית (`:68`) | `progression-timing.png` |

- **קבוע (כל הקבוצה):** 71 גופנים, 75 צבעים, 14 מתחת ל-11pt.
- **נגישות:** 2 תוויות לכל הקבוצה. אייקון כל משימה/אתגר/הישג הוא אימוג'י בלבד.

### 2.12 Tutorial — `Views/Tutorial/TutorialView.swift`
- **היום:** 5 עמודים עם אימוג'י גדול, כותרת ותיאור; Skip.
- **אימוג'י:** `:13` 🎯, ‏`:15` 💜, ‏`:17` 🔗, ‏`:19` 🪙, ‏`:21` 🎮.
- **קבוע:** 8 גופנים.
- **נגישות:** תווית אחת.
- **צילום:** `tutorial-first-launch.png` (השקה ראשונה), ‏`tutorial-how-to-play.png`.

### 2.13 Settings — `Views/Settings/GameSettingsView.swift`
- **היום:** צליל, הפטיקה, אפקטים, חשבון, משפטי, מחיקת חשבון.
- **אימוג'י:** אין.
- **Alerts/sheets:** sheets ‏`:285` (Link account), ‏`:288` (Privacy), ‏`:291` (Terms); alerts ‏`:294` (Delete Account?), ‏`:309` (reauth), ‏`:330` (restore). **נשארים נייטיב** (§10).
- **קבוע:** 30 גופנים; 12 טקסטים ≤0.45; כותרות 10pt (`:350`).
- **נגישות:** כבר מכבד Reduce Motion (`:15`), בלי תוויות.
- **צילום:** `settings-top.png`, ‏`settings-scrolled.png`.

### 2.14 Onboarding (נוסף, לא ברשימה)
- `SetUsernameView.swift:72` ✓ טקסטואלי. צילום: `onboarding-set-username.png`.

---

## 3. כל ה-alerts, ה-sheets וה-dialogs (20)
| # | file:line | סוג | נושא |
|---|---|---|---|
| 1 | `Views/Home/HomeView.swift:118` | fullScreenCover | Tutorial |
| 2 | `Views/Home/HomeView.swift:122` | sheet | Best scores |
| 3 | `Views/Home/HomeView.swift:125` | sheet | Update notice |
| 4 | `Views/Home/BestScoresCard.swift:156` | alert | PurchaseEnvironmentAlert (גלובלי, `PerfectTapApp.swift:36`) |
| 5 | `Views/Game/GameView.swift:152` | alert | Quit Game? |
| 6 | `Views/Profile/ShopView.swift:152` | alert | תוצאת רכישה (אחד לכולם) |
| 7 | `Views/Profile/ShopView.swift:160` | confirmationDialog | חנות |
| 8 | `Views/Profile/CosmeticStudio/CosmeticPurchaseFlow.swift:217` | alert | סטודיו |
| 9 | `Views/Profile/CosmeticStudio/CosmeticPurchaseFlow.swift:227` | alert | סטודיו |
| 10 | `Views/Profile/CosmeticStudio/CosmeticPreviewStudioView.swift:263` | alert | הערת equip |
| 11 | `Views/Profile/CosmeticStudio/CosmeticStudioShopSection.swift:190` | sheet | Preview |
| 12 | `Views/Social/FriendDetailView.swift:103` | confirmationDialog | Remove friend |
| 13 | `Views/Social/FriendDetailView.swift:107` | confirmationDialog | Block |
| 14 | `Views/Progression/SeasonPassView.swift:76` | alert | Reward Temporarily Unavailable |
| 15 | `Views/Settings/GameSettingsView.swift:285` | sheet | Link account |
| 16 | `Views/Settings/GameSettingsView.swift:288` | sheet | Privacy |
| 17 | `Views/Settings/GameSettingsView.swift:291` | sheet | Terms |
| 18 | `Views/Settings/GameSettingsView.swift:294` | alert | Delete Account? |
| 19 | `Views/Settings/GameSettingsView.swift:309` | alert | Reauth for delete |
| 20 | `Views/Settings/GameSettingsView.swift:330` | alert | Restore |

---

## 4. ניגודיות (מ-`scripts/design/contrast.py`, פירוט מלא ב-`design/tokens/tokens.json` → `contrast`)
| צבע טקסט | על `#0A0A0F` | AA טקסט קטן (4.5) |
|---|---|---|
| זהב `#FABA42` | 11.44:1 | ✅ |
| כתום `#FF8A1F` (מוצע) | 8.38:1 | ✅ |
| לבן | 19.75:1 | ✅ |
| לבן 0.45 | 4.49:1 | ❌ (בדיוק מתחת לסף) |
| לבן 0.4 | 3.77:1 | ❌ |
| לבן 0.35 / 0.3 | 3.15:1 / 2.62:1 | ❌ |
| לבן 0.25 | 2.14:1 | ❌ |
| לבן על מילוי זהב / כתום | 1.73:1 / 2.36:1 | ❌ — חובה `#0A0A0F` על מילוי מותג |

---

## 5. צילומים
- תיקייה: `docs/ux/screens/1.2.1-baseline/` (PNG). המכשיר: iPhone 17 Pro ‏iOS 26.5 (`155BDBAD-…`). ‏iPad Pro 11-inch (M5) ‏iOS 26.5 (`5C75E934-…`), קידומת `ipad-`.
- הסימולטור לא נמחק לפני הריצה. בפועל האפליקציה לא הייתה מותקנת בו, ולכן הריצה התחילה בהתקנה ראשונה: Onboarding עם המשתמש המקומי `baseline` (‏OfflineBackend), ‏Lv.1. המטבעות (32) והשיא (210) נצברו מקומית מהסיבוב של test_05 (כלכלה legacy מקומית ב-offline, בלי שרת).
- הפקה: `xcodebuild test … -only-testing:PerfectTapUITests/DesignBaselineScreenshotTests` ואז `xcrun xcresulttool export attachments`. כל 19 בדיקות ה-iPhone ו-3 בדיקות ה-iPad עברו.
- **ממצא AX:** `home-a11y-xxxl.png` (‏`UICTContentSizeCategoryAccessibilityXXXL`) זהה כמעט לחלוטין ל-`home-top.png`: הטקסט ב-Home לא גדל כלל עם Dynamic Type.

### 5.1 קבצים (30 קבצים, 11.1 MB)
- `game-countdown.png` (271 KB)
- `game-idle-hud.png` (424 KB)
- `game-over-scrolled.png` (694 KB)
- `game-over-top.png` (682 KB)
- `home-a11y-xxxl.png` (733 KB)
- `home-scrolled.png` (627 KB)
- `home-top.png` (723 KB)
- `ipad-game-over-top.png` (561 KB)
- `ipad-home-top.png` (605 KB)
- `ipad-mode-select.png` (377 KB)
- `leaderboard.png` (86 KB)
- `mode-select.png` (368 KB)
- `onboarding-set-username.png` (338 KB)
- `profile.png` (237 KB)
- `progression-achievements.png` (278 KB)
- `progression-challenges.png` (307 KB)
- `progression-daily.png` (150 KB)
- `progression-quests.png` (163 KB)
- `progression-season.png` (318 KB)
- `progression-timing.png` (127 KB)
- `progression-wheel.png` (170 KB)
- `revive-modal.png` (469 KB)
- `settings-scrolled.png` (201 KB)
- `settings-top.png` (228 KB)
- `shop.png` (274 KB)
- `social-duel-lobby.png` (237 KB)
- `social-friends.png` (131 KB)
- `studio.png` (983 KB)
- `tutorial-first-launch.png` (291 KB)
- `tutorial-how-to-play.png` (291 KB)

### 5.2 לא נלכד
| מסך/מצב | סיבה |
|---|---|
| רשימת חברים מלאה, בקשה נכנסת, פרטי חבר | not captured (needs backend) — ב-offline אין חברים |
| Duel lobby לשונית JOIN ומשחק פעיל, הזמנה נכנסת, תוצאות דו-קרב (Victory/Defeat/Tie) | not captured (needs backend) — דורש דו-קרב בשרת |
| Leaderboard עם רשומות; מצב כשל (נראה זהה לריק) | not captured (needs backend) — נלכד מצב ריק בלבד |
| Shop: חבילות IAP עם מחירים, alert תוצאת רכישה | not captured — דורש StoreKit/רכישה (אסור) |
| Daily claim, תוצאת גלגל, LEVEL UP, Season claim | not captured — דורש claim/סיבוב (לא בוצע בכוונה) |
| Sheets ו-alerts של Settings (Link account, Delete, Restore), ‏PurchaseEnvironmentAlert, ‏Update notice | not captured — דורשים פעולות חשבון/StoreKit או מצב שרת |
| Revive ב-iPad, ‏Studio ב-AX | לא נדרש בהיקף; Studio AX כבר מתועד ב-`docs/cosmetics/qa/` |
