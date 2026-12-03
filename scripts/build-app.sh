#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="DNSChanger.app"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME"

echo "==> Building DNSChanger and dnschangerd (release)..."
cd "$ROOT_DIR"
swift build -c release

BIN_DIR="$(swift build -c release --show-bin-path)"
APP_BIN="$BIN_DIR/DNSChanger"
DAEMON_BIN="$BIN_DIR/dnschangerd"

if [[ ! -x "$APP_BIN" ]] || [[ ! -x "$DAEMON_BIN" ]]; then
    echo "Error: Expected release binaries not found in $BIN_DIR" >&2
    exit 1
fi

echo "==> Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p \
    "$APP_BUNDLE/Contents/MacOS" \
    "$APP_BUNDLE/Contents/Library/HelperTools" \
    "$APP_BUNDLE/Contents/Resources"

cp "$APP_BIN" "$APP_BUNDLE/Contents/MacOS/DNSChanger"
cp "$DAEMON_BIN" "$APP_BUNDLE/Contents/Library/HelperTools/dnschangerd"
cp "$ROOT_DIR/Resources/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
cp "$ROOT_DIR/Resources/com.dnschanger.daemon.plist" "$APP_BUNDLE/Contents/Resources/com.dnschanger.daemon.plist"
chmod 755 "$APP_BUNDLE/Contents/MacOS/DNSChanger" "$APP_BUNDLE/Contents/Library/HelperTools/dnschangerd"

# Sign with an available Apple Development identity if present; otherwise fall back to ad-hoc signing.
SIGN_IDENTITY="${CODESIGN_IDENTITY:-}"
if [[ -z "$SIGN_IDENTITY" ]]; then
    SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development|Developer ID Application/{print $2; exit}' || true)"
fi

if [[ -n "$SIGN_IDENTITY" ]]; then
    echo "==> Code-signing with identity: $SIGN_IDENTITY"
    codesign --force --options runtime --sign "$SIGN_IDENTITY" "$APP_BUNDLE/Contents/Library/HelperTools/dnschangerd"
    codesign --force --options runtime --sign "$SIGN_IDENTITY" "$APP_BUNDLE"
else
    echo "==> Code-signing ad-hoc (-)"
    codesign --force --sign - "$APP_BUNDLE/Contents/Library/HelperTools/dnschangerd"
    codesign --force --sign - "$APP_BUNDLE"
fi

echo "==> Verifying code signature..."
codesign --verify --deep --strict "$APP_BUNDLE"

echo "==> Build complete: $APP_BUNDLE"
