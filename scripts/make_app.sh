#!/bin/bash
# Assembles build/Patchbay.app from the release binary and signs it ad hoc.
#
#   scripts/make_app.sh               build, assemble, sign
#   scripts/make_app.sh --skip-build  assemble from the release binary already built
#
# The script never launches the app.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD=1
[ "${1:-}" = "--skip-build" ] && BUILD=0

if [ "$BUILD" = 1 ]; then
    swift build -c release --package-path "$ROOT" --product Patchbay
fi
BIN="$(swift build -c release --package-path "$ROOT" --show-bin-path)/Patchbay"
[ -x "$BIN" ] || { echo "make_app.sh: no release binary at $BIN" >&2; exit 1; }

APP="$ROOT/build/Patchbay.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$BIN" "$APP/Contents/MacOS/Patchbay"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleExecutable</key><string>Patchbay</string>
    <key>CFBundleIdentifier</key><string>local.patchbay.prototype</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>Patchbay</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1</string>
    <key>CFBundleVersion</key><string>$(date +%Y%m%d%H%M)</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSAudioCaptureUsageDescription</key><string>Patchbay taps an app's audio only to change its level, mute it or play it on another device, as you ask. Audio is processed in memory and never saved.</string>
    <key>NSDesktopFolderUsageDescription</key><string>Patchbay reads the header of an audio file a playing app has open on your Desktop, to show its format. This is off unless you turn on file inspection.</string>
    <key>NSDocumentsFolderUsageDescription</key><string>Patchbay reads the header of an audio file a playing app has open in Documents, to show its format. This is off unless you turn on file inspection.</string>
    <key>NSDownloadsFolderUsageDescription</key><string>Patchbay reads the header of an audio file a playing app has open in Downloads, to show its format. This is off unless you turn on file inspection.</string>
</dict>
</plist>
PLIST
printf 'APPL????' > "$APP/Contents/PkgInfo"
plutil -lint "$APP/Contents/Info.plist" > /dev/null

codesign --force --sign - --identifier local.patchbay.prototype --timestamp=none "$APP"
codesign --verify --strict "$APP"
echo "assembled $APP"
