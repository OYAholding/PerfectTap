#!/usr/bin/env bash
# PerfectTap 1.2.1 database upgrade, one step at a time (approval ב1).
#
#   export PT_SUPPORT_DB_URL='postgresql://...'     # owner only; never in chat or git
#                                                   # or PT_SUPPORT_DB_URL=linked: no password; the signed-in
#                                                   # Supabase CLI issues a short-lived login for each step
#   scripts/release/upgrade-1.2.1.sh preflight      # read-only: target, CLI, exactly five pending migrations
#   scripts/release/upgrade-1.2.1.sh backup         # read-only on the server: encrypted dump, then checks the file
#   PT_CONFIRM_PRODUCTION=yes scripts/release/upgrade-1.2.1.sh apply
#                                                   # snapshot -> five migrations -> player data check
#   scripts/release/upgrade-1.2.1.sh check          # read-only: player data against the snapshot
#   PT_CONFIRM_PRODUCTION=yes scripts/release/upgrade-1.2.1.sh rollback <contain|avatar|restore|reenable> '<reason>'
#                                                   # one reviewed file of ROLLBACK_1.2.1.he.md (א׳, ב׳, ו׳, ג׳)
#
# If `apply` stops in the middle, fix the cause and run `apply` again (no new backup): it
# keeps the original backup and snapshot and installs only the migrations that are still missing.
#
#   scripts/release/rehearse-1.2.1.sh <backup file> # between backup and apply: the whole upgrade and the whole
#                                                   # rollback on a restored copy, offline, on this Mac
#   scripts/release/upgrade-1.2.1.sh cleanup        # lists backups past the 14 days; deletes with PT_CONFIRM_DELETE=yes
#
# `apply` refuses without a backup made by this script in the last 2 hours that also
# passed the rehearsal.
# The dump holds personal data: it is written only encrypted (openssl asks for a
# passphrase; keep it in the password manager) to ~/PerfectTap-backups, outside the repo.
# It covers the schemas auth, public, private, legacy and supabase_migrations: every
# player table. Next to it: .digests (one fingerprint per table, taken in the same
# database snapshot as the dump) and .inventory (names of what is NOT in the dump: Vault
# entries, jobs, publications, functions, function secrets; never a value). How to
# rebuild those: docs/release/BACKUP_1.2.1.he.md.
# Undo: docs/release/ROLLBACK_1.2.1.he.md.
#
# Local test: PT_UPGRADE_LOCAL=yes with a 127.0.0.1:558xx URL (isolated stack only).
set -euo pipefail
cd "$(dirname "$0")/../.."
die() { echo "REFUSING: $*" >&2; exit 2; }

EXPECTED="20261210100000 20261211100000 20261212100000 20261213100000 20261220100000"
SCHEMAS=(--schema=auth --schema=public --schema=private --schema=legacy --schema=supabase_migrations)
CLI="2.119.0"
RB=supabase/rollback
# Reviewed content of the five migrations and the rollback files (content_sha below).
CONTENT="b24aad4c32dcde06fd07c2a10a6ee2be00a7a71fbd661ac43d0dcf0f649ac355"
content_sha() {
  local v
  { for v in $EXPECTED; do cat supabase/migrations/"$v"_*.sql; done; cat "$RB"/*.sql; } | shasum -a 256 | cut -d' ' -f1
}
DIR="${PT_BACKUP_DIR:-$HOME/PerfectTap-backups}"

KEEP_DAYS=14
SELF="$PWD/scripts/release/upgrade-1.2.1.sh"

if [[ "${1:-}" == __dump ]]; then   # called by backup() inside its database snapshot
  [[ -n "${PT_SNAP:-}" && -n "${PT_DUMP_URL:-}" && -n "${PT_DUMP_FILE:-}" ]] || die "internal step"
  pg_dump "$PT_DUMP_URL" --snapshot="$PT_SNAP" --format=custom "${SCHEMAS[@]}" |
    openssl enc -aes-256-cbc -pbkdf2 -iter 600000 -pass env:PT_BACKUP_PASSPHRASE -salt -out "$PT_DUMP_FILE"
  exit
fi

step="${1:-}"
case "$step" in preflight|backup|apply|check|rollback|cleanup) ;; *) sed -n '2,34p' "$0"; exit 2;; esac
[[ "$step" == cleanup || -n "${PT_SUPPORT_DB_URL:-}" ]] || die "set PT_SUPPORT_DB_URL (database connection string)"
case "$DIR/" in "$PWD"/*) die "the backup folder is inside the repo";; esac
case "$DIR/" in *"/Mobile Documents/"*|*/CloudStorage/*|*/Dropbox/*) die "the backup folder is synced to a cloud service";; esac
mkdir -p "$DIR"; chmod 700 "$DIR"
git -C "$DIR" rev-parse --git-dir >/dev/null 2>&1 && die "the backup folder is inside a git repository"
URL="${PT_SUPPORT_DB_URL:-}"

if [[ "${PT_UPGRADE_LOCAL:-}" == yes ]]; then
  [[ "$step" == cleanup || "$URL" =~ @127\.0\.0\.1:558[0-9][0-9]/ ]] || die "local mode accepts only 127.0.0.1:558xx"
  REF=local
else
  # shellcheck source=../lib/perfecttap-target.sh
  source scripts/lib/perfecttap-target.sh
  REF="$(resolve_perfecttap_ref "")"
  [[ "$step" == cleanup || "$URL" == linked || "$URL" == *"$REF"* ]] || die "PT_SUPPORT_DB_URL is not the PerfectTap project $REF"
  [[ "$step" == cleanup ]] || verify_perfecttap_target "$REF"
fi
STAMP="$DIR/last-backup-$REF"
# The password goes to the tools through the environment, not on their command line.
# linked: the CLI's own temporary login (valid for minutes, member of postgres). Each CLI
# database command replaces it, so login() runs again after them.
PUSH=()
login() {
  [[ "${LINKED:-}" == yes ]] || return 0
  local creds
  creds="$(supabase db dump --linked --project-ref "$REF" --dry-run 2>/dev/null | PT_REF="$REF" python3 -c '
import os, re, shlex, sys
v = dict(re.findall(r"^export (PG[A-Z]+)=\"(.*)\"$", sys.stdin.read(), re.M)); ref = os.environ["PT_REF"]
if not all(v.get(k) for k in ("PGHOST", "PGPORT", "PGUSER", "PGPASSWORD")): sys.exit(1)
if ref not in v["PGHOST"] + v["PGUSER"] or v["PGPORT"] != "5432": sys.exit(1)
print("export PGPASSWORD=" + shlex.quote(v["PGPASSWORD"]))
print("URL=" + shlex.quote("postgresql://%s@%s:5432/postgres" % (v["PGUSER"], v["PGHOST"])))')" \
    || die "the Supabase CLI did not issue a login for $REF"
  eval "$creds"
  export PGSSLMODE=require PGOPTIONS="-c role=postgres"
}
if [[ "$step" != cleanup && "$REF" != local && "$URL" == linked ]]; then
  LINKED=yes; PUSH=(--linked --project-ref "$REF"); unset PT_SUPPORT_DB_URL
  login
  [[ "$(psql "$URL" -X -q -tA -c 'select current_user')" == postgres ]] || die "the temporary login does not work as postgres"
elif [[ "$step" != cleanup ]]; then
  parsed="$(PT_URL="$URL" python3 -c '
import os, shlex, sys, urllib.parse as u
try:
    p = u.urlsplit(os.environ["PT_URL"]); port = p.port
    ok = p.username and p.password and p.hostname and port and not p.fragment
    mode = u.parse_qs(p.query).get("sslmode", ["require"])[0]
except ValueError: ok = False
if not ok: sys.exit(1)
if "127.0.0.1" != p.hostname and (port == 6543 or mode not in ("require", "verify-ca", "verify-full")): sys.exit(3)
print("export PGPASSWORD=" + shlex.quote(u.unquote(p.password)))
print("URL=" + shlex.quote(u.urlunsplit(p._replace(netloc=p.netloc.rpartition("@")[0].partition(":")[0] + "@" + p.netloc.rpartition("@")[2]))))' 2>/dev/null)" || {
    [[ $? == 3 ]] && die "use the Session pooler (port 5432, not 6543) with sslmode=require"
    die "cannot read PT_SUPPORT_DB_URL; remove the [ ] around the password and percent-encode its special characters"
  }
  eval "$parsed"; unset parsed PT_SUPPORT_DB_URL
  [[ "$REF" == local ]] || export PGSSLMODE=require
  PUSH=(--db-url "$URL")
fi

q() { psql "$URL" -X -q -tA -v ON_ERROR_STOP=1 -c "$1"; }
RESUME=no

preflight() {
  [[ "$(supabase --version 2>/dev/null | head -1)" == "$CLI" ]] || die "Supabase CLI must be $CLI"
  [[ "$(content_sha)" == "$CONTENT" ]] || die "the migration or rollback files are not the reviewed ones; use an unmodified checkout of the release"
  local applied pending
  applied="$(q 'select version from supabase_migrations.schema_migrations order by 1')"
  pending="$(comm -23 <(ls supabase/migrations | sed 's/_.*//' | sort) <(sort <<<"$applied") | xargs)"
  if [[ -z "$pending" && ! -f "$DIR/applied-$REF" && "$(q "select to_regclass('private.pre_upgrade_1_2_1') is not null")" == t ]]; then
    RESUME=finish   # all five are in, but the checks after them did not finish
  elif [[ "$pending" != "$EXPECTED" ]]; then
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
  if [[ $RESUME != finish ]]; then   # the CLI itself can connect and sees the same list
    supabase db push "${PUSH[@]}" --dry-run >/dev/null 2>&1 || die "the Supabase CLI cannot connect to the database"
    login
  fi
  if [[ $RESUME == finish ]]; then echo "OK preflight: target $REF, all five migrations are in; only the checks after them are missing"
  elif [[ $RESUME == yes ]]; then echo "OK preflight: target $REF, an earlier apply stopped; still missing: $pending"
  else echo "OK preflight: target $REF, exactly the five 1.2.1 migrations are pending, log_statement=$stmt"; fi
}

inventory() { # names and settings only, never a value
  local other objects
  other="$(q "select string_agg(distinct n.nspname, ' ') from pg_class c join pg_namespace n on n.oid = c.relnamespace
               where c.relkind in ('r','p') and n.nspname !~ '^pg_' and n.nspname <> 'information_schema'
                 and n.nspname not in ('auth','public','private','legacy','supabase_migrations','storage','realtime','_realtime','vault','cron','net',
                                       'extensions','graphql','supabase_functions','pgsodium','_supavisor','_analytics')")"
  [[ -z "$other" ]] || die "schemas with tables that the backup does not cover: $other"
  objects="$(q "select case when to_regclass('storage.objects') is null then 0 else (xpath('/row/n/text()', query_to_xml('select count(*) as n from storage.objects', false, true, '')))[1]::text::bigint end")"
  [[ "$objects" == 0 ]] || die "Storage has $objects files; the backup does not cover files"
  echo "taken_at $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "postgres $(q 'show server_version')"
  echo "storage_files $objects"
  q "select 'extension ' || extname || ' ' || extversion from pg_extension order by 1"
  q "select 'publication ' || pubname || ' ' || schemaname || '.' || tablename from pg_publication_tables where schemaname in ('public','private') order by 1"
  q "select 'job ' || jobname || ' | ' || schedule || ' | ' || command from cron.job where jobname like 'perfecttap-%' order by 1"
  q "select 'vault_name ' || coalesce(name, '(unnamed)') from vault.secrets order by 1"
  if [[ "$REF" != local ]]; then
    supabase functions list --project-ref "$REF" -o json 2>/dev/null | python3 -c 'import json,sys
for f in sorted(json.load(sys.stdin), key=lambda f: f["slug"]): print("function", f["slug"], "v%s" % f.get("version"), "verify_jwt=%s" % f.get("verify_jwt"))'
    supabase secrets list --project-ref "$REF" -o json 2>/dev/null | python3 -c 'import json,sys
for s in sorted(x["name"] for x in json.load(sys.stdin)): print("function_secret_name", s)'
  fi
}

backup() {
  umask 077
  local base file rows bad=0 t n got
  [[ "$(q "select count(*) from supabase_migrations.schema_migrations where version = any(string_to_array('$EXPECTED',' '))")" == 0 ]] \
    || die "part of 1.2.1 is already installed; apply keeps using the backup made before it"
  base="$DIR/perfecttap-$REF-$(date -u +%Y%m%dT%H%M%SZ)"; file="$base.dump.enc"
  if [[ -z "${PT_BACKUP_PASSPHRASE:-}" ]]; then
    local again
    read -rsp "Backup passphrase (12+ characters, from the password manager): " PT_BACKUP_PASSPHRASE; echo
    read -rsp "Again: " again; echo
    [[ "$PT_BACKUP_PASSPHRASE" == "$again" ]] || die "the passphrases differ"
  fi
  [[ ${#PT_BACKUP_PASSPHRASE} -ge 12 ]] || die "the passphrase is shorter than 12 characters"
  export PT_BACKUP_PASSPHRASE
  tmutil addexclusion "$DIR" 2>/dev/null || true   # no copies in Time Machine that outlive the 14 days
  inventory > "$file.inventory"
  # One database snapshot for the dump and the fingerprints: players may keep playing.
  PT_DUMP_URL="$URL" PT_DUMP_FILE="$file" PT_SELF="$SELF" psql "$URL" -X -q -tA -v ON_ERROR_STOP=1 > "$file.digests" <<'SQL' || die "the dump failed"
begin isolation level repeatable read read only;
select pg_export_snapshot() as snap \gset
\setenv PT_SNAP :snap
\! "$PT_SELF" __dump
\if :SHELL_ERROR
  select 1/0;
\endif
\i scripts/release/row-digests.sql
commit;
SQL
  # Read the whole finished file back and count the rows really in it. pg_restore may
  # close the pipe before openssl's last bytes; a wrong or damaged file still fails,
  # in pg_restore or in the counts.
  rows="$({ openssl enc -d -aes-256-cbc -pbkdf2 -iter 600000 -pass env:PT_BACKUP_PASSPHRASE -in "$file" 2>/dev/null || true; } | pg_restore --data-only -f - \
      | awk '/^COPY /{t=$2;n[t]+=0;next} /^\\\.$/{t="";next} t!=""{n[t]++} END{for(k in n) print k, n[k]}')"
  while IFS='|' read -r t n _; do
    got="$(awk -v t="$t" '$1==t{print $2}' <<<"$rows")"
    [[ "$got" == "$n" ]] || { echo "MISMATCH $t: file ${got:-missing}, server $n" >&2; bad=1; }
  done < "$file.digests"
  for t in auth.users auth.identities public.profiles public.friendships public.duels public.leaderboard_scores private.profile_data \
           private.economy private.economy_events private.economy_grants private.purchase_ledger private.legacy_claims legacy.players; do
    grep -q "^$t|" "$file.digests" || { echo "MISSING $t" >&2; bad=1; }
  done
  [[ $bad == 0 ]] || die "the backup file does not match the server; do not continue"
  ( cd "$DIR" && shasum -a 256 "$(basename "$file")" "$(basename "$file").digests" "$(basename "$file").inventory" > "$file.sha256" )
  echo "$file" > "$STAMP"
  echo "OK backup: $file ($(du -h "$file" | cut -f1 | xargs)), $(wc -l < "$file.digests" | xargs) tables, every row count matches"
  echo "Next: scripts/release/rehearse-1.2.1.sh '$file'"
}

cleanup() {
  local applied="$DIR/applied-$REF" f
  [[ -f "$applied" ]] || die "no successful apply is recorded; the backups stay"
  if [[ -z "$(find "$applied" -mtime +$((KEEP_DAYS - 1)))" ]]; then
    echo "KEEP: less than $KEEP_DAYS days since the successful apply ($(cat "$applied"))"; return
  fi
  while IFS= read -r f; do
    if [[ "${PT_CONFIRM_DELETE:-}" == yes ]]; then rm -f -- "$f" && echo "deleted $f"; else echo "would delete $f"; fi
  done < <(find "$DIR" -maxdepth 1 -type f -name "perfecttap-$REF-*" -mtime +$((KEEP_DAYS - 1)))
  [[ "${PT_CONFIRM_DELETE:-}" == yes ]] || echo "Nothing was deleted. To delete: PT_CONFIRM_DELETE=yes $0 cleanup"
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
  preflight
  # A resumed upgrade keeps using the backup from before the first migration.
  [[ $RESUME != no || -n "$(find "$STAMP" -mmin -120 2>/dev/null)" ]] || die "no backup from the last 2 hours; run: $0 backup"
  local file; file="$(cat "$STAMP")"
  ( cd "$DIR" && shasum -a 256 -c "$file.sha256" ) >/dev/null 2>&1 || die "the backup file changed or is missing"
  [[ "$(cat "$file.rehearsed" 2>/dev/null)" == "$(shasum -a 256 < "$file" | cut -d' ' -f1) $CONTENT" ]] \
    || die "this backup did not pass the rehearsal; run: scripts/release/rehearse-1.2.1.sh '$file'"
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
  local pushed=yes
  if [[ $RESUME != finish ]]; then supabase db push "${PUSH[@]}" --yes || pushed=no; fi
  if [[ $pushed == no ]]; then
    echo "STOPPED: the migrations did not finish. Do not open 1.2.1. Recorded on the server:" >&2
    login
    q "select version from supabase_migrations.schema_migrations where version = any(string_to_array('$EXPECTED',' ')) order by 1" >&2 || true
    ( check ) || true
    die "do not open 1.2.1. Fix the cause and run apply again, or follow ROLLBACK_1.2.1.he.md"
  fi
  login
  [[ "$(q "select count(*) from supabase_migrations.schema_migrations where version = any(string_to_array('$EXPECTED',' '))")" == 5 ]] \
    || die "not all five migrations are recorded"
  echo "OK migrations: all five recorded"
  check
  [[ "$(q "select count(*) from vault.secrets where name like 'perfecttap_push_%'")" == 0 ]] \
    || die "could not confirm that push is off (Vault records)"
  echo "OK push is still off (no Vault records)"
  date -u +%Y-%m-%dT%H:%M:%SZ > "$DIR/applied-$REF"
  echo "Next: test the live 1.2.0 app now (sign in, save, friends, duel, leaderboard)."
}

rollback() {   # the reviewed files only; each is one transaction and may run again
  [[ "${PT_CONFIRM_PRODUCTION:-}" == yes ]] || die "set PT_CONFIRM_PRODUCTION=yes"
  [[ "$(content_sha)" == "$CONTENT" ]] || die "the migration or rollback files are not the reviewed ones"
  local file
  case "${1:-}" in
    contain) file=push_containment;; avatar) file=avatar_ownership_rollback;;
    restore) file=avatar_restore;; reenable) file=push_reenable;; *) die "say which: contain, avatar, restore or reenable";;
  esac
  [[ ${#2} -ge 10 ]] || die "give a reason of 10 characters or more"
  psql "$URL" -X -v ON_ERROR_STOP=1 -v operator=owner -v ticket=RB-1 -v reason="$2" -f "$RB/20261220_$file.sql" || die "$file did not run; nothing changed"
  echo "OK rollback step: $file"
}

"$step" "${2:-}" "${3:-}"
