#!/bin/bash
# Builds build/ToneTest.app: an inaudible test tone with its own bundle ID, for testing taps
# without changing anything anyone hears. See scripts/tone/ToneTest.swift.
#
#   scripts/make_tone_app.sh
#   open -n build/ToneTest.app --args -amplitude 0.0001 -seconds 30
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/ToneTest.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
swiftc -O "$ROOT/scripts/tone/ToneTest.swift" -o "$APP/Contents/MacOS/ToneTest" 2> >(grep -v 'search path' >&2)

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>ToneTest</string>
    <key>CFBundleIdentifier</key><string>local.patchbay.tonetest</string>
    <key>CFBundleName</key><string>ToneTest</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>LSBackgroundOnly</key><true/>
</dict>
</plist>
PLIST
plutil -lint "$APP/Contents/Info.plist" > /dev/null
codesign --force --sign - --identifier local.patchbay.tonetest --timestamp=none "$APP"
echo "assembled $APP"
