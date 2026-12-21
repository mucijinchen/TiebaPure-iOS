#!/usr/bin/env bash
# Both CI paths build the checked-in Xcode project for a real device.
set -euo pipefail

xcodebuild -project TiebaPure.xcodeproj -scheme TiebaPure \
  -configuration Release -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$DERIVED_DATA" \
  -onlyUsePackageVersionsFromResolvedFile \
  build CODE_SIGNING_ALLOWED=NO
APP="$DERIVED_DATA/Build/Products/Release-iphoneos/TiebaPure.app"
test "$(/usr/libexec/PlistBuddy -c 'Print :MinimumOSVersion' "$APP/Info.plist")" = 16.4
test "$(/usr/libexec/PlistBuddy -c 'Print :MinimumOSVersion' "$APP/PlugIns/TiebaPureOpenIn.appex/Info.plist")" = 16.4
load_commands="$(otool -l "$APP/TiebaPure" | awk '/cmd LC_LOAD/{command=$2} /SwiftData.framework/{print command}' | sort -u)"
test "$load_commands" = LC_LOAD_WEAK_DYLIB
test -f "$APP/PrivacyInfo.xcprivacy"
plutil -lint "$APP/PrivacyInfo.xcprivacy"
test -f "$APP/LICENSE"
grep -Fq 'GNU GENERAL PUBLIC LICENSE' "$APP/LICENSE"
test -f "$APP/SwiftProtobuf-Apache-2.0.txt"
grep -Fq 'Apache License' "$APP/SwiftProtobuf-Apache-2.0.txt"
test "$(/usr/libexec/PlistBuddy -c 'Print :CADisableMinimumFrameDurationOnPhone' "$APP/Info.plist")" = true

if [[ ${1:-} == --package ]]; then
  output="${2:-build}"
  mkdir -p "$output"
  staging="$(mktemp -d "$output/ipa.XXXXXXXX")"
  trap 'rm -rf "$staging"' EXIT
  mkdir "$staging/Payload"
  ditto "$APP" "$staging/Payload/TiebaPure.app"
  (
    cd "$staging"
    test -x Payload/TiebaPure.app/TiebaPure
    test -x Payload/TiebaPure.app/PlugIns/TiebaPureOpenIn.appex/TiebaPureOpenIn
    test -s Payload/TiebaPure.app/PlugIns/TiebaPureOpenIn.appex/OpenInTiebaPure.js
    zip -qry TiebaPure-unsigned.ipa Payload
    unzip -tq TiebaPure-unsigned.ipa
    shasum -a 256 TiebaPure-unsigned.ipa
  )
  mv "$staging/TiebaPure-unsigned.ipa" "$output/"
fi
