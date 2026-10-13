#!/bin/bash
# Builds the KeyValue + Ubiquity modules for the simulator and runs every test of both modules:
#   - with the dylib injected: all of them must print MCI_TEST_RESULT: PASS
#   - as a control without the dylib (NOINJECT=1): none of them may pass, which proves the checks measure the replacement
# Usage:  MCI_SIM_DEVICE=<simulator udid> tests/ubiquity/run-all.sh
# (bundle ids com.mastericloud.test.ubiq* / .kvs*; the simulator is a variable on purpose: apps of other people share the machine)
set -uo pipefail
cd "$(dirname "$0")/../.."
: "${MCI_SIM_DEVICE:?set MCI_SIM_DEVICE to the UDID of the simulator to use}"
export THEOS=${THEOS:-$HOME/theos}
# Compiler chatter is only shown when a step fails.
quiet() { local log; log=$(mktemp); "$@" >"$log" 2>&1 || { cat "$log"; exit 1; }; tail -1 "$log"; }
quiet env MCI_MODULES="Common KeyValue Ubiquity" MCI_NO_TWEAK=1 MCI_EXTRA="tests/ubiquity/Entry.m" MCI_OUT=tests/build/ubiq-sim.dylib tests/build-sim.sh
export MCI_DYLIB=$PWD/tests/build/ubiq-sim.dylib
UBIQ=$(quiet tests/make-app.sh UbiqTest com.mastericloud.test.ubiq tests/ubiquity/tests.m tests/ubiquity/SwiftTests.swift) || exit 1
KVS=$(quiet tests/make-app.sh KvsTest com.mastericloud.test.kvs tests/keyvalue/tests.m) || exit 1

status=0
summary() { grep -E "MCI_TEST_RESULT" "$1" | tail -1; }
run() {   # name, expected (pass|fail), command...
  local name=$1 expected=$2; shift 2
  local out started=$SECONDS; out=$(mktemp)
  "$@" >"$out" 2>&1; local code=$?
  local verdict=pass; [ $code -ne 0 ] && verdict=fail
  local mark=ok; [ "$verdict" != "$expected" ] && { mark=UNEXPECTED; status=1; }
  printf "%-36s expected %-4s got %-4s %-10s %s (%ss)\n" "$name" "$expected" "$verdict" "$mark" "$(summary "$out")" "$((SECONDS - started))"
  [ "$mark" = ok ] || cat "$out"
}
run "ubiquity (dylib injected)"          pass tests/run-app.sh "$UBIQ" 400
run "keyvalue (dylib injected)"          pass tests/run-app.sh "$KVS" 400
run "keyvalue relaunch + other process"  pass tests/keyvalue/relaunch.sh
run "ubiquity relaunch (sync state)"     pass tests/ubiquity/relaunch.sh
run "ubiquity (control, no dylib)"       fail env NOINJECT=1 tests/run-app.sh "$UBIQ" 400
run "keyvalue (control, no dylib)"       fail env NOINJECT=1 tests/run-app.sh "$KVS" 400
run "keyvalue relaunch (control)"        fail env NOINJECT=1 tests/keyvalue/relaunch.sh
run "ubiquity relaunch (control)"        fail env NOINJECT=1 tests/ubiquity/relaunch.sh
exit $status
