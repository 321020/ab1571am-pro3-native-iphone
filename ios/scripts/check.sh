#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Use the Swift toolchain on PATH, or reuse the user's isolated Swiftly installation.
if ! command -v swift >/dev/null; then
    tools="${SWIFT_TOOLS:?Install Swift or set SWIFT_TOOLS to an isolated Swiftly installation.}"
    export SWIFTLY_HOME_DIR="$tools/swiftly" SWIFTLY_BIN_DIR="$tools/bin"
    export PATH="$SWIFTLY_BIN_DIR:$PATH"
fi
swift --version
swift test --package-path Core --scratch-path "${EARBUD_SCRATCH:-$HOME/.cache/earbud-ios/core}"
# Syntax-only checks are portable and cannot type-check Apple frameworks on Linux.
swiftc -frontend -parse -target arm64-apple-ios16.0-simulator -D DEBUG App/*.swift
swiftc -frontend -parse -target arm64-apple-ios16.0 App/*.swift
if command -v plutil >/dev/null; then
    plutil -lint -- Config/Info.plist Config/PrivacyInfo.xcprivacy EarbudLab.xcodeproj/project.pbxproj
fi
bash -n scripts/build-mac.sh
if grep -riEn 'StoreKit|ReportAccess|\.purchase\(|Store\.swift' App Config Core/Sources EarbudLab.xcodeproj; then
    echo 'Unexpected payment dependency in this free build.' >&2
    exit 1
fi
echo 'Portable checks passed. An Xcode device build and a physical GATT test are still needed.'
