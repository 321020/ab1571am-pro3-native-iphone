#!/bin/bash
# Run the free report UI on an installed iPhone simulator. No account is required.
set -euo pipefail
cd "$(dirname "$0")/.."
EARBUD_IOS="${EARBUD_IOS:-27.2}"
out="${EARBUD_RESULTS:-$PWD/.build/ui-$(date +%s)}"
mkdir -p "$out"
id="${EARBUD_SIMULATOR_ID:-}"
if [[ -z "$id" ]]; then
    if [[ "${EARBUD_COMPACT_DARK:-0}" == 1 ]]; then
        runtime="com.apple.CoreSimulator.SimRuntime.iOS-${EARBUD_IOS//./-}"
        id="$(xcrun simctl create 'Earbud compact' com.apple.CoreSimulator.SimDeviceType.iPhone-SE-3rd-generation "$runtime" || true)"
    fi
fi
if [[ -z "$id" ]]; then
    id="$(xcrun simctl list devices available --json | python3 -c '
import json, sys, re
phones = []
for runtime, devices in json.load(sys.stdin)["devices"].items():
    if ".iOS-" not in runtime: continue
    version = tuple(map(int, re.findall("[0-9]+", runtime.split(".iOS-")[-1])))
    if sys.argv[1] and ".".join(map(str, version)) != sys.argv[1]: continue
    for device in devices:
        if device["name"].startswith("iPhone") and device.get("isAvailable", True):
            rank = (device["name"] in ("iPhone SE (3rd generation)", "iPhone 13 mini", "iPhone 16e")) if sys.argv[2]=="1" else device["name"]=="iPhone 17"
            phones.append((version,rank,device["name"],device["udid"]))
if not phones: sys.exit("No iPhone simulator installed")
print(max(phones)[-1])' "${EARBUD_IOS:-}" "${EARBUD_COMPACT_DARK:-0}")"
fi
args=(-project EarbudLab.xcodeproj -scheme EarbudLab -configuration Debug
      -destination "platform=iOS Simulator,id=$id" -parallel-testing-enabled NO
      -derivedDataPath "$PWD/.build/UITestData" -skipPackageUpdates)
case "${1:-all}" in
    select) echo "$id"; exit 0 ;;
    build) xcodebuild build-for-testing "${args[@]}"; exit 0 ;;
    boot) xcrun simctl bootstatus "$id" -b
          if [[ "${EARBUD_COMPACT_DARK:-0}" == 1 ]]; then xcrun simctl ui "$id" appearance dark; fi
          exit 0 ;;
    test) ;;
    all) xcodebuild build-for-testing "${args[@]}"; xcrun simctl bootstatus "$id" -b ;;
    *) exit 2 ;;
esac
xcodebuild test-without-building "${args[@]}" -resultBundlePath "$out/Smoke.xcresult" \
    -only-testing:EarbudLabUITests -test-timeouts-enabled YES -default-test-execution-time-allowance 180
xcrun xcresulttool get test-results summary --path "$out/Smoke.xcresult" > "$out/summary.json"
python3 - "$out/summary.json" <<'PY'
import json, sys
s = json.load(open(sys.argv[1]))
assert s["passedTests"] >= 3 and s["failedTests"] == 0 and s.get("skippedTests", 0) == 0, s
print("UI tests passed:", s["passedTests"])
PY
xcrun xcresulttool export attachments --path "$out/Smoke.xcresult" --output-path "$out/screenshots"
