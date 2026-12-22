# PerfectTap 1.2.1 (7): visual identity, social cards, opt-in notifications

Base `main` (1.2.0, live), head `release/1.2.1`. Merging publishes the updated privacy policy (GitHub Pages). It does not deploy the backend and does not upload a build.

## What players get
- **Artwork:** 89 owner-approved assets replace the emoji (avatars, coins, trophies, modes, achievements, rewards, Revive heart). The art gate fails closed on anything unapproved.
- **Personal best** celebration on Game Over; a tap anywhere closes it.
- **Duel and friend cards** outside rounds, with an explicit "Play Now" instead of automatic navigation.
- **Push notifications, off by default:** friend requests, duel invitations, accepted invitations, rematches. The first opt-in turns on all four; each can be turned off and the choices are kept. Names are hidden on the Lock Screen by default. No marketing notifications.
- **Clearer states** for purchases, rewards and connection problems, with an offline banner.

Unchanged: gameplay, timing, scoring, product IDs, prices, StoreKit fulfilment and the economy ledger.

## Backend (not deployed by this PR)
| Migration | Effect |
|---|---|
| `20261210100000_avatar_ownership` | Avatars are checked on write and filtered on read; existing ownership is captured first; leaderboard v2 next to an unchanged v1 |
| `20261211100000_economy_event_status` | Read-only status RPC |
| `20261212100000_push_notifications` | Push tables and RPCs, outbox triggers on invitations and friend requests |
| `20261213100000_push_wake_pg_net` | Dispatcher wake-up; makes no network call until the Vault entries exist |
| `20261220100000_push_first_enable` | First opt-in defaults; foreign key on the binding log |

The new edge function `push-dispatch` is not deployed. The migrations go to production **before** the app ships; 1.2.0 keeps working with them.

**Player data:** the migrations change no existing row. `supabase/rollback/` has a pre-upgrade snapshot, a read-only data check, push containment and re-enable, the rollback to 1.2.0 behaviour, and an avatar restore. Steps: `docs/release/ROLLBACK_1.2.1.he.md`.

## Privacy
- Policy: push token, its use, delivery through Apple, and (already true in 1.2.0) purchase records and their retention after account deletion.
- `PrivacyInfo.xcprivacy`: Device ID also for App Functionality. App Store Connect needs the same change, by hand, before submission.

## Final review, 2026-12-22
Three independent reviews (server, iOS, then the fixes themselves) found no blockers. Fixed from them:
- **Alert flooding:** cancelling and re-sending a friend request or invitation rang the recipient's phone every time. Extra alerts are now dropped (`private.push_flooded`); the request itself still arrives in the app.
- **Shop Buy:** with a duel card on screen, Buy did nothing visible and repeated taps stacked confirmations. The confirmation now opens at once, once, and the card comes back after it.
- **Accepted duel lost:** starting a round while an accept was still in flight left the guest with no way to the duel. It is now offered after the round, from the card and from Friends, and survives a lost connection.
- **Unstable tests:** overlap tests relied on `async let` timing. They now hold the first request at a gate, so the overlap is certain.

Known and not changed: an "accepted" alert expires with the invitation (10 minutes), and a lost confirmation reply followed by an offline sign-out leaves the server binding until it expires.

`scripts/release/upgrade-1.2.1.sh` (backup, snapshot, migrations, data check) and `scripts/release/push-secrets.sh` were added for the operator. The upgrade tool accepts only the reviewed SQL, resumes after a partial failure, and was tested locally with a forced failure in the fourth migration and a full restore of its backup. Neither has run against production.

`scripts/release/rehearse-1.2.1.sh` restores the encrypted backup into a throw-away Postgres container with no network, compares every row with the backup, applies the five migrations, adds new player activity, runs the full rollback and checks that old and new data are intact. `apply` refuses a backup that did not pass it. Both push and avatar migrations now set a 5 s `lock_timeout`, so they give up instead of making players wait. Plan, exclusions and restore steps: `docs/release/BACKUP_1.2.1.he.md`. Tested on synthetic data only (42/42); an independent review found one leak risk for an unusual database password and smaller gaps, all fixed.

## Local results
UI, StoreKit and performance as tested at `77c2d37`. Unit, database, upgrade and rollback were run again on `a7f6745`, after the review fixes, with 6 UI tests of the shop, cards and Friends (6/6).

| Check | Result |
|---|---|
| Unit | 697 run, 0 failed, 3 skipped (run separately earlier, 3/3) |
| Overlap and duel tests, 50 times each | 1400/1400 |
| UI, iPhone 17 Pro | 90 run, 0 failed, 1 skipped |
| UI, Pro Max / SE / iPad | 53/53, 52/53, 52/53 (below) |
| StoreKit, iOS 26.2 and 18.5 | 28/28 each |
| Release and Release-IAP builds, flag guards | pass |
| pgTAP / push integration | 1244/1244, 7/7 |
| Upgrade 1.2.0 to 1.2.1 | 52/52 and 17/17 |
| Rollback, data check and restore | 100/100, with 36 calls of 1.2.0 answering the same before, after and after the rollback |
| Perf gate (simulator) | pass 2/2; round end to Game Over 67 and 76 ms on average, 50 ms baseline, 150 ms limit |

**Open points, both blocking before submission:**
- iPad: one PLAY tap was not registered in the full run. 15/15 on repeat, cause not proven. TestFlight test T1.
- Wi-Fi that is connected without internet is not always detected as offline. TestFlight test T2.

The SE failure was a test assumption (an older best score on the simulator); the test was fixed and passed.

**Not run:** a real push, a signed build, a physical device, production, `supabase/tests/integration/run.sh` (runs in this CI).

## CI
- Guards, secret scan, Deno, local Supabase (pgTAP and end-to-end), unit tests, StoreKit tests, Release and Release-IAP builds.
- The `release/**` branch push also runs the strict art release gate.
- Not in CI: UI tests, upgrade and rollback scripts, performance. These ran locally.

## Before merging
- [ ] CI green on the push and on the PR
- [ ] Production migrations applied and 1.2.0 checked
- [ ] Two-iPhone push test passed (Debug)
- [ ] "Last updated" set in `website/index.html` and `LegalTextView.swift`
- [ ] Owner approval to merge

🤖 Generated with [Claude Code](https://claude.com/claude-code)
