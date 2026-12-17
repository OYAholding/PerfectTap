# PerfectTap 1.2.1 — הפעלת Push (APNs): ראנבוק לבעלים

מסמך זה הוא רשימת הפעולות שרק **הבעלים** מבצע כדי להדליק Push ב-1.2.1 (שער O7, ראו `docs/push/PUSH_1.2.1.md` §6).
כל השאר כבר מוכן בענף `g/push-on` (מקומי, לא נדחף), כך שההדלקה היא מיזוג שעבר סקירה.

כללי ברזל:
- **אף מפתח או סוד לא נכנס לריפו, לצ'אט או לצילום מסך.** בכל מקום שכתוב `<...>` מכניסים את הערך בעצמכם, ישירות בכלי (טרמינל / Dashboard).
- קובץ ה-`.p8` נשמר רק מחוץ לריפו (מנהל סיסמאות). `scripts/security/check-secret-files.sh` חוסם `.p8` בריפו.
- כל שלב הוא החלטה נפרדת. אם שלב נכשל: עוצרים ומדווחים, לא "מתקנים תוך כדי".

## 0. מה כבר מוכן בענף `g/push-on`

| חלק | מה נעשה |
|---|---|
| iOS | `PT_PUSH_ENABLED = YES` ב-Release וב-Release-IAP. ב-Debug / Debug-StoreKit / Release-IAP-Staging נשאר `NO` (ראו §4: בדיקת מכשיר נעשית עם ארגומנט ההשקה `-PTPushEnabled`, שעובד רק ב-DEBUG). |
| Entitlements | קובץ אחד, `PerfectTap.entitlements`, לכל הקונפיגורציות: `aps-environment = development` (הדפוס הסטנדרטי של חתימה אוטומטית). הבנייה והארכוב נחתמים בזהות פיתוח; ה-export ל-App Store חותם מחדש עם פרופיל ההפצה, שמחליף את הערך ל-`production`. |
| Info.plist | `UIBackgroundModes: [remote-notification]` (נדרש ל-silent challenge). |
| שומרים | `scripts/qa/assert-built-flags.sh`: אם הדגל YES, חייבים remote-notification, וקובץ ה-entitlements של הקונפיגורציה הנבדקת חייב להצהיר `aps-environment = development` (ובאפליקציה חתומה: `production`); אם NO, אסור ששניהם יופיעו. `fastlane build` בודק ב-IPA החתום: דגל YES, background mode, `aps-environment = production`. |
| שרת | מיגרציה חדשה `20261213100000_push_wake_pg_net.sql`: מפעילה `pg_net`, מחברת את `private.push_wake()` ל-`net.http_post` אל `push-dispatch` עם הכותרת `x-push-dispatch-secret`, קוראת URL וסוד **רק** מ-Supabase Vault לפי שם, ורושמת שני cron jobs (dispatch כל דקה כשיש עבודה, sweep יומי). **בלי רשומות Vault היא לא עושה כלום** (חוזרת ל-`pg_notify`). |

### 0.1 תצורה בפועל (נבדק בקוד ובמחשב המקומי, 2026-12-17, ענף `g/push-on`)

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

מסקנה: ה-App ID עוד לא מוכן ל-Push (לפי הראיות המקומיות). §2.1 הוא תנאי למיזוג, ו-§2.1 שלב 6 מאמת אותו.

## 1. Stage 1 — בדיקת ה-runtime המאוחסן (לפני מפתח Apple)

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

הערה: אם הקריאה עם ה-anon JWT מחזירה `401` עם `Invalid JWT` מה-gateway (ולא JSON של הבדיקה), זה אומר שמפתחות ה-legacy כבויים בפרויקט. זה משפיע על §3.5 (ה-bearer) — לרשום ולדווח.

## 2. Apple Developer (הבעלים בלבד)

### 2.1 Capability על ה-App ID
1. https://developer.apple.com/account → **Certificates, Identifiers & Profiles**.
2. **Identifiers** → לבחור `com.perfecttap.app`.
3. בלשונית **Capabilities** לסמן **Push Notifications** (אין צורך ב-"Configure" / תעודות SSL: אנחנו משתמשים במפתח `.p8`).
4. **Save** → באישור "Modify App Capabilities" ללחוץ **Confirm**.
5. Xcode עם חתימה אוטומטית ייצר מחדש את פרופילי הפיתוח/ההפצה בבנייה הבאה. אם Xcode פתוח: Settings → Accounts → הצוות → **Download Manual Profiles** (לא חובה).
6. **אימות (מקומי, בלי סודות):** אחרי בנייה חתומה אחת על המכשיר (Xcode → Run על ה-iPhone) — בטרמינל:
   ```sh
   cd ~/Library/Developer/Xcode/UserData/Provisioning\ Profiles
   for f in *.mobileprovision; do security cms -D -i "$f" > /tmp/pp.plist 2>/dev/null
     echo "$f $(/usr/libexec/PlistBuddy -c 'Print :Entitlements:application-identifier' /tmp/pp.plist) aps=$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:aps-environment' /tmp/pp.plist 2>/dev/null || echo ABSENT)"; done; rm -f /tmp/pp.plist
   ```
   מצופה: פרופיל חדש של `K88C7DPG4C.com.perfecttap.app` עם `aps=development`. אם עדיין `ABSENT` — ה-capability לא נשמר; לחזור לשלב 3. (פרופיל ה-App Store עם `aps=production` נוצר רק ב-`fastlane build` / Archive, §4.1.)

> חשוב: **אין למזג את `g/push-on` לפני שלב זה.** אחרי המיזוג כל בנייה חתומה (גם Debug על מכשיר) דורשת את ה-capability, אחרת החתימה נכשלת.

### 2.2 מפתח APNs (`.p8`)
1. **Keys** → כפתור **+**.
2. Key Name: `PerfectTap APNs`.
3. לסמן **Apple Push Notifications service (APNs)** → **Configure**:
   - Environment: **Sandbox & Production** (Stage 2 משתמש ב-Sandbox, האפליקציה בחנות ב-Production);
   - Key Restriction: **Team Scoped (All Topics)** (אם המסך מציע זאת).
   → **Save** → **Continue** → **Register**.
4. **Download** — אפשר להוריד **פעם אחת בלבד**. הקובץ `AuthKey_<KEY_ID>.p8` נשמר במנהל הסיסמאות, לא בריפו ולא ב-Desktop המסונכרן.
5. לרשום:
   - **Key ID** (10 תווים, מופיע בדף המפתח);
   - **Team ID** (Membership details, למעלה מימין; צריך להתאים ל-`DEVELOPMENT_TEAM` ב-`ios/PerfectTap/project.yml`).

## 3. Supabase (Production, אחרי סקירת המיזוג)

כל הפקודות עם `<PROJECT_REF>` = ה-ref של פרויקט ה-Production (`supabase/.perfecttap-ref`).

### 3.1 בדיקה מקדימה (residual 9)
ב-Dashboard → SQL Editor:
```sql
show log_statement;   -- חייב להיות none או ddl, לא all (אחרת ערכי Vault והסודות ייכנסו ללוגים)
```

### 3.2 מיגרציות
```sh
supabase link --project-ref <PROJECT_REF>
supabase db push --linked --dry-run     # לוודא שמופיעות רק 20261212100000_push_notifications ו-20261213100000_push_wake_pg_net
supabase db push --linked
```
אחרי זה: טבלאות ה-push קיימות, `pg_net` מופעל, שני cron jobs רשומים — **והכול עדיין רדום** כי אין רשומות Vault.

### 3.3 סודות הפונקציה
יוצרים סוד dispatch חדש (64 תווי hex) ושומרים אותו במנהל הסיסמאות:
```sh
openssl rand -hex 32        # להעתיק למנהל הסיסמאות; זה <PUSH_DISPATCH_SECRET>
```
מגדירים (הערכים לא מוצגים על המסך ולא נשמרים בהיסטוריה):
```sh
supabase secrets set --project-ref <PROJECT_REF> APNS_KEY_ID=<KEY_ID> APNS_TEAM_ID=<TEAM_ID> APNS_TOPIC=com.perfecttap.app
supabase secrets set --project-ref <PROJECT_REF> APNS_KEY_P8="$(cat '<נתיב מחוץ לריפו>/AuthKey_<KEY_ID>.p8')"
read -rs PDS && supabase secrets set --project-ref <PROJECT_REF> PUSH_DISPATCH_SECRET="$PDS"; unset PDS
supabase secrets list --project-ref <PROJECT_REF>    # מציג שמות ו-digest בלבד
```
אימות: ברשימה חייבים להופיע **כל** חמשת השמות, באיות הזה בדיוק: `APNS_KEY_P8`, `APNS_KEY_ID`, `APNS_TEAM_ID`, `APNS_TOPIC`, `PUSH_DISPATCH_SECRET` (בנוסף לסודות שכבר קיימים ולסודות `SUPABASE_*` של הפלטפורמה). שם שגוי (למשל `APNS_KEY` במקום `APNS_KEY_P8`) = הפונקציה עונה `503 apns_not_configured` ב-§3.6.
`APNS_TOPIC` הוא ה-bundle id בדיוק: `com.perfecttap.app`.

### 3.4 פריסת הפונקציה
```sh
supabase functions deploy push-dispatch --project-ref <PROJECT_REF>
```
(`verify_jwt = true` לפי `supabase/config.toml`; הפונקציה דורשת בנוסף את `x-push-dispatch-secret`.)

### 3.5 Vault — זה המתג שמדליק את ה-wake
ב-SQL Editor (לא לשמור את השאילתה כ-snippet; להריץ ולמחוק מהעורך):
```sql
select vault.create_secret('https://<PROJECT_REF>.supabase.co/functions/v1/push-dispatch', 'perfecttap_push_dispatch_url');
select vault.create_secret('<PUSH_DISPATCH_SECRET — אותו ערך כמו בסעיף 3.3>', 'perfecttap_push_dispatch_secret');
-- ה-gateway (verify_jwt = true) דורש JWT: ה-legacy anon JWT (ציבורי ממילא; לעולם לא service_role)
select vault.create_secret('<LEGACY_ANON_JWT>', 'perfecttap_push_dispatch_bearer');
```
אם ב-Stage 1 התברר שמפתחות legacy כבויים (`Invalid JWT`): לא ליצור את ה-bearer, ולדווח. החלופה (פריסה עם `--no-verify-jwt`, כשהסוד של הפונקציה נשאר חובה) היא שינוי ב-`config.toml` שדורש סקירה נפרדת.

עדכון ערך קיים (למשל רוטציה של הסוד — לעדכן גם את `PUSH_DISPATCH_SECRET` בסעיף 3.3):
```sql
select vault.update_secret((select id from vault.secrets where name = 'perfecttap_push_dispatch_secret'), '<ערך חדש>');
```

### 3.6 אימות
```sql
select extname, extversion from pg_extension where extname in ('pg_net', 'pg_cron', 'supabase_vault');
select jobname, schedule, command, active from cron.job where jobname like 'perfecttap-push-%';
--   perfecttap-push-dispatch | * * * * *  | select private.push_dispatch_tick()
--   perfecttap-push-sweep    | 41 4 * * * | select private.sweep_push()
select name from vault.secrets where name like 'perfecttap_push_%' order by name;   -- שמות בלבד
select private.push_dispatch_request('dispatch');   -- מחזיר מספר בקשה (NULL = לא מוגדר)
-- אחרי כמה שניות:
select id, status_code, error_msg, left(content::text, 300) from net._http_response order by id desc limit 3;
```
פירוש `status_code`:
| תשובה | משמעות |
|---|---|
| `200` + JSON סיכום (למשל `claimed: 0`) | הכול מחובר |
| `401` + `Invalid JWT` / `Missing authorization header` | ה-gateway: חסר / לא תקין `perfecttap_push_dispatch_bearer` |
| `401` + `not_authorized` | הסוד ב-Vault לא זהה ל-`PUSH_DISPATCH_SECRET` |
| `503` + `server_not_configured` | `PUSH_DISPATCH_SECRET` חסר או קצר מ-32 תווים |
| `503` + `apns_not_configured` | חסר אחד מ-`APNS_KEY_P8` / `APNS_KEY_ID` / `APNS_TEAM_ID` / `APNS_TOPIC` |

### 3.7 מתג כיבוי (בכל רגע)
```sql
delete from vault.secrets where name = 'perfecttap_push_dispatch_url';   -- מיידי: אין יותר קריאות רשת, רק pg_notify
-- אופציונלי: select cron.unschedule('perfecttap-push-dispatch');
```
ההתראות הקיימות נשארות בתור (`push_deliveries`) ואינן נשלחות. החזרה = יצירת הרשומה מחדש (§3.5).

## 4. Stage 2 — בדיקה על מכשיר אמיתי (Sandbox)

תסריט הקבלה המלא עם שני מכשירים ושני חשבונות: `docs/push/PUSH_LOCAL_ACCEPTANCE_1.2.1.he.md` §3.

1. ב-Xcode: סכמת **PerfectTap** → Edit Scheme → Run → Arguments → **Arguments Passed On Launch** → להוסיף `-PTPushEnabled`.
   (Debug מדבר עם Supabase של Production; בלי הארגומנט Push כבוי ב-Debug — כך בדיקות יחידה ו-UI לא נוגעות ב-Push.)
2. להריץ Debug על ה-iPhone של הבעלים (חתימת פיתוח → `aps-environment = development` → APNs Sandbox).
   **רק Debug.** אל תריצו Release / Release-IAP מ-Xcode על מכשיר לבדיקת Push: בנייה כזו חתומה בפיתוח (טוקן Sandbox) אבל מדווחת לשרת `production` (`APNsEnvironment.current` לפי `DEBUG`), ו-APNs יחזיר `BadDeviceToken` → ה-binding יבוטל. Production נבדק רק דרך TestFlight (§4.1).
3. באפליקציה: Settings → **NOTIFICATIONS** → להדליק → לאשר את בקשת ההרשאה של iOS → להדליק קטגוריה (למשל Friend requests).
4. תוך דקה בערך ה-binding צריך לעבור מ-pending ל-active (silent challenge). בדיקה (ללא טוקנים):
   ```sql
   select state, apns_env, created_at, activated_at from private.push_bindings order by created_at desc limit 5;
   select public.push_pop_stats();
   ```
5. מחשבון שני: לשלוח בקשת חברות למשתמש של הבעלים → התראה על מסך הנעילה.
   ```sql
   select purpose, status, attempts, apns_id is not null as has_apns_id, last_reason
     from private.push_deliveries order by id desc limit 5;   -- מצופה: sent + apns_id
   ```
   **קריטריון:** `200` + `apns-id` + התראה שהתקבלה במכשיר.
6. מדידות (§5 במסמך הטכני): throughput מאומת (N שליחות סדרתיות ו-N מקבילות עם טוקן ספק אמיתי) ושיעור ההמרה pending → active (§5 כאן).
7. בסיום: Sign out באפליקציה (מבטל את ה-binding), להסיר את `-PTPushEnabled` מהסכמה.

### 4.1 TestFlight (סביבת Production של APNs)
בנייה עם `fastlane build` (בודקת ב-IPA המיוצא: `PT_PUSH_ENABLED = YES`, remote-notification, `aps-environment = production` — הערך שה-export כתב לפי פרופיל ההפצה, למרות שבקובץ המקור כתוב `development`) → TestFlight → להתקין, להדליק התראות, ולוודא `apns_env = production` ו-`state = active` + התראה אמיתית מבקשת חברות.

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

1. מיזוג `g/push-on` אחרי סקירה (ורק אחרי §2.1).
2. CI: `ios-release-build` מריץ את בדיקת-העצמית של השומר ואת השומר על Release ו-Release-IAP.
3. `fastlane build` → TestFlight (§4.1) → החלטת סף (§5) → הגשה.
4. App Store Connect → App Privacy: **אין סוג נתונים חדש** (טוקן המכשיר משמש לפונקציונליות האפליקציה בלבד).

## 7. נסיגה
- **שרת (מיידי):** §3.7.
- **לקוח:** בנייה עם `PT_PUSH_ENABLED = NO` מחייבת גם להסיר את `aps-environment` מקובצי ה-entitlements ואת `UIBackgroundModes` מ-`project.yml` (השומר דוחה בנייה לא עקבית).
