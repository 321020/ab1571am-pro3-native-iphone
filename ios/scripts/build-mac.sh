#!/bin/bash
# Build for validation only. No team, provisioning, installation, uploads or purchases.
set -euo pipefail
cd "$(dirname "$0")/.."
command -v xcodebuild >/dev/null || { echo '请在装有 Xcode 的 Mac 上运行。' >&2; exit 1; }
out="${EARBUD_DERIVED_DATA:-$PWD/.build/DerivedData}"
xcodebuild -version
sdk_version="$(xcrun --sdk iphoneos --show-sdk-version)"
echo "iPhoneOS SDK $sdk_version"
[[ "$sdk_version" == 27.2 ]] || { echo 'Select Xcode 27.2 with DEVELOPER_DIR.' >&2; exit 1; }
plutil -lint Config/Info.plist
xcrun swift test --package-path Core
for config in Debug Release; do
    if [[ "$config" == Debug ]]; then
        platform='generic/platform=iOS Simulator'
        sdk=iphonesimulator
    else
        platform='generic/platform=iOS'
        sdk=iphoneos
    fi
    xcodebuild -project EarbudLab.xcodeproj -scheme EarbudLab \
        -configuration "$config" -destination "$platform" \
        -derivedDataPath "$out" -skipPackageUpdates \
        ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
    bundle="$out/Build/Products/$config-$sdk/EarbudLab.app"
    test -x "$bundle/EarbudLab"
    plutil -lint "$bundle/Info.plist"
    test "$(/usr/libexec/PlistBuddy -c 'Print :DTSDKName' "$bundle/Info.plist")" = "${sdk}${sdk_version}"
    minimum="$(/usr/libexec/PlistBuddy -c 'Print :MinimumOSVersion' "$bundle/Info.plist")"
    [[ "$minimum" == 16.0 || "$minimum" == 16.0.0 ]] || exit 1
    /usr/libexec/PlistBuddy -c 'Print :NSBluetoothAlwaysUsageDescription' "$bundle/Info.plist"
    printf 'Validated unsigned build %s\n' "$bundle"
done
