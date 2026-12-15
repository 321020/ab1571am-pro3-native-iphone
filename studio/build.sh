#!/bin/bash
# Run from repo root. No signing, credentials, private fixtures, or upload to Apple.
set -euo pipefail
cd studio
mkdir -p build/logs
OUT="$PWD/build"
xcodebuild -version | tee build/logs/toolchain.txt
test "$(xcrun --sdk iphoneos --show-sdk-version)" = 27.2
plutil -lint ios/Info.plist
plutil -lint ios/HeliousStudio.xcodeproj/project.pbxproj
for mode in Release Debug; do
  if [ "$mode" = Release ];then sdk=iphoneos;else sdk=iphonesimulator;fi
  xcodebuild -project ios/HeliousStudio.xcodeproj -target HeliousStudio -configuration "$mode" -sdk "$sdk" \
    CONFIGURATION_BUILD_DIR="$OUT/$mode" OBJROOT="$OUT/Obj" SYMROOT="$OUT/Products" \
    ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build > "$OUT/logs/$mode.log" 2>&1 || {
        grep -E 'error:|warning:|^\*\*' "$OUT/logs/$mode.log" | tail -50
        exit 1
    }
  app="$OUT/$mode/HeliousStudio.app"
  test -x "$app/HeliousStudio" && test -s "$app/Bridge.js" && test -s "$app/Site/index.html"
  test ! -f "$app/embedded.mobileprovision"
  test "$(/usr/libexec/PlistBuddy -c 'Print :DTSDKName' "$app/Info.plist")" = "${sdk}27.2"
  /usr/libexec/PlistBuddy -c 'Print :MinimumOSVersion' "$app/Info.plist" | grep -E '^16[.]0([.]0)?$'
  file "$app/HeliousStudio"
  if [ "$mode" = Release ];then
    ditto -c -k --keepParent "$app" build/HeliousStudio-unsigned.zip
    shasum -a 256 build/HeliousStudio-unsigned.zip | tee build/logs/sha256.txt
  fi
done
