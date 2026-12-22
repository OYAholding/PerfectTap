#!/usr/bin/env bash
# Enters the five push-dispatch secrets (approval ב2). Run by the OWNER, in Terminal.
#
#   scripts/release/push-secrets.sh ~/path/AuthKey_XXXXXXXXXX.p8           # checks only, sends nothing
#   PT_CONFIRM_PRODUCTION=yes scripts/release/push-secrets.sh <file.p8>    # sends to Supabase
#
# Nothing secret is printed, written to disk, or put on a command line: the values
# go to the Supabase CLI through a pipe. The dispatch secret is typed in hidden;
# create it first in the password manager (64 hex characters), because the same value
# goes into Vault later (OWNER_PUSH_ENABLE_1.2.1.he.md 3.6). This script does not
# turn push on: without the Vault records nothing is sent.
set -euo pipefail
set +x
cd "$(dirname "$0")/../.."
die() { echo "REFUSING: $*" >&2; exit 2; }
P8="${1:-}"
[[ -f "$P8" ]] || die "pass the path of AuthKey_<KEY_ID>.p8"
P8="$(cd "$(dirname "$P8")" && pwd)/$(basename "$P8")"
case "$P8" in "$PWD"/*) die "the key is inside the repo (public on GitHub). Move it out first";; esac
KEY_ID="$(basename "$P8" .p8)"; KEY_ID="${KEY_ID#AuthKey_}"
[[ "$KEY_ID" =~ ^[A-Z0-9]{10}$ ]] || die "the file name must stay AuthKey_<10 character Key ID>.p8"
openssl pkey -in "$P8" -noout -text 2>/dev/null | grep -Eq 'prime256v1|P-256' || die "not a P-256 private key (.p8 from Apple)"
ASC_ENV="$HOME/.config/perfecttap/apple/asc.env"
if [[ -f "$ASC_ENV" ]] && grep -q "$KEY_ID" "$ASC_ENV"; then die "this is the App Store Connect key, not the APNs key"; fi
echo "OK key file: Key ID $KEY_ID, P-256 private key"

[[ "${PT_CONFIRM_PRODUCTION:-}" == yes ]] || { echo "Check only; nothing was sent."; exit 0; }
[[ "$(supabase --version 2>/dev/null | head -1)" == "2.119.0" ]] || die "Supabase CLI must be 2.119.0"
# shellcheck source=../lib/perfecttap-target.sh
source scripts/lib/perfecttap-target.sh
REF="$(resolve_perfecttap_ref "")"
verify_perfecttap_target "$REF"
read -rsp "PUSH_DISPATCH_SECRET (64 hex, from the password manager; hidden): " PDS; echo
[[ "$PDS" =~ ^[0-9a-f]{64}$ ]] || die "expected 64 characters 0-9 a-f (openssl rand -hex 32)"
supabase secrets set --project-ref "$REF" --env-file <(
  printf 'APNS_KEY_ID=%s\nAPNS_TEAM_ID=K88C7DPG4C\nAPNS_TOPIC=com.perfecttap.app\nPUSH_DISPATCH_SECRET=%s\n' "$KEY_ID" "$PDS"
  # One line, without the BEGIN/END lines: the function strips them and all whitespace
  # anyway (apns_jwt.ts importP8), and a one-line value needs no .env escaping.
  printf 'APNS_KEY_P8=%s\n' "$(grep -v -- '-----' "$P8" | tr -d '[:space:]')"
) >/dev/null
unset PDS
names="$(supabase secrets list --project-ref "$REF" -o json | python3 -c 'import json,sys; print("\n".join(s["name"] for s in json.load(sys.stdin)))')"
for n in APNS_KEY_P8 APNS_KEY_ID APNS_TEAM_ID APNS_TOPIC PUSH_DISPATCH_SECRET; do
  grep -qx "$n" <<<"$names" && echo "OK $n" || die "$n is missing"
done
echo "All five secrets are stored. Push is still off until the Vault records exist."
