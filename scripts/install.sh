#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DEST="/Applications/DNSChanger.app"

"$ROOT_DIR/scripts/build-app.sh"

echo "==> Installing $APP_DEST..."
pkill -x DNSChanger 2>/dev/null || true
sleep 0.5
rm -rf "$APP_DEST"
cp -R "$ROOT_DIR/build/DNSChanger.app" "$APP_DEST"

if [[ "${1:-}" == "--with-helper" ]]; then
    echo "==> Installing privileged background helper daemon (requires sudo)..."
    sudo mkdir -p "/Library/Application Support/DNSChanger"
    sudo launchctl bootout system/com.dnschanger.daemon 2>/dev/null || true
    sudo cp -f "$APP_DEST/Contents/Library/HelperTools/dnschangerd" "/Library/Application Support/DNSChanger/dnschangerd"
    sudo chown root:wheel "/Library/Application Support/DNSChanger/dnschangerd"
    sudo chmod 755 "/Library/Application Support/DNSChanger/dnschangerd"
    sudo cp -f "$APP_DEST/Contents/Resources/com.dnschanger.daemon.plist" "/Library/LaunchDaemons/com.dnschanger.daemon.plist"
    sudo chown root:wheel "/Library/LaunchDaemons/com.dnschanger.daemon.plist"
    sudo chmod 644 "/Library/LaunchDaemons/com.dnschanger.daemon.plist"
    sudo launchctl bootstrap system "/Library/LaunchDaemons/com.dnschanger.daemon.plist"
    sudo launchctl kickstart -k system/com.dnschanger.daemon
fi

echo "==> Launching DNSChanger.app..."
open "$APP_DEST"
echo "Done! Look for the tiny shield outline icon in your top-right macOS menu bar."
