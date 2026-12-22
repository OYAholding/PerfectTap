#!/usr/bin/env bash
# PerfectTap 1.2.1 database upgrade, one step at a time (approval ב1).
#
#   export PT_SUPPORT_DB_URL='postgresql://...'     # owner only; never in chat or git
#   scripts/release/upgrade-1.2.1.sh preflight      # read-only: target, CLI, exactly five pending migrations
#   scripts/release/upgrade-1.2.1.sh backup         # read-only on the server: encrypted dump, then checks the file
#   PT_CONFIRM_PRODUCTION=yes scripts/release/upgrade-1.2.1.sh apply
#                                                   # snapshot -> five migrations -> player data check
#   scripts/release/upgrade-1.2.1.sh check          # read-only: player data against the snapshot
#
# If `apply` stops in the middle, fix the cause and run `apply` again: it keeps the
# original snapshot and installs only the migrations that are still missing.
#
# `apply` refuses without a backup made by this script in the last 2 hours.
# The dump holds personal data: it is written only encrypted (openssl asks for a
# passphrase; keep it in the password manager) to ~/PerfectTap-backups, outside the repo.
# It covers the schemas auth, public, private, legacy and supabase_migrations. Vault secrets,
# function secrets and cron jobs are not in it; Supabase's own backup is the full one.
# Undo: docs/release/ROLLBACK_1.2.1.he.md.
#
# Local test: PT_UPGRADE_LOCAL=yes with a 127.0.0.1:558xx URL (isolated stack only).
set -euo pipefail
cd "$(dirname "$0")/../.."
die() { echo "REFUSING: $*" >&2; exit 2; }

EXPECTED="20261210100000 20261211100000 20261212100000 20261213100000 20261220100000"
SCHEMAS=(--schema=auth --schema=public --schema=private --schema=legacy --schema=supabase_migrations)
COUNTED="auth.users auth.identities public.profiles public.leaderboard_scores public.duels private.profile_data private.economy private.economy_events private.purchase_ledger"
CLI="2.119.0"
RB=supabase/rollback
# Reviewed content of the five migrations and the rollback files (content_sha below).
CONTENT="85a1fbfe6ec88b948dba482e9a605e374275c62e9a5500be90ebde4e89337136"
content_sha() {
  local v
  { for v in $EXPECTED; do cat supabase/migrations/"$v"_*.sql; done; cat "$RB"/*.sql; } | shasum -a 256 | cut -d' ' -f1
}
DIR="${PT_BACKUP_DIR:-$HOME/PerfectTap-backups}"

step="${1:-}"
case "$step" in preflight|backup|apply|check) ;; *) sed -n '2,20p' "$0"; exit 2;; esac
[[ -n "${PT_SUPPORT_DB_URL:-}" ]] || die "set PT_SUPPORT_DB_URL (database connection string)"
case "$DIR/" in "$PWD"/*) die "the backup folder is inside the repo";; esac
URL="$PT_SUPPORT_DB_URL"

if [[ "${PT_UPGRADE_LOCAL:-}" == yes ]]; then
  [[ "$URL" =~ @127\.0\.0\.1:558[0-9][0-9]/ ]] || die "local mode accepts only 127.0.0.1:558xx"
  REF=local
else
  # shellcheck source=../lib/perfecttap-target.sh
  source scripts/lib/perfecttap-target.sh
  REF="$(resolve_perfecttap_ref "")"
  [[ "$URL" == *"$REF"* ]] || die "PT_SUPPORT_DB_URL is not the PerfectTap project $REF"
  verify_perfecttap_target "$REF"
fi
STAMP="$DIR/last-backup-$REF"
# The password goes to the tools through the environment, not on their command line.
eval "$(PT_URL="$URL" python3 -c '
import os, shlex, urllib.parse as u
p = u.urlsplit(os.environ["PT_URL"]); host = p.netloc.rpartition("@")
user, _, pw = host[0].partition(":")
if pw: print("export PGPASSWORD=" + shlex.quote(u.unquote(pw)))
print("URL=" + shlex.quote(u.urlunsplit(p._replace(netloc=user + "@" + host[2]))))')"

q() { psql "$URL" -X -q -tA -v ON_ERROR_STOP=1 -c "$1"; }
counts() {
  local t n
  for t in $COUNTED; do
    n="$(q "select count(*) from $t")" || return 1
    [[ "$n" =~ ^[0-9]+$ ]] || return 1
    echo "$t $n"
  done
}
RESUME=no

preflight() {
  [[ "$(supabase --version 2>/dev/null | head -1)" == "$CLI" ]] || die "Supabase CLI must be $CLI"
  [[ "$(content_sha)" == "$CONTENT" ]] || die "the migration or rollback files are not the reviewed ones; use an unmodified checkout of the release"
  local applied pending
  applied="$(q 'select version from supabase_migrations.schema_migrations order by 1')"
  pending="$(comm -23 <(ls supabase/migrations | sed 's/_.*//' | sort) <(sort <<<"$applied") | xargs)"
  if [[ "$pending" != "$EXPECTED" ]]; then
    [[ -n "$pending" && "$EXPECTED" == *" $pending" && "$(q "select to_regclass('private.pre_upgrade_1_2_1') is not null")" == t ]] \
      || die "pending migrations are [${pending}], expected [${EXPECTED}]"
    RESUME=yes
  fi
  local unknown
  unknown="$(comm -13 <(ls supabase/migrations | sed 's/_.*//' | sort) <(sort <<<"$applied") | xargs)"
  [[ -z "$unknown" ]] || die "the server has migrations this checkout does not: $unknown"
  local stmt; stmt="$(q 'show log_statement')"
  [[ "$stmt" == none || "$stmt" == ddl ]] || die "log_statement is '$stmt' (must be none or ddl)"
  local vault; vault="$(q "select count(*) from vault.secrets where name like 'perfecttap_push_%'")"
  [[ "$vault" == 0 ]] || die "push Vault records already exist; push would start during the upgrade"
  if [[ $RESUME == yes ]]; then echo "OK preflight: target $REF, an earlier apply stopped; still missing: $pending"
  else echo "OK preflight: target $REF, exactly the five 1.2.1 migrations are pending, log_statement=$stmt"; fi
}

backup() {
  umask 077; mkdir -p "$DIR"; chmod 700 "$DIR"
  local base file before after
  base="$DIR/perfecttap-$REF-$(date -u +%Y%m%dT%H%M%SZ)"; file="$base.dump.enc"
  if [[ -z "${PT_BACKUP_PASSPHRASE:-}" ]]; then
    local again
    read -rsp "Backup passphrase (12+ characters, from the password manager): " PT_BACKUP_PASSPHRASE; echo
    read -rsp "Again: " again; echo
    [[ "$PT_BACKUP_PASSPHRASE" == "$again" ]] || die "the passphrases differ"
  fi
  [[ ${#PT_BACKUP_PASSPHRASE} -ge 12 ]] || die "the passphrase is shorter than 12 characters"
  export PT_BACKUP_PASSPHRASE
  local enc=(openssl enc -aes-256-cbc -pbkdf2 -iter 600000 -pass env:PT_BACKUP_PASSPHRASE)
  before="$(counts)" || die "could not count the rows"
  pg_dump "$URL" --format=custom --no-owner "${SCHEMAS[@]}" | "${enc[@]}" -salt -out "$file"
  after="$(counts)" || die "could not count the rows"
  # Read the whole finished file back and count the rows really in it. pg_restore may
  # close the pipe before openssl's last bytes; a wrong or damaged file still fails,
  # in pg_restore or in the counts.
  local rows t n lo hi bad=0
  rows="$({ "${enc[@]}" -d -in "$file" 2>/dev/null || true; } | pg_restore --data-only -f - \
      | awk '/^COPY /{t=$2;n[t]+=0;next} /^\\\.$/{t="";next} t!=""{n[t]++} END{for(k in n) print k, n[k]}')"
  while read -r t lo; do
    hi="$(awk -v t="$t" '$1==t{print $2}' <<<"$after")"
    n="$(awk -v t="$t" '$1==t{print $2}' <<<"$rows")"; n="${n:-0}"
    if ! awk -v t="$t" '$1==t{f=1} END{exit !f}' <<<"$rows"; then echo "MISSING $t in the file" >&2; bad=1
    elif (( n < (lo<hi?lo:hi) || n > (lo>hi?lo:hi) )); then echo "MISMATCH $t: file $n, server $lo..$hi" >&2; bad=1
    else echo "ok $t: $n rows"; fi
  done <<<"$before"
  [[ $bad == 0 ]] || die "the backup file does not match the server; do not continue"
  shasum -a 256 "$file" > "$file.sha256"
  echo "$file" > "$STAMP"
  echo "OK backup: $file ($(du -h "$file" | cut -f1 | xargs)), readable and complete for the counted tables"
}

check() {
  local out
  out="$(psql "$URL" -X -q -tA -F '|' -v ON_ERROR_STOP=1 -f "$RB/20261220_player_data_check.sql")"
  echo "$out"
  [[ "$(grep -c '|' <<<"$out")" == 7 && "$(grep -c '|0$' <<<"$out")" == 7 ]] \
    || die "player data differs from the snapshot; stop and follow ROLLBACK_1.2.1.he.md"
  echo "OK check: 0 affected accounts in all seven rows"
}

apply() {
  [[ "${PT_CONFIRM_PRODUCTION:-}" == yes ]] || die "set PT_CONFIRM_PRODUCTION=yes only after the owner approved ב1"
  [[ -n "$(find "$STAMP" -mmin -120 2>/dev/null)" ]] || die "no backup from the last 2 hours; run: $0 backup"
  shasum -a 256 -c "$(cat "$STAMP").sha256" >/dev/null || die "the backup file changed or is missing"
  preflight
  local rows profiles snap
  if [[ $RESUME == no ]]; then
    rows="$(psql "$URL" -X -q -tA -F ' ' -v ON_ERROR_STOP=1 -v operator=owner -v ticket=REL-121 -v reason='snapshot before 1.2.1' \
              -f "$RB/20261220_pre_upgrade_snapshot.sql" | tail -1)"
    read -r profiles snap _ <<<"$rows"
    [[ -n "${snap:-}" && "$profiles" == "$snap" ]] || die "snapshot incomplete: $rows"
    echo "OK snapshot: $snap of $profiles profiles"
  else
    echo "OK snapshot: keeping the one made before the first migration"
  fi
  if ! supabase db push --db-url "$URL" --yes; then
    echo "STOPPED: the migrations did not finish. Recorded on the server:" >&2
    q "select version from supabase_migrations.schema_migrations where version = any(string_to_array('$EXPECTED',' ')) order by 1" >&2 || true
    ( check ) || true
    die "do not open 1.2.1. Fix the cause and run apply again, or follow ROLLBACK_1.2.1.he.md"
  fi
  [[ "$(q "select count(*) from supabase_migrations.schema_migrations where version = any(string_to_array('$EXPECTED',' '))")" == 5 ]] \
    || die "not all five migrations are recorded"
  echo "OK migrations: all five recorded"
  check
  [[ "$(q "select count(*) from vault.secrets where name like 'perfecttap_push_%'")" == 0 ]] \
    || die "could not confirm that push is off (Vault records)"
  echo "OK push is still off (no Vault records)"
  echo "Next: test the live 1.2.0 app now (sign in, save, friends, duel, leaderboard)."
}

"$step"
