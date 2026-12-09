# WiFi Chill Shield

A lightweight native macOS menu bar application that automatically switches active network interfaces to **encrypted Cloudflare `1.1.1.1` DNS-over-HTTPS (DoH)** once captive portal login is complete — keeping local DHCP DNS active only while the captive popup needs it.

<p align="center">
  <img src="docs/images/hero-preview.png" alt="WiFi Chill Shield macOS Menu Bar App — Secure 1.1.1.1 DoH and Captive Portal Waiting states" width="760">
</p>

## Why WiFi Chill Shield?

Public Wi-Fi networks (hotels, cafes, airports) require local DHCP DNS during the captive login popup, but keeping the router's DNS afterward lets the local network inspect or hijack every domain you visit. **WiFi Chill Shield** automates the entire handoff silently:

- **Automatic Captive Portal Handoff** — On every Wi-Fi switch, new active interface, wake from sleep, or mid-session captive expiry, WiFi Chill Shield reverts active interfaces to local DHCP DNS so the captive login page loads cleanly.
- **Auto Sign-In for AIS WiFi & True WiFi** — Click the top-right gear (`⚙`) icon to save your `.@ AIS SUPER WiFi` / `AISwifi` and `.@ TRUEWIFI` credentials in **macOS Keychain**. When a matching captive portal appears, WiFi Chill Shield routes a silent background WebKit session through an interface-scoped local proxy (`en0`, bypassing macOS Captive Isolation), handles AIS's 2-step `/confirmlogin` confirmation automatically, notifies macOS via `CNMarkPortalOnline`, and switches straight to encrypted `1.1.1.1` DoH.
- **True Encrypted DNS (`1.1.1.1` DoH)** — Once `captive.apple.com` confirms internet access and `https://1.1.1.1/dns-query` responds over TLS (IP-SAN, zero bootstrap DNS loop; automatic failover to `1.0.0.1`), WiFi Chill Shield routes DNS through a built-in native Swift UDP+TCP DoH proxy on `127.0.0.1:53`.
- **Optional Disable IPv6** — One-click toggle to disable IPv6 on active interfaces while protected (preventing IPv6 DNS leaks), while preserving and restoring your original `Automatic` / `LinkLocal` IPv6 config during captive portals, pause, quit, or uninstall.
- **Tiny Top-Right Menu Bar Icon** — Runs silently as an `LSUIElement` agent (no Dock icon), turning into a **green outline** as soon as encrypted `1.1.1.1` DNS is active.
- **Built-In Helper & Launch at Login** — Uses Apple's native `SMAppService.daemon` (`BundleProgram` bundled directly inside `WiFi Chill Shield.app`) + `SMAppService.mainApp` for login startup. Approve once in **System Settings → Login Items & Extensions** with zero `/Library` installs, zero repeated password prompts, and automatic helper updates whenever the app is updated.
- **Zero Location Services Permission** — Detects Wi-Fi changes via macOS `SCDynamicStore` (`ProfileID`, router, DHCP, and `CaptiveNetwork` state) without requesting Location access.

---

## Auto Sign-In for AIS WiFi & True WiFi

<p align="center">
  <img src="docs/images/settings-autologin.png" alt="WiFi Chill Shield Auto Sign-In Settings for AIS WiFi and True WiFi" width="760">
</p>

Click the **gear (`⚙`)** icon at the top-right of the menu bar popover to configure automatic sign-in:

- **AIS WiFi** (`.@ AIS SUPER WiFi` / `AISwifi`) — Mobile number & WiFi password (`*388*1#`), including automatic confirmation on AIS's 2-step `/confirmlogin` session-replacement screen.
- **True WiFi** (`.@ TRUEWIFI` / `TrueMove H`) — TrueID / mobile & WiFi password (`*871*4#`).
- **Works During macOS Captive Isolation** — Uses an ephemeral `127.0.0.1` HTTP/CONNECT proxy (`ScopedHTTPProxy`) backed by `NWConnection` scoped directly to your Wi-Fi interface (`en0`), then calls Apple's official `CNMarkPortalOnline` once `http://captive.apple.com/hotspot-detect.html` returns `Success`.
- **Keychain-only storage** — Passwords are stored encrypted in your macOS Login Keychain (`com.wifichillshield.app.captive-login`) and never written to plaintext files.
- **Safety guards** — Submits at most once per captive portal session (preventing account lockout) and immediately stops with a fallback button if a CAPTCHA challenge is present.

---

## Menu Bar Icon States

<p align="center">
  <img src="docs/images/menubar-icons.png" alt="WiFi Chill Shield Menu Bar Icon States" width="760">
</p>

| Icon Appearance | State | Behavior |
| --- | --- | --- |
| **Green outline shield** | Secure DNS Active | System DNS routed via local `127.0.0.1:53` encrypted DoH proxy to `1.1.1.1` |
| **Amber outline shield** | Probing / Captive Waiting | Local DHCP DNS active so captive login popup loads; re-probes until ready |
| **Monochrome outline shield** | Paused / Setup Needed | Using local DHCP DNS |
| **Slashed outline shield** | Offline / Error | No active network interface or port 53 conflict (local DHCP preserved) |

---

## Architecture

```mermaid
flowchart LR
    UI["WiFi Chill Shield.app\n(Menu Bar UI + Hidden WKWebView)"] <-->|"Unix Socket IPC\n/var/run/wifichillshieldd.sock"| SM["wifichillshieldd\n(StateMachine + Scoped Captive Prober)"]
    UI -->|"Ephemeral ScopedHTTPProxy\n(requiredInterface: en0)"| PORTAL["AIS / True Captive Portal"]
    SM -->|"127.0.0.1 / DHCP / IPv6 Off\n+ CNMarkPortalOnline"| SC["macOS SystemConfiguration"]
    MDNS["macOS mDNSResponder"] -->|"UDP / TCP :53"| PROXY["LocalDNSProxy\n(127.0.0.1:53)"]
    PROXY -->|"HTTPS POST\napplication/dns-message"| CF["Cloudflare DoH\nhttps://1.1.1.1/dns-query\n(failover: 1.0.0.1)"]
```

### Fail-Safe DHCP & IPv6 Recovery

WiFi Chill Shield never leaves your Mac stranded without DNS:
- Verifies `127.0.0.1:53` is bound **and** `https://1.1.1.1/dns-query` responds before changing system DNS.
- Tracks only services it modified (`managed-services.json` / `managed-ipv6.json`) and restores local DHCP DNS + original IPv6 settings on `SIGTERM`/`SIGINT`, explicit Quit, Pause, uninstall, or consecutive DoH health-check failures.

---

## Requirements

- macOS 13 (Ventura) or newer (macOS 14+ recommended for interface-scoped `WKWebView` captive auto-sign-in)
- Swift 6 / Xcode Command Line Tools (for building from source)

## Build & Install

```bash
git clone https://github.com/aorjoa/WiFi-Chill-Shield.git
cd WiFi-Chill-Shield

# Build and install "/Applications/WiFi Chill Shield.app", then launch it
./scripts/install.sh
```

On first launch, **WiFi Chill Shield** automatically registers its built-in helper daemon (`SMAppService.daemon`) — simply approve **WiFi Chill Shield** once in **System Settings → General → Login Items & Extensions** (click **Open Login Items Settings…** in the menu bar popover). No files are copied to `/Library/LaunchDaemons`, and future app updates reload the built-in helper automatically with zero password prompts.

*(Upgrading from an older version that installed `/Library/LaunchDaemons/com.wifichillshield.daemon.plist`? Click **Switch to Built-In Helper…** in the popover, or run `./scripts/install.sh --clean-legacy`.)*

## Verify Encrypted DNS

1. Confirm the top-right menu bar icon shows a **green outline**.
2. Inspect active resolvers:
   ```bash
   scutil --dns | head -n 20
   ```
3. Visit [https://1.1.1.1/help](https://1.1.1.1/help) and verify **Connected to 1.1.1.1 = Yes** and **Using DNS over HTTPS (DoH) = Yes**.

## Development & Tests

```bash
# Run all 49 unit & integration tests (DNS wire protocol, state machine, scoped captive prober, ScopedHTTPProxy, local UDP/TCP DoH proxy, IPC, WebKit mock portals, menu bar icons)
swift test

# Build signed release bundle into "./build/WiFi Chill Shield.app"
./scripts/build-app.sh
```

## Troubleshooting & Logs

- **Daemon state & DNS transitions**: `/var/log/wifichillshieldd.log`
- **Captive auto-sign-in diagnostics** (password-free — logs URLs, matched provider, and submission status): `~/Library/Logs/WiFiChillShield/autologin.log`

## Uninstall

Click **Disable Helper…** inside the menu bar popover and move `/Applications/WiFi Chill Shield.app` to the Trash (macOS automatically unregisters the built-in helper), or run:

```bash
./scripts/uninstall.sh
```

This cleanly unloads the `com.wifichillshield.helper` built-in daemon (and any legacy `com.wifichillshield.daemon`), restores local DHCP DNS and IPv6 settings, and removes `/Applications/WiFi Chill Shield.app` and any `/Library/Application Support/WiFiChillShield` config files.
