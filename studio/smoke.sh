#!/bin/bash
set -euo pipefail
cd studio
OUT="$PWD/build/logs"
id="$(xcrun simctl list devices available --json | python3 -c '
import sys,json
devices=json.load(sys.stdin)["devices"]
choices=[i for k,items in devices.items() if "iOS-27-2" in k for i in items if i["name"].startswith("iPhone ")]
assert choices
print(next((i for i in choices if i["name"]=="iPhone 17"),choices[0])["udid"])')"
trap 'xcrun simctl shutdown "$id" >/dev/null 2>&1 || :' EXIT
xcrun simctl bootstatus "$id" -b
xcrun simctl install "$id" build/Debug/HeliousStudio.app
bundle=xyz.helious.earbudlab.studio
data="$(xcrun simctl get_app_container "$id" "$bundle" data)"
xcrun simctl launch "$id" "$bundle" --smoke-demo
for i in $(seq 1 80); do
  if test -s "$data/Documents/smoke.json";then break;fi
  sleep 2
done
xcrun simctl io "$id" screenshot "$OUT/firmware.png"
if ! test -s "$data/Documents/smoke.json";then
 xcrun simctl spawn "$id" log show --last 3m --style compact --predicate 'process == "HeliousStudio"' |tail -80
 exit 1
fi
cp "$data/Documents/smoke.json" "$OUT/smoke.json"
cat "$OUT/smoke.json"
python3 - <<'PY'
import json
r=json.load(open('build/logs/smoke.json'))
assert all(r[k]is True for k in ['secure','ble','identity','project','patch']),r
assert r['bridge']=='native' and r['hardware']is False and r['targets']==22
assert r['size']==1577216 and r['sha256']==json.load(open('assets.json'))['checks']['firmware/V310.1.865.10_popup_patched_fota.bin']
PY
xcrun simctl terminate "$id" "$bundle"
xcrun simctl launch "$id" "$bundle"
sleep 8
xcrun simctl io "$id" screenshot "$OUT/home.png"
