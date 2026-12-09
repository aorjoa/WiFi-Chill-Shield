#!/usr/bin/env bash
set -euo pipefail

echo "==> Stopping WiFi Chill Shield.app..."
pkill -x WiFiChillShield 2>/dev/null || true
pkill -x DNSChanger 2>/dev/null || true

echo "==> Unloading built-in and any legacy background helper daemons (requires sudo)..."
sudo launchctl bootout system/com.wifichillshield.helper 2>/dev/null || true
sudo launchctl bootout system/com.wifichillshield.daemon 2>/dev/null || true
sudo launchctl bootout system/com.dnschanger.daemon 2>/dev/null || true
sudo rm -f \
    /Library/LaunchDaemons/com.wifichillshield.daemon.plist \
    /var/run/wifichillshieldd.sock \
    /Library/LaunchDaemons/com.dnschanger.daemon.plist \
    /var/run/dnschangerd.sock
sudo rm -rf "/Library/Application Support/WiFiChillShield" "/Library/Application Support/DNSChanger"

echo "==> Restoring DHCP local DNS on any service pointing to 127.0.0.1..."
/usr/sbin/networksetup -listallnetworkservices | /usr/bin/tail -n +2 | while IFS= read -r svc; do
    case "$svc" in
        \**) continue ;;
    esac
    current=$(/usr/sbin/networksetup -getdnsservers "$svc" 2>/dev/null || true)
    if [[ "$current" == "127.0.0.1" ]]; then
        echo "    Restoring DHCP DNS on: $svc"
        sudo /usr/sbin/networksetup -setdnsservers "$svc" Empty || true
    fi
done

sudo /usr/bin/dscacheutil -flushcache || true
sudo /usr/bin/killall -HUP mDNSResponder || true

echo "==> Removing /Applications/WiFi Chill Shield.app..."
rm -rf "/Applications/WiFi Chill Shield.app" "/Applications/DNSChanger.app"

echo "WiFi Chill Shield has been completely uninstalled and local DHCP DNS restored."
