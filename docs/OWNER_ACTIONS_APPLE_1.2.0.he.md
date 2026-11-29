# PerfectTap 1.2.0 — פעולות בעלים מול Apple (לפי סדר ביצוע)

> הוכן ב-29.11.2026 (Agent E). מקורות ונימוקים: `docs/APPLE_SUBMISSION_1.2.0.md`.
> **לעולם לא לשלוח בצ'אט** סיסמאות, קודי אימות, מפתחות (`.p8`), סודות, מספרי בנק או מספרי מס. כל אלה מוזנים רק באתרים של Apple ושל Supabase.
> הקישורים הישירים נכונים לממשק הנוכחי. אם קישור לא נפתח, נווטו לפי הנתיב שמופיע לצידו.

## סדר העבודה בקצרה
1. **היום, כי זה לוקח ימים:** הסכם Paid Apps ← בנק ← מס (שלבים 1–3).
2. בזמן ההמתנה: Sandbox Tester ו-Sign in with Apple (שלבים 4–5).
3. אחרי פריסת השרת לייצור (G7/G8): כתובות ASSN V2 (שלב 6).
4. לפני ההגשה: App Privacy, דירוג גיל והצפנה (שלבים 7–8).

---

## שלב 1 — הסכם Paid Apps (ארוך טווח, להתחיל ראשון)
- **מי:** רק בעל החשבון (Account Holder).
- **תנאי מקדים:** אין.
- **מה זה פותח:**
  - יצירת 9 מוצרי ה-IAP ובדיקתם ב-Sandbox.
  - רכישות בזמן App Review. לפי Apple: "Paid In-App Purchases won't function in review until this agreement is active."

1. היכנסו ל-<https://appstoreconnect.apple.com/business> (נתיב: App Store Connect ← **Business**).
2. בלשונית **Agreements**, בשורה **Paid Apps**, לחצו **View and Agree to Terms**.
3. קראו את ההסכם ואשרו. זו פעולה משפטית, ורק אתם מבצעים אותה.
4. **בדיקה:** הסטטוס עובר ל-Pending User Info עד שמשלימים בנק ומס, אחר כך ל-Processing, ובסוף ל-**Active**. רק Active נחשב.

## שלב 2 — פרטי בנק
- **תנאי מקדים:** שלב 1 נחתם.
- **מה זה פותח:** הפעלת ההסכם ותשלומים מ-Apple.

1. באותו עמוד Business, בשורה Paid Apps, תחת **Bank Account**, לחצו **Add** (או **Set Up**).
2. הזינו את פרטי חשבון הבנק של OYA **ישירות בטופס של Apple**. לא בצ'אט ולא בקובץ בריפו.
3. **בדיקה:** הבנק מופיע עם סטטוס תקין, וההסכם ממשיך ל-Processing.

## שלב 3 — טפסי מס
- **תנאי מקדים:** שלב 1 נחתם.
- **מה זה פותח:** הפעלת ההסכם. בלי טופס U.S. tax ההסכם נשאר Pending User Info.

1. באותו עמוד, תחת **Tax Forms**, לחצו **Set Up Tax Forms**.
2. מלאו את טופס ה-U.S. (לישות לא-אמריקאית בדרך כלל W-8BEN-E), ואת טפסי המדינות שהמערכת מבקשת.
   - אם אינכם בטוחים איזה טופס מתאים, היוועצו ברואה החשבון. אני לא נותן ייעוץ מס.
3. **בדיקה:** אחרי בנק ומס, ההסכם עובר ל-Processing ואחר כך ל-**Active**. זה יכול לקחת כמה ימים.
4. כשהסטטוס Active, עדכנו את ה-Lead. הוא יסמן את Agreements כ-Passed בלדג'ר.

---

## שלב 4 — יצירת Sandbox Tester (לבדיקות במכשיר)
- **תנאי מקדים:** אין. יוצרים כבר עכשיו. רכישות בפועל יעבדו רק אחרי שלב 1.
- **מה זה פותח:** בדיקת רכישות במכשיר ובדיקת G-ECON מול Sandbox של ייצור.

1. היכנסו ל-<https://appstoreconnect.apple.com/access/users/sandbox> (נתיב: **Users and Access** ← **Sandbox** ← **+**). בפעם הראשונה הכפתור נקרא **Create Test Accounts**.
2. מלאו שם פרטי ושם משפחה.
3. הזינו אימייל **שאף פעם לא שימש כ-Apple Account**. אפשר כתובת עם `+`, למשל `<כתובת>+pt1@<דומיין>`.
4. בחרו סיסמה חזקה. **אל תשלחו אותה לאף אחד**, ושמרו אותה במנהל הסיסמאות.
5. בחרו מדינה, למשל United States, כדי שהמחירים יופיעו בדולר כמו ב-catalog.
6. לחצו **Create**.
7. **שימוש באייפון:** הגדרות ← **Developer** ← **Sandbox Apple Account** ← Sign In.
   - לפי Apple, אפליקציות מ-TestFlight רצות תמיד ב-Sandbox.

## שלב 5 — Sign in with Apple (נדרש לחבילות המטבעות)
- **תנאי מקדים:** גישה ל-Apple Developer ול-Supabase Dashboard.
- **מה זה פותח:** חבילות מטבעות (נדרשת התחברות לפני רכישה ראשונה), G5.

**חשוב:** האפליקציה משתמשת בזרימה **נייטיב בלבד** (ID token).
לפי Supabase: "If you're building a native app only, you do not need to configure the OAuth settings."
לכן **לא צריך Services ID ולא מפתח/סוד** כרגע. הם נדרשים רק אם בעתיד תהיה התחברות דרך האתר, ואז צריך לחדש את הסוד כל 6 חודשים.

1. <https://developer.apple.com/account/resources/identifiers/list> (נתיב: Certificates, Identifiers & Profiles ← **Identifiers**).
   - פתחו את `com.perfecttap.app` ווודאו ש-**Sign in with Apple** מסומן.
   - אם אינו מסומן: סמנו ← **Save**. ייתכן שיידרש build חדש עם provisioning מעודכן; עדכנו את ה-Lead.
2. <https://supabase.com/dashboard/project/pgvtaotdyspwnpqtxpju/auth/providers> ← **Apple**:
   - הפעילו (**Enable**).
   - בשדה **Client IDs** הזינו `com.perfecttap.app`.
   - את שדות ה-OAuth (Secret Key) השאירו ריקים.
   - לחצו **Save**.
   - **לבצע רק אחרי אישור ה-Lead לשלב G5**, כי זה שינוי בפרויקט הייצור.
3. באותו Dashboard: **Authentication ← Sign In / Providers** (או Settings): ודאו ש-**Allow manual linking** פעיל. האפליקציה מקשרת את Apple לחשבון האורח הקיים.
4. **אם בעתיד תרצו התחברות web:** Identifiers ← **+** ← Services ID; ואז Keys ← **+** ← Sign in with Apple.
   - את הסוד מזינים **רק** ב-Supabase Dashboard.
   - לא ב-git, ולא ב-`config.toml` (שם הוא נשאר `env(...)`).
5. **בדיקה:** במכשיר עם build ה-RC: SHOP ← BUY COINS ← בחירת חבילה ← Sign in with Apple ← חזרה למסך הרכישה.

---

## שלב 6 — App Store Server Notifications V2 (ייצור + Sandbox)
- **תנאי מקדים:** פונקציית `app-store-notifications` פרוסה בייצור (G7/G8, באישורכם), עם `APPLE_ENABLED_ENVIRONMENTS=Production,Sandbox`.
- **מה זה פותח:**
  - טיפול בהחזרים (refund) וביטולים בזמן אמת.
  - חלק משער G5.
  - נדרש לפני הגשה.

1. <https://appstoreconnect.apple.com/apps/6760975737/distribution/info> (נתיב: Apps ← PerfectTap! ← **General ← App Information** ← גלילה ל-**App Store Server Notifications**).
2. תחת **Production Server URL** לחצו **Set Up URL** והזינו:
   `https://pgvtaotdyspwnpqtxpju.supabase.co/functions/v1/app-store-notifications`
   ובחרו **Version 2**.
3. תחת **Sandbox Server URL** הזינו **אותה כתובת**, Version 2.
   - Apple מתירה כתובת זהה לשתי הסביבות.
   - אם משאירים Sandbox ריק, Apple שולחת את שתיהן ל-Production.
4. לחצו **Save**.
5. **בדיקה:** בקשו מה-Lead לשלוח test notification. הוא נשלח דרך ה-API ולא מכאן.
   - ודאו בלוגים של Supabase שהתקבל ונרשם עם `environment` נכון.

---

## שלב 7 — App Privacy: הוספת Purchases
- **תנאי מקדים:** אין. לבצע **לפני ההגשה**, ורצוי קרוב לשחרור.
  - השאלון חל על כל האפליקציה ומתפרסם מיד ב-Publish, בלי טיוטה.
- **מה זה פותח:** הצהרת פרטיות מדויקת ל-1.2.0. השרת שומר מזהי עסקה, מוצר, סביבה, זמנים ומזהה חשבון.

1. <https://appstoreconnect.apple.com/apps/6760975737/distribution/privacy> (נתיב: Apps ← PerfectTap! ← **App Privacy**) ← **Edit** ליד Data Types.
2. סמנו **Purchases ← Purchase History**. ההגדרה של Apple: "An account's or individual's purchases or purchase tendencies".
3. **Purpose:** App Functionality בלבד.
4. **Linked to the user:** Yes. **Used for tracking:** No.
5. **אל תשנו** את 11 הסוגים הקיימים (`docs/APP_PRIVACY_DECLARATION.he.md`).
   - שימו לב: ב-ASC השאלה Linked נשמרת לכל מטרה בנפרד. בדקו שה-Purchase History נשמר כ-Linked.
6. **Publish**.
7. **בדיקה:** בדף החנות, "Data Linked to You" כולל **Purchases**.

## שלב 8 — דירוג גיל והצפנה (אישור בלבד)
- **תנאי מקדים:** גרסה 1.2.0 קיימת ב-ASC (נוצרת בשלב ההגשה).
- **מה זה פותח:** הגשה.

1. **דירוג גיל:** App Information ← **Age Rating** ← **Edit**. ודאו שהתשובות נשארות כמו ב-14.11.2026:
   - User-Generated Content = Yes
   - Messaging and Chat = No
   - Advertising = Yes
   - Parental Controls / Age Assurance = No
   - Unrestricted Web Access = No
   - כל תיאורי התוכן = None
   - הדירוג הצפוי: **4+**.
   - קניות בתוך האפליקציה **לא** משנות את הדירוג, אבל החנות מציגה "In-App Purchases" אוטומטית.
2. **הצפנה (Export Compliance):** אין מה למלא. ה-build מצהיר `ITSAppUsesNonExemptEncryption = false`, ולכן השאלה נענית אוטומטית לכל build.
   - אם ASC בכל זאת שואל: האפליקציה משתמשת רק בהצפנה של מערכת ההפעלה (HTTPS).

---

## בסוף: מה אתם מאשרים במפורש (ה-Lead מבצע, ורק אחרי "כן" מכם)
| פעולה | שער |
|---|---|
| יצירת 9 ה-IAP במחירים מה-catalog (בלתי הפיך) | G3/G4, אחרי שלב 1 |
| יצירת גרסה 1.2.0, העלאת build, `metadata_push` | הגשה |
| הגשה ל-App Review עם 9 ה-IAP מצורפים, **Manual release** ו-**Phased release** | הגשה |
| פתיחת `sales_enabled[Production]` ולחיצה על **Release** | שחרור |
