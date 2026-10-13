#!/bin/bash
# Builds a bare-bones simulator test app (NO iCloud / CloudKit entitlements - same situation as a sideloaded app).
#   tests/make-app.sh <AppName> <bundle-id> <source files...>        (.m / .mm / .swift)
# The harness (tests/harness/main.m) provides UIApplicationMain and calls  int MCIRunTests(void)  on a
# background thread, prints the result line and exits.  Prints the .app path on the last line.
set -euo pipefail
cd "$(dirname "$0")/.."
NAME=$1; BUNDLE=$2; shift 2
SDK=$(xcrun --sdk iphonesimulator --show-sdk-path)
APP=tests/build/apps/$NAME.app
rm -rf "$APP"; mkdir -p "$APP"
objs=(); n=0; swiftfiles=()
for f in tests/harness/main.m "$@"; do
  case "$f" in
    *.swift) swiftfiles+=("$f") ;;
    *.mm) o="tests/build/apps/$NAME.$n.o"; n=$((n+1)); clang -arch arm64 -isysroot "$SDK" -mios-simulator-version-min=16.0 -fobjc-arc -g -x objective-c++ -I tests/harness -c "$f" -o "$o"; objs+=("$o") ;;
    *.m) o="tests/build/apps/$NAME.$n.o"; n=$((n+1)); clang -arch arm64 -isysroot "$SDK" -mios-simulator-version-min=16.0 -fobjc-arc -g -x objective-c -I tests/harness -c "$f" -o "$o"; objs+=("$o") ;;
  esac
done
link=(clang -arch arm64 -isysroot "$SDK" -mios-simulator-version-min=16.0 -framework Foundation -framework UIKit -framework CloudKit -framework CoreData -framework CoreLocation -lc++)
if [ ${#swiftfiles[@]} -gt 0 ]; then
  swiftc -sdk "$SDK" -target arm64-apple-ios17.0-simulator -parse-as-library -import-objc-header tests/harness/Bridging.h -emit-object -module-name "${NAME}Swift" -o "tests/build/apps/$NAME.swift.o" "${swiftfiles[@]}"
  objs+=("tests/build/apps/$NAME.swift.o")
  link+=(-L"$(dirname "$(xcrun --sdk iphonesimulator --find swiftc)")/../lib/swift/iphonesimulator" -Xlinker -rpath -Xlinker /usr/lib/swift)
fi
"${link[@]}" "${objs[@]}" -o "$APP/$NAME"
cat > "$APP/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$BUNDLE</string>
<key>CFBundleExecutable</key><string>$NAME</string>
<key>CFBundleName</key><string>$NAME</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>MinimumOSVersion</key><string>16.0</string>
<key>UIDeviceFamily</key><array><integer>1</integer></array>
<key>UILaunchScreen</key><dict/>
<key>CFBundleSupportedPlatforms</key><array><string>iPhoneSimulator</string></array>
</dict></plist>
PLIST
codesign -f -s - "$APP" >/dev/null 2>&1
echo "$APP"
