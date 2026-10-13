#!/bin/bash
# Proves with real processes that
#   - NSUbiquitousKeyValueStore values survive a relaunch (launches 1 and 2, one install), and
#   - a change made to default.plist by ANOTHER process (this script, on the host, while launch 3 keeps running)
#     is noticed and reported through NSUbiquitousKeyValueStoreDidChangeExternallyNotification.
#   tests/keyvalue/relaunch.sh [NOINJECT=1 for the control run]
# Set MCI_SIM_DEVICE to the simulator to use. Needs tests/build/ubiq-sim.dylib (or MCI_DYLIB):  MCI_MODULES="Common KeyValue Ubiquity" MCI_NO_TWEAK=1 MCI_EXTRA="tests/ubiquity/Entry.m" MCI_OUT=tests/build/ubiq-sim.dylib tests/build-sim.sh
set -uo pipefail
cd "$(dirname "$0")/../.."
BUNDLE=com.mastericloud.test.kvsrelaunch
DEVICE=${MCI_SIM_DEVICE:-booted}
DYLIB="${MCI_DYLIB:-$PWD/tests/build/ubiq-sim.dylib}"
APP=$(tests/make-app.sh KvsRelaunch $BUNDLE tests/keyvalue/relaunch.m) || { echo "$APP"; exit 1; }
APP=$(echo "$APP" | tail -1)
xcrun simctl terminate "$DEVICE" $BUNDLE >/dev/null 2>&1
xcrun simctl uninstall "$DEVICE" $BUNDLE >/dev/null 2>&1
xcrun simctl install "$DEVICE" "$APP" || exit 1
status=0
launch() {   # launches the app in the background, output in $OUT, pid in $PID
  OUT=$(mktemp)
  if [ "${NOINJECT:-0}" = "1" ]; then
    xcrun simctl launch --console-pty --terminate-running-process "$DEVICE" $BUNDLE >"$OUT" 2>&1 &
  else
    SIMCTL_CHILD_DYLD_INSERT_LIBRARIES="$DYLIB" xcrun simctl launch --console-pty --terminate-running-process "$DEVICE" $BUNDLE >"$OUT" 2>&1 &
  fi
  PID=$!
}
finish() {   # waits for the launch to end (at most $1 seconds), prints its output, records the verdict
  for i in $(seq 1 "$1"); do kill -0 $PID 2>/dev/null || break; sleep 1; done
  kill $PID 2>/dev/null
  grep -v "^objc\[" "$OUT"
  grep -q "MCI_TEST_RESULT: PASS" "$OUT" || status=1
}
for n in 1 2; do
  launch
  finish 90
done

# Launch 3: wait until the app has loaded the store, then edit its plist from this (separate) process.
launch
for i in $(seq 1 90); do grep -q EXTERNAL_READY "$OUT" && break; kill -0 $PID 2>/dev/null || break; sleep 1; done
DATA=$(xcrun simctl get_app_container "$DEVICE" $BUNDLE data)
PLIST="$DATA/Documents/MasteriCloud/KeyValueStore/default.plist"
if grep -q EXTERNAL_READY "$OUT"; then
  [ -f "$PLIST" ] && python3 - "$PLIST" <<'PY'
import plistlib, sys
path = sys.argv[1]
with open(path, "rb") as f:
    store = plistlib.load(f)
store["r.string"] = "edited by python"      # changed
store["r.added"] = 7                        # added
store.pop("r.long", None)                   # removed
with open(path, "wb") as f:                 # edited in place, like a text editor would
    plistlib.dump(store, f, fmt=plistlib.FMT_BINARY)
PY
  touch "$DATA/Documents/external-edit.done"   # also without a plist (control run), so the app does not wait for it
fi
finish 120
xcrun simctl uninstall "$DEVICE" $BUNDLE >/dev/null 2>&1
exit $status
