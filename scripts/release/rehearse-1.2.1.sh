#!/usr/bin/env bash
# Rehearses the 1.2.1 upgrade AND its rollback on a restored copy of a real backup.
#
#   scripts/release/rehearse-1.2.1.sh ~/PerfectTap-backups/perfecttap-<ref>-<time>.dump.enc
#
# Isolation: a throw-away Postgres container with NO network (--network none, no
# published port). It cannot reach Production, Apple or anything else, so no alert can
# be sent. The decrypted data exists only in the container's memory (tmpfs): it is piped
# in, never written to a file, and disappears when the container is removed at the end,
# also after a failure or Ctrl-C.
#
# It asks for the passphrase again on purpose: paste it from the password manager, which
# proves that the stored key opens the backup.
#
# Steps: restore everything -> each row equals the backup -> snapshot, five migrations ->
# each old row unchanged -> new player activity -> full rollback -> nothing lost ->
# remove. Prints table names, counts and results only; no player data.
# Success writes <backup>.rehearsed, which `upgrade-1.2.1.sh apply` requires.
set -euo pipefail
cd "$(dirname "$0")/../.."
die() { echo "FAILED: $*" >&2; exit 1; }
FILE="${1:-}"; [[ -f "$FILE" && -f "$FILE.digests" && -f "$FILE.sha256" ]] || die "pass a backup file made by upgrade-1.2.1.sh"
FILE="$(cd "$(dirname "$FILE")" && pwd)/$(basename "$FILE")"
( cd "$(dirname "$FILE")" && shasum -a 256 -c "$FILE.sha256" ) >/dev/null 2>&1 || die "the backup file changed"
UP=scripts/release/upgrade-1.2.1.sh; RB=supabase/rollback
eval "$(sed -n '/^EXPECTED=/p;/^RB=/p;/^CONTENT=/p;/^content_sha() {/,/^}/p' "$UP")"
[[ "$(content_sha)" == "$CONTENT" ]] || die "the migration or rollback files are not the reviewed ones"
IMAGE="${PT_REHEARSAL_IMAGE:-public.ecr.aws/supabase/postgres:17.11.0.018}"
docker image inspect "$IMAGE" >/dev/null 2>&1 || die "Docker is not running or the image $IMAGE is missing"
[[ "$(sed -n 's/^postgres \([0-9]*\).*/\1/p' "$FILE.inventory")" == 17 ]] || die "the server is not Postgres 17"
if [[ -z "${PT_BACKUP_PASSPHRASE:-}" ]]; then read -rsp "Backup passphrase (paste it from the password manager): " PT_BACKUP_PASSPHRASE; echo; fi
export PT_BACKUP_PASSPHRASE

C="perfecttap-rehearsal-$$"; TMP="$(mktemp -d)"; chmod 700 "$TMP"; START=$SECONDS
gone() {
  local rc=$?
  docker rm -f "$C" >/dev/null 2>&1 || true; rm -rf "$TMP"
  if docker ps -a --format '{{.Names}}' | grep -qx "$C"; then echo "WARNING: remove the container by hand: docker rm -f $C" >&2; rc=1
  else echo "Removed: container, its data and temporary files"; fi
  exit "$rc"
}
trap gone EXIT; trap 'exit 130' INT TERM
export PGPASSWORD; PGPASSWORD="$(openssl rand -hex 16)"
POSTGRES_PASSWORD="$PGPASSWORD" docker run -d --rm --name "$C" --network none --log-driver none --memory 2g --memory-swap 2g \
  --tmpfs /var/lib/postgresql/data:rw,size=700m -e POSTGRES_PASSWORD -e PGPASSWORD "$IMAGE" >/dev/null
[[ "$(docker inspect "$C" --format '{{.HostConfig.NetworkMode}} {{len .HostConfig.PortBindings}}')" == "none 0" ]] || die "the container is not isolated"
for i in $(seq 90); do docker exec "$C" pg_isready -q -h 127.0.0.1 -U supabase_admin && break; [[ $i == 90 ]] && die "the database did not start"; sleep 1; done
db() { docker exec -i "$C" psql -h 127.0.0.1 -d postgres -X -q -v ON_ERROR_STOP=1 -v VERBOSITY=terse "$@"; }   # -U <role> first
q() { db -U postgres -tA -c "$1"; }
digests() { db -U supabase_admin -tA < scripts/release/row-digests.sql > "$TMP/$1"; }
changed() { diff "$TMP/$1" "$TMP/$2" | sed -n 's/^[<>] \([^|]*\)|.*/\1/p' | sort -u | xargs; }
say() { echo "ok $1 ($((SECONDS - START))s)"; }
if docker exec "$C" bash -c 'exec 3<>/dev/tcp/1.1.1.1/443' 2>/dev/null; then die "the container can reach the internet"; fi
say "isolated: no network, no port, data in memory only"

db -U supabase_admin >/dev/null 2>&1 <<'SQL' || die "could not empty the new database"
drop schema if exists auth cascade; drop schema if exists private cascade; drop schema if exists legacy cascade;
drop schema if exists supabase_migrations cascade; drop schema if exists public cascade;
create extension if not exists pg_cron;
SQL
{ openssl enc -d -aes-256-cbc -pbkdf2 -iter 600000 -pass env:PT_BACKUP_PASSPHRASE -in "$FILE" 2>/dev/null || true; } |
  docker exec -i "$C" pg_restore -h 127.0.0.1 -U supabase_admin -d postgres --exit-on-error 2>&1 |
  { grep -E "error:|Command was" || true; } | cut -c1-160 > "$TMP/restore.err" \
  || { head -4 "$TMP/restore.err" >&2; die "the backup did not restore (wrong passphrase, or see above)"; }
digests restored
diff -q "$FILE.digests" "$TMP/restored" >/dev/null || die "restored rows differ from the backup in: $(diff "$FILE.digests" "$TMP/restored" | sed -n 's/^[<>] \([^|]*\)|.*/\1/p' | sort -u | xargs)"
say "restored from the file alone: $(wc -l < "$TMP/restored" | xargs) tables, $(awk -F'|' '{s+=$2} END{print s}' "$TMP/restored") rows, every row identical"

op() { db -U postgres -v operator=rehearsal -v ticket=REL-121 -v reason='local upgrade rehearsal' < "$RB/20261220_$1.sql" > "$TMP/$1.out" 2>&1 || { tail -3 "$TMP/$1.out" | cut -c1-200 >&2; die "$1"; }; }
data_check() {
  local out; out="$(db -U postgres -tA -F '|' < "$RB/20261220_player_data_check.sql")"
  [[ "$(grep -c '|' <<<"$out")" == 7 && "$(grep -c '|0$' <<<"$out")" == 7 ]] || { echo "$out" >&2; die "player data check $1"; }
}
op pre_upgrade_snapshot
digests before
for v in $EXPECTED; do
  f="$(ls supabase/migrations/"$v"_*.sql)"
  { cat "$f"; printf "\ninsert into supabase_migrations.schema_migrations (version, name) values ('%s', '%s');\n" "$v" "$(basename "$f" .sql | cut -d_ -f2-)"; } |
    db -U postgres -1 > "$TMP/mig.out" 2>&1 || { grep -m2 ERROR "$TMP/mig.out" | cut -c1-200 >&2; die "migration $v"; }
done
digests after
awk -F'|' 'NR==FNR{old[$1]=1;next} $1 in old' "$TMP/before" "$TMP/after" > "$TMP/after_old"
[[ "$(wc -l < "$TMP/before")" == "$(wc -l < "$TMP/after_old")" ]] || die "a table disappeared"
[[ "$(changed before after_old)" == supabase_migrations.schema_migrations ]] || die "the migrations changed rows in: $(changed before after_old)"
data_check "after the migrations"
say "five migrations: every row of every 1.2.0 table identical, data check 0 in all seven rows"

db -U postgres < scripts/release/rehearsal-activity.sql > "$TMP/act.out" 2>&1 || { grep -m2 ERROR "$TMP/act.out" | cut -c1-200 >&2; die "player activity on 1.2.1"; }
NEW_SQL="select concat_ws(' ', (select count(*) from public.profiles where username = 'rehearsal_new'), (select count(*) from private.purchase_ledger where transaction_id = 'rehearsal-tx-1'),
  (select count(*) from public.friendships where 'fe000000-0000-4000-8000-000000000001' in (user_a, user_b)),
  (select count(*) from public.duels where status = 'completed' and 'fe000000-0000-4000-8000-000000000001' in (host_id, guest_id)),
  (select count(*) from public.leaderboard_scores where user_id = 'fe000000-0000-4000-8000-000000000001'),
  (select count(*) from private.economy_events where event_key = 'fe000000-0000-4000-8000-0000000000e1') + (select count(*) from private.economy_grants where event_key = 'fe000000-0000-4000-8000-0000000000e1') > 0)"
[[ "$(q "$NEW_SQL")" == "1 1 1 1 1 t" ]] || die "the new activity was not stored: $(q "$NEW_SQL")"
digests active
op push_containment; op avatar_ownership_rollback
digests rolled
extra="$(changed active rolled | tr ' ' '\n' | grep -vE '^private\.(push_|support_actions$)' | xargs || true)"
[[ -z "$extra" ]] || die "the rollback changed rows in: $extra"
MASK="select md5(string_agg(x, '' order by x)) from (select md5((to_jsonb(p) - 'avatar' - 'updated_at' - 'public_data')::text || (p.public_data - 'equipped_avatar')::text) x from public.profiles p
  union all select md5((d.data - 'avatar' - 'equipped_avatar')::text || d.id) from private.profile_data d) z"
M="$(q "$MASK")"
op avatar_restore
FIELDS="$(awk -F'|' 'NF==2 && $2 ~ /^ *[0-9]+ *$/ {gsub(/ /,"",$2); print $2}' "$TMP/avatar_restore.out")"
[[ -n "$FIELDS" ]] || die "the avatar restore gave no result"
[[ "$(q "select count(*) from private.pre_upgrade_1_2_1 s join public.profiles p on p.id = s.user_id where p.avatar is distinct from s.avatar")" == 0 ]] \
  || die "an avatar is not back to its value before the upgrade"
digests final
extra="$(changed rolled final | tr ' ' '\n' | grep -vE '^(public\.profiles|private\.(profile_data|economy|support_actions))$' | xargs || true)"
[[ -z "$extra" ]] || die "the avatar restore changed rows in: $extra"
[[ "$(q "$MASK")" == "$M" ]] || die "the avatar restore changed more than avatars"
grep "^private.economy|" "$TMP/rolled" | diff -q - <(grep "^private.economy|" "$TMP/final") >/dev/null || die "the avatar restore touched balances"
[[ "$(q "$NEW_SQL")" == "1 1 1 1 1 t" ]] || die "the rollback lost new activity"
data_check "after the rollback"
say "full rollback: old data intact; every avatar is back ($FIELDS fields restored); the new account, purchase, friend, duel, score and reward are kept"

if [[ -n "${PT_REHEARSAL_CONTROL:-}" ]]; then   # test only: one changed value must be noticed
  db -U supabase_admin -c "set session_replication_role = replica; update private.profile_data set data = data || '{\"x\":1}' where id = (select min(id::text)::uuid from private.profile_data)"
  digests control; [[ "$(changed final control)" == private.profile_data ]] && say "control: one changed value in one row is detected" || die "control"
fi
echo "$(shasum -a 256 < "$FILE" | cut -d' ' -f1) $CONTENT" > "$FILE.rehearsed"
echo "PASSED rehearsal in $((SECONDS - START))s"
