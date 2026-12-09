#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="WiFi Chill Shield.app"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME"

echo "==> Building WiFiChillShield and wifichillshieldd (release)..."
cd "$ROOT_DIR"
swift build -c release

BIN_DIR="$(swift build -c release --show-bin-path)"
APP_BIN="$BIN_DIR/WiFiChillShield"
DAEMON_BIN="$BIN_DIR/wifichillshieldd"

if [[ ! -x "$APP_BIN" ]] || [[ ! -x "$DAEMON_BIN" ]]; then
    echo "Error: Expected release binaries not found in $BIN_DIR" >&2
    exit 1
fi

echo "==> Assembling $APP_BUNDLE (with built-in SMAppService LaunchDaemon)..."
rm -rf "$APP_BUNDLE" "$BUILD_DIR/DNSChanger.app"
mkdir -p \
    "$APP_BUNDLE/Contents/MacOS" \
    "$APP_BUNDLE/Contents/Library/HelperTools" \
    "$APP_BUNDLE/Contents/Library/LaunchDaemons" \
    "$APP_BUNDLE/Contents/Resources"

cp "$APP_BIN" "$APP_BUNDLE/Contents/MacOS/WiFiChillShield"
cp "$DAEMON_BIN" "$APP_BUNDLE/Contents/Library/HelperTools/wifichillshieldd"
cp "$ROOT_DIR/Resources/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
# SMAppService.daemon loads its plist directly from Contents/Library/LaunchDaemons/
cp "$ROOT_DIR/Resources/com.wifichillshield.helper.plist" "$APP_BUNDLE/Contents/Library/LaunchDaemons/com.wifichillshield.helper.plist"
chmod 755 "$APP_BUNDLE/Contents/MacOS/WiFiChillShield" "$APP_BUNDLE/Contents/Library/HelperTools/wifichillshieldd"
chmod 644 "$APP_BUNDLE/Contents/Library/LaunchDaemons/com.wifichillshield.helper.plist"

# Sign inner helper first, then outer .app bundle (required for SMAppService.daemon)
SIGN_IDENTITY="${CODESIGN_IDENTITY:-}"
if [[ -z "$SIGN_IDENTITY" ]]; then
    SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development|Developer ID Application/{print $2; exit}' || true)"
fi

if [[ -n "$SIGN_IDENTITY" ]]; then
    echo "==> Code-signing with identity: $SIGN_IDENTITY"
    codesign --force --options runtime --identifier com.wifichillshield.helper --sign "$SIGN_IDENTITY" "$APP_BUNDLE/Contents/Library/HelperTools/wifichillshieldd"
    codesign --force --options runtime --sign "$SIGN_IDENTITY" "$APP_BUNDLE"
else
    echo "==> Code-signing ad-hoc (-)"
    codesign --force --identifier com.wifichillshield.helper --sign - "$APP_BUNDLE/Contents/Library/HelperTools/wifichillshieldd"
    codesign --force --sign - "$APP_BUNDLE"
fi

echo "==> Verifying code signature..."
codesign --verify --deep --strict "$APP_BUNDLE"

echo "==> Build complete: $APP_BUNDLE"
