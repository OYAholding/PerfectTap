#!/usr/bin/env bash
# Turns push delivery on or off in Production, in one step (approval ב2, owner only).
#
#   scripts/release/push-enable.sh check                          # read-only: is everything ready, is push off?
#   PT_CONFIRM_PRODUCTION=yes scripts/release/push-enable.sh on ~/path/AuthKey_XXXXXXXXXX.p8
#   PT_CONFIRM_PRODUCTION=yes scripts/release/push-enable.sh off  # stops sending at once
#
# `on` does OWNER_PUSH_ENABLE_1.2.1.he.md 3.3-3.7: a new random dispatch secret, the five
# function secrets, the Vault records (the URL last: it is the switch), then one test call.
# If the test call does not answer 200, the switch is removed again and push stays off.
# Nothing secret is printed, written to disk or put on a command line.
set -euo pipefail
set +x
cd "$(dirname "$0")/../.."
die() { echo "REFUSING: $*" >&2; exit 2; }
step="${1:-}"; P8="${2:-}"
case "$step" in check|on|off) ;; *) sed -n '2,13p' "$0"; exit 2;; esac
[[ "$step" == check || "${PT_CONFIRM_PRODUCTION:-}" == yes ]] || die "set PT_CONFIRM_PRODUCTION=yes"
[[ "$step" != on || -f "$P8" ]] || die "pass the path of AuthKey_<KEY_ID>.p8"

if [[ "${PT_PUSH_LOCAL_URL:-}" == *@127.0.0.1:558* ]]; then   # test of the database part only (isolated stack)
  REF=local; URL="$PT_PUSH_LOCAL_URL"
else
  # shellcheck source=../lib/perfecttap-target.sh
  source scripts/lib/perfecttap-target.sh
  REF="$(resolve_perfecttap_ref "")"; verify_perfecttap_target "$REF"
  [[ "$(supabase --version 2>/dev/null | head -1)" == "2.119.0" ]] || die "Supabase CLI must be 2.119.0"
  LINKED=yes; URL=
  eval "$(sed -n '/^login() {/,/^}/p' scripts/release/upgrade-1.2.1.sh)"
  login
fi
BASE="https://$REF.supabase.co"
q() { psql "$URL" -X -q -tA -v ON_ERROR_STOP=1 -c "$1"; }
off() { q "delete from vault.secrets where name = 'perfecttap_push_dispatch_url'"; }
is_off() { [[ "$(q "select count(*) from vault.secrets where name = 'perfecttap_push_dispatch_url'")" == 0 ]]; }

if [[ "$step" == off ]]; then
  off; is_off || die "the switch is still there"
  echo "OK push is off: no new alert leaves the server."
  echo "Before turning it on again, clear the waiting alerts: command א׳ in docs/release/ROLLBACK_1.2.1.he.md"
  exit
fi

[[ "$(q "select to_regprocedure('private.push_dispatch_request(text)') is not null")" == t ]] || die "the 1.2.1 migrations are not installed"
[[ "$(q "select count(*) from cron.job where jobname like 'perfecttap-push-%' and active")" == 2 ]] || die "the two push jobs are not active"
stmt="$(q 'show log_statement')"; [[ "$stmt" == none || "$stmt" == ddl ]] || die "log_statement is '$stmt': secrets would reach the logs"
echo "OK database: push functions and jobs are installed"
if [[ "$REF" != local ]]; then
  keys="$(supabase projects api-keys --project-ref "$REF" -o json 2>/dev/null)"
  ANON="$(python3 -c 'import json,sys; print(next((k["api_key"] for k in json.load(sys.stdin) if k.get("name") == "anon"), ""))' <<<"$keys")"; unset keys
  [[ "$ANON" == eyJ* ]] || die "the legacy anon key is not available (guide 3.6)"
  for t in http_request_queue _http_response; do
    code="$(curl -s -o /dev/null -w '%{http_code}' "$BASE/rest/v1/$t?select=id" -H "apikey: $ANON" -H 'Accept-Profile: net')"
    [[ "$code" == 406 ]] || die "the net schema answers $code through the API, expected 406 (guide 3.5)"
  done
  echo "OK the network queue is not reachable through the API"
  # Without the dispatch secret the function must refuse: 401 not_authorized, or 503 before the secrets exist.
  body="$(curl -s -X POST "$BASE/functions/v1/push-dispatch" -H "Authorization: Bearer $ANON" -H 'content-type: application/json' -d '{}')"
  case "$body" in *not_authorized*|*server_not_configured*) echo "OK push-dispatch is deployed and refuses a call without its secret";; *) die "unexpected answer from push-dispatch: ${body:0:120}";; esac
else ANON="${PT_PUSH_LOCAL_BEARER:-eyJlocal}"; BASE=https://local.invalid; fi
if is_off; then echo "Push is OFF"; else echo "Push is ON"; fi
[[ "$step" == on ]] || exit 0

PDS="$(openssl rand -hex 32)"
if [[ "$REF" != local ]]; then
  off   # never on with half-changed secrets
  printf '%s\n' "$PDS" | scripts/release/push-secrets.sh "$P8"
fi
# Values travel inside the SQL text on stdin. An existing record is replaced; the URL goes last.
put() { printf "delete from vault.secrets where name = '%s';\nselect vault.create_secret('%s', '%s') is not null;\n" "$1" "$2" "$1"; }
{ echo 'begin;'; put perfecttap_push_dispatch_secret "$PDS"; put perfecttap_push_dispatch_bearer "$ANON"
  put perfecttap_push_dispatch_url "$BASE/functions/v1/push-dispatch"; echo 'commit;'; } |
  psql "$URL" -X -q -tA -v ON_ERROR_STOP=1 >/dev/null || die "the Vault records were not stored; push stays off"
unset PDS
echo "OK three Vault records"
id="$(q "select private.push_dispatch_request('dispatch')")" || id=
status=
if [[ -n "$id" ]]; then
  for _ in $(seq 20); do
    status="$(q "select coalesce(status_code::text, 'error ' || left(error_msg, 120)) from net._http_response where id = $id")" || status=
    [[ -n "$status" ]] && break; sleep 2
  done
fi
if [[ "$status" != 200 ]]; then
  off; is_off || die "the test call failed AND the switch could not be removed: run '$0 off' now"
  die "the test call answered '${status:-nothing}', expected 200. Push is off again (guide 3.7 explains the codes)"
fi
echo "OK test call: 200. Push is ON."
echo "This does not prove the Apple key yet: send a friend request between two phones (P1-P10)."
