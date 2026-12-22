# PerfectTap 1.2.1 — הפעלת Push (התראות): מדריך לבעלים

## רשימת סימון (עמוד אחד)

עושים לפי הסדר. אם שלב לא נראה כמו בעמודה "מה אמורים לראות" — **עוצרים ושואלים**, לא מנסים לתקן.
"Claude" = אפשר לבקש מסוכן להכין או להסביר; את הלחיצה, הסוד והאישור נותן רק הבעלים.

| ✔ | # | מה עושים | איפה | מה אמורים לראות | פירוט |
|---|---|---|---|---|---|
| ✅ | 1 | מדליקים **Push Notifications** לאפליקציה. **פעיל, אומת מול Apple 2026-12-22** | אתר Apple Developer | ה-V ליד Push Notifications נשאר אחרי רענון הדף | §2.1 |
| ☐ | 2 | יוצרים מפתח APNs ומורידים קובץ `.p8` **פעם אחת** | אתר Apple Developer | קובץ `AuthKey_XXXXXXXXXX.p8` שמור במנהל הסיסמאות | §2.2 |
| ✅ | 3 | בדיקת שרת זמנית (לא צריך מפתח). **עברה 2026-12-21**, ראו `docs/release/APPROVALS_1.2.1.he.md` | טרמינל | תשובות `403` עם `apns-id` (כאן `403` = הצלחה) | §1 |
| ☐ | 4 | מאשרים שהקוד עבר סקירה ודחיפה | GitHub | ל-PR של `g/integration` יש CI ירוק. המיזוג ל-main בא אחרי בדיקת השרת (`docs/release/RELEASE_AND_DEVICE_PLAN_1.2.1.he.md` שלב 8) | §6 |
| ☐ | 5 | מעדכנים את בסיס הנתונים | טרמינל | שלוש מיגרציות ה-push הותקנו; עדיין **לא** נשלח כלום | §3.1–3.2 |
| ☐ | 6 | מכניסים 5 סודות ומעלים את הפונקציה | טרמינל | חמשת השמות ברשימה, הפונקציה `push-dispatch` קיימת | §3.3–3.4 |
| ☐ | 7 | בודקים שתור הרשת לא פתוח ל-API | טרמינל | `406` ו-`PGRST106` | §3.5 |
| ☐ | 8 | **המתג**: יוצרים 3 רשומות Vault | Supabase SQL Editor | שלושה שמות ברשימה | §3.6 |
| ☐ | 9 | בדיקת חיבור | Supabase SQL Editor | `status_code = 200` | §3.7 |
| ☐ | 10 | שני אייפונים, שני חשבונות — **Debug** | Xcode + מכשירים | התראה "New friend request" על המסך הנעול | §4 |
| ☐ | 11 | שני אייפונים, שני חשבונות — **TestFlight** | מכשירים | אותו דבר, עם `apns_env = production` | §4.1 |
| ☐ | 12 | מחליטים על סף ומשחררים | — | הסף רשום ב-§5 לפני ההגשה | §5–§6 |

**לכבות הכול ברגע אחד (Supabase → SQL Editor):**
```sql
delete from vault.secrets where name = 'perfecttap_push_dispatch_url';
```

**אסור לשתף — לא בצ'אט (גם לא עם Claude), לא בצילום מסך, לא ב-Git, לא במייל:**
- הקובץ `.p8` והתוכן שלו;
- הערך של `PUSH_DISPATCH_SECRET` (אותו ערך נמצא גם ב-Vault);
- מפתחות Supabase מסוג `service_role` / `sb_secret_...` וסיסמת בסיס הנתונים;
- טוקן של מכשיר (רצף ארוך של אותיות וספרות). השאילתות במדריך לא מציגות טוקנים.

**מותר לשתף:** Key ID, ‏Team ID, ‏Bundle ID, קודי תשובה (`200`, `401`), ושמות של סודות (בלי הערך).

### איך לקרוא את המדריך
- `<...>` = מחליפים בערך שלכם, כולל הסוגריים.
- "טרמינל" = האפליקציה Terminal במק. הפקודות רצות מתוך תיקיית הריפו, אלא אם כתוב אחרת.
- גרסת Supabase CLI חייבת להיות `2.119.0` (`supabase --version`). ההודעה "A new version is available" — מתעלמים, לא משדרגים.
- השלבים ב-Apple וב-Supabase נבדקו ב-2026-12-19 מול **התיעוד הרשמי**, לא מול האתרים עצמם (הם דורשים כניסה). אם כפתור נקרא קצת אחרת, מחפשים את השם הקרוב; אם אין כזה — עוצרים ושואלים.

## 0. מצב הקוד

נכון ל-2026-12-19: כל עבודת ה-push, כולל `g/push-final`, נמצאת בענף המקומי `g/integration`. **שום דבר מזה לא נדחף ל-GitHub, לא הותקן ב-Production ולא נשלח ל-Apple.**
גרסת האפליקציה ב-`project.yml` הוכנה ל-`1.2.1` (build 7) בענף המקומי, ומחכה לאישור הבעלים.
הרקע הטכני: `docs/push/PUSH_1.2.1.md` §6 (שער O7).

| חלק | מה נעשה |
|---|---|
| iOS | `PT_PUSH_ENABLED = YES` ב-Release וב-Release-IAP. ב-Debug / Debug-StoreKit / Release-IAP-Staging נשאר `NO` (ראו §4: בדיקת מכשיר נעשית עם ארגומנט ההשקה `-PTPushEnabled`, שעובד רק ב-DEBUG). |
| Entitlements | קובץ אחד, `PerfectTap.entitlements`, לכל הקונפיגורציות: `aps-environment = development` (הדפוס הסטנדרטי של חתימה אוטומטית). הבנייה והארכוב נחתמים בזהות פיתוח; ה-export ל-App Store חותם מחדש עם פרופיל ההפצה, שמחליף את הערך ל-`production`. |
| Info.plist | `UIBackgroundModes: [remote-notification]` (נדרש ל-silent challenge). |
| שומרים | `scripts/qa/assert-built-flags.sh`: אם הדגל YES, חייבים remote-notification, וקובץ ה-entitlements של הקונפיגורציה הנבדקת חייב להצהיר `aps-environment = development` (ובאפליקציה חתומה: `production`); אם NO, אסור ששניהם יופיעו. `fastlane build` בודק ב-IPA החתום: דגל YES, background mode, `aps-environment = production`. |
| שרת | מיגרציה חדשה `20261213100000_push_wake_pg_net.sql`: מפעילה `pg_net`, מחברת את `private.push_wake()` ל-`net.http_post` אל `push-dispatch` עם הכותרת `x-push-dispatch-secret`, קוראת URL וסוד **רק** מ-Supabase Vault לפי שם, ורושמת שתי משימות מתוזמנות. **בלי רשומות Vault אין שום קריאת רשת** (חוזרת ל-`pg_notify`). המשימה היומית כן רצה, בכוונה: היא רק מנקה טבלאות push מקומיות, גם כש-push כבוי. |

### 0.1 תצורה בפועל (נבדק בקוד, 2026-12-18; הפרופילים המקומיים נבדקו ב-2026-12-17)

| פריט | ערך בפועל | איפה |
|---|---|---|
| Bundle ID / Team | `com.perfecttap.app` / `K88C7DPG4C`, חתימה אוטומטית | `ios/PerfectTap/project.yml` |
| `aps-environment` | `development` בקובץ היחיד `PerfectTap.entitlements` (כל 5 הקונפיגורציות, `CODE_SIGN_ENTITLEMENTS`) | `ios/PerfectTap/PerfectTap.entitlements` |
| `UIBackgroundModes` | `[remote-notification]` (Info.plist משותף לכל הקונפיגורציות) | `ios/PerfectTap/Info.plist` |
| `PT_PUSH_ENABLED` | Debug `NO` · Debug-StoreKit `NO` · **Release `YES`** · **Release-IAP `YES`** · Release-IAP-Staging `NO` | `project.yml` |
| סביבת APNs שהאפליקציה מדווחת לשרת | בנייה עם `DEBUG` → `development`; כל בנייה אחרת → `production` (`APNsEnvironment.current`) | `Services/Push/PushModels.swift` |
| בדיקת IPA | `fastlane build`: ‏`PT_PUSH_ENABLED = YES`, ‏remote-notification, ‏`aps-environment = production` ב-IPA המיוצא; ארכוב עם `-allowProvisioningUpdates` (מפתח ASC) | `fastlane/Fastfile` |
| פונקציה | `push-dispatch`, ‏`verify_jwt = true`, דורשת בנוסף כותרת `x-push-dispatch-secret` | `supabase/config.toml` |
| **סודות פונקציה (שמות בלבד)** | `APNS_KEY_P8`, `APNS_KEY_ID`, `APNS_TEAM_ID`, `APNS_TOPIC`, `PUSH_DISPATCH_SECRET` (≥ 32 תווים). את `SUPABASE_URL` ו-`SUPABASE_SECRET_KEY`/`SUPABASE_SERVICE_ROLE_KEY` הפלטפורמה מספקת — **לא** להגדיר | `functions/push-dispatch/index.ts`, `_shared/auth.ts` |
| **רשומות Vault (שמות בלבד)** | `perfecttap_push_dispatch_url` (https בלבד), `perfecttap_push_dispatch_secret` (זהה ל-`PUSH_DISPATCH_SECRET`), `perfecttap_push_dispatch_bearer` (אופציונלי, ל-gateway) | `migrations/20261213100000_push_wake_pg_net.sql` |
| cron | `perfecttap-push-dispatch` (`* * * * *`), `perfecttap-push-sweep` (`41 4 * * *`) — נרשמים במיגרציה | אותה מיגרציה |
| **פרופילים מקומיים** | 3 פרופילים ב-`~/Library/Developer/Xcode/UserData/Provisioning Profiles` (2 של `com.perfecttap.app`: פיתוח ו-App Store, נוצרו 2026-12-04; ו-wildcard). **באף אחד אין `aps-environment`** → ה-capability של Push **לא** היה מופעל על ה-App ID כשנוצרו. אין תיקייה `~/Library/MobileDevice/Provisioning Profiles`. | בדיקה read-only ב-`security cms -D -i` |

עדכון 2026-12-22: ה-capability של Push **פעיל** ב-App ID (נקרא ב-App Store Connect API). הפרופילים המקומיים קודמים להפעלה ומתחדשים בבנייה החתומה.

## 1. בדיקת שרת זמנית (Stage 1, לא צריך מפתח Apple)

מטרה: להוכיח שב-Supabase המאוחסן יש HTTP/2 יוצא ל-APNs ו-WebCrypto תקין. לא צריך מפתח, לא entitlement, לא pg_net.
הבדיקה שולחת רק ל-`api.sandbox.push.apple.com` עם טוקן, topic ומפתח דמה (קוד ה-spike של D0, commit `35789ba`).

```sh
# בתיקייה זמנית מחוץ לריפו
REPO="<נתיב הריפו המקומי>"
P="$(mktemp -d)/apns-probe"; mkdir -p "$P" && cd "$P" && supabase init
mkdir -p supabase/functions/apns-probe
for f in probe.ts apns_jwt.ts; do git -C "$REPO" show 35789ba:spikes/apns-d0/$f > supabase/functions/apns-probe/$f; done
cat > supabase/functions/apns-probe/index.ts <<'EOF'
import { runProbe } from "./probe.ts";
Deno.serve(async (req) => {
  const offline = new URL(req.url).pathname.endsWith("/offline");
  const out = await runProbe({ network: !offline });
  out.where = "hosted supabase edge function";
  return new Response(JSON.stringify(out, null, 2), { headers: { "content-type": "application/json" } });
});
EOF
supabase functions deploy apns-probe --project-ref <PROJECT_REF>
```

הרצה (המפתח הציבורי מסוג legacy anon JWT, מ-Dashboard → Project Settings → API Keys → Legacy API keys → `anon`; **לעולם לא** service_role):

```sh
read -rs ANON_JWT   # מדביקים את ה-anon JWT, לא מוצג
curl -s -H "Authorization: Bearer $ANON_JWT" "https://<PROJECT_REF>.supabase.co/functions/v1/apns-probe" > stage1.json
supabase functions delete apns-probe --project-ref <PROJECT_REF>
unset ANON_JWT
```

מה לרשום מתוך `stage1.json` (הפלט מכיל רק נתוני דמה):
- `runtime.hasCreateHttpClient` (true/false);
- `jwt.check` עבר (WebCrypto ES256 תקין);
- `requests[*].status` = `403` עם `reason` = `MissingProviderToken` / `InvalidProviderToken` ועם `apns-id`: זה **הצלחה** (APNs ענה על HTTP/2);
- אם `hasCreateHttpClient`: `protocolProbe.http2_only` ענה, `http1_only` נכשל.

**החלטה:** עובר → ממשיכים. נכשל (אין h2, egress חסום, שגיאת WebCrypto) → עוצרים; O6 נפתח מחדש (relay / FCM / דחייה), שום דבר לא נבחר אוטומטית.

הערה: אם הקריאה עם ה-anon JWT מחזירה `401` עם `Invalid JWT` מה-gateway (ולא JSON של הבדיקה), זה אומר שמפתחות ה-legacy כבויים בפרויקט. זה משפיע על §3.6 (ה-bearer) — לרשום ולדווח.

## 2. Apple Developer (הבעלים בלבד)

### 2.1 Capability על ה-App ID
1. https://developer.apple.com/account → **Certificates, Identifiers & Profiles**.
2. **Identifiers** → לבחור `com.perfecttap.app` (ואם מופיע כפתור **Edit**, ללחוץ עליו). צריך תפקיד Account Holder או Admin.
   צריך להופיע Bundle ID ‏`com.perfecttap.app` ו-App ID Prefix ‏`K88C7DPG4C`. אם מופיע צוות אחר — מחליפים צוות למעלה מימין.
3. ברשימת **Capabilities** לסמן **Push Notifications**. אם מופיע לידו כפתור "Configure" עם תעודות (Certificates) — **לא ללחוץ**: אנחנו משתמשים במפתח `.p8` ולא בתעודות.
4. **Save** → אם קופץ חלון אישור (בערך "Modify App Capabilities") ללחוץ **Confirm**. האזהרה שפרופילים קיימים יפסיקו להיות תקפים היא צפויה; Xcode יוצר חדשים.
   **בדיקה:** לרענן את הדף ולפתוח שוב את `com.perfecttap.app` — הסימון נשאר.
5. Xcode עם חתימה אוטומטית ייצר מחדש את פרופילי הפיתוח/ההפצה בבנייה הבאה. אם Xcode פתוח: Settings → Accounts → הצוות → **Download Manual Profiles** (לא חובה).
6. **אימות (מקומי, בלי סודות):** אחרי בנייה חתומה אחת על המכשיר (Xcode → Run על ה-iPhone) — בטרמינל:
   ```sh
   cd ~/Library/Developer/Xcode/UserData/Provisioning\ Profiles
   for f in *.mobileprovision; do security cms -D -i "$f" > /tmp/pp.plist 2>/dev/null
     echo "$f $(/usr/libexec/PlistBuddy -c 'Print :Entitlements:application-identifier' /tmp/pp.plist) aps=$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:aps-environment' /tmp/pp.plist 2>/dev/null || echo ABSENT)"; done; rm -f /tmp/pp.plist
   ```
   מצופה: פרופיל חדש של `K88C7DPG4C.com.perfecttap.app` עם `aps=development`. אם עדיין `ABSENT` — ה-capability לא נשמר; לחזור לשלב 3. (פרופיל ה-App Store עם `aps=production` נוצר רק ב-`fastlane build` / Archive, §4.1.)

> חשוב: קובץ ה-entitlements עם Push כבר נמצא ב-`g/integration`, ולכן **כל בנייה חתומה ממנו (גם Debug על מכשיר) תיכשל עד ששלב זה נעשה**. לכן הוא ראשון, ולפני מיזוג ל-`develop/1.2.1` או ל-`main`.

### 2.2 מפתח APNs (`.p8`)
1. **Keys** → כפתור **+**.
2. Key Name: `PerfectTap APNs`. (אם האתר אומר שהגעתם למספר המפתחות המרבי — **לא** למחוק מפתח קיים; לעצור ולשאול.)
3. לסמן **Apple Push Notifications service (APNs)** → **Continue**, ואז **Configure** ליד השירות (בחלק מהמסכים Configure מופיע לפני Continue; הסדר לא משנה):
   - Environment: **Sandbox & Production** (Stage 2 משתמש ב-Sandbox, האפליקציה בחנות ב-Production);
   - Key Restriction: **Team Scoped (All Topics)**.
   אם המסך לא מציע את הבחירות האלה, ממשיכים בלעדיהן ורושמים את זה. אם הוא מציע רק סביבה אחת — עוצרים ושואלים.
   → מאשרים (**Save** / **Confirm** / **Register**, לפי המסך).
4. **Download** — אפשר להוריד **פעם אחת בלבד**. הקובץ `AuthKey_<KEY_ID>.p8` נשמר במנהל הסיסמאות, לא בריפו ולא ב-Desktop המסונכרן.
5. לרשום:
   - **Key ID** (10 תווים, מופיע בדף המפתח);
   - **Team ID**: חייב להיות `K88C7DPG4C` (זה הערך ב-`ios/PerfectTap/project.yml`).
6. **בדיקה:** המפתח מופיע ברשימת **Keys** עם השירות APNs, והקובץ נפתח ממנהל הסיסמאות. זה לא אותו מפתח כמו המפתח של App Store Connect ש-fastlane משתמש בו; לא להחליף ביניהם.

## 3. Supabase (Production, אחרי סקירת המיזוג)

**הדרך הקצרה (מחליפה את 3.3 עד 3.7):** אחרי המיגרציות ופריסת הפונקציה, פקודה אחת. היא יוצרת סוד אקראי, מזינה את הסודות, יוצרת את רשומות ה-Vault ועושה קריאת בדיקה. אם התשובה אינה `200`, היא מכבה את Push שוב.
```sh
scripts/release/push-enable.sh check                                                  # קריאה בלבד
PT_CONFIRM_PRODUCTION=yes scripts/release/push-enable.sh on '<נתיב>/AuthKey_<KEY_ID>.p8'
PT_CONFIRM_PRODUCTION=yes scripts/release/push-enable.sh off                          # כיבוי מיידי
```
`200` לא מוכיח שהמפתח של Apple תקין. ההוכחה היא התראה אמיתית בין שני מכשירים (§4).

כל הפקודות עם `<PROJECT_REF>` = ה-ref של פרויקט ה-Production (`supabase/.perfecttap-ref`).

### 3.1 בדיקה מקדימה (residual 9)
ב-Dashboard → SQL Editor:
```sql
show log_statement;   -- חייב להיות none או ddl, לא all (אחרת ערכי Vault והסודות ייכנסו ללוגים)
```

### 3.2 מיגרציות
```sh
scripts/release/upgrade-1.2.1.sh preflight    # קריאה בלבד
scripts/release/upgrade-1.2.1.sh backup       # גיבוי מוצפן; קריאה בלבד בשרת
scripts/release/rehearse-1.2.1.sh <הקובץ>     # חזרה גנרלית מקומית, בלי רשת
PT_CONFIRM_PRODUCTION=yes scripts/release/upgrade-1.2.1.sh apply
```
הכלי מסרב להמשיך אם זה לא פרויקט PerfectTap, אם אין גיבוי מהשעתיים האחרונות שעבר את החזרה הגנרלית, אם ממתינה מיגרציה שאינה אחת מהחמש, אם תוכן הקבצים שונה ממה שנסקר, או אם כבר יש רשומות Push ב-Vault. אם הוא נעצר באמצע: `ROLLBACK_1.2.1.he.md`. `apply` מצלם את מצב השחקנים, מריץ את המיגרציות ובודק את הנתונים.
הרשימה המלאה, ורק היא:
`20261210100000_avatar_ownership` · `20261211100000_economy_event_status` · `20261212100000_push_notifications` · `20261213100000_push_wake_pg_net` · `20261220100000_push_first_enable`.
השתיים הראשונות לא קשורות ל-push ומותקנות יחד עם השאר.
לא להשתמש כאן ב-`scripts/deploy-supabase.sh --apply`: הוא מעדכן גם פונקציות והגדרות התחברות.

אחרי זה: טבלאות ה-push קיימות, `pg_net` מופעל, שתי משימות מתוזמנות רשומות — **ועדיין אין שום קריאת רשת**, כי אין רשומות Vault. המשימה היומית רצה כבר עכשיו על טבלאות ריקות; זה תקין.

### 3.3 סודות הפונקציה
יוצרים סוד dispatch חדש (64 תווי hex) ושומרים אותו במנהל הסיסמאות:
```sh
openssl rand -hex 32 | tr -d "\n" | pbcopy   # לא מוצג; מדביקים מיד במנהל הסיסמאות. זה <PUSH_DISPATCH_SECRET>
```
מזינים את חמשת הסודות. הכלי לא מציג אותם, לא כותב אותם לדיסק ולא מעביר אותם בשורת הפקודה:
```sh
scripts/release/push-secrets.sh '<נתיב מחוץ לריפו>/AuthKey_<KEY_ID>.p8'                             # בדיקת הקובץ בלבד, לא שולח כלום
PT_CONFIRM_PRODUCTION=yes scripts/release/push-secrets.sh '<נתיב מחוץ לריפו>/AuthKey_<KEY_ID>.p8'   # מבקש את סוד ה-dispatch ושולח
```
אימות: ברשימה חייבים להופיע **כל** חמשת השמות, באיות הזה בדיוק: `APNS_KEY_P8`, `APNS_KEY_ID`, `APNS_TEAM_ID`, `APNS_TOPIC`, `PUSH_DISPATCH_SECRET` (בנוסף לסודות שכבר קיימים ולסודות `SUPABASE_*` של הפלטפורמה). שם שגוי (למשל `APNS_KEY` במקום `APNS_KEY_P8`) = הפונקציה עונה `503 apns_not_configured` ב-§3.7.
`APNS_TOPIC` הוא ה-bundle id בדיוק: `com.perfecttap.app`.

### 3.4 פריסת הפונקציה
```sh
supabase functions deploy push-dispatch --project-ref <PROJECT_REF>
```
(`verify_jwt = true` לפי `supabase/config.toml`; הפונקציה דורשת בנוסף את `x-push-dispatch-secret`.)

### 3.5 בדיקה: תור הרשת לא פתוח ל-API
הסוד של הפונקציה עובר לרגע בטבלה `net.http_request_queue` בתוך בסיס הנתונים, עד שהבקשה נשלחת. ההרחבה `pg_net` פותחת את הטבלה לכל תפקיד SQL, והבעלים שלה הוא `supabase_admin` — לכן המיגרציה שלנו **לא יכולה** לסגור אותה (נבדק מקומית). מה שמגן בפועל: השחקנים מגיעים רק דרך ה-API, והסכמה `net` לא פתוחה בו. מוודאים שזה נכון גם ב-Production, **לפני** שיוצרים את רשומות ה-Vault:
```sh
read -r PUB   # מדביקים את ה-publishable key (sb_publishable_..., ציבורי; מופיע גם ב-project.yml)
for t in http_request_queue _http_response; do
  curl -s -w ' HTTP %{http_code}\n' "https://<PROJECT_REF>.supabase.co/rest/v1/$t?select=id" -H "apikey: $PUB" -H 'Accept-Profile: net'
done; unset PUB
```
**מצופה בשתי השורות:** `PGRST106` ו-`HTTP 406`. אם מתקבל `200` (אפילו `[]`) — לא ממשיכים: ב-Dashboard, בהגדרות ה-Data API, ברשימת הסכמות החשופות צריכות להיות רק `public` ו-`graphql_public`.

למידע בלבד, מי יכול לקרוא ברמת ה-SQL:
```sql
select r as role, t as tbl, has_table_privilege(r, t, 'SELECT') as can_read
  from unnest(array['anon', 'authenticated']) r, unnest(array['net.http_request_queue', 'net._http_response']) t;
```
`true` הוא הערך הצפוי ב-Supabase, ולא תקלה כל עוד הבדיקה הקודמת נתנה `406`. לא להוסיף את `net` לסכמות החשופות, לעולם.
אם הסוד דלף בכל זאת: הוא מאפשר רק "להעיר" את המשלח, לא לקרוא נתונים ולא לכתוב התראה. מחליפים אותו (§7).

### 3.6 Vault — זה המתג שמדליק את השליחה
ב-SQL Editor (לא לשמור את השאילתה כ-snippet; להריץ ולמחוק מהעורך):
```sql
select vault.create_secret('https://<PROJECT_REF>.supabase.co/functions/v1/push-dispatch', 'perfecttap_push_dispatch_url');
select vault.create_secret('<PUSH_DISPATCH_SECRET — אותו ערך כמו בסעיף 3.3>', 'perfecttap_push_dispatch_secret');
-- ה-gateway (verify_jwt = true) דורש JWT: ה-legacy anon JWT (ציבורי ממילא; לעולם לא service_role)
select vault.create_secret('<LEGACY_ANON_JWT>', 'perfecttap_push_dispatch_bearer');
```
**תלות שצריך לזכור:** ‏Supabase הודיעה שהיא מוציאה משימוש את מפתחות ה-legacy (`anon`, ‏`service_role`) בתחילת 2027. המפתח ממשיך לעבוד עד שמכבים אותו ב-Settings → API Keys. **כיבוי שלו יעצור את ההתראות** (‏`401 Invalid JWT` ב-§3.7). לפני כיבוי צריך לעבור לפריסה בלי בדיקת ה-gateway, כמתואר בשורה הבאה.

אם ב-Stage 1 התברר שמפתחות legacy כבויים (`Invalid JWT`): לא ליצור את ה-bearer, ולדווח. החלופה (פריסה עם `--no-verify-jwt`, כשהסוד של הפונקציה נשאר חובה) היא שינוי ב-`config.toml` שדורש סקירה נפרדת.

עדכון ערך קיים (למשל רוטציה של הסוד — לעדכן גם את `PUSH_DISPATCH_SECRET` בסעיף 3.3):
```sql
select vault.update_secret((select id from vault.secrets where name = 'perfecttap_push_dispatch_secret'), '<ערך חדש>');
```

### 3.7 אימות
```sql
select extname, extversion from pg_extension where extname in ('pg_net', 'pg_cron', 'supabase_vault');
select jobname, schedule, command, active from cron.job where jobname like 'perfecttap-push-%';
--   perfecttap-push-dispatch | * * * * *  | select private.push_dispatch_tick()
--   perfecttap-push-sweep    | 41 4 * * * | select private.push_daily_sweep()
select name from vault.secrets where name like 'perfecttap_push_%' order by name;   -- שמות בלבד
select private.push_dispatch_request('dispatch');   -- מחזיר מספר בקשה (NULL = לא מוגדר)
-- אחרי כמה שניות:
select id, status_code, error_msg, left(content::text, 300) from net._http_response order by id desc limit 3;
```
פירוש `status_code`:
| תשובה | משמעות |
|---|---|
| `200` + JSON סיכום (למשל `claimed: 0`) | החיבור מבסיס הנתונים לפונקציה תקין. **זה עוד לא מוכיח שהמפתח של Apple נכון:** בלי התראה בתור הפונקציה לא פונה ל-Apple. ההוכחה היא התראה אמיתית בסעיף 4 |
| `500` + `dispatch_failed` | בדרך כלל `.p8` פגום. מזינים שוב את הסודות (§3.3) |
| `401` + `Invalid JWT` / `Missing authorization header` | ה-gateway: חסר / לא תקין `perfecttap_push_dispatch_bearer` |
| `401` + `not_authorized` | הסוד ב-Vault לא זהה ל-`PUSH_DISPATCH_SECRET` |
| `503` + `server_not_configured` | `PUSH_DISPATCH_SECRET` חסר או קצר מ-32 תווים |
| `503` + `apns_not_configured` | חסר אחד מ-`APNS_KEY_P8` / `APNS_KEY_ID` / `APNS_TEAM_ID` / `APNS_TOPIC` |

### 3.8 מתג כיבוי (בכל רגע)
```sql
delete from vault.secrets where name = 'perfecttap_push_dispatch_url';   -- מיידי: אין יותר קריאות רשת, רק pg_notify
-- בדיקה: מצופה NULL
select private.push_dispatch_request('dispatch');
```
ההתראות הקיימות נשארות בתור (`push_deliveries`) ואינן נשלחות; התראה שכבר הגיעה ל-Apple לא ניתנת לביטול. הניקוי היומי ממשיך לרוץ, בכוונה: הוא מוחק קודים חד-פעמיים שפגו ורשומות ישנות, בלי רשת. **לא** לבטל את `perfecttap-push-sweep`.
**אחרי העצירה המהירה מריצים גם את פקודה א׳** ב-`docs/release/ROLLBACK_1.2.1.he.md`, אחרת התראות ישנות יישלחו כשמדליקים שוב.
החזרה = יצירת רשומת ה-URL מחדש (השורה הראשונה ב-§3.6), ואז פקודה ג׳ באותו מסמך.

## 4. בדיקה בשני מכשירים

צריך: שני אייפונים (**A** ו-**B**), שני חשבונות במשחק עם שם משתמש (**חשבון 1** ב-A, **חשבון 2** ב-B). בשניהם: אינטרנט, בלי Focus / נא לא להפריע, בלי Low Power Mode, ולא לסגור את האפליקציה בהחלקה למעלה.

עושים את כל הבדיקה פעמיים, קודם Debug ואז TestFlight. אלה שני עולמות נפרדים אצל Apple:

| | Debug (§4) | TestFlight (§4.1) |
|---|---|---|
| איך מתקינים | Xcode → Run, בכבל | אפליקציית TestFlight |
| Push דולק? | רק עם הארגומנט `-PTPushEnabled` **ורק כשההפעלה היא מתוך Xcode**; פתיחה מהאייקון = Push כבוי | תמיד זמין |
| `apns_env` בשאילתה | `development` | `production` |
| בסיס הנתונים | **Production** (אותם חשבונות אמיתיים) | Production |
| מה זה מוכיח | מפתח, סודות, שרת ואפליקציה עובדים יחד | החתימה לחנות נכונה |

שתי ההתקנות הן אותה אפליקציה (`com.perfecttap.app`), ואחת מחליפה את השנייה. במעבר ביניהן: קודם **Sign out**, אחר כך מתקינים, נכנסים שוב ומדליקים Push מחדש.

התסריט המלא (18 צעדים): `docs/push/PUSH_LOCAL_ACCEPTANCE_1.2.1.he.md` §3. הליבה:

1. ב-Xcode: סכמת **PerfectTap** → Edit Scheme → Run → Arguments → **Arguments Passed On Launch** → להוסיף `-PTPushEnabled`.
   (Debug מדבר עם Supabase של Production; בלי הארגומנט Push כבוי ב-Debug — כך בדיקות יחידה ו-UI לא נוגעות ב-Push.)
2. להריץ על A ועל B, כל אחד מחובר ל-Xcode (חתימת פיתוח → `aps-environment = development` → APNs Sandbox).
   להשאיר את שתי ההרצות פעילות ב-Xcode עד סוף הבדיקה, ולשלוח את האפליקציה לרקע עם מסך הבית.
   **רק Debug.** אל תריצו Release / Release-IAP מ-Xcode על מכשיר לבדיקת Push: בנייה כזו חתומה בפיתוח (טוקן Sandbox) אבל מדווחת לשרת `production` (`APNsEnvironment.current` לפי `DEBUG`), ו-APNs יחזיר `BadDeviceToken` → ה-binding יבוטל. Production נבדק רק דרך TestFlight (§4.1).
3. בשני המכשירים: Settings → **NOTIFICATIONS** → להדליק **Push Notifications** → **Allow** בחלון של iOS. ארבע הקטגוריות נדלקות יחד בפעם הראשונה; **Show names on Lock Screen** נשאר כבוי.
   מצופה: חלון ההרשאה מופיע רק אחרי ההדלקה. בזמן שהוא פתוח המתג לא מוצג; אחרי Allow הוא דולק. אם נבחר Don't Allow: כבוי, עם "Notifications are off for PerfectTap in iOS Settings."; מתקנים ב-iOS Settings → PerfectTap → Notifications.
4. תוך דקה בערך ה-binding צריך לעבור מ-pending ל-active (silent challenge). בדיקה (ללא טוקנים):
   ```sql
   select state, apns_env, created_at, activated_at from private.push_bindings order by created_at desc limit 5;
   select public.push_pop_stats();
   ```
5. לנעול את A. מ-B לשלוח בקשת חברות לחשבון 1 → על המסך הנעול של A: **New friend request**. הקשה עליה פותחת את כרטיס הבקשה. אחר כך הפוך: B נעול, A שולח הזמנה לדו-קרב → **You have a new duel invitation**.
   ```sql
   select purpose, status, attempts, apns_id is not null as has_apns_id, last_reason
     from private.push_deliveries order by id desc limit 5;   -- מצופה: sent + apns_id
   ```
   **עבר** = `status = sent`, ‏`has_apns_id = true`, וההתראה נראתה בשני הכיוונים. `sent` בלי התראה במכשיר: לבדוק Focus והגדרות iOS, ולדווח.
   פרטיות: A עושה Sign out, נכנס לחשבון אחר, ו-B שולח שוב לחשבון 1 → ב-A לא מגיע כלום.
6. מדידות (§5 במסמך הטכני): throughput מאומת (N שליחות סדרתיות ו-N מקבילות עם טוקן ספק אמיתי) ושיעור ההמרה pending → active (§5 כאן).
7. בסיום: Sign out בשני המכשירים (מבטל את ה-binding), להסיר את `-PTPushEnabled` מהסכמה.

### 4.1 TestFlight (סביבת Production של APNs)
```sh
PT_CONFIRM_IAP_CEILING=yes bundle exec fastlane build configuration:Release-IAP                                # בנייה ובדיקות, בלי העלאה
PT_CONFIRM=yes bundle exec fastlane beta skip_build:true                                                       # העלאה, לבודקים פנימיים בלבד
```
(**חייבים `Release-IAP`**: זו הבנייה שמוכרת, כמו 1.2.0. `fastlane build` בלי הפרמטר בונה גרסה בלי רכישות, ואסור להגיש אותה: היא תסיר את הרכישות מהאפליקציה החיה.) מצופה בסוף הראשונה: `IPA 1.2.1 (...)`. אחר כך מתקינים מ-TestFlight על A ועל B וחוזרים על צעדים 3–5, בלי Xcode ובלי ארגומנט.

מה קורה: הבנייה עם `fastlane build` (בודקת ב-IPA המיוצא: `PT_PUSH_ENABLED = YES`, remote-notification, `aps-environment = production` — הערך שה-export כתב לפי פרופיל ההפצה, למרות שבקובץ המקור כתוב `development`) → TestFlight → להתקין, להדליק התראות, ולוודא `apns_env = production` ו-`state = active` + התראה אמיתית מבקשת חברות.

> איך זה עובד: הארכוב נחתם בזהות פיתוח ולכן הקובץ אומר `development`. ה-export (`export_method: app-store`, חתימה אוטומטית) חותם מחדש עם פרופיל ההפצה, שבו `aps-environment = production`. לא אומת מקומית (אין חתימה בסביבת הסוכן): הבנייה החתומה הראשונה היא האימות. אם `fastlane build` נכשל בבדיקה `IPA aps-environment=... expected "production"`, או ב-"Provisioning profile ... doesn't match ... aps-environment", לעצור ולדווח — לא לשנות את קובץ ה-entitlements ידנית.

## 5. החלטת סף: שיעור ההמרה pending → active

ה-binding פעיל רק אחרי שה-silent push הגיע והאפליקציה אישרה את ה-nonce. iOS מגביל silent pushes (Low Power Mode, force-quit, תקציב), ולכן חלק מהמכשירים יישארו pending (לא יקבלו כלום) עד הפעלה מאוחרת יותר.

מדידה (על TestFlight ובשבוע הראשון; רק רישומים בני 24 שעות לפחות):
```sql
select count(*) as registrations,
       round(100.0 * count(*) filter (where activated_at <= created_at + interval '10 minutes') / nullif(count(*), 0), 1) as pct_10m,
       round(100.0 * count(*) filter (where activated_at <= created_at + interval '24 hours')   / nullif(count(*), 0), 1) as pct_24h
  from private.push_bindings
 where created_at between now() - interval '14 days' and now() - interval '24 hours';
```

הצעה (הבעלים מחליט ורושם את הסף **לפני** השחרור):
| תוצאה (n ≥ 20) | החלטה מוצעת |
|---|---|
| `pct_24h ≥ 90%` ו-`pct_10m ≥ 70%` | לשחרר כמו שזה |
| `pct_24h` בין 70% ל-90% | לשחרר, לעקוב שבועית עם `push_pop_stats()`; שיפור ניסיונות challenge נוספים ל-1.2.2 |
| `pct_24h < 70%` | לא לשחרר את Push ב-1.2.1 בלי החלטה מפורשת (משתמשים ידליקו התראות ולא יקבלו כלום) |

הסף שנבחר: `pct_24h ≥ ____%`, `pct_10m ≥ ____%`, גודל מדגם `n ≥ ____` (תאריך: ________).

## 6. שחרור

1. אחרי סקירה ואישור הבעלים `g/integration` נדחף וממוזג דרך PR (ורק אחרי §2.1).
2. CI: `ios-release-build` מריץ את בדיקת-העצמית של השומר ואת השומר על Release ו-Release-IAP.
3. `fastlane build` → TestFlight (§4.1) → החלטת סף (§5) → הגשה.
4. App Store Connect → App Privacy: טוקן המכשיר נשמר בשרת ומקושר לחשבון. Apple לא אומרת במפורש לאיזה סוג הוא שייך; ההצהרה המחמירה היא להוסיף את המטרה **App Functionality** ל-**Device ID** שכבר מוצהר (Linked). אין סוג נתונים חדש. ראו `docs/APP_PRIVACY_DECLARATION.he.md`.

## 7. נסיגה ותקלות

| מצב | מה עושים |
|---|---|
| משהו לא תקין, רוצים לעצור עכשיו | §3.8. עובד מיד לכל המשתמשים, בלי גרסה חדשה. המשחק ממשיך לעבוד והזמנות מופיעות בתוך האפליקציה |
| ה-`.p8` דלף או אבד | Apple Developer → **Keys** → המפתח → **Revoke**; יוצרים חדש (§2.2) ומעדכנים `APNS_KEY_P8` ו-`APNS_KEY_ID` (§3.3). בין לבין לא נשלחות התראות |
| `PUSH_DISPATCH_SECRET` דלף | ערך חדש ב-§3.3, ומיד אותו ערך ב-Vault (`vault.update_secret`, ‏§3.6), ואז §3.7 |
| רוצים להסיר Push מהאפליקציה | גרסה חדשה: `PT_PUSH_ENABLED = NO`, וגם להסיר `aps-environment` מ-`PerfectTap.entitlements` ו-`UIBackgroundModes` מ-`project.yml`. משימה של מפתח; גם הבדיקה ב-`fastlane build` דורשת היום `YES` |

לא מבטלים את המיגרציות ולא מוחקים טבלאות: הכיבוי ב-§3.8 מספיק.
לא מכבים את ה-capability ב-Apple כל עוד גרסה עם Push בחנות או בבנייה.
