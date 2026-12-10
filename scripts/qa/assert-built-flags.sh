#!/usr/bin/env bash
# Asserts the monetization / economy flags resolved in a BUILT PerfectTap.app.
#
#   scripts/qa/assert-built-flags.sh <path/to/PerfectTap.app>                # Release: every flag NO
#   scripts/qa/assert-built-flags.sh --release-iap <path/to/PerfectTap.app>  # Release-IAP
#
# Release (default): PT_MONETIZATION_PROFILE=Off, every PT_IAP_* and
#   PT_AUTHORITATIVE_ECONOMY_ENABLED NO.
# Release-IAP: PT_MONETIZATION_PROFILE=AppStoreIAP (the QA-only AppStoreIAPStaging
#   profile is REJECTED, so a staging build can never pass as the upload binary),
#   the five PT_IAP_* ceilings YES and the PT_AUTHORITATIVE_ECONOMY_ENABLED
#   capability YES (both server-gated at runtime, plan V3).
# Both: PT_COSMETIC_STUDIO_ENABLED must be YES (Cosmetic Studio ships in 1.2.0) and
#   the production Supabase URL must be https (never a local staging backend).
# A missing key always fails (a release artifact must state every flag), except the
# feature flags in OFF_IF_PRESENT, which must be NO when present (absent = off).
# Push consistency (F-D2-7, 1.2.1 push ON). PT_PUSH_ENABLED may be YES or NO
#   (absent = NO), but the build must agree with it:
#   * NO / absent (push inert): the built app has no remote-notification
#     UIBackgroundModes and no aps-environment in its embedded entitlements
#     (signed builds; unsigned builds embed none), and the source it was built
#     from (ios/ project.yml, Info.plist, *.entitlements, project.pbxproj) declares
#     neither.
#   * YES (push on): the built Info.plist UIBackgroundModes contains
#     remote-notification, and the entitlements file that project.pbxproj assigns
#     to the configuration under test (Release, or Release-IAP with --release-iap)
#     declares aps-environment = development (standard automatic signing: builds
#     and archives are development-signed; the App Store export rewrites it to
#     production from the distribution profile). A SIGNED app with embedded
#     entitlements must carry aps-environment = production, i.e. this guard on a
#     signed app is meant for the exported App Store build (fastlane build checks
#     the same in the IPA); an unsigned or development-signed archive app is
#     checked through the source entitlements.
#   Any other PT_PUSH_ENABLED value fails. Source root overridable with
#   PT_FLAGS_SOURCE_ROOT; self-test: scripts/qa/test-assert-built-flags.sh.
set -euo pipefail
MODE="release"
if [[ "${1:-}" == "--release-iap" ]]; then MODE="release-iap"; shift; fi
APP="${1:?usage: assert-built-flags.sh [--release-iap] <PerfectTap.app>}"
PLIST="$APP/Info.plist"
[[ -f "$PLIST" ]] || { echo "FAIL: $PLIST not found"; exit 1; }
IAP_FLAGS=(PT_IAP_CATALOG_ENABLED PT_IAP_SERVER_VERIFICATION_ENABLED PT_IAP_COIN_PACKS_ENABLED
           PT_IAP_REMOVE_ADS_ENABLED PT_IAP_PREMIUM_SKINS_ENABLED)
read_key() { /usr/libexec/PlistBuddy -c "Print :$1" "$PLIST" 2>/dev/null; }
is_no()  { [[ "$1" == "NO" || "$1" == "false" ]]; }
is_yes() { [[ "$1" == "YES" || "$1" == "true" ]]; }
fail=0
expect() { # key, want (NO|YES|literal)
  local v; v="$(read_key "$1" || true)"
  case "$2" in
    NO)  is_no "$v"  && echo "  ok   $1 = $v" || { echo "  FAIL $1 = '${v:-<missing>}' (want NO)"; fail=1; } ;;
    YES) is_yes "$v" && echo "  ok   $1 = $v" || { echo "  FAIL $1 = '${v:-<missing>}' (want YES)"; fail=1; } ;;
    *)   [[ "$v" == "$2" ]] && echo "  ok   $1 = $v" || { echo "  FAIL $1 = '${v:-<missing>}' (want $2)"; fail=1; } ;;
  esac
}
if [[ "$MODE" == "release" ]]; then
  expect PT_MONETIZATION_PROFILE Off
  for f in "${IAP_FLAGS[@]}"; do expect "$f" NO; done
  expect PT_AUTHORITATIVE_ECONOMY_ENABLED NO
else
  expect PT_MONETIZATION_PROFILE AppStoreIAP
  for f in "${IAP_FLAGS[@]}"; do expect "$f" YES; done
  expect PT_AUTHORITATIVE_ECONOMY_ENABLED YES
fi
expect PT_IAP_LOCAL_STOREKIT_TESTING NO
expect PT_COSMETIC_STUDIO_ENABLED YES
url="$(read_key SUPABASE_URL || true)"
if [[ "$url" == https://*.supabase.co ]]; then echo "  ok   SUPABASE_URL = $url"; else echo "  FAIL SUPABASE_URL = '${url:-<missing>}' (want the https production project)"; fail=1; fi
OFF_IF_PRESENT=(PT_EMAIL_OTP_ENABLED)
for f in "${OFF_IF_PRESENT[@]}"; do
  if v="$(read_key "$f")"; then expect "$f" NO; else echo "  ok   $f absent (off)"; fi
done
# --- push: build must agree with PT_PUSH_ENABLED (F-D2-7) ----------------------
bad() { echo "  FAIL $1"; fail=1; }
SRC="${PT_FLAGS_SOURCE_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}/ios/PerfectTap"
push_v="$(read_key PT_PUSH_ENABLED || true)"
if [[ -n "$push_v" ]] && ! is_no "$push_v" && ! is_yes "$push_v"; then
  bad "PT_PUSH_ENABLED = '$push_v' (want YES or NO)"
elif [[ -z "$push_v" ]] || is_no "$push_v"; then
  echo "  ok   PT_PUSH_ENABLED = ${push_v:-<absent>} (push off: checking push is inert)"
  if /usr/libexec/PlistBuddy -c "Print :UIBackgroundModes" "$PLIST" 2>/dev/null | grep -qw "remote-notification"; then
    bad "built Info.plist UIBackgroundModes contains remote-notification (push is off)"
  else
    echo "  ok   built Info.plist: no remote-notification background mode"
  fi
  ent="$(mktemp -t pt-flags-ent)"
  if codesign -d --entitlements :- "$APP" > "$ent" 2>/dev/null && [[ -s "$ent" ]]; then
    if /usr/libexec/PlistBuddy -c "Print :aps-environment" "$ent" >/dev/null 2>&1; then
      bad "embedded entitlements contain aps-environment (push is off)"
    else
      echo "  ok   embedded entitlements: no aps-environment"
    fi
  else
    echo "  ok   no embedded entitlements (unsigned build): source entitlements checked below"
  fi
  rm -f "$ent"
  if [[ -f "$SRC/project.yml" ]]; then
    src_bad=0
    while IFS= read -r -d '' e; do
      if /usr/libexec/PlistBuddy -c "Print :aps-environment" "$e" >/dev/null 2>&1; then
        bad "source ${e#"$SRC"/} declares aps-environment (push is off)"; src_bad=1
      fi
    done < <(find "$SRC" -name '*.entitlements' -not -path '*/build/*' -not -path '*/DerivedData/*' -print0)
    if [[ -f "$SRC/Info.plist" ]] && { /usr/libexec/PlistBuddy -c "Print :UIBackgroundModes" "$SRC/Info.plist" 2>/dev/null | grep -qw "remote-notification" \
         || /usr/libexec/PlistBuddy -c "Print :aps-environment" "$SRC/Info.plist" >/dev/null 2>&1; }; then
      bad "source Info.plist declares remote-notification / aps-environment (push is off)"; src_bad=1
    fi
    # project.yml (comments stripped) and the generated project: no push capability,
    # entitlement or background mode.
    if sed 's/#.*$//' "$SRC/project.yml" | grep -Eq 'aps-environment|remote-notification|UIBackgroundModes|com\.apple\.Push'; then
      bad "source project.yml declares aps-environment / UIBackgroundModes / push capability (push is off)"; src_bad=1
    fi
    pbx="$SRC/PerfectTap.xcodeproj/project.pbxproj"
    if [[ -f "$pbx" ]] && grep -Eq 'aps-environment|remote-notification|UIBackgroundModes|com\.apple\.Push' "$pbx"; then
      bad "source project.pbxproj declares aps-environment / UIBackgroundModes / push capability (push is off)"; src_bad=1
    fi
    [[ $src_bad -eq 0 ]] && echo "  ok   source config ($SRC): no aps-environment, no remote-notification background mode"
  else
    bad "source config not found at $SRC (set PT_FLAGS_SOURCE_ROOT)"
  fi
else
  echo "  ok   PT_PUSH_ENABLED = $push_v (push on: checking background mode + aps-environment entitlement)"
  if /usr/libexec/PlistBuddy -c "Print :UIBackgroundModes" "$PLIST" 2>/dev/null | grep -qw "remote-notification"; then
    echo "  ok   built Info.plist: UIBackgroundModes contains remote-notification"
  else
    bad "built Info.plist UIBackgroundModes lacks remote-notification (push is on: silent challenges need it)"
  fi
  ent="$(mktemp -t pt-flags-ent)"
  if codesign -d --entitlements :- "$APP" > "$ent" 2>/dev/null && [[ -s "$ent" ]]; then
    aps="$(/usr/libexec/PlistBuddy -c "Print :aps-environment" "$ent" 2>/dev/null || true)"
    if [[ "$aps" == "production" ]]; then echo "  ok   embedded entitlements (signed, exported): aps-environment = production"
    else bad "embedded entitlements aps-environment = '${aps:-<missing>}' (want production in the signed App Store build)"; fi
  else
    echo "  ok   no embedded entitlements (unsigned build): source entitlements checked below"
  fi
  rm -f "$ent"
  # The entitlements file project.pbxproj assigns to this configuration (XcodeGen
  # output: one XCBuildConfiguration block per target and configuration).
  if [[ "$MODE" == "release-iap" ]]; then CFG="Release-IAP"; else CFG="Release"; fi
  pbx="$SRC/PerfectTap.xcodeproj/project.pbxproj"
  if [[ -f "$pbx" ]]; then
    ents="$(awk -v want="$CFG" '
      /isa = XCBuildConfiguration;/ { inb = 1; e = ""; next }
      inb && /CODE_SIGN_ENTITLEMENTS = / { v = $0; sub(/.*CODE_SIGN_ENTITLEMENTS = /, "", v); sub(/;.*$/, "", v); gsub(/"/, "", v); e = v }
      inb && /^[[:space:]]*name = / { n = $0; sub(/.*name = /, "", n); sub(/;.*$/, "", n); gsub(/"/, "", n)
                                      if (n == want && e != "") print e; inb = 0 }' "$pbx" | sort -u)"
    if [[ -z "$ents" ]]; then
      bad "source project.pbxproj: no CODE_SIGN_ENTITLEMENTS for configuration $CFG"
    else
      while IFS= read -r e; do
        f="$SRC/$e"
        aps=""; [[ -f "$f" ]] && aps="$(/usr/libexec/PlistBuddy -c "Print :aps-environment" "$f" 2>/dev/null || true)"
        if [[ "$aps" == "development" ]]; then echo "  ok   source $e ($CFG): aps-environment = development (export rewrites to production)"
        else bad "source $e ($CFG): aps-environment = '${aps:-<missing>}' (want development; the App Store export sets production)"; fi
      done <<<"$ents"
    fi
  else
    bad "source project.pbxproj not found at $pbx (set PT_FLAGS_SOURCE_ROOT)"
  fi
fi
echo "PT_BACKEND = $(read_key PT_BACKEND || echo '<missing>')"
if [[ $fail -ne 0 ]]; then echo "FAIL: built app flags do not match $MODE"; exit 1; fi
echo "PASS: built app flags match $MODE"
