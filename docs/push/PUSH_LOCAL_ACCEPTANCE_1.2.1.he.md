# PerfectTap 1.2.1 — קבלת Push מקומית (ללא APNs אמיתי)

מצב: מוזג ל-`g/integration` (מקומי, לא נדחף); השלמות 2026-12-18 בענף `g/push-final` — תוצאות ב-`PUSH_1.2.1.md` §8.5.
הטבלאות כאן: הרצה מ-2026-12-17 בענף `g/push-on`. לוגים: `/Users/ohavasus/Desktop/PerfectTap!/Xcode/g-1.2.1/push/logs/`.

**מה זה מוכיח:** לוגיקת הלקוח (Swift, עם fakes של iOS ו-backend), לוגיקת השרת (pgTAP על stack מקומי מבודד בפורטים 558xx) והמשלח (Deno, APNs מדומה מקומי).
**מה זה לא מוכיח:** שהתראה אמיתית מגיעה ממכשיר למכשיר. זה דורש את §3.

## 1. סיכום הרצות

| חבילה | פקודה / סקריפט | תוצאה | לוג |
|---|---|---|---|
| שומר דגלי בנייה (self-test) | `scripts/qa/test-assert-built-flags.sh` | 27/27 ok, ALL PASS | `logs/guard_selftest.log` |
| pgTAP מלא (stack ‏`perfecttap-121`, ‏558xx) | `g-1.2.1/push/run-db.sh` → `supabase test db` | 20 קבצים, 1205 בדיקות, **PASS** (היה 19/1185; נוסף `push_acceptance.test.sql`, 20) | `logs/db_run2.log` |
| Deno — אינטגרציית `push-dispatch` מול ה-stack | אותו סקריפט, `integration.test.ts` | 7/7 ok | `logs/db_run2.log` |
| Deno — יחידה (`apns`, `apns_jwt`, `dispatcher`) | `deno test … apns.test.ts apns_jwt.test.ts dispatcher.test.ts` | 35/35 ok | `logs/deno_unit.log` |
| Swift — יחידה (Push + הצגה חברתית) | `g-1.2.1/push/run-ios-tests.sh` (סימולטור `PT-PUSH-17`, Debug) | 111 בדיקות ב-6 suites (PushRegistrar 35, NotificationRouting 12, SocialInboxPushOpen 11, SocialInbox 24, PresentationCenter 21, GameplaySafety 8), 0 כשלים, **TEST SUCCEEDED**; 1 skipped: `testKeychainItemsAreThisDeviceOnlyAfterFirstUnlock` (XCTSkip קיים: Keychain לא זמין ב-test host) | `logs/swift_run1.log` |
| Swift — **PerfectTapTests מלא** אחרי תיקון המתג (§2.2) | `g-1.2.1/push/run-ios-full.sh` | **625 בדיקות, 0 כשלים, 3 skipped** (2 רינדור snapshots + Keychain), TEST SUCCEEDED; מתוכן Push/חברתי: 113 (PushRegistrar 37) | `logs/swift_fix1.log` |

ה-stack הופעל, נבדק ונעצר בתוך אותה החזקה של נעילת `heavy.sh` (`supabase stop --no-backup`; ‏0 קונטיינרים של `perfecttap-121` נשארו). לא נגעו ב-stacks אחרים.
ריצת DB ראשונה (`logs/db_run1.log`) נכשלה בבדיקה אחת בגלל שגיאה בבדיקה עצמה (`'sandbox'` במקום `'Sandbox'` ב-fixture); תוקן, ריצה 2 עברה.

## 2. מקרה → בדיקה → תוצאה

סימון: **[חדש]** = נוסף בענף הזה במסגרת הקבלה; השאר קיימים ומצוטטים.

### 2.1 דיכוי כפילות בחזית
| מקרה | בדיקה | תוצאה |
|---|---|---|
| `willPresent` מחזיר `[]` (בלי banner/צליל/תג) לכל ארבע הקטגוריות, גם ל-silent וגם כשהדגל כבוי; האירוע מנותב פעם אחת ל-in-app | `NotificationRoutingTests.testForegroundNeverShowsASystemBannerAndRoutesInApp` | PASS |
| Realtime ואז push לאותו אירוע → כרטיס אחד | `SocialInboxPushOpenTests.testPushAndRealtimeForOneEventShowOneCard` | PASS |
| **[חדש]** push בחזית → Realtime → push כפול (APNs at-least-once), דרך `NotificationRouter` האמיתי + `SocialInbox` + `PresentationCenter`: ‏`[]` בכל פעם, כרטיס `duel-invite:<id>` מוצג פעם אחת, תור ריק | `SocialInboxPushOpenTests.testForegroundPushRealtimeAndDuplicatePushShowOneCardAndNoBanner` | PASS |
| **[חדש]** push בחזית בזמן סיבוב: לא מוצג (GameplaySafety), מוצג פעם אחת בסוף הסיבוב | `SocialInboxPushOpenTests.testForegroundPushDuringARoundWaitsForTheRoundToEnd` | PASS |
| `apns-collapse-id = <kind>:<source_id>` זהה בין לקוח לשרת | `NotificationRoutingTests.testCollapseIDMatchesServer`; ‏Deno `apns.test.ts` "alert headers…" | PASS / ok |
| ניקוי התראות שנמסרו כשהפריט נפתר (best-effort) | `SocialInboxPushOpenTests.testResolvedItemsAreReportedForNotificationCleanup` | PASS |

### 2.2 הרשאה נדחתה
| מקרה | בדיקה | תוצאה |
|---|---|---|
| דחייה בבקשת ההרשאה: לא נרשמים, `isOptedIn = false`, אין בקשה שנייה | `PushRegistrarTests.testDeniedPermissionLeavesPushOff` | PASS |
| בקשת הרשאה רק אחרי הדלקה ב-Settings, לעולם לא בהפעלה | `PushRegistrarTests.testPermissionPromptOnlyOnOptInAndOnlyWhenUndetermined` | PASS |
| **[חדש]** מסך Settings (`PushSettingsModel`): המתג נשאר כבוי, מוצגת הודעה, `canSetNames = false`, אין רישום ואין קריאות שרת; ניסיון שני — אין prompt נוסף | `PushRegistrarTests.testSettingsToggleWithDeniedPermissionStaysOffAndExplains` | PASS |
| **[חדש]** כיבוי במסך Settings משחרר את ה-binding בשרת | `PushRegistrarTests.testSettingsToggleOffReleasesTheBinding` | PASS |
| הרשאה בוטלה ב-iOS Settings אחרי הדלקה: אין רישום בהפעלה הבאה | `PushRegistrarTests.testLaunchReRegistersOnlyWhenOptedInAndAuthorized` | PASS |
| דגל כבוי: אין prompt, אין רישום, אין קריאות | `PushRegistrarTests.testFlagOffDoesNothing` | PASS |

**ממצא — תוקן (בקשת הרכז):** אם המשתמש הדליק Push באפליקציה ואחר כך כיבה התראות ל-PerfectTap ב-iOS Settings, המתג הוצג "דולק". עכשיו `PushSettingsModel` בודק מחדש את ההרשאה (`PushRegistrar.refreshAuthorization()`) כשמסך Settings מופיע וכשהאפליקציה חוזרת ל-`scenePhase == .active`: המתג מוצג כבוי, עם ההודעה הקיימת "Notifications are off for PerfectTap in iOS Settings.". ה-opt-in וה-binding בשרת **לא** משתנים (אין unregister אוטומטי, כמו בעיצוב הקיים); כשמדליקים שוב ב-iOS המתג חוזר לדולק. בדיקות: `PushRegistrarTests.testSettingsReflectsPermissionRevokedInIOSWithoutUnregistering`, `testRefreshAuthorizationIsInertWhenFlagOff`.

### 2.3 פתיחה מהתראה (deep link)
| מקרה | בדיקה | תוצאה |
|---|---|---|
| אין סשן → בלי תוכן, ההתראה נזרקת | `NotificationRoutingTests.testNoSessionShowsNothingAndDiscards` | PASS |
| `recipient_hint` של binding אחר → בלי תוכן, בלי fetch | `NotificationRoutingTests.testRecipientHintOfAnotherBindingShowsNothing` | PASS |
| **[חדש]** אותו מקרה מקצה לקצה עם `SocialInbox` אמיתי: 0 קריאות `loadDuelInvitation`, שום כרטיס | `SocialInboxPushOpenTests.testOpeningAnAlertForAnotherBindingFetchesNothing` | PASS |
| payload לא תקין / route לא תואם / מזהים לא UUID → נזרק | `NotificationRoutingTests.testPayloadParsingIsStrict`, `testMalformedPayloadIsDropped` | PASS |
| תקין → refetch דרך RLS → כרטיס (הזמנה / בקשת חברות / "Play now") | `SocialInboxPushOpenTests.testInvitePushRefetchesAndShowsTheRealtimeCard`, `testFriendRequestPushShowsTheRequestCard`, `testInviteAcceptedPushShowsPlayNowForTheSender` | PASS |
| פג / לא שלי / לא קיים → Toast בלבד ("no longer available") | `SocialInboxPushOpenTests.testExpiredOrForeignInviteShowsOnlyAToast`, `testInviteAcceptedPushForTheRecipientIsUnavailable` | PASS |
| החלפת חשבון באמצע הפתיחה / stamp ישן → נזרק | `NotificationRoutingTests.testAccountSwitchDuringResolutionIsDropped`, `SocialInboxPushOpenTests.testStaleStampIsDropped` | PASS |
| cold launch: נשמר ומבוצע כשה-UI עולה, עם בדיקת חשבון מחדש | `NotificationRoutingTests.testColdLaunchOpenIsReplayedWhenTheInboxIsUp`, `testColdLaunchReplayStillChecksTheAccount` | PASS |

### 2.4 מכשיר משותף / החלפת חשבון / התנתקות
| מקרה | בדיקה | תוצאה |
|---|---|---|
| logout מקוון: unregister לפי `binding_id`, ניקוי מקומי, `removeAllDelivered`, push כבוי לחשבון הבא | `PushRegistrarTests.testOnlineSignOutUnregistersByBindingAndClearsLocally` | PASS |
| logout אופליין: `pendingUnregister` נשמר ונשלח רק לאותו חשבון; לא לחשבון אחר; נשאר בתור כל עוד אופליין; פג ומוגבל | `PushRegistrarTests.testOfflineSignOutDefersUnregisterAndFlushesForSameAccountOnly`, `testDeferredUnregisterIsNotSentForADifferentAccountWithoutOptIn`, `testDeferredUnregisterStaysQueuedWhileStillOffline`, `testDeferredUnregistersExpireAndAreCapped`, `testDeferredUnregisterRunsAtNextLaunchWithoutOptIn` | PASS |
| **[חדש]** החלפת חשבון: התראות שנמסרו לחשבון הקודם נמחקות, ה-binding שלו לא משמש לחשבון החדש, החדש לא שולח unregister ל-binding הקודם | `PushRegistrarTests.testAccountSwitchClearsThePreviousAccountsAlertsAndNeverUsesItsBinding` | PASS |
| התראה של החשבון הקודם נפתחת אחרי החלפה → בלי תוכן | `NotificationRoutingTests.testAlertForPreviousAccountOnSharedDeviceShowsNothing` | PASS |
| שרת: החלפת חשבון באותה התקנה → binding חדש, הקודם `revoked:reassigned`; המכשיר לא מקבל יותר לחשבון הקודם | pgTAP `push_notifications.test.sql` (R7, "account isolation…") | PASS |
| שרת: unregister מושהה של binding שכבר לא פעיל / של משתמש אחר → no-op; לעולם לא מבטל את הבעלים החדש | pgTAP `push_notifications.test.sql` (R19, ‏"offline logout…") | PASS |
| **[חדש]** שרת, מקצה לקצה: מסירה שבתור לבעלים הקודם לא נשלחת אחרי ההחלפה ולא מופנית ל-binding החדש; unregister מאוחר של הקודם = no-op והחדש נשאר `active` | pgTAP `push_acceptance.test.sql` 10, 12–16 | PASS |

### 2.5 פרטיות מסך נעילה
| מקרה | בדיקה | תוצאה |
|---|---|---|
| טקסט גנרי כברירת מחדל לכל ארבעת הסוגים; `userInfo` רק `route, source_id, kind, recipient_hint` | Deno `apns.test.ts` ("alert: generic text by default…", "generic copy for all four kinds") | ok |
| שם משתמש רק אם ה-SQL החזיר `sender_name`; מנוקה ומקוצר | Deno `apns.test.ts` ("R16: username only when…") | ok |
| `lock_screen_names` ברירת מחדל false ל-binding; רק הבעלים משנה | pgTAP `push_notifications.test.sql` ("addendum 1.1…", "another user cannot change…") | PASS |
| המשלח מקבל `sender_name` רק כש-`lock_screen_names=true` ל-binding הזה; אף פעם uid/email | pgTAP `push_notifications.test.sql` (R16) | PASS |
| **[חדש]** לפי מכשיר ולא לפי משתמש: חשבון אחד, שני מכשירים, שמות דולקים רק במכשיר 1 → מכשיר 1 מקבל שם, מכשיר 2 גנרי | pgTAP `push_acceptance.test.sql` 2–9 | PASS |
| **[חדש]** binding חדש אחרי החלפת חשבון מתחיל עם שמות כבויים, גם אם לבעלים הקודם היו דולקים; ההתראות שלו גנריות | pgTAP `push_acceptance.test.sql` 11, 14 | PASS |
| לקוח: הגדרת השמות נשלחת עם ה-binding של המכשיר הזה, ברירת מחדל כבוי | `PushRegistrarTests.testPreferencesUseThisDevicesBindingAndDefaultOff` | PASS |
| לוגים לא מכילים טוקן / nonce / JWT / טקסט payload | Deno `dispatcher.test.ts` ("logs never contain…") | ok |

### 2.6 בידוד Sandbox / Production (`account_environment`)
| מקרה | בדיקה | תוצאה |
|---|---|---|
| שורת outbox חוצת-סביבות (נכפתה ידנית) → `environment_mismatch`, נדלגת | pgTAP `push_notifications.test.sql` ("Sandbox sender → Production recipient is skipped") | PASS |
| **[חדש]** Sandbox → Sandbox (בקשת חברות) נמסרת; `apns_env` (development/production) הוא רמז ניתוב בלבד | pgTAP `push_acceptance.test.sql` 17 | PASS |
| **[חדש]** Sandbox → Production נחסם כבר במקור (`player_unavailable`, pair guard) | pgTAP `push_acceptance.test.sql` 18 | PASS |
| **[חדש]** אין שורת outbox חוצת-סביבות; כל מסירת alert מכוונת ל-binding של הנמען | pgTAP `push_acceptance.test.sql` 19–20 | PASS |
| המשלח לא מקבל סביבה, uid או email | pgTAP `push_acceptance.test.sql` 8 | PASS |

### 2.7 תצורה (בנייה)
| מקרה | בדיקה | תוצאה |
|---|---|---|
| YES ⇒ remote-notification + `aps-environment`; NO ⇒ אף אחד; ערך אחר נכשל (27 מקרים) | `scripts/qa/test-assert-built-flags.sh` | 27/27 |
| wake דרך pg_net רק עם Vault מלא (https + סוד ≥ 32), אחרת `pg_notify`; cron רשום; אין EXECUTE ללקוח | pgTAP `push_wake.test.sql` | PASS |

## 3. קבלת Push אמיתית — **לא בוצעה**

קבלת Push אמיתית דורשת **שני מכשירים פיזיים עם שני חשבונות, על בנייה חתומה, אחרי שהבעלים הפעיל את ה-capability ב-Apple Developer והגדיר את הסודות** (`docs/push/OWNER_PUSH_ENABLE_1.2.1.he.md` §2–§3). **זה לא נעשה.** בסביבת הסוכן אין חתימה, אין מפתח `.p8` ואין גישה ל-Production, ולכן אף התראה אמיתית לא נשלחה ולא התקבלה.

### 3.1 תנאים מוקדמים
- §2.1 (capability) ו-§2.1 שלב 6 (פרופיל עם `aps-environment`) הושלמו.
- §3.2–§3.7 הושלמו, והבדיקה ב-§3.7 נתנה `status_code = 200`.
- מכשיר **A** (iPhone של הבעלים) ומכשיר **B** (iPhone שני), שניהם מחוברים לאינטרנט, לא ב-Focus / Do Not Disturb, Low Power Mode כבוי.
- שני חשבונות Production: **חשבון 1** ב-A, **חשבון 2** ב-B, שניהם עם username. חשבון שלישי **3** לבדיקת המכשיר המשותף.
- שלב Sandbox (§3.2 כאן): Debug מ-Xcode עם `-PTPushEnabled` על שני המכשירים. שלב Production (§3.4): TestFlight על שני המכשירים.

### 3.2 תסריט (Sandbox, Debug + `-PTPushEnabled`)
| # | פעולה | תוצאה צפויה | ✔ |
|---|---|---|---|
| 1 | A: Settings → NOTIFICATIONS → להדליק → **Allow** בבקשת iOS. לוודא שארבע הקטגוריות נדלקו יחד וששמות במסך הנעילה כבויים. B: אותו דבר. | אין prompt לפני ההדלקה. תוך כ-דקה: `select state, apns_env from private.push_bindings order by created_at desc limit 2;` → שתי שורות `active`, `development`. | |
| 2 | A ברקע (מסך הבית). B: לשלוח בקשת חברות לחשבון 1. | ב-A מגיעה התראה: **"New friend request"** (בלי שם). | |
| 3 | A: להקיש על ההתראה. | האפליקציה נפתחת ומציגה את כרטיס בקשת החברות של חשבון 2 (נטען מהשרת). | |
| 4 | A באפליקציה, במסך הבית של המשחק (לא בסיבוב). B: לשלוח הזמנה לדו-קרב. | **אין** banner של iOS; כרטיס הזמנה אחד בתוך האפליקציה (לא שניים, למרות push + Realtime). | |
| 5 | A: להתחיל סיבוב. B: לשלוח rematch / הזמנה. | שום דבר לא קופץ בזמן הסיבוב; בסוף הסיבוב מופיע כרטיס אחד. | |
| 6 | A ברקע. B: לשלוח הזמנה, ולבטל אותה (או לחכות שתפוג) **לפני** שמקישים ב-A. אז להקיש ב-A. | Toast "no longer available", אין כרטיס. | |
| 7 | A: להדליק **Show names on Lock Screen**. B: לשלוח הזמנה. | במסך הנעילה של A מופיע שם המשתמש של חשבון 2. ב-B (שמות כבויים) כל התראה נשארת גנרית. | |
| 8 | A: לכבות שמות. B: לשלוח הזמנה. | שוב גנרי. | |
| 9 | A: לקבל הזמנה מ-B. | ב-B: "Your duel invitation was accepted"; הקשה → "Play now". | |
| 10 | **מכשיר משותף:** A: Sign out מחשבון 1 (מחובר לרשת) → Sign in לחשבון 3. B: לשלוח הזמנה **לחשבון 1**. | ב-A **לא** מגיעה התראה. `select state, revoke_reason from private.push_bindings order by created_at desc limit 3;` → ה-binding של חשבון 1 ב-A `revoked` (`unregistered`). Push בחשבון 3 כבוי עד שמדליקים. | |
| 11 | A (חשבון 3): להדליק Push. B: הזמנה לחשבון 1 שוב. | עדיין אין התראה ב-A. | |
| 12 | **logout אופליין:** A: Sign in לחשבון 1, להדליק Push, לוודא `active`. להעביר את A למצב טיסה → Sign out. B: הזמנה לחשבון 1. | ייתכן שתגיע התראה גנרית למכשיר (מגבלה מתועדת; APNs לא מבטיח). לרשום מה קרה. | |
| 13 | A: לכבות מצב טיסה, לפתוח את האפליקציה (חשבון 1 או 3). | ה-unregister המושהה נשלח רק אם חשבון 1 מחובר; ה-binding של חשבון 1 → `revoked`. אם חשבון 3 מחובר: ה-binding הקודם מסתיים ב-`reassigned` עם הרישום של 3. | |
| 14 | A: iOS Settings → PerfectTap → Notifications → **כבוי**. B: הזמנה. | אין התראה. חזרה לאפליקציה → Settings → NOTIFICATIONS: המתג **כבוי** + ההודעה "Notifications are off for PerfectTap in iOS Settings."; להדליק שוב ב-iOS → המתג חוזר לדולק. | |
| 15 | אימות שרת אחרי כל הסדרה: `select purpose, status, last_reason from private.push_deliveries order by id desc limit 20;` | `sent` עם `apns_id` למסירות שהתקבלו; `skipped:*` למבוטלות/פגות/סביבה; אין `failed_final` לא מוסבר. | |

### 3.3 Sandbox ↔ Production
16. חשבון Sandbox (מרשימת `sandbox_identity_allowlist`) על B, חשבון Production על A: לנסות לשלוח בקשת חברות → צפוי `player_unavailable`, ואין התראה.

### 3.4 Production (TestFlight)
17. לחזור על שלבים 1–4, 7, 10 עם בנייה מ-TestFlight על שני המכשירים. צפוי `apns_env = production`, `state = active`, והתראות מגיעות.
18. למדוד את שיעור ההמרה pending → active (`OWNER_PUSH_ENABLE_1.2.1.he.md` §5) ולרשום מול הסף שנבחר.

תוצאה: לצרף את טבלת ה-✔, צילומי מסך של מסך הנעילה (בלי נתונים אישיים), ואת פלט השאילתות (בלי טוקנים).

## 4. מה לא נבדק מקומית
- מסירה אמיתית מ-APNs (Sandbox ו-Production), זמני הגעה, ויסות iOS ל-silent push (שיעור ההמרה pending → active).
- `aps-environment = production` ב-IPA המיוצא (רק `fastlane build` חתום בודק).
- התנהגות runtime המאוחסן של Supabase (HTTP/2 ל-APNs) — Stage 1 של הבעלים.
- `pg_net` → `push-dispatch` מאוחסן (gateway JWT, Vault) — §3.7 של הבעלים.
- ממשק Settings ויזואלי (המתג, ההודעה): נבדק רק המודל (`PushSettingsModel`), לא בדיקת UI.
