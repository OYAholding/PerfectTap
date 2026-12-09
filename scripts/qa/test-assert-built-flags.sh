#!/usr/bin/env bash
# Regression self-test for scripts/qa/assert-built-flags.sh (offline, no build).
# Fabricates a minimal Release .app Info.plist and a minimal ios/PerfectTap source
# tree in a temp dir, then checks the guard's verdict for each case. Covers the
# push-inert checks (F-D2-7) and that a clean Release still passes unchanged.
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

check() {   # name, want (pass|fail), [text the FAIL output must contain]
  local out rc
  out="$(PT_FLAGS_SOURCE_ROOT="$TMP/src" bash "$GUARD" "$TMP/PerfectTap.app" 2>&1)"; rc=$?
  if { [[ "$2" == pass ]] && [[ $rc -eq 0 ]]; } \
     || { [[ "$2" == fail ]] && [[ $rc -ne 0 ]] && { [[ -z "${3:-}" ]] || grep -qF -- "$3" <<<"$out"; }; }; then
    echo "  ok   $1 (exit $rc)"
  else
    echo "  FAIL $1: want $2, exit $rc"; echo "$out" | sed 's/^/        /'; failures=$((failures + 1))
  fi
}

make_app; check "clean Release (comment mentioning aps-environment is ignored)" pass
make_app; $PB -c "Delete :PT_PUSH_ENABLED" "$TMP/PerfectTap.app/Info.plist"; check "PT_PUSH_ENABLED absent, clean" pass
make_app; $PB -c "Set :PT_PUSH_ENABLED YES" "$TMP/PerfectTap.app/Info.plist"; check "PT_PUSH_ENABLED YES (unchanged rule)" fail "PT_PUSH_ENABLED = 'YES' (want NO)"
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

if [[ $failures -eq 0 ]]; then echo "assert-built-flags self-test: ALL PASS"; exit 0; fi
echo "assert-built-flags self-test: $failures FAILED"; exit 1
