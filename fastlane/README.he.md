# Fastlane — PerfectTap

אימות מול App Store Connect נעשה **רק** עם מפתח API של הצוות (role: App Manager). אין Apple ID וסיסמה.
כל ה-lanes נעולים על האפליקציה PerfectTap (App ID `6760975737`, Bundle ID `com.perfecttap.app`)
ונכשלים אם ה-API מחזיר אפליקציה אחרת.

## הגדרה מקומית (פעם אחת)
המפתח וההגדרות נשמרים **מחוץ לריפו** (הרשאות `600`):

```
~/.config/perfecttap/apple/AuthKey_<KEY_ID>.p8
~/.config/perfecttap/apple/asc.env
```

`asc.env`:
```
ASC_KEY_ID=<KEY_ID>
ASC_ISSUER_ID=<ISSUER_ID>
ASC_KEY_PATH=$HOME/.config/perfecttap/apple/AuthKey_<KEY_ID>.p8
```
ה-Fastfile מסרב להשתמש בקובץ `.p8` שנמצא בתוך הריפו. `*.p8` ו-`AuthKey_*.p8` חסומים ב-`.gitignore`.

```bash
brew install ruby xcodegen                       # Ruby של המערכת (2.6) ישן מדי
export PATH="/opt/homebrew/opt/ruby/bin:$PATH" LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8
bundle config set --local path vendor/bundle
bundle install
```

## Lanes
| Lane | כותב ל-App Store Connect? | מה עושה |
|---|---|---|
| `asc_check` | לא | בודק חיבור, גרסאות, builds, TestFlight, סטטוס review, ו-HTTP של Privacy/Support URL |
| `iap_check` | לא | משווה את manifest תשעת מוצרי ה-IAP מול App Store Connect ומדווח מה חסר |
| `iap_prepare` | לא, וגם לא מתחבר ל-ASC | מכין טיוטה: מאמת metadata, סוגים ומחירי StoreKit מקומיים וכותב report. לא דורש מוצרי ASC או screenshots |
| `iap_reconcile` | dry-run כברירת מחדל; כתיבה רק עם `confirm_create:true` וגם `PT_CONFIRM=yes` | reconciler אידמפוטנטי: גילוי מוצרים קיימים, diff מול `catalog.json` (סוג, שם, לוקליזציה, מחיר USD, זמינות, צילום Review, הערות), בדיקת price point, יצירה/עדכון ואימות read-back. לעולם לא מוחק, לא משנה סוג ולא שולח ל-Review |
| `iap_submission_validate` | לא — קריאה בלבד | שער סופי: דורש שכל 9 המוצרים קיימים ב-ASC ושיש PNG תקין לכל צילום review שהוגדר בקטלוג |
| `metadata_pull` | לא | מוריד metadata ל-`fastlane/metadata` (פרטי איש קשר ל-review לא נכנסים לגיט) |
| `validate_release` | לא | גרסה > החיה, גרסת App Store Connect = `MARKETING_VERSION`, מספר build פנוי, מחרוזת ATT, ‏privacy manifest, ‏5 כתובות חוקיות, אין סודות בריפו. נכשל כשיש חסם |
| `release_report` | לא | אותן בדיקות → `build/fastlane/release_report.md` |
| `build` | לא | `xcodegen generate` + ‏`.ipa` חתום ל-`build/fastlane/`. מספר build = מעל כל מה שהועלה. בודק את הגרסה **בתוך** ה-IPA |
| `beta` | **כן** — `PT_CONFIRM=yes` | `build` (או `skip_build:true` ל-IPA קיים שנבדק) + העלאה ל-TestFlight עם "What to Test" מ-`testflight_notes.txt`, לקבוצות פנימיות בלבד. בלי Beta App Review ובלי בודקים חיצוניים |
| `testflight_finish` | **כן** — `PT_CONFIRM=yes` | משלים build שכבר עובד (`build:3`): compliance (רק אם חסר), "What to Test", קבוצות פנימיות |
| `internal_group` | **כן** — `PT_CONFIRM=yes` | יוצר את "PerfectTap Internal" אם חסרה. בודקים מוסיפים ב-App Store Connect (חייבים להיות משתמשי הצוות) |
| `rename_version` | **כן** — `PT_CONFIRM=yes` | משנה את שם הגרסה **הניתנת לעריכה** (`version:1.1.0`). לעולם לא את החיה |
| `metadata_push` | **כן** — `PT_CONFIRM=yes` | מעלה טקסט metadata בלבד. בלי binary, בלי צילומי מסך, בלי שליחה ל-review |

```bash
bundle exec fastlane asc_check
bundle exec fastlane iap_check
bundle exec fastlane iap_prepare
bundle exec fastlane iap_submission_validate
bundle exec fastlane iap_reconcile                      # dry-run
ruby fastlane/test/iap_reconciler_test.rb              # בדיקות offline ל-diff
bundle exec fastlane metadata_pull
PT_CONFIRM_IAP_CEILING=yes bundle exec fastlane build configuration:Release-IAP   # הבנייה שמוכרת
PT_CONFIRM=yes bundle exec fastlane beta skip_build:true   # רק אחרי אישור מפורש; מסרב לבנייה בלי רכישות
```

אף lane לא שולח ל-App Review, לא מפיץ לבודקים חיצוניים ולא משחרר גרסה. אלה פעולות ידניות ב-App Store Connect.
