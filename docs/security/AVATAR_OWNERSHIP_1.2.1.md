# Avatar ownership enforcement (PerfectTap 1.2.1, task B4)

Status: **local engineering only, verified on an isolated local stack on 2026-12-08** (project `perfecttap-121`, ports 558xx, Supabase CLI 2.119.0, Postgres 17). No production access, no deploy. The deploy needs owner approval.

- Migration: `supabase/migrations/20261210100000_avatar_ownership.sql`
- Tests:
  - `supabase/tests/database/avatar_ownership.test.sql` (pgTAP, 81 assertions)
  - `supabase/tests/integration/avatar_ownership.test.ts` (PostgREST + Auth)
  - `supabase/tests/integration/decoder_compat_1_2_0.swift` (the 1.2.0 leaderboard decoder)
- Plan: V3 §5, overridden by addendum §1.3.

## 1. Problem (V3 §5.1, re-verified in code)

The avatar fields were never checked against ownership:

- `save_profile_for` (`20261204110000:296-302`) stores `p->>'avatar'` and `public_data.equipped_avatar` exactly as the client sends them.
- Every social read path then returns those stored values to other players:
  - `get_player_profiles`, `search_players`, `get_recent_players`, `get_blocked_players` and `get_match_history`.
  - The snapshot columns `duels.host_avatar` / `guest_avatar`, `friend_requests.from_avatar` / `to_avatar` and `duel_invitations.*_avatar`. The app reads these tables directly, and they are published to Realtime (`20261112083607:864-866, 891`).
- Authenticated users could also read `profiles.avatar` directly through a column grant (`20261204120000:94`).
- The 1.2.x client shows `public_data.equipped_avatar` first and uses `avatar` only as a fallback (`PlayerProfile.socialAvatarID`). Both fields therefore have to be filtered.

## 2. Map of every path that writes `owned_items`

Each environment (`Production`, `Sandbox`) has its own runtime row, `private.economy_runtime.mode`, which is one of `legacy`, `activating`, `authoritative` or `contained`. "Server item" below means an id in `private.server_owned_items(active config)`: the active config's shop rows plus its `starter_items`, `challenge_rewards` and `season_premium_items` (`20261125200000:88-99`).

| # | Path | Caller | legacy | activating | authoritative / contained |
|---|---|---|---|---|---|
| 1 | `save_profile` → `sanitize_economy` → `save_profile_for` (`20261204100000:284-370`) | client | `sanitize_economy_legacy`: the client fully controls `owned_items`; only IAP premium ids are filtered (`20261122120000:170-183`) | refused (`economy_transition`) | A server item is kept only if it is already stored; stored server items are re-added. **Non-server ids, including group-B avatars, are client-addable.** |
| 2 | `set_profile_item` (`20261122120000:217-232`) | server only | — (purchases refuse with `economy_disabled`) | — | Called after a ledger row: `purchase_economy_item` / `_bundle` (`economy_events` `shop_purchase`), `submit_economy_event` `starter_item` / `season_tier` / `challenge` (`economy_grants.item_id`), and IAP fulfil / revoke / reinstate (premium **themes** only) |
| 3 | `claim-legacy-account` → `claim_legacy_profile_fresh` → `claim_legacy_profile` → `save_profile_for` (**bypasses sanitize**) → `after_legacy_claim_economy` (`20261204100000:380-475`, `20261204110000:371-446`) | service role (Edge Function) | The Firebase `owned_items` are copied as-is | refused | Snapshot accounts (`legacy_snapshot_uids`) keep the Firebase `owned_items`. JIT accounts (not in the snapshot) lose every server item. |
| 4 | `profile_data_ownership_guard` (`20261129120000:39-96`) | trigger, every mode | Strips unpaid Studio (`*.slot`) ids only; never adds anything | same | same |
| 5 | Restore | client / Edge | "Restore Purchases" → `verify-purchase` → `record_verified_purchase` → path 2, IAP premium themes only. Account restore / merge in the app (`AuthViewModel.mergedOwnedItems`) → path 1. | same | same |
| 6 | `revoke_purchase` / `reinstate_purchase` | Edge / service | IAP premium items only (no avatar is an IAP product) | | |
| 7 | Support and ops SQL (`support_*`, `reconcile_*`) | owner | Coins only; snapshots read `owned_items` but never write them | | |

`profiles.avatar` itself is written only by `save_profile_for`, which serves both path 1 and path 3.

**Conclusion.**

- A stored `owned_items` is **not** proof of ownership:
  - Everything written in `legacy` mode (all of 1.0–1.1 and Firebase) is client-written.
  - In `authoritative` mode, any id that is not a server item (for example a future or group-B avatar) can still be added by the client.
  - The only independently verified sources are `economy_events` `shop_purchase` (`kind = ledger_delta`) and `economy_grants.item_id`.
- The snapshot is therefore classified `grandfathered_unverified`. It is restricted to the nine `legacy_priced` catalog ids. Group-B, unknown, theme or junk ids in `owned_items` never confer entitlement.

Production and Sandbox have been authoritative since 2026-12-05, according to the plan. This still needs re-checking on the real environments (🔒). A fresh local stack starts with both environments in `legacy`.

## 3. Model

### 3.1 Catalog

`private.avatar_catalog(item_id, tier, active)`:

- `free`: `default` and `avatar_default`.
- `legacy_priced`: `avatar_cool`, `ninja`, `alien`, `robot`, `wizard`, `dragon`, `unicorn`, `king` and `devil`.
- `ledger_only`: the 10 group-B ids, all with `active = false`.
- A trigger closes the `legacy_priced` set: no new `legacy_priced` row, no promotion to it, and no deletes.

### 3.2 Ownership (`private.avatar_ownership` view, column `basis`)

| basis | source | verified |
|---|---|---|
| `ledger` | `economy_events` `shop_purchase` / `ledger_delta`, `metadata.item_id` or `item_ids[]` | yes |
| `grant` | `economy_grants.item_id`, source `starter_item` / `season_tier` / `challenge` | yes |
| `grandfathered_unverified` | `private.avatar_ownership_baseline` (`migration_snapshot`, `legacy_runtime`) and `private.avatar_ownership_legacy_baseline` joined through `legacy_claims` | **no** |

- `ledger` and `grant` are read live from the ledgers, so there is no copy to keep in sync.
- Both baseline tables are append-only or frozen, with TRUNCATE refused. Clients and the service role have no table grants on them.

### 3.3 Entitlement: `private.avatar_entitled(uid, id)`

The id must be in the catalog and active, otherwise the result is false. Then:

- **`free`**: always true.
- **`ledger_only`**: true only with a `ledger` or `grant` basis, in every environment and every runtime mode.
- **`legacy_priced`**: true with a `ledger`, `grant` or `grandfathered_unverified` basis. It is also true while the account's environment runs in `legacy` mode, because `owned_items` is client-owned there anyway (plan §5.2).
  - While in `legacy` mode, a trigger also adds any `legacy_priced` id found in `owned_items` to the baseline (`legacy_runtime`), so the avatar survives a later switch to authoritative.

### 3.4 Write enforcement

A non-entitled id is stored as `avatar_default`:

- **`public.profiles`**: trigger `BEFORE INSERT OR UPDATE OF avatar, public_data`, applied to `avatar` and `public_data.equipped_avatar`. Updates to best scores and usernames do not fire it.
- **`private.profile_data`**: trigger on `data.avatar` and `data.equipped_avatar`.
- **Snapshot tables**: `BEFORE INSERT` triggers on `friend_requests` and `duel_invitations`, plus `BEFORE INSERT OR UPDATE OF guest_id` on `duels`.
  - These cover `profile_identity`, `invite_to_duel` and `create_friend_request`, which copy `profiles.avatar` directly (`20261204120000:186, 215`), and any future path.

### 3.5 Read filtering

These functions return each avatar field only if it is entitled, checked field by field:

- `get_player_profiles` (`avatar` and `equipped_avatar`), `search_players`, `get_recent_players`, `get_blocked_players` and `profile_identity`.
- `get_my_profile`, the owner's own copy (`avatar` and `equipped_avatar`).
- `get_match_history`: the live avatar is used only when the snapshot has none. Completed-duel snapshots are history and are left unchanged (V3 §5.3).
- `get_leaderboard_v2` and `get_period_leaderboard_v2`.

### 3.6 Direct reads

The migration runs `revoke select (avatar) on public.profiles from public, anon, authenticated`. A guard in the migration fails the deploy if any of those roles can still read the column.

### 3.7 Leaderboards

`get_leaderboard` and `get_period_leaderboard` are unchanged: same signature, body and grants, still returning `TABLE(username, score, verified)`, so the 1.2.0 decoder is unaffected. The new v2 functions add `avatar`.

**Documented deviation (QA item 4).** v1 `get_leaderboard` is `SECURITY INVOKER` over `leaderboard_scores`, which has no avatar column. After the column revoke, the caller cannot read `profiles.avatar`. To handle this:

- `get_leaderboard_v2` keeps v1's exact invoker body, so it has the same caller, the same RLS and the same rows.
- It adds `private.board_avatar(user_id)`, a small `SECURITY DEFINER` helper that returns only the effective avatar of a player in the caller's environment, and `avatar_default` otherwise.
- This keeps v1's RLS semantics instead of re-implementing them in a definer body. The definer helper is the one deviation.
- `get_period_leaderboard_v2` follows v1's own pattern: a private definer body behind a public invoker wrapper.
- Grants: each v2 object, including `board_avatar`, receives exactly the EXECUTE grantees of its v1 counterpart, copied from `pg_proc.proacl` at migration time. pgTAP asserts that the ACLs are equal.

### 3.8 No destructive repair

The migration updates and deletes nothing in existing profile, avatar, duel, invitation or friend-request rows. Its only writes are inserts into its own new tables: the catalog and the two baselines. Stored values change only on the account's next save; until then, reads are already filtered.

## 4. Residual risk (documented, accepted by plan)

1. **`grandfathered_unverified` is not verifiable.** The snapshot can contain `legacy_priced` avatars obtained by manipulation before the deploy (any 1.0–1.1 client, a modified client, or Firebase-era writes). They cannot be told apart from honest legacy purchases that never reached a server ledger.
   - Bounded to the nine `legacy_priced` ids, and to accounts that existed (or were in the Firebase snapshot) at capture time.
   - Never applies to `ledger_only` items.
   - A read-only comparison report (grandfathered vs ledger/grant) on production is 🔒 (O5).
2. **Legacy runtime.** If an environment ever returns to `legacy`, `legacy_priced` avatars are effectively client-owned again, as they were before 1.2.0. This is a known weakness of legacy mode. `ledger_only` stays strict.
3. **Historical snapshots** keep the avatar stored at creation:
   - completed duels: permanent, by design;
   - pending friend requests created before the deploy: until they are answered;
   - pending invitations: they expire after 10 minutes;
   - waiting duels: cleaned up after 24 hours.
4. **Legacy claim after deploy (UX, not security).** `claim_legacy_profile` writes the profile before inserting `legacy_claims`. The claimed avatar is therefore stored as `avatar_default` during the claim. Ownership itself is kept through the Firebase baseline, so the player's next save, or simply re-equipping, restores it.
5. **Future avatars** must be added to `avatar_catalog` as `ledger_only`. An avatar sold in the shop but missing from the catalog is refused (fail closed).
6. **Privileged roles** (owner `postgres`, `service_role`, `supabase_admin`, and platform roles such as `pg_read_all_data` members) can still read the column. This is by design: the criterion is that no non-service, non-owner client role can read it.

## 5. Verification (run 2026-12-08, isolated stack)

### Bug found and fixed by the run

The legacy-runtime capture trigger's `INSERT` was missing the `source` value ("INSERT has more target columns than expressions"). On the first run, every save with `owned_items` in `legacy` mode failed. That broke `avatar_ownership`, `economy_adversarial`, `economy_hardening` and `economy_runtime`. The fix adds the missing `'legacy_runtime'` value; no assertion was changed.

### pgTAP: `supabase test db`

All 15 files pass: **895 tests, Result: PASS**.

| file | tests |
|---|---|
| avatar_ownership | 81 |
| cosmetic_studio_catalog | 51 |
| economy_adversarial | 73 |
| economy_hardening | 31 |
| economy_ledger | 20 |
| economy_runtime | 136 |
| economy_sources | 124 |
| environment_isolation | 61 |
| perfecttap | 70 |
| purchase_ledger | 42 |
| sales_gate | 32 |
| score_integrity | 41 |
| season_calendar | 35 |
| social_history | 68 |
| support_operations | 30 |

**One existing expectation was changed.** `perfecttap.test.sql` asserted that a forged `equipped_avatar: "cat"` is shown to other players. That asserted the vulnerability itself (V3 §5.1, §5.4 "arbitrary string → reset"), so it now expects `avatar_default`.

### What the avatar_ownership suite covers

- **Catalog:** tiers and the closed `legacy_priced` set.
- **Legitimate owners kept and shown to others:** ledger purchase, season grant, starter grant through the real path, migration baseline, and a post-deploy Firebase snapshot claim through `claim_legacy_profile_fresh`.
- **Manipulation reset:**
  - unowned priced id;
  - arbitrary string;
  - non-string value;
  - forged `owned_items`, forged `public_data.equipped_avatar` and forged `profile_data`.
- **`ledger_only`:** `owned_items` and grandfathered rows never entitle; a grant does; an inactive item is refused even with a ledger record.
- **Sandbox in legacy mode:** same `ledger_only` rules; capture is restricted to `legacy_priced`.
- **Existing exposure without a new save:**
  - Every read RPC returns `avatar_default`: `get_player_profiles` (both fields), `search_players`, `get_recent_players`, `get_match_history`, `get_blocked_players`, and both v2 boards.
  - The stored value is untouched, and the next save resets it.
  - Completed-duel history is unchanged.
- **New snapshots filtered:** friend request, rematch invitation, new duel.
- **1.2.0:** v1 boards return the exact, non-empty JSON.
- **Privileges, v2 ACL parity and frozen baselines:** see below.

### Integration (real PostgREST + Auth)

`avatar_ownership.test.ts`: **3 passed, 0 failed.**

Raw responses:

- `GET /rest/v1/profiles?select=avatar`
  - as anon: HTTP 401, `42501 permission denied for table profiles`;
  - as authenticated: HTTP 403, `42501`.
- `select=id,username` as authenticated: HTTP 200.

### 1.2.0 decoder

`decoder_compat_1_2_0.swift` ran on the real v1 payload `[{"username":…,"score":4242,"verified":true}]`. Output: `OK: 1.2.0 decoder read 1 row(s)`, rc 0. Negative control: `[]` gives rc 1.

### Effective privileges, measured after all migrations

**Access to `public.profiles`:**

| role | table SELECT | `avatar` SELECT | `username` SELECT |
|---|---|---|---|
| anon | f | f | f |
| authenticated | f | **f** | t |
| PUBLIC | f | f | f |
| authenticator | f | f | f |
| service_role | t | t | t |
| postgres (owner) | t | t | t |

**Every role that can read `avatar`:**

- `postgres` (owner) and `service_role`.
- `supabase_admin` (superuser).
- `pg_read_all_data`, `supabase_read_only_user` and `supabase_etl_admin`: platform roles, none reachable through PostgREST.

`authenticator` can switch only to `anon`, `authenticated` and `service_role`. `anon` and `authenticated` are members of no role.

**Grants and policies:**

- `relacl` on `profiles`: `postgres` and `service_role` only.
- Column ACLs: `authenticated=r` on `id`, `username`, `level`, `created_at` and `updated_at` only. `avatar`, `best_scores` and `public_data` have no client grant.
- `role_table_grants`: `postgres` and `service_role` only.
- `role_column_grants`: no `avatar` grant to `anon`, `authenticated` or `PUBLIC`.
- RLS is enabled, with one policy: `SELECT` to `{authenticated}`, using `private.rls_profile_visible(id)`.
- `profiles` is not in the Realtime publication.

**`pg_default_acl` interpretation:**

- **Tables:** `postgres` in `public` grants new tables (`r`) to `postgres` and `service_role` only. So a table created by the migrations is never auto-readable by clients; this is what the pgTAP check asserts.
  - `supabase_admin`'s defaults in `public` grant tables to anon and authenticated. They apply only to objects `supabase_admin` creates. `profiles` and every app table are owned by `postgres`, so they do not apply.
  - `postgres` in `public` still grants sequences (`S`) to anon and authenticated. That is not relevant to `avatar`.
- **Functions (residual):** `postgres` in `public` grants new functions (`f`) to `authenticated` and `service_role`. A new public function is therefore client-callable unless it revokes explicitly. This migration revokes and re-grants every new function explicitly, and the existing guard refuses public `SECURITY DEFINER` functions.

**v1/v2 grant parity:** `proacl` of each v2 object equals its v1 counterpart.

- `get_leaderboard` and `get_leaderboard_v2`: `authenticated`, `service_role`. `board_avatar` has the same grants.
- Period boards, public and private: `authenticated` only.
- The public v2 functions are `SECURITY INVOKER` and `STABLE`, like v1.

### Not run, and why

- `supabase/tests/integration/backend.test.ts`, the existing end-to-end suite. It needs Edge Functions, Realtime and a fake Firebase. Its `run.sh` is wired to the 556xx stack, and the isolated stack was started without those services. The changes it would exercise (duels, friend requests, claims, Realtime rows) are covered at the database level by pgTAP.
- A data-bearing upgrade: applying this migration onto a database that already holds profiles. On the fresh stack the capture inserted 0 rows. The capture selection itself is tested through `avatar_baseline_candidates()` and `avatar_legacy_baseline_candidates()`, which are the exact queries the migration uses.

## 6. Open questions

- **O5 🔒:** whether to run the read-only grandfathered-vs-ledger report on production after deploy.
- **D5 🔒:** activation, pricing and selling path of the group-B avatars (they must stay `ledger_only`).
- Should support be given a tool to add or revoke a `grant` for disputed avatar ownership? Out of scope for 1.2.1.
- The 1.2.1 client must call `get_leaderboard_v2` / `get_period_leaderboard_v2`; C-wave work.
