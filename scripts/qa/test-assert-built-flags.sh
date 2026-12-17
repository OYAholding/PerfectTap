#!/usr/bin/env bash
# Regression self-test for scripts/qa/assert-built-flags.sh (offline, no build).
# Fabricates a minimal Release .app Info.plist and a minimal ios/PerfectTap source
# tree in a temp dir, then checks the guard's verdict for each case. Covers the
# push-inert checks (F-D2-7) when PT_PUSH_ENABLED is NO/absent, the push-on
# consistency checks (1.2.1: background mode + the development aps-environment
# entitlement for the configuration under test) when it is YES, and that other flags stay enforced.
# Not covered offline: the embedded-entitlements branch of signed builds (embedded
# production required; needs a real signature: the fabricated app is unsigned, like
# the CI simulator build; fastlane build checks the exported IPA).
#
#   scripts/qa/test-assert-built-flags.sh      # exit 0 = all cases behave
set -uo pipefail
GUARD="$(cd "$(dirname "$0")" && pwd)/assert-built-flags.sh"
TMP="$(mktemp -d -t pt-flags-selftest)"
trap 'rm -rf "$TMP"' EXIT
PB=/usr/libexec/PlistBuddy
failures=0

make_app() {   # fresh Release app + clean source tree
  rm -rf "$TMP/PerfectTap.app" "$TMP/src"
  mkdir -p "$TMP/PerfectTap.app" "$TMP/src/ios/PerfectTap/PerfectTap.xcodeproj"
  local p="$TMP/PerfectTap.app/Info.plist"
  $PB -c "Add :CFBundleExecutable string PerfectTap" "$p" >/dev/null
  $PB -c "Add :PT_MONETIZATION_PROFILE string Off" "$p"
  for f in PT_IAP_CATALOG_ENABLED PT_IAP_SERVER_VERIFICATION_ENABLED PT_IAP_COIN_PACKS_ENABLED \
           PT_IAP_REMOVE_ADS_ENABLED PT_IAP_PREMIUM_SKINS_ENABLED PT_AUTHORITATIVE_ECONOMY_ENABLED \
           PT_IAP_LOCAL_STOREKIT_TESTING PT_EMAIL_OTP_ENABLED PT_PUSH_ENABLED; do
    $PB -c "Add :$f string NO" "$p"
  done
  $PB -c "Add :PT_COSMETIC_STUDIO_ENABLED string YES" "$p"
  $PB -c "Add :SUPABASE_URL string https://example.supabase.co" "$p"
  local s="$TMP/src/ios/PerfectTap"
  printf 'name: PerfectTap\n# no aps-environment entitlement / remote-notification background mode until O7\n' > "$s/project.yml"
  $PB -c "Add :CFBundleName string PerfectTap" "$s/Info.plist" >/dev/null
  $PB -c "Add :com.apple.developer.applesignin array" "$s/PerfectTap.entitlements" >/dev/null
  $PB -c "Add :com.apple.developer.applesignin:0 string Default" "$s/PerfectTap.entitlements"
  echo '// generated' > "$s/PerfectTap.xcodeproj/project.pbxproj"
}

# Push ON (1.2.1): built Info.plist YES + remote-notification; source as XcodeGen
# writes it: every configuration -> PerfectTap.entitlements (aps-environment =
# development; the App Store export rewrites it to production); a test-target
# Release block without entitlements; project.yml declares the background mode.
make_push_on() {
  make_app
  local p="$TMP/PerfectTap.app/Info.plist" s="$TMP/src/ios/PerfectTap"
  $PB -c "Set :PT_PUSH_ENABLED YES" -c "Add :UIBackgroundModes array" -c "Add :UIBackgroundModes:0 string remote-notification" "$p"
  $PB -c "Add :aps-environment string development" "$s/PerfectTap.entitlements"
  printf 'targets:\n  PerfectTap:\n    info:\n      properties:\n        UIBackgroundModes: [remote-notification]\n' >> "$s/project.yml"
  pbx_block() {  # id, name, [entitlements]
    printf '\t\t%s /* %s */ = {\n\t\t\tisa = XCBuildConfiguration;\n\t\t\tbuildSettings = {\n' "$1" "$2"
    [[ -n "${3:-}" ]] && printf '\t\t\t\tCODE_SIGN_ENTITLEMENTS = %s;\n' "$3"
    printf '\t\t\t\tPRODUCT_NAME = PerfectTap;\n\t\t\t};\n\t\t\tname = %s;\n\t\t};\n' "$2"
  }
  { echo '// !$*UTF8*$!'; echo '/* Begin XCBuildConfiguration section */'
    pbx_block A1 Debug PerfectTap.entitlements
    pbx_block A2 Release PerfectTap.entitlements
    pbx_block A3 '"Release-IAP"' PerfectTap.entitlements
    pbx_block A4 '"Release-IAP-Staging"' PerfectTap.entitlements
    pbx_block B2 Release
    echo '/* End XCBuildConfiguration section */'; } > "$s/PerfectTap.xcodeproj/project.pbxproj"
}
to_iap() {   # turn the fabricated Release app into a Release-IAP one
  local p="$TMP/PerfectTap.app/Info.plist"
  $PB -c "Set :PT_MONETIZATION_PROFILE AppStoreIAP" "$p"
  for f in PT_IAP_CATALOG_ENABLED PT_IAP_SERVER_VERIFICATION_ENABLED PT_IAP_COIN_PACKS_ENABLED \
           PT_IAP_REMOVE_ADS_ENABLED PT_IAP_PREMIUM_SKINS_ENABLED PT_AUTHORITATIVE_ECONOMY_ENABLED; do
    $PB -c "Set :$f YES" "$p"
  done
}

GUARD_ARGS=()
check() {   # name, want (pass|fail), [text the FAIL output must contain]
  local out rc
  out="$(PT_FLAGS_SOURCE_ROOT="$TMP/src" bash "$GUARD" ${GUARD_ARGS[@]+"${GUARD_ARGS[@]}"} "$TMP/PerfectTap.app" 2>&1)"; rc=$?
  if { [[ "$2" == pass ]] && [[ $rc -eq 0 ]]; } \
     || { [[ "$2" == fail ]] && [[ $rc -ne 0 ]] && { [[ -z "${3:-}" ]] || grep -qF -- "$3" <<<"$out"; }; }; then
    echo "  ok   $1 (exit $rc)"
  else
    echo "  FAIL $1: want $2, exit $rc"; echo "$out" | sed 's/^/        /'; failures=$((failures + 1))
  fi
}

make_app; check "clean Release (comment mentioning aps-environment is ignored)" pass
make_app; $PB -c "Delete :PT_PUSH_ENABLED" "$TMP/PerfectTap.app/Info.plist"; check "PT_PUSH_ENABLED absent, clean" pass
make_app; $PB -c "Set :PT_PUSH_ENABLED YES" "$TMP/PerfectTap.app/Info.plist"; check "PT_PUSH_ENABLED YES on a push-off build" fail "UIBackgroundModes lacks remote-notification"
make_app; $PB -c "Set :PT_COSMETIC_STUDIO_ENABLED NO" "$TMP/PerfectTap.app/Info.plist"; check "other flag still enforced" fail "PT_COSMETIC_STUDIO_ENABLED"
make_app; $PB -c "Add :UIBackgroundModes array" -c "Add :UIBackgroundModes:0 string remote-notification" \
  "$TMP/PerfectTap.app/Info.plist"; check "built UIBackgroundModes remote-notification" fail "built Info.plist UIBackgroundModes"
make_app; $PB -c "Add :UIBackgroundModes array" -c "Add :UIBackgroundModes:0 string audio" \
  "$TMP/PerfectTap.app/Info.plist"; check "built UIBackgroundModes without remote-notification" pass
make_app; $PB -c "Add :aps-environment string development" "$TMP/src/ios/PerfectTap/PerfectTap.entitlements"
  check "source entitlements aps-environment" fail "source PerfectTap.entitlements declares aps-environment"
make_app; mkdir -p "$TMP/src/ios/PerfectTap/Ext"
  $PB -c "Add :aps-environment string production" "$TMP/src/ios/PerfectTap/Ext/Ext.entitlements" >/dev/null
  check "aps-environment in any source *.entitlements" fail "source Ext/Ext.entitlements declares"
make_app; $PB -c "Add :UIBackgroundModes array" -c "Add :UIBackgroundModes:0 string remote-notification" \
  "$TMP/src/ios/PerfectTap/Info.plist"; check "source Info.plist remote-notification" fail "source Info.plist declares"
make_app; printf 'targets:\n  PerfectTap:\n    info:\n      properties:\n        UIBackgroundModes: [remote-notification]\n' \
  >> "$TMP/src/ios/PerfectTap/project.yml"; check "project.yml UIBackgroundModes" fail "source project.yml declares"
make_app; printf '    entitlements:\n      properties:\n        aps-environment: development\n' \
  >> "$TMP/src/ios/PerfectTap/project.yml"; check "project.yml aps-environment entitlement" fail "source project.yml declares"
make_app; echo 'SystemCapabilities = { com.apple.Push = { enabled = 1; }; };' \
  >> "$TMP/src/ios/PerfectTap/PerfectTap.xcodeproj/project.pbxproj"; check "project.pbxproj push capability" fail "source project.pbxproj declares"
make_app; rm -rf "$TMP/src/ios"; check "source tree missing" fail "source config not found"
make_app; $PB -c "Set :PT_PUSH_ENABLED maybe" "$TMP/PerfectTap.app/Info.plist"; check "PT_PUSH_ENABLED neither YES nor NO" fail "want YES or NO"

# --- push ON (1.2.1) ---------------------------------------------------------------
make_push_on; check "push on: consistent Release (development entitlements, background mode)" pass
make_push_on; $PB -c "Set :PT_PUSH_ENABLED NO" "$TMP/PerfectTap.app/Info.plist"
  $PB -c "Delete :UIBackgroundModes" "$TMP/PerfectTap.app/Info.plist"
  check "push off but source still declares push (inert rule unchanged)" fail "declares aps-environment"
make_push_on; $PB -c "Delete :UIBackgroundModes" "$TMP/PerfectTap.app/Info.plist"
  check "push on: built Info.plist without background modes" fail "UIBackgroundModes lacks remote-notification"
make_push_on; $PB -c "Set :UIBackgroundModes:0 audio" "$TMP/PerfectTap.app/Info.plist"
  check "push on: background modes without remote-notification" fail "UIBackgroundModes lacks remote-notification"
make_push_on; $PB -c "Set :aps-environment production" "$TMP/src/ios/PerfectTap/PerfectTap.entitlements"
  check "push on: source entitlements hard-code production (breaks the development-signed archive)" fail "aps-environment = 'production' (want development"
make_push_on; $PB -c "Delete :aps-environment" "$TMP/src/ios/PerfectTap/PerfectTap.entitlements"
  check "push on: source entitlements without aps-environment" fail "aps-environment = '<missing>' (want development"
make_push_on; rm "$TMP/src/ios/PerfectTap/PerfectTap.entitlements"
  check "push on: entitlements file missing" fail "PerfectTap.entitlements (Release): aps-environment = '<missing>'"
make_push_on; sed -i '' '/A2 \/\* Release \*\//,/name = Release;/{/CODE_SIGN_ENTITLEMENTS/d;}' "$TMP/src/ios/PerfectTap/PerfectTap.xcodeproj/project.pbxproj"
  check "push on: Release configuration without CODE_SIGN_ENTITLEMENTS" fail "no CODE_SIGN_ENTITLEMENTS for configuration Release"
make_push_on; mkdir -p "$TMP/src/ios/PerfectTap/Other"
  $PB -c "Add :com.apple.developer.applesignin array" "$TMP/src/ios/PerfectTap/Other/NoPush.entitlements" >/dev/null
  sed -i '' '/A2 /,/name = Release;/s|= PerfectTap.entitlements;|= Other/NoPush.entitlements;|' "$TMP/src/ios/PerfectTap/PerfectTap.xcodeproj/project.pbxproj"
  check "push on: Release configuration points at an entitlements file without push" fail "source Other/NoPush.entitlements (Release): aps-environment = '<missing>'"
make_push_on; rm "$TMP/src/ios/PerfectTap/PerfectTap.xcodeproj/project.pbxproj"
  check "push on: project.pbxproj missing" fail "source project.pbxproj not found"
GUARD_ARGS=(--release-iap)
make_push_on; to_iap; check "push on: consistent Release-IAP (--release-iap)" pass
make_push_on; to_iap; mkdir -p "$TMP/src/ios/PerfectTap/Other"
  $PB -c "Add :com.apple.developer.applesignin array" "$TMP/src/ios/PerfectTap/Other/NoPush.entitlements" >/dev/null
  sed -i '' '/A3 /,/name = "Release-IAP";/s|= PerfectTap.entitlements;|= Other/NoPush.entitlements;|' "$TMP/src/ios/PerfectTap/PerfectTap.xcodeproj/project.pbxproj"
  check "push on: Release-IAP points at an entitlements file without push (--release-iap)" fail "(Release-IAP): aps-environment = '<missing>'"
make_push_on; to_iap; $PB -c "Delete :UIBackgroundModes" "$TMP/PerfectTap.app/Info.plist"
  check "push on: Release-IAP without background mode (--release-iap)" fail "UIBackgroundModes lacks remote-notification"
GUARD_ARGS=()

if [[ $failures -eq 0 ]]; then echo "assert-built-flags self-test: ALL PASS"; exit 0; fi
echo "assert-built-flags self-test: $failures FAILED"; exit 1
