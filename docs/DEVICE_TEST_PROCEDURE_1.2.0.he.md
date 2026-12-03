# PerfectTap 1.2.0: נוהל בדיקה על מכשיר פיזי

הסימולטור עבר את מבחן הביצועים 3/3 ב-28.11 (`docs/perf/qa-1.2.0-idle-iphone16pro-run*.json`). זו ראיה ברמת סימולטור בלבד, ולכן הנוהל הזה סוגר את G9/G10 על חומרה אמיתית. הנוהל מאחד שלושה מסמכים קיימים ומפנה אליהם: `docs/perf/DEVICE_PROFILING_PROTOCOL.he.md`, ‏`docs/STOREKIT_DEVICE_SANDBOX_QA.he.md` ו-`docs/OWNER_CHECKLIST_1.2.0.he.md` (פרק ה׳).

## 0. ציוד ובילדים

| פריט | פירוט |
|---|---|
| מכשירים | חובה iPhone אחד. מומלץ שניים: ישן (11/12/SE 2–3, ‏60Hz) ו-ProMotion (15 Pro ומעלה). iPad לבדיקת פריסה. |
| Mac | Xcode 26 עם Instruments. **אף build או בדיקת ביצועים אחרת לא רצה במקביל** (בלי סשנים אחרים ובלי Docker CI). |
| אודיו | AirPods או אוזניות Bluetooth, ואוזניות חוטיות אם יש. |
| בילד A: פרופיילינג | Xcode → Product → **Profile** בתצורת **Release** על המכשיר (חתימת פיתוח). הדגלים כמו ב-App Store: מכירות כבויות. |
| בילד B: Sandbox | **Release-IAP** מ-TestFlight פנימי (runbook שלב 10). דורש אישור העלאה. |
| בילד C: קוסמטיקה (QA-02) | **עודכן 3.12.2026:** Cosmetic Studio נמצא ב-1.2.0 והדגל `YES` בכל ה-Release. ממדדים את Classic, Quack Attack, Purrfect Tap ו-Boom Mode **בבילד A עצמו**, 3 ריצות לכל מראה. זו ראיית שחרור. |
| בילד D: Sandbox מול staging מקומי (חדש) | תצורת **`Release-IAP-Staging`** שמותקנת דרך Xcode (Product → Run, עם חתימת פיתוח), מול Supabase מקומי ב-Mac. מאפשר לבדוק את כל 9 ה-IAP ואת רכישות ה-Studio **בלי** להפעיל את הכלכלה ב-Production. ההכנה בסעיף 2א. אי אפשר להעלות את הבילד הזה ל-Apple. |

לפני כל מדידה: סוללה מעל 50%, בלי Low Power Mode, המכשיר לא חם, וכל האפליקציות האחרות סגורות. מריצים כל תרחיש 3 פעמים.

## 1. ביצועים עם Instruments (בילד A)

תבניות: **Animation Hitches**, ‏**Time Profiler + Hangs**, ‏**Allocations**, ו-**Points of Interest** (signposts של subsystem `com.perfecttap.perf`: ‏`game.finish`, ‏`nav.roundEndToGameOver`, ‏`audio.musicSchedule`, ‏`audio.stopMusic`, ‏`audio.engineSetup`, ‏`game.viewBootstrap`).

תרחישים 1–8 לפי `DEVICE_PROFILING_PROTOCOL.he.md`: הפעלה קרה, Classic ×3 עם PLAY AGAIN, ‏Timed 60s עם מוזיקה, revive (רק ב-TestFlight), ‏AirPods, רקע/חזית, אופליין, ו-10 סבבים רצופים.

נוסף ל-1.2.0:
- **9. מעבר עונה:** משנים את תאריך המכשיר לעונה הבאה (קדימה בלבד) ופותחים את האפליקציה. ההתקדמות העונתית מתאפסת, מטבעות ופריטים נשמרים, ואין Hang בטעינה.
- **10. כל 15 המצבים:** סבב אחד בכל מצב. בודקים שאין קריסה ושאין hitch מעל 250ms.

### קריטריון קבלה (זהה לספי `scripts/qa/perf-gate.py`)

| מדד | גבול | מקור |
|---|---|---|
| Hang | אף אחד ≥ 250ms | Hangs |
| פריימים ≥ 250ms במשחק | 0 | Animation Hitches |
| פריימים ≥ 100ms במשחק | עד 2 לכל סשן | Animation Hitches |
| Hitch ratio | מתחת ל-0.6% (בערך 6ms/s) | Animation Hitches |
| `nav.roundEndToGameOver` | ממוצע < 150ms, מקסימום < 250ms, **על המכשיר הישן** | Points of Interest |
| `game.viewBootstrap` | < 50ms | Points of Interest |
| זיכרון אחרי 10 סבבים | < 150MB, בלי צמיחה מתמשכת | Allocations |
| Hitch מחזורי סביב 10.7s ב-Timed | אין | Animation Hitches |

רושמים את הטבלה מ-`DEVICE_PROFILING_PROTOCOL.he.md` לכל מכשיר. שומרים את קובצי ה-`.trace` מחוץ ל-git (הם גדולים), ומעתיקים את המספרים ל-`docs/QA_1.2.0_MATRIX.md`.

## 2. StoreKit Sandbox (בילד B)

תנאי פתיחה:
- ההסכמים פעילים, ו-9 המוצרים נוצרו ב-ASC (שתי הפעולות דורשות אישור).
- המיגרציות וה-Edge Functions נפרסו.
- `iap_sales_control` פתוח **ל-Sandbox בלבד**, ו-Production סגור.
- נוצר Sandbox Tester, והמכשיר מחובר אליו ב-Settings → App Store → Sandbox Account.

מבצעים את 14 התרחישים ב-`STOREKIT_DEVICE_SANDBOX_QA.he.md`: אורח, non-consumable, ‏Restore, מטבעות לאורח, קישור Apple, ‏retry/duplicate, חשבון שגוי, מכשיר שני, Ask to Buy, ‏refund, ‏kill switch, שרת לא זמין, refund reversal ו-Production סגור.

ראיות לכל עסקה:
- `transactionId`
- צילום מסך של המחיר
- הפלט של `scripts/support/pt-support.sh purchase <transactionId>`: שורת ledger אחת, ואין זיכוי כפול
- לוג `verify-purchase` / `app-store-notifications`

בנוסף, אחרי refund של coin pack: היתרה יורדת עד אפס ולא נוצר חוב (`coin_debt` כבוי).

## 2א. Sandbox מול staging מקומי (בילד D): לפני פריסה ל-Production

תנאי פתיחה: ההסכמים פעילים, ו-9 המוצרים נוצרו ב-ASC. בלי זה StoreKit לא מחזיר מוצרים גם ב-Sandbox.

הכנה. ה-Mac וה-iPhone צריכים להיות באותה רשת Wi-Fi:
1. `supabase start`, ואחריו `supabase db reset --local`. כל 10 המיגרציות נטענות.
2. `scripts/qa/write-staging-xcconfig.sh` כותב את כתובת ה-LAN של ה-Mac ואת המפתח המקומי. הקובץ לא נכנס ל-git.
3. מצב כלכלה לבדיקה, ב-DB **המקומי בלבד**: מאשרים config מקומי, מבצעים `economy_transition` ל-`activating` ואחר כך ל-`authoritative`, ומפעילים `set_economy_control('cosmetic_purchases_enabled', true)`, `iap_products.enabled` ו-`iap_sales_control` עבור Sandbox. הפקודות המדויקות נמצאות בסעיף G-ECON של `docs/STAGING_AND_DEPLOY_PLAN_1.2.0.md`, ומריצים אותן מול ה-DB המקומי.
4. ב-Xcode בוחרים scheme `PerfectTap` עם תצורת **Release-IAP-Staging** ומריצים על המכשיר. ב-iPhone: Settings → App Store → Sandbox Account.

תרחישים, 3 פעמים כל אחד כשרלוונטי:
- קניית כל אחת מ-4 חבילות המטבעות עם Sign in with Apple. היתרה מגיעה **מהשרת**, ויש שורת ledger אחת לכל עסקה.
- קניית פריט Studio בודד, ואחר כך חבילה של אוסף שחלק מפריטיו כבר בבעלות. המחיר המחושב (proration) נכון ואין חיוב כפול.
- Preview Studio לא משנה מטבעות, בעלות או סטטיסטיקה.
- Remove Ads ו-4 הסקינים כאורח, ואחר כך Restore.
- החלפת חשבון באמצע הזמנה: לא נגבה כלום מהחשבון השני.
- מצב טיסה לפני קנייה: מוצגת ההודעה "רכישות לא זמינות זמנית", המשחק ממשיך, ושום דבר לא נקנה.
- Containment: `pt-support.sh contain purchases` (מקומי) סוגר רכישות חדשות. רכישה שכבר שולמה מתממשת, ו-refund עדיין מעובד.
- C2: `pt-support.sh hold on`: חבילת מטבעות נשארת לא מסוימת ולא מזוכה. אחרי `hold off` היא מזוכה פעם אחת בלבד.
- loadout: מלבישים במכשיר אחד, מתחברים לאותו חשבון בסימולטור, וה-loadout מסונכרן.

**מגבלה:** ASSN (התראות שרת של Apple) לא מגיע למכונה מקומית. refund ו-revocation דרך התראה נבדקים בסעיף 2, מול Production ב-Sandbox.

## 3. אודיו

הקוד: `SoundEngine` משתמש ב-`AVAudioSession` עם `.ambient` + `.mixWithOthers`, ומטפל ב-interruption וב-`AVAudioEngineConfigurationChange`.

| # | תרחיש | מצופה |
|---|---|---|
| A1 | מתג שקט מופעל | אין צלילי משחק (התנהגות `.ambient`), וההפטיקה עובדת |
| A2 | Spotify/Music מנגן ברקע, ואז משחק | המוזיקה החיצונית ממשיכה ומתערבבת עם צלילי המשחק, ולא נעצרת |
| A3 | חיבור וניתוק AirPods באמצע Endless | הצליל עובר להתקן החדש בלי קפיאה. ההקשה הבאה מגיבה (`audio.engineSetup` < 50ms) |
| A4 | שיחת טלפון או FaceTime נכנסת, ואז ניתוק | אחרי החזרה הצלילים חוזרים בלי להפעיל מחדש את האפליקציה |
| A5 | Siri באמצע סבב | כמו A4 |
| A6 | נעילת מסך באמצע סבב, ואז פתיחה | המשחק מושהה, מגיעה ספירת 3-2-1, והצליל חוזר |
| A7 | עוצמה מינימלית ומקסימלית | אין עיוות או clipping בצלילי perfect ו-miss |
| A8 | פרסומת revive עם צליל, ואז חזרה | צלילי המשחק חוזרים, והמוזיקה לא מנגנת פעמיים |
| A9 | 10 סבבים רצופים עם מוזיקה | אין הצטברות של nodes או צלילים כפולים, והזיכרון יציב |

עם בילד C בלבד: חוזרים על A1–A3 עם חבילות הצלילים Quack Attack, ‏Purrfect Tap ו-Boom Mode.

## 4. סיום

הבדיקה עוברת כשכל השורות בפרקים 1–3 עוברות על לפחות מכשיר אחד, ופרק 1 עובר על המכשיר הישן. מעדכנים את `docs/QA_1.2.0_MATRIX.md` ואת PR #14. כל כשל נפתח כממצא עם קובץ trace ותרחיש מדויק.
