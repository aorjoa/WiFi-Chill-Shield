#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DEST="/Applications/WiFi Chill Shield.app"

"$ROOT_DIR/scripts/build-app.sh"

echo "==> Installing $APP_DEST..."
pkill -x WiFiChillShield 2>/dev/null || true
pkill -x DNSChanger 2>/dev/null || true
sleep 0.5
rm -rf "$APP_DEST" "/Applications/DNSChanger.app"
cp -R "$ROOT_DIR/build/WiFi Chill Shield.app" "$APP_DEST"

if [[ "${1:-}" == "--clean-legacy" ]]; then
    echo "==> Removing legacy external /Library/LaunchDaemons helper (requires sudo)..."
    sudo launchctl bootout system/com.wifichillshield.daemon 2>/dev/null || true
    sudo launchctl bootout system/com.dnschanger.daemon 2>/dev/null || true
    sudo rm -f \
        /Library/LaunchDaemons/com.wifichillshield.daemon.plist \
        /Library/LaunchDaemons/com.dnschanger.daemon.plist \
        /var/run/wifichillshieldd.sock \
        /var/run/dnschangerd.sock
    sudo rm -f \
        "/Library/Application Support/WiFiChillShield/wifichillshieldd" \
        "/Library/Application Support/DNSChanger/dnschangerd"
    sudo rm -rf "/Library/Application Support/DNSChanger"
fi

echo "==> Launching WiFi Chill Shield.app..."
open "$APP_DEST"
echo "Done! Look for the tiny shield outline icon in your top-right macOS menu bar."
echo "Approve the built-in helper once in System Settings -> General -> Login Items & Extensions."
