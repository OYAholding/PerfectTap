#!/usr/bin/env bash
# scripts/release/upgrade-1.2.1.sh against a local 1.2.0 database, and a full restore
# of the backup it makes.
#
#   reset to the 1.2.0 head → seed → the refusals → preflight → backup → apply that
#   fails after the third migration → apply again (resumes) →
#   check → reset to 1.2.0 → load the decrypted backup → every row of auth.users,
#   auth.identities, public.*, private.* and legacy.* equals the state at backup time.
#
# Usage: g_upgrade_script_backup_restore.sh <workdir> <repo>   (ISOLATED, already started
# 558xx stack). LOCAL ONLY; proves the procedure, not Production's own data or load.
set -euo pipefail
WD="$(cd "${1:?usage: $0 <workdir> <repo>}" && pwd)"; REPO="$(cd "${2:?repo}" && pwd)"
HERE="$REPO/supabase/tests/upgrade"; UP="$REPO/scripts/release/upgrade-1.2.1.sh"
MIGS=(20261210100000_avatar_ownership.sql 20261211100000_economy_event_status.sql 20261212100000_push_notifications.sql 20261213100000_push_wake_pg_net.sql 20261220100000_push_first_enable.sql)
SB=(supabase --workdir "$WD"); HOLD="$WD/.held_migrations_g"; TMP="$(mktemp -d)"
STATUS=$("${SB[@]}" status -o json 2>/dev/null)
j() { echo "$STATUS" | python3 -c "import json,sys; print(json.load(sys.stdin)[\"$1\"])"; }
DB=$(j DB_URL); API=$(j API_URL); KEY=$(j PUBLISHABLE_KEY)
[[ "$DB" =~ @127\.0\.0\.1:558[0-9][0-9]/ ]] || { echo "refusing: not the isolated 558xx stack" >&2; exit 2; }
ADMIN="${DB/postgres:postgres@/supabase_admin:postgres@}"
PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); echo "ok - $1"; }; bad() { FAIL=$((FAIL+1)); echo "not ok - $1"; }
q() { psql "$DB" -X -q -tA -v ON_ERROR_STOP=1 -c "$1"; }
export PT_UPGRADE_LOCAL=yes PT_SUPPORT_DB_URL="$DB?sslmode=disable" PT_BACKUP_DIR="$TMP/backups" PT_BACKUP_PASSPHRASE="local-test-passphrase"
run() { "$UP" "$1" > "$TMP/$2.log" 2>&1; }
yes_() { if run "$1" "$3"; then ok "$2"; else bad "$2"; tail -8 "$TMP/$3.log" | sed 's/^/#   /'; fi; }
no_() { # step, label, log, expected text
  if run "$1" "$3"; then bad "$2 (it ran)"; elif grep -q "$4" "$TMP/$3.log"; then ok "$2"; else bad "$2 (other error)"; tail -4 "$TMP/$3.log" | sed 's/^/#   /'; fi; }

mkdir -p "$HOLD"
back() { for m in "${MIGS[@]}"; do [ -f "$HOLD/$m" ] && mv "$HOLD/$m" "$WD/supabase/migrations/$m"; done; rmdir "$HOLD" 2>/dev/null || true; [ -z "${PT_KEEP_LOGS:-}" ] || cp "$TMP"/*.log "$PT_KEEP_LOGS"/; rm -rf "$TMP"; }
trap back EXIT
for m in "${MIGS[@]}"; do mv "$WD/supabase/migrations/$m" "$HOLD/$m"; done
"${SB[@]}" db reset --local >/dev/null 2>&1
VIEWER=$(curl -sf "$API/auth/v1/signup" -H "apikey: $KEY" -H 'Content-Type: application/json' -d '{}' | python3 -c 'import json,sys; print(json.load(sys.stdin)["user"]["id"])')
q "insert into public.profiles(id, username) values ('$VIEWER', 'viewer_up') on conflict (id) do nothing" 2>/dev/null || true
psql "$DB" -X -q -v ON_ERROR_STOP=1 -v viewer="$VIEWER" -f "$HERE/seed_1_2_0.psql" > /dev/null

digest() { # one line per table: name, rows, digest of all rows
  local t
  q "select format('%I.%I', schemaname, tablename) from pg_tables where schemaname in ('public','private','legacy')
       and tablename <> 'pre_upgrade_1_2_1' union all select 'auth.users' union all select 'auth.identities' order by 1" |
  while read -r t; do echo "$t $(psql "$ADMIN" -X -q -tA -F ' ' -c "select count(*), md5(coalesce(string_agg(r::text, '|' order by r::text), '')) from $t r")"; done
}

no_ apply "apply refuses without the confirmation variable" a1 "PT_CONFIRM_PRODUCTION"
export PT_CONFIRM_PRODUCTION=yes
no_ apply "apply refuses without a fresh backup" a2 "no backup"
PT_SUPPORT_DB_URL="postgresql://u:p@db.example.com:5432/postgres" no_ preflight "a foreign address is refused" a3 "REFUSING"
for pw in '[secretpw]' 'secret#pw' 'secret/pw'; do
  PT_SUPPORT_DB_URL="${DB/postgres:postgres@/postgres:$pw@}" no_ preflight "an unreadable password stops the tool: $pw" a6 "percent-encode"
  if grep -qF "$pw" "$TMP/a6.log"; then bad "the password was printed"; fi
done
yes_ preflight "preflight finds exactly the five migrations" p1
digest > "$TMP/before.txt"
yes_ backup "encrypted backup, read back and counted" b1
FILE="$(cat "$TMP/backups/last-backup-local")"
[ "$(stat -f %Lp "$FILE" 2>/dev/null || stat -c %a "$FILE")" = 600 ] && ok "the backup file is private to its owner" || bad "backup file mode"
grep -aqE "viewer_up|PGDMP" "$FILE" && bad "the backup file is readable as plain text" || ok "the backup file is encrypted"
[ "$(find "$TMP/backups" -type f | wc -l | xargs)" = 5 ] && ok "no unencrypted copy is left" || bad "unexpected files in the backup folder"
no_ apply "apply refuses a backup that was not rehearsed" r0 "did not pass the rehearsal"
REH="$REPO/scripts/release/rehearse-1.2.1.sh"
if PT_BACKUP_PASSPHRASE="not-the-passphrase" "$REH" "$FILE" > "$TMP/r1.log" 2>&1; then bad "a wrong passphrase must fail"; else ok "the rehearsal fails with a wrong passphrase"; fi
[ -f "$FILE.rehearsed" ] && bad "a failed rehearsal left a pass mark" || ok "a failed rehearsal leaves no pass mark"
if PT_REHEARSAL_CONTROL=1 "$REH" "$FILE" > "$TMP/r2.log" 2>&1; then ok "offline rehearsal: restore, upgrade, new activity, full rollback"; else bad "offline rehearsal"; fi
sed 's/^/#   /' "$TMP/r2.log"
grep -qE "every avatar is back \([1-9]" "$TMP/r2.log" && ok "the rehearsal really restored an avatar" || bad "no avatar was restored in the rehearsal"
[ "$(docker ps -a --format '{{.Names}}' | grep -c perfecttap-rehearsal)" = 0 ] && ok "no rehearsal container is left" || bad "rehearsal container left"
no_ cleanup "cleanup refuses before a successful apply" cl0 "the backups stay"
cp "$FILE" "$TMP/keep"; printf x >> "$FILE"
no_ apply "apply refuses a changed backup file" a4 "changed or is missing"
cp "$TMP/keep" "$FILE"
psql "$DB" -X -q -c "begin; lock table public.profiles in row exclusive mode; select pg_sleep(20); rollback" >/dev/null 2>&1 & HOLDER=$!
sleep 1; T0=$SECONDS
no_ apply "a busy table: the migration gives up instead of making players wait" lk "lock timeout"
[ $((SECONDS - T0)) -lt 15 ] && ok "and it gives up quickly ($((SECONDS - T0))s)" || bad "it waited $((SECONDS - T0))s"
wait "$HOLDER" || true
[ "$(q "select count(*) from supabase_migrations.schema_migrations where version >= '20261210100000'")" = 0 ] && ok "nothing was installed" || bad "partly installed after the lock timeout"
psql "$ADMIN" -X -q -v ON_ERROR_STOP=1 -c "create function public.pt_break() returns event_trigger language plpgsql as \$\$ begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261212100000') then raise exception 'forced failure'; end if; end \$\$" \
  -c "create event trigger pt_break on ddl_command_start execute function public.pt_break()" >/dev/null
no_ apply "a failure in the fourth migration stops apply with instructions" f1 "run apply again"
grep -q "OK check: 0 affected" "$TMP/f1.log" && ok "player data is checked after the partial run" || { bad "no data check after the partial run"; tail -12 "$TMP/f1.log" | sed 's/^/#   /'; }
[ "$(q "select count(*) from supabase_migrations.schema_migrations where version >= '20261210100000'")" = 3 ] && ok "exactly three migrations are recorded" || { bad "recorded migrations after the failure"; q "select version from supabase_migrations.schema_migrations where version >= '20261210100000'" | sed 's/^/#   /'; }
psql "$ADMIN" -X -q -v ON_ERROR_STOP=1 -c "drop event trigger pt_break" -c "drop function public.pt_break()" >/dev/null
no_ backup "a new backup in the middle of the upgrade is refused" b2 "already installed"
yes_ preflight "preflight recognises the partial upgrade" p3
yes_ apply "apply: the original snapshot, five migrations, 0 affected accounts, push off" a5
grep -q "OK push is still off" "$TMP/a5.log" && ok "push stays off after the migrations" || bad "push state after the migrations"
yes_ check "check can be run again" c1
rm "$TMP/backups/applied-local"
yes_ apply "apply finishes the checks when all five are in but it was cut off" a7
[ -f "$TMP/backups/applied-local" ] && ok "the successful apply is recorded" || bad "applied mark"
yes_ cleanup "cleanup keeps the backup during the 14 days" cl1; grep -q "^KEEP" "$TMP/cl1.log" && ok "it says so" || bad "cleanup wording"
cp -p "$TMP/backups/last-backup-local" "$TMP/lb"; mkdir "$TMP/old"; cp -p "$TMP/backups"/perfecttap-local-* "$TMP/old/"
touch -t "$(date -v-15d +%Y%m%d%H%M)" "$TMP/backups/applied-local" "$TMP/backups"/perfecttap-local-*
yes_ cleanup "after 14 days cleanup lists the files and deletes nothing" cl2
[ "$(ls "$TMP/backups" | grep -c '^perfecttap-local-')" = 5 ] && ok "nothing was deleted without the confirmation" || bad "cleanup deleted early"
export PT_CONFIRM_DELETE=yes; yes_ cleanup "with the confirmation it deletes them" cl3; unset PT_CONFIRM_DELETE
[ "$(ls "$TMP/backups" | grep -c '^perfecttap-local-')" = 0 ] && ok "the expired backup is gone" || bad "expired files left"
cp -p "$TMP/old"/* "$TMP/backups/"
grep -q "keeping the one made before" "$TMP/a5.log" && ok "the second apply keeps the first snapshot" || bad "snapshot on resume"
no_ preflight "preflight refuses once the migrations are in" p2 "pending migrations are"

# The operator commands: rollback steps through the tool, and the push switch (database part).
rb() { local want=$1 name=$2 rc=0; shift 2; "$UP" rollback "$@" > "$TMP/rb.log" 2>&1 || rc=$?; [ $rc = "$want" ] && ok "$name" || { bad "$name (rc=$rc)"; tail -4 "$TMP/rb.log" | sed 's/^/#   /'; }; }
( unset PT_CONFIRM_PRODUCTION; rb 2 "rollback refuses without the confirmation" contain 'kit rollback test'; [ "$FAIL" = 0 ] ) && PASS=$((PASS+1)) || bad "rollback confirmation"
export PT_CONFIRM_PRODUCTION=yes
rb 2 "rollback refuses an unknown step" everything 'kit rollback test'
rb 2 "rollback refuses without a reason" contain ''
PUSHSW="$REPO/scripts/release/push-enable.sh"; export PT_PUSH_LOCAL_URL="$DB"
"$PUSHSW" check > "$TMP/ps1.log" 2>&1 && grep -q "Push is OFF" "$TMP/ps1.log" && ok "push switch: check says OFF" || { bad "push switch check"; tail -4 "$TMP/ps1.log" | sed 's/^/#   /'; }
: > "$TMP/AuthKey_TESTTEST12.p8"
if "$PUSHSW" on "$TMP/AuthKey_TESTTEST12.p8" > "$TMP/ps2.log" 2>&1; then bad "push switch reported success without a 200"; else grep -q "Push is off again" "$TMP/ps2.log" && ok "push switch: a failed test call turns push off again" || { bad "push switch failure path"; tail -4 "$TMP/ps2.log" | sed 's/^/#   /'; }; fi
[ "$(q "select count(*) from vault.secrets where name = 'perfecttap_push_dispatch_url'")" = 0 ] && ok "push switch: the URL record is gone" || bad "URL record left"
"$PUSHSW" off > "$TMP/ps3.log" 2>&1 && ok "push switch: off can be repeated" || bad "push switch off"
unset PT_PUSH_LOCAL_URL
rb 0 "rollback contain runs through the tool" contain 'kit rollback test'
rb 0 "rollback avatar runs through the tool" avatar 'kit rollback test'
rb 0 "rollback restore runs through the tool" restore 'kit rollback test'
unset PT_CONFIRM_PRODUCTION
yes_ check "player data is intact after the rollback" c9

"${SB[@]}" db reset --local >/dev/null 2>&1
PGOPTIONS='-c session_replication_role=replica' psql "$ADMIN" -X -q -v ON_ERROR_STOP=1 -c "do \$\$ declare s text; begin
  select string_agg(format('%I.%I', schemaname, tablename), ', ') into s from pg_tables
   where schemaname in ('public','private','legacy') or (schemaname = 'auth' and tablename in ('users','identities'));
  execute 'truncate ' || s || ' cascade'; end \$\$" >/dev/null
openssl enc -aes-256-cbc -pbkdf2 -iter 600000 -d -pass env:PT_BACKUP_PASSPHRASE -in "$FILE" -out "$TMP/plain"
pg_restore -l "$TMP/plain" | grep -E "TABLE DATA (public|private|legacy) |TABLE DATA auth (users|identities) |SEQUENCE SET (public|private|legacy) " > "$TMP/toc"
if PGOPTIONS='-c session_replication_role=replica' pg_restore --data-only --exit-on-error -L "$TMP/toc" -d "$ADMIN" "$TMP/plain" > "$TMP/r.log" 2>&1; then ok "the backup loads into a clean 1.2.0 database"
else bad "restore"; head -5 "$TMP/r.log" | sed 's/^/#   /'; fi
digest > "$TMP/after.txt"
if diff "$TMP/before.txt" "$TMP/after.txt" > "$TMP/d"; then ok "every row equals the state at backup time ($(wc -l < "$TMP/before.txt" | xargs) tables, $(awk '{s+=$2} END{print s}' "$TMP/before.txt") rows)"
else bad "restored rows differ"; head -8 "$TMP/d" | sed 's/^/#   /'; fi
echo "# passed $PASS, failed $FAIL"
[ "$FAIL" = 0 ]
