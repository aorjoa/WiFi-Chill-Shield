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

if [[ "${1:-}" == "--with-helper" ]]; then
    echo "==> Installing privileged background helper daemon (requires sudo)..."
    sudo mkdir -p "/Library/Application Support/WiFiChillShield"
    # Clean up legacy DNSChanger daemon if previously installed to prevent port 53 conflict
    sudo launchctl bootout system/com.dnschanger.daemon 2>/dev/null || true
    sudo rm -f /Library/LaunchDaemons/com.dnschanger.daemon.plist /var/run/dnschangerd.sock
    sudo rm -rf "/Library/Application Support/DNSChanger"

    sudo launchctl bootout system/com.wifichillshield.daemon 2>/dev/null || true
    sudo cp -f "$APP_DEST/Contents/Library/HelperTools/wifichillshieldd" "/Library/Application Support/WiFiChillShield/wifichillshieldd"
    sudo chown root:wheel "/Library/Application Support/WiFiChillShield/wifichillshieldd"
    sudo chmod 755 "/Library/Application Support/WiFiChillShield/wifichillshieldd"
    sudo cp -f "$APP_DEST/Contents/Resources/com.wifichillshield.daemon.plist" "/Library/LaunchDaemons/com.wifichillshield.daemon.plist"
    sudo chown root:wheel "/Library/LaunchDaemons/com.wifichillshield.daemon.plist"
    sudo chmod 644 "/Library/LaunchDaemons/com.wifichillshield.daemon.plist"
    sudo launchctl bootstrap system "/Library/LaunchDaemons/com.wifichillshield.daemon.plist"
    sudo launchctl kickstart -k system/com.wifichillshield.daemon
fi

echo "==> Launching WiFi Chill Shield.app..."
open "$APP_DEST"
echo "Done! Look for the tiny shield outline icon in your top-right macOS menu bar."
