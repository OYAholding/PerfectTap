# PerfectTap 1.2.1: פערי UX (סוכן G, ענף `g/ux`)

בסיס: `g/qa` + `origin/develop/1.2.1` (271e77e). מקומי בלבד: לא נדחף, לא מוזג, בלי Apple, בלי Supabase Production.
אמנות: שום סטטוס ב-ArtCatalog לא שונה, לא נוספו imagesets, לא הופעל `approve.py`. כל המסכים נראים כמו היום עד שהבעלים מאשר אמנות (O3).

מקרא סטטוס: **קיים** (קובץ:שורה + בדיקה), **תוקן** (commit), **לא אפשרי מקומית** (והסיבה).

קומיטים:
- `f1bce0f` גידור 4 שורות האימוג'י האחרונות + `badge_h2h`.
- `48b0b40` אימות נמען להזמנה, שיא אישי עם מצב משחק, דוגמאות DEBUG לצילום, בדיקות.
- `d01139f`, ‏`b9a2802` התאמת בדיקות הצילום לתוויות VoiceOver המלאות של הכפתורים.

אימות: ‏`PerfectTapTests` ‏639 הורצו, 2 דולגו, 0 נכשלו (בסיס: 617). ‏`UXReviewScreenshotTests` ‏9/9 עברו. כלי האמנות: 71 בדיקות OK.

## 1. אימוג'י (plan §6, `scripts/art/emoji_scan.py`)

| דרישה | סטטוס |
|---|---|
| `ShopView.swift:670` ‏`item.icon` | **תוקן** `f1bce0f`: ‏`ShopItemIcon` (`Components/ShopItemIcon.swift`). ערכות נושא ו-Tap FX הן swatch פרוצדורלי (P), תגים ו-trails עוברים דרך `ArtImage` וטבלת ה-glyphs של §6, והאימוג'י נשאר fallback עד O3. בדיקות: `UXGapsTests.testThemesAndTapFXRenderProceduralSwatchesNeverEmoji`, `testBadgesAndTrailsGoThroughTheGlyphTable`, `testCosmeticIconsDrawNoArtWhileNothingIsApproved` |
| `FriendDetailView.swift:124` ‏`badgeEmoji` | **תוקן** `f1bce0f`: ‏`FriendDetailView.equippedCosmetics` (`FriendDetailView.swift:143`) + ‏`ShopItemIcon` (`:125`), עם תווית VoiceOver אחת ("Badge: …, Theme: …"). בדיקה: `testFriendProfileShowsBadgeThenNonDefaultTheme` |
| `FriendDetailView.swift:131` ‏`theme.icon` | **תוקן** `f1bce0f`: ‏swatch של ערכת הנושא (P). אותה בדיקה |
| `TutorialView.swift:126` ‏`item.icon` | **תוקן** `f1bce0f`: ‏`ShopItemIcon` (`TutorialView.swift:126`). Starter: ‏`theme_neon` ו-`fx_ripple` הם swatches |
| `badge_h2h` (A12) | **תוקן** `f1bce0f`: ‏`ArtImage(.badgeH2h)` בשורת ה-head-to-head (`FriendDetailView.swift:241`). ה-fallback ריק, כך שלא מצויר כלום עד שהנכס מאושר |
| מזהים, מחירים, בעלות, אזורי לחיצה | **קיים**, ללא שינוי. בדיקה: `testIconRenderingKeepsIdsPricesAndOwnershipUntouched`. הכרטיס שומר על אותו Button, אותו padding ואותו `accessibilityIdentifier` |
| `ReviveModalView`, מסך המשחק, HUD, ‏TAP, בר התזמון, חיים | **לא נגעתי** (חסום על O4 / נעול) |

תוצאת סריקה אחרי התיקון: `ungated 0, gated 43, blocked 1` (לפני: ‏`ungated 4, gated 42`). ‏D10 עדיין לא מתקיים, וזה צפוי עד O3/O4.

## 2. אוואטרים (plan §4)

| דרישה | סטטוס |
|---|---|
| נשמר לכל חשבון | **קיים**: ‏`profile_data.equipped_avatar` (`BackendCodec.swift:109, :203`), מיזוג בכניסה מעדיף את ערך השרת אם הוא בבעלות החשבון (`AuthViewModel.swift:682`, ‏`isValidAvatar :782`), ניקוי מקומי ביציאה/החלפה (`AuthViewModel.swift:106, 141, 409, 497`). **נוספו בדיקות** `48b0b40`: ‏`testEquippedAvatarSurvivesTheServerProfileRoundTrip`, ‏`testSignInMergeAdoptsTheAccountsOwnAvatarAndRejectsUnownedOnes` |
| לא ידוע / חסר → Rookie (`avatar_default`) | **קיים**: ‏`ArtCatalog.avatarArtID(for:)` (`ArtCatalog.swift:230`), ‏`ShopItem.avatarEmoji(for:)` (`ShopItem.swift:61`). בדיקות: `AvatarIdentityTests.testUnknownIDFallsBackToDefault`, ‏`ArtFallbackTests.testAvatarUnknownMissingAndLegacyIDsResolveToDefault`, ‏**חדש** `UXGapsTests.testMissingServerAvatarIsTheRookieDefault` |
| Profile | **קיים** `ProfileView.swift:26` (`AvatarView.orLegacy`, ‏.l, equipped) |
| Home | **קיים** `HomeView.swift:210` (`AvatarView.inlineText`) |
| Shop | **קיים** `ShopView.swift:601` (תצוגה מקדימה), ‏`:666` (כרטיס, state נעול/בבעלות/מצויד) |
| Friends: כרטיס, בקשות, הזמנות, היסטוריה | **קיים** `FriendsView.swift:887` (הכרטיס שלי), ‏`:914`/`:953` (בקשות נכנסות/יוצאות), ‏`:988`/`:1037` (הזמנות), ‏`:805` (היסטוריה; יריב שהוסתר → Rookie) |
| `SocialPlayerRow` | **קיים** `SocialComponents.swift:67` (חיפוש, אחרונים, חסומים) |
| FriendDetail | **קיים** `FriendDetailView.swift:108` (לא זמין/נמחק → Rookie) |
| Lobby | **קיים** `DuelLobbyView.swift:74` (המארח רואה את האורח; האורח נכנס ישר למשחק) |
| Results | **קיים** `DuelResultsView.swift:305` |
| popup הזמנה | **קיים** `PresentationComponents.swift:324` (`AvatarView` בתוך טבעת `expires_at`) |
| Leaderboard (v2) | **קיים** `LeaderboardView.swift:161`, נתונים מ-`get_leaderboard_v2` (`LeaderboardRPC.swift`), בדיקות `LeaderboardV2FallbackTests`. **בכוונה** ה-fallback הוא `EmptyView`: הלוח של 1.2.0 לא הציג אוואטרים, ולכן עד O3 הוא נשאר כמו היום. ב-fallback ל-v1 אין אוואטר בכלל (לא מוחלף באוואטר המקומי) |
| חיתוך עגול ו-legibility ב-32–44 pt | **קיים** `AvatarView.swift` (‏`clipShape(Circle())`, ‏emoji בגודל 60% מהצד, תג נעילה/מצויד מ-32 pt ומעלה ולא ב-24). בדיקות: `AvatarIdentityTests.testSizes`, ‏`testViewBuildsForEveryIDSizeAndState`, ‏**חדש** `testAvatarRowSizesAreTheLegibleOnes`. בדיקה חזותית של אמנות אמיתית: **לא אפשרי מקומית** עד שיש master מאושר (O3) |

## 3. Popups (plan §8, §10)

| דרישה | סטטוס |
|---|---|
| סגנון כהה + זהב, פעולה ראשית ברורה, סגירה, VoiceOver | **קיים** `PresentationComponents.swift:258-288` (Action Card: ‏surface2 + מסגרת `goldOrangeGradient`, ‏escape → "Later"), ‏Modal ‏`:373`, ‏Celebration ‏`:402`. הכרזות VoiceOver: `PresentationModels.swift` ‏`announcement`. בדיקה: `PresentationCenterTests.testModalIsNotAnnouncedButOthersAre` |
| תור בלי כפילויות | **קיים** `PresentationCenter.swift:135-142`. בדיקות: `testDedupeByKeyAcrossQueueCurrentAndSession`, ‏`SocialInboxTests.testRealtimeRedeliveryIsDeduped` |
| כרטיס הזמנה: חבר (אוואטר + שם), מצב משחק, Accept/Decline | **קיים** `SocialInbox.swift` ‏`incomingInviteRequest`. **בדיקה חדשה** `SocialInboxTests.testIncomingInviteCardShowsFriendAvatarModeAndAcceptDecline` |
| אימות מחדש לפני הצגה: עדיין pending ולא פג | **קיים** (revalidate). בדיקות: `testIncomingInviteNoLongerPendingAfterRoundIsDiscarded`, ‏`testExpiredIncomingInviteIsNotShown` |
| **החשבון הנוכחי הוא הנמען** | **תוקן** `48b0b40`: סינון ב-`handleIncomingInvites` (`SocialInbox.swift:174`) ובדיקה ב-revalidate (`:212`, גם `backend.currentUID`), ‏`isRecipient` ‏`:426`. קודם נבדק רק בנתיב ה-push. בדיקות: `testIncomingInviteForAnotherRecipientIsNeverShown`, ‏`testIncomingInviteWhoseRowNoLongerTargetsThisAccountIsDiscardedAtRevalidation`, ‏`testIncomingInviteRevalidationAfterBackendSwitchedAccountShowsNothing` |
| אף פעם לא בזמן סיבוב פעיל (`isProtected`), אלא בתור | **קיים**. בדיקות: `PresentationCenterTests.testEventsDuringCountdownPlayingReviveProduceNothingThenShowAfter`, ‏`SocialInboxTests.testIncomingInviteDuringRoundIsQueuedAndRevalidatedAfter` |
| הזמנה בוטלה | **קיים** (בתור): `testIncomingInviteNoLongerPendingAfterRoundIsDiscarded`. **חדש** (מוצג כרגע): `testShowingInviteCancelledBySenderIsRemoved` |
| הזמנה פגה | **קיים**: `testExpiredIncomingInviteIsNotShown`, ‏`DuelAutoLaunchCoordinatorTests.testInviteExpiringWhileQueuedIsNeverShown`. **חדש**: `testQueuedInviteThatExpiresDuringTheRoundIsNeverShown` |
| נענתה ממכשיר אחר (יוצאת מהתור, בלי כרטיס ישן) | **קיים** (בתור): `testIncomingInviteWithdrawnWhenRowLeavesTheList`. **חדש** (מוצג): `testShowingInviteAnsweredOnAnotherDeviceIsRemovedAndNotReshown` |
| "Play Now" אחרי אישור | **קיים**: `DuelAutoLaunchCoordinatorTests` (‏21 בדיקות, כולל החלפת חשבון והקשה כפולה) |
| שיא אישי: ערך שמור אמיתי עם הקשר מצב | **תוקן** `48b0b40`: התג ב-Game Over מציג "NEW ‹MODE› BEST" ואת השיא השמור של אותו מצב (`profile.bestScore(for:)` אחרי השמירה), עם תווית VoiceOver (`GameOverView.swift:141`). הטקסטים ב-`PersonalBestPresentation.swift`. בדיקות: `testPersonalBestShowsTheStoredValueWithItsMode`, ‏`testPersonalBestValueComesFromTheStoredProfileForThatMode`. **החלטה:** לא הוספתי Celebration חוסם ב-Game Over: הוא היה מכסה HOME / PLAY AGAIN אחרי כל סיבוב ראשון (שתמיד שיא) ומשנה התנהגות בלי אישור. המודל (`PersonalBestPresentation.celebration`) קיים ומשמש את דוגמת הצילום. אם הבעלים רוצה את הגרסה החוסמת, זו החלטה פתוחה |
| זיכוי/פרס רק באישור שרת, פעם אחת לעסקה | **קיים**: `EconomyPresentationTests.testIAPCelebratesOnlyServerFirstCreditForTheCurrentAccount`, ‏`testAppWideListenerPresentsOnceAndOnlyFirstCredit`, ‏`testSynchronousCelebratesOnlyApplied`, ‏`testDuplicateStaysSilentEvenWithPresentedEventStoreWiped` |
| F-W2-10: רכישה בלי תשובת שרת עדיין חוגגת כמו 1.2.0 | **קיים** `EconomyPresentation.swift` ‏`iapCredit` ("no server answer = the local ledger's first credit"). בדיקה: אותה `testIAPCelebratesOnlyServerFirstCreditForTheCurrentAccount` (מקרה `server: nil` → ‏`.celebrate`). לא שונה |
| כשל רשת / retry / restore | **קיים**: `testNetworkOrMissingRPCIsUnavailableWithOneToastAndNoRetry`, ‏`testTimeoutAfter90SecondsWithBackoffBudget`, ‏`testRestoreIsOneSummaryModalWithASingleButton`, ‏`testShopOutcomesMapToTheirOwnPresentation`. **חדש** (כשל Accept → toast שגיאה, בלי ניווט): `testAcceptFailureShowsAnErrorToastAndDoesNotNavigate` |
| החלפת חשבון באמצע | **קיים**: `PresentationCenterTests.testAccountSwitchClearsQueueAndCurrent`, ‏`testSwitchDuringRevalidationNeverShowsOldAccountRequest`, ‏`SocialInboxTests.testLateDeliveryFromOldAccountListenerIsIgnored` |

## 4. צילומי מסך לבעלים (offline)

- `PresentationReviewSamples.swift` (‏`#if DEBUG` בלבד, ולא קיים ב-Release): הארגומנט `-PTUITestPresentationSample <invite|playNow|personalBest|rewardToast|offlineError>` פועל רק יחד עם `-PTUITestOfflineBackend`. כשמגיעים ל-Home הוא מכניס בקשה אחת דרך `PresentationCenter` הרגיל. הכפתורים רק סוגרים.
- `PerfectTapUITests/UXReviewScreenshotTests.swift`: ‏`test_01_popup_duel_invite`, ‏`test_02_popup_play_now`, ‏`test_03_popup_personal_best`, ‏`test_04_popup_reward_toast`, ‏`test_05_popup_offline_error`, ‏`test_06_shop_themes_and_tapfx_swatches`, ‏`test_07_tutorial_starter_picker`, ‏`test_08_game_over_personal_best`, ‏`test_09_profile_and_friends_avatars`. בדיקות יחידה: `testReviewSamplesNeedTheOfflineBackendArgument`, ‏`testReviewSamplesUseTheRealPresentationModels`.

## 5. לא אפשרי מקומית

- **FriendDetail עם חבר אמיתי** (תג + swatch, ‏head-to-head): ב-backend אופליין אין חברים, ולכן אין צילום. הלוגיקה מכוסה בבדיקת יחידה.
- **מראה האמנות עצמה** (אוואטרים, glyphs, ‏`badge_h2h`, כתר): אין master מאושר (O3). כל הנתיבים מוצגים כ-fallback.
- **הזמנה אמיתית בין שני מכשירים / Realtime / push**: דורש stack Supabase. לפי ההנחיה לא השתמשתי ב-Docker. מכוסה ב-`FakeSocialBackend`.
- **ReviveModalView**: חסום על O4.
