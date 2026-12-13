#!/bin/bash
# Assembles build/Patchbay.app from the release binary and signs it.
#
#   scripts/make_app.sh               build, assemble, sign
#   scripts/make_app.sh --skip-build  assemble from the release binary already built
#
# Signing: with the first Apple Development certificate in the keychain, else ad hoc; set
# PATCHBAY_SIGN_IDENTITY to a certificate's name or SHA-1, or to "-" for ad hoc. macOS ties
# System Audio Recording to the signature: an ad hoc signature changes with every build, so each
# build is asked again, while a certificate's stays the same.
#
# The icon comes from Resources/AppIcon/AppIcon.icns when it exists. The script never launches
# the app.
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
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Patchbay"

# SwiftPM's default build system records the deployment target (15.0) as the SDK the binary was
# built with. macOS goes by that number to pick the design: stamped 15.0, Patchbay ran in the
# pre-macOS 26 style on newer systems, whose toolbar background reaches 3 points into the sidebar.
# Record the SDK the build used. The signature below covers the change.
MINOS="$(vtool -show-build "$BIN" | awk '$1 == "minos" {print $2; exit}')"
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
vtool -set-build-version macos "$MINOS" "$SDK_VERSION" -replace \
    -output "$APP/Contents/MacOS/Patchbay" "$APP/Contents/MacOS/Patchbay" 2> >(grep -v "code signature will be invalid" >&2)
STAMPED="$(vtool -show-build "$APP/Contents/MacOS/Patchbay" | awk '$1 == "sdk" {print $2; exit}')"
[ "$STAMPED" = "$SDK_VERSION" ] || { echo "make_app.sh: SDK stamp is $STAMPED, expected $SDK_VERSION" >&2; exit 1; }

ICON_KEY=""
if [ -f "$ROOT/Resources/AppIcon/AppIcon.icns" ]; then
    cp "$ROOT/Resources/AppIcon/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
    ICON_KEY="<key>CFBundleIconFile</key><string>AppIcon</string>"
fi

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
    <key>CFBundleShortVersionString</key><string>0.2.0</string>
    <key>CFBundleVersion</key><string>$(date +%Y%m%d%H%M)</string>
    $ICON_KEY
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSAudioCaptureUsageDescription</key><string>Patchbay taps an app's audio to change its level, mute it or play it on another device, and to record it when you ask. Audio is processed in memory, and saved only to recordings you start.</string>
    <key>NSDesktopFolderUsageDescription</key><string>Patchbay reads the header of an audio file a playing app has open on your Desktop, to show its format. This is off unless you turn on file inspection.</string>
    <key>NSDocumentsFolderUsageDescription</key><string>Patchbay reads the header of an audio file a playing app has open in Documents, to show its format. This is off unless you turn on file inspection.</string>
    <key>NSDownloadsFolderUsageDescription</key><string>Patchbay reads the header of an audio file a playing app has open in Downloads, to show its format. This is off unless you turn on file inspection.</string>
</dict>
</plist>
PLIST
printf 'APPL????' > "$APP/Contents/PkgInfo"
plutil -lint "$APP/Contents/Info.plist" > /dev/null

IDENTITY="${PATCHBAY_SIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
    # `|| true`: no keychain (ssh, CI) or an early awk exit must fall back to ad hoc, not abort.
    IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk '/"Apple Development: / {print $2; exit}' || true)"
fi
IDENTITY="${IDENTITY:--}"
codesign --force --sign "$IDENTITY" --identifier local.patchbay.prototype --timestamp=none "$APP"
codesign --verify --strict "$APP"
if [ "$IDENTITY" = "-" ]; then
    echo "assembled $APP, signed ad hoc"
else
    echo "assembled $APP, signed with $(codesign -dvv "$APP" 2>&1 | awk -F= '/^Authority=/ {print $2; exit}')"
fi
