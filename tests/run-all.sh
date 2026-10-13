#!/bin/bash
# Builds the full simulator dylib (every module + Tweak.xm, exactly what `make dylib` ships) and runs every
# test app against it on the booted simulator. Each app is also run once WITHOUT the dylib as a control:
# the control must NOT pass, otherwise the test proves nothing.
#
#   tests/run-all.sh            run everything
#   tests/run-all.sh cloudkit   run only the apps whose name contains "cloudkit"
set -uo pipefail
cd "$(dirname "$0")/.."
FILTER=${1:-}

tests/build-sim.sh || exit 1

# name | app | bundle id | sources | kind
#   gating: must pass with the dylib AND fail without it (otherwise it proves nothing)
#   smoke:  must pass with the dylib; the control result is only reported (the unpatched app may survive too)
SUITES=(
  "cloudkit|CKTest|com.mastericloud.test.ck|tests/cloudkit/tests.m tests/cloudkit/SwiftTests.swift|gating"
  "syncengine|SyncTest|com.mastericloud.test.sync|tests/syncengine/tests.m tests/syncengine/SyncEngineTests.swift|gating"
  "swiftdata|SwiftDataTest|com.mastericloud.test.swiftdata|tests/swiftdata/tests.m tests/swiftdata/SwiftDataTests.swift|gating"
  "keyvalue|KVSTest|com.mastericloud.test.kvs|tests/keyvalue/tests.m|gating"
  "ubiquity|UbiqTest|com.mastericloud.test.ubiq|tests/ubiquity/tests.m tests/ubiquity/SwiftTests.swift|gating"
)

failed=0
for suite in "${SUITES[@]}"; do
  IFS='|' read -r name app bundle sources kind <<<"$suite"
  [[ -n "$FILTER" && "$name" != *"$FILTER"* ]] && continue
  echo "================ $name"
  # shellcheck disable=SC2086
  tests/make-app.sh "$app" "$bundle" $sources >/dev/null 2>&1 || { echo "build failed: $name"; failed=1; continue; }
  if tests/run-app.sh "tests/build/apps/$app.app" 240 >"tests/build/$name.log" 2>&1; then
    echo "  with MasteriCloud : $(grep MCI_TEST_RESULT "tests/build/$name.log")"
  else
    echo "  with MasteriCloud : FAILED  (see tests/build/$name.log)"; grep -E "FAIL|TIMEOUT|Terminating" "tests/build/$name.log" | head -10; failed=1
  fi
  if NOINJECT=1 tests/run-app.sh "tests/build/apps/$app.app" 90 >"tests/build/$name.control.log" 2>&1; then
    if [ "$kind" = smoke ]; then echo "  control (no dylib): also passes (smoke test, not evidence by itself)"
    else echo "  control (no dylib): PASSED - the tests do not prove anything"; failed=1; fi
  else
    echo "  control (no dylib): fails as expected"
  fi
done
# Key-value persistence across two real launches of one installation.
if [[ -z "$FILTER" || "keyvalue" == *"$FILTER"* ]]; then
  echo "================ keyvalue relaunch"
  if MCI_DYLIB="$PWD/tests/build/MasteriCloud-sim.dylib" tests/keyvalue/relaunch.sh >tests/build/relaunch.log 2>&1; then
    echo "  with MasteriCloud : $(grep MCI_TEST_RESULT tests/build/relaunch.log | tail -1)"
  else
    echo "  with MasteriCloud : FAILED  (see tests/build/relaunch.log)"; grep -E "FAIL|TIMEOUT" tests/build/relaunch.log | head; failed=1
  fi
  if NOINJECT=1 tests/keyvalue/relaunch.sh >tests/build/relaunch.control.log 2>&1; then
    echo "  control (no dylib): PASSED - the test proves nothing"; failed=1
  else
    echo "  control (no dylib): fails as expected"
  fi
fi
# iCloud Drive sync state (evicted items, paused sync) across three real launches.
if [[ -z "$FILTER" || "ubiquity" == *"$FILTER"* ]]; then
  echo "================ ubiquity relaunch"
  if MCI_DYLIB="$PWD/tests/build/MasteriCloud-sim.dylib" tests/ubiquity/relaunch.sh >tests/build/ubiq-relaunch.log 2>&1; then
    echo "  with MasteriCloud : $(grep MCI_TEST_RESULT tests/build/ubiq-relaunch.log | tail -1)"
  else
    echo "  with MasteriCloud : FAILED  (see tests/build/ubiq-relaunch.log)"; grep -E "FAIL|TIMEOUT" tests/build/ubiq-relaunch.log | head; failed=1
  fi
  if NOINJECT=1 tests/ubiquity/relaunch.sh >tests/build/ubiq-relaunch.control.log 2>&1; then
    echo "  control (no dylib): PASSED - the test proves nothing"; failed=1
  else
    echo "  control (no dylib): fails as expected"
  fi
fi
exit $failed
