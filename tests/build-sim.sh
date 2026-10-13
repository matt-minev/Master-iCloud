#!/bin/bash
# Builds the iOS *Simulator* flavour of MasteriCloud for the test harness:  tests/build/MasteriCloud-sim.dylib
#
# Isolation knobs (so two people can build/test different modules at the same time):
#   MCI_MODULES="Common KeyValue Ubiquity"   only compile src/<these>/   (default: every dir under src/)
#   MCI_NO_TWEAK=1                           skip Tweak.xm
#   MCI_EXTRA="tests/foo/Entry.m ..."        extra sources (e.g. a constructor that installs the modules)
#   MCI_OUT=tests/build/foo-sim.dylib        output path     (default: tests/build/MasteriCloud-sim.dylib)
# (The shipping dylib is built for devices with `make dylib`; this runs the same sources through the same
#  Logos "internal" generator, just targeting the simulator SDK so it can be injected into test apps.)
set -euo pipefail
cd "$(dirname "$0")/.."
THEOS="${THEOS:-$HOME/theos}"
BUILD=tests/build

SDK=$(xcrun --sdk iphonesimulator --show-sdk-path)
INC=(-I src); for d in src/*/; do INC+=(-I "${d%/}"); done
COMMON=(-arch arm64 -isysroot "$SDK" -mios-simulator-version-min=14.0 -fobjc-arc -Os -g "${INC[@]}" -Wno-unused-command-line-argument -Wno-deprecated-declarations -Wno-#warnings)

MODULES=${MCI_MODULES:-$(cd src && ls)}
OUTDYLIB=${MCI_OUT:-$BUILD/MasteriCloud-sim.dylib}
OBJ="$BUILD/obj-$(basename "$OUTDYLIB" .dylib)"
rm -rf "$OBJ"; mkdir -p "$OBJ"
DIRS=(); for m in $MODULES; do DIRS+=("src/$m"); done
XMFILES=$(find "${DIRS[@]}" -name '*.xm' | sort)
SRCFILES=$(find "${DIRS[@]}" \( -name '*.m' -o -name '*.mm' \) | sort)
[ "${MCI_NO_TWEAK:-0}" = "1" ] || XMFILES="Tweak.xm $XMFILES"
SRCFILES="$SRCFILES ${MCI_EXTRA:-}"
objs=()
n=0
for f in $XMFILES; do
  gen="$OBJ/$n.xm.mm"; n=$((n+1))
  "$THEOS/bin/logos.pl" -c generator=internal "$f" > "$gen"
  o="${gen%.mm}.o"
  clang "${COMMON[@]}" -x objective-c++ -fno-objc-arc-exceptions -c "$gen" -o "$o"
  objs+=("$o")
done
for f in $SRCFILES; do
  o="$OBJ/$n.o"; n=$((n+1))
  case "$f" in *.mm) lang=objective-c++ ;; *) lang=objective-c ;; esac
  clang "${COMMON[@]}" -x $lang -c "$f" -o "$o"
  objs+=("$o")
done
clang -dynamiclib -arch arm64 -isysroot "$SDK" -mios-simulator-version-min=14.0 \
  -install_name "@rpath/$(basename "$OUTDYLIB")" -framework Foundation -weak_framework CloudKit -lc++ \
  "${objs[@]}" -o "$OUTDYLIB"
codesign -f -s - "$OUTDYLIB" >/dev/null 2>&1
echo "built $OUTDYLIB"
