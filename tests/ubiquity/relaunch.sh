#!/bin/bash
# Proves with real processes that the iCloud Drive sync state (evicted items, paused sync) outlives the app.
#   tests/ubiquity/relaunch.sh [NOINJECT=1 for the control run]
# Set MCI_SIM_DEVICE to the simulator to use. Needs tests/build/ubiq-sim.dylib (or MCI_DYLIB), see tests/ubiquity/run-all.sh.
set -uo pipefail
cd "$(dirname "$0")/../.."
BUNDLE=com.mastericloud.test.ubiqrelaunch
DEVICE=${MCI_SIM_DEVICE:-booted}
DYLIB="${MCI_DYLIB:-$PWD/tests/build/ubiq-sim.dylib}"
APP=$(tests/make-app.sh UbiqRelaunch $BUNDLE tests/ubiquity/relaunch.m) || { echo "$APP"; exit 1; }
APP=$(echo "$APP" | tail -1)
xcrun simctl terminate "$DEVICE" $BUNDLE >/dev/null 2>&1
xcrun simctl uninstall "$DEVICE" $BUNDLE >/dev/null 2>&1
xcrun simctl install "$DEVICE" "$APP" || exit 1
status=0
for launch in 1 2 3; do
  OUT=$(mktemp)
  if [ "${NOINJECT:-0}" = "1" ]; then
    xcrun simctl launch --console-pty --terminate-running-process "$DEVICE" $BUNDLE >"$OUT" 2>&1 &
  else
    SIMCTL_CHILD_DYLD_INSERT_LIBRARIES="$DYLIB" xcrun simctl launch --console-pty --terminate-running-process "$DEVICE" $BUNDLE >"$OUT" 2>&1 &
  fi
  PID=$!
  for i in $(seq 1 120); do kill -0 $PID 2>/dev/null || break; sleep 1; done
  kill $PID 2>/dev/null
  grep -v "^objc\[" "$OUT"
  grep -q "MCI_TEST_RESULT: PASS" "$OUT" || status=1
done
xcrun simctl uninstall "$DEVICE" $BUNDLE >/dev/null 2>&1
exit $status
