#!/bin/bash
# Installs a test app on the booted simulator and runs it with MasteriCloud injected.
#   tests/run-app.sh <path.app> [timeout-seconds]            (set NOINJECT=1 to run WITHOUT the dylib as a control)
# Exit status: 0 when the app printed "MCI_TEST_RESULT: PASS", 1 otherwise. App output is echoed.
set -uo pipefail
cd "$(dirname "$0")/.."
APP=$1; TIMEOUT=${2:-90}
DEVICE=${MCI_SIM_DEVICE:-booted}
BUNDLE=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Info.plist")
xcrun simctl terminate "$DEVICE" "$BUNDLE" >/dev/null 2>&1
xcrun simctl uninstall "$DEVICE" "$BUNDLE" >/dev/null 2>&1      # fresh container => empty Documents
xcrun simctl install "$DEVICE" "$APP" || exit 1
DYLIB="${MCI_DYLIB:-$PWD/tests/build/MasteriCloud-sim.dylib}"   # MCI_DYLIB overrides which build is injected
[ -n "${MASTERICLOUD_TRACE:-}" ] && export SIMCTL_CHILD_MASTERICLOUD_TRACE=1   # log calls that fall through to real CloudKit code
OUT=$(mktemp)
if [ "${NOINJECT:-0}" = "1" ]; then
  xcrun simctl launch --console-pty --terminate-running-process "$DEVICE" "$BUNDLE" >"$OUT" 2>&1 &
else
  SIMCTL_CHILD_DYLD_INSERT_LIBRARIES="$DYLIB" SIMCTL_CHILD_MASTERICLOUD_VERBOSE=${MASTERICLOUD_VERBOSE:-0} SIMCTL_CHILD_MASTERICLOUD_QUIET=${MASTERICLOUD_QUIET:-0} \
    xcrun simctl launch --console-pty --terminate-running-process "$DEVICE" "$BUNDLE" >"$OUT" 2>&1 &
fi
PID=$!
for i in $(seq 1 "$TIMEOUT"); do
  kill -0 $PID 2>/dev/null || break
  sleep 1
done
if kill -0 $PID 2>/dev/null; then echo "TIMEOUT after ${TIMEOUT}s"; kill $PID 2>/dev/null; xcrun simctl terminate "$DEVICE" "$BUNDLE" >/dev/null 2>&1; fi
cat "$OUT"
grep -q "MCI_TEST_RESULT: PASS" "$OUT"
