import Foundation
import AppKit
import ServiceManagement
import WiFiChillShieldCore

enum BuiltInHelperStatus: Equatable, Sendable {
    case enabled
    case requiresApproval
    case notRegistered
    case notFound
}

enum HelperInstallerError: Error, LocalizedError {
    case bundleNotInstalledInApp
    case authorizationCancelled
    case scriptFailed(String)
    case registrationFailed(String)

    var errorDescription: String? {
        switch self {
        case .bundleNotInstalledInApp:
            return "Run WiFi Chill Shield.app from /Applications to enable the built-in helper."
        case .authorizationCancelled:
            return "Administrator authorization was cancelled."
        case .scriptFailed(let detail):
            return detail
        case .registrationFailed(let detail):
            return detail
        }
    }
}

/// Manages the built-in LaunchDaemon (`SMAppService.daemon`) bundled directly inside
/// `WiFi Chill Shield.app/Contents/Library/LaunchDaemons/com.wifichillshield.helper.plist`,
/// plus one-time cleanup of any legacy external `/Library/LaunchDaemons` helper.
enum HelperInstaller {
    private static let legacyWiFiChillPlist = WiFiChillShieldConstants.launchDaemonPlistPath
    private static let legacyDNSChangerPlist = "/Library/LaunchDaemons/com.dnschanger.daemon.plist"
    private static let userDisabledDefaultsKey = "com.wifichillshield.app.userDisabledBuiltInHelper"

    static var isUserDisabledBuiltInHelper: Bool {
        get { UserDefaults.standard.bool(forKey: userDisabledDefaultsKey) }
        set { UserDefaults.standard.set(newValue, forKey: userDisabledDefaultsKey) }
    }

    private static var daemonService: SMAppService {
        SMAppService.daemon(plistName: WiFiChillShieldConstants.daemonPlistName)
    }

    static func builtInStatus() -> BuiltInHelperStatus {
        switch daemonService.status {
        case .enabled:
            return .enabled
        case .requiresApproval:
            return .requiresApproval
        case .notRegistered:
            return .notRegistered
        case .notFound:
            return .notFound
        @unknown default:
            return .notFound
        }
    }

    static func hasLegacyExternalHelper() -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: legacyWiFiChillPlist) || fm.fileExists(atPath: legacyDNSChangerPlist)
    }

    static func isHelperInstalled() -> Bool {
        let status = builtInStatus()
        return status == .enabled || status == .requiresApproval || hasLegacyExternalHelper()
    }

    /// Registers the built-in `SMAppService.daemon` bundled inside `WiFi Chill Shield.app`.
    /// Returns the resulting status (`.enabled` or `.requiresApproval`).
    @discardableResult
    static func registerBuiltInHelper() throws -> BuiltInHelperStatus {
        guard Bundle.main.bundleURL.pathExtension == "app" else {
            throw HelperInstallerError.bundleNotInstalledInApp
        }

        isUserDisabledBuiltInHelper = false
        let service = daemonService
        do {
            try service.register()
        } catch {
            // macOS often throws Operation Not Permitted while transitioning status to `.requiresApproval`
            let current = builtInStatus()
            if current == .enabled || current == .requiresApproval {
                return current
            }
            throw HelperInstallerError.registrationFailed(error.localizedDescription)
        }
        return builtInStatus()
    }

    /// Re-registers the built-in helper if it is already marked `.enabled` yet not running,
    /// or performs a normal first-time registration otherwise. Automatically retries transient
    /// `EPERM` ("Operation not permitted") errors while `backgroundtaskmanagementd` settles after unregister.
    @discardableResult
    static func ensureRegisteredBuiltInHelper() async throws -> BuiltInHelperStatus {
        guard Bundle.main.bundleURL.pathExtension == "app" else {
            throw HelperInstallerError.bundleNotInstalledInApp
        }

        isUserDisabledBuiltInHelper = false
        let didUnregisterFirst = (builtInStatus() == .enabled)
        if didUnregisterFirst {
            try? await unregisterBuiltInHelper(markUserDisabled: false)
            try? await Task.sleep(nanoseconds: 700_000_000)
        }

        let retryDelaysNs: [UInt64] = [800_000_000, 1_200_000_000, 1_800_000_000]
        var lastError: Error?

        for attempt in 0...retryDelaysNs.count {
            do {
                return try registerBuiltInHelper()
            } catch {
                lastError = error
                let current = builtInStatus()
                if current == .enabled || current == .requiresApproval {
                    return current
                }
                guard attempt < retryDelaysNs.count, isTransientRegistrationError(error) else {
                    throw error
                }
                try? await Task.sleep(nanoseconds: retryDelaysNs[attempt])
            }
        }

        throw lastError ?? HelperInstallerError.registrationFailed("Failed to register built-in helper.")
    }

    static func isTransientRegistrationError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(EPERM) {
            return true
        }
        let desc = error.localizedDescription.lowercased()
        return desc.contains("operation not permitted")
    }

    /// Unregisters the built-in `SMAppService.daemon` (no admin password AppleScript needed).
    static func unregisterBuiltInHelper(markUserDisabled: Bool = true) async throws {
        if markUserDisabled {
            isUserDisabledBuiltInHelper = true
        }
        try await daemonService.unregister()
    }

    /// Opens macOS System Settings directly to General → Login Items & Extensions.
    static func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    /// Removes any legacy `/Library/LaunchDaemons` plist from earlier versions so it does not
    /// collide with the built-in `SMAppService.daemon` on port 53, then registers the built-in helper.
    @discardableResult
    static func migrateFromLegacyHelper() throws -> BuiltInHelperStatus {
        if hasLegacyExternalHelper() {
            try runWithAdminPrivileges(removeLegacyExternalHelperScript())
        }
        return try registerBuiltInHelper()
    }

    /// Removes legacy external helper files and restores DHCP DNS if still pointing to 127.0.0.1.
    static func removeLegacyExternalHelper() throws {
        try runWithAdminPrivileges(removeLegacyExternalHelperScript())
    }

    static func removeLegacyExternalHelperScript() -> String {
        let dstPlist = shellQuoted(legacyWiFiChillPlist)
        let oldPlist = shellQuoted(legacyDNSChangerPlist)
        let legacyLabel = shellQuoted(WiFiChillShieldConstants.legacyDaemonLabel)
        let sock = shellQuoted(WiFiChillShieldConstants.socketPath)
        let oldBin = shellQuoted(WiFiChillShieldConstants.daemonInstallPath)

        return """
        #!/bin/bash
        set -euo pipefail
        /bin/launchctl bootout system/\(legacyLabel) 2>/dev/null || true
        /bin/launchctl bootout system/com.dnschanger.daemon 2>/dev/null || true
        /bin/sleep 0.4
        /bin/rm -f \(dstPlist) \(oldPlist) \(sock) /var/run/dnschangerd.sock \(oldBin)
        /bin/rm -rf '/Library/Application Support/DNSChanger'
        /usr/sbin/networksetup -listallnetworkservices | /usr/bin/tail -n +2 | while IFS= read -r svc; do
            case "$svc" in
                \\**) continue ;;
            esac
            current=$(/usr/sbin/networksetup -getdnsservers "$svc" 2>/dev/null || true)
            if [ "$current" = "127.0.0.1" ]; then
                /usr/sbin/networksetup -setdnsservers "$svc" Empty || true
            fi
        done
        /usr/bin/dscacheutil -flushcache || true
        /usr/bin/killall -HUP mDNSResponder || true
        """
    }

    static func launchDaemonPlistXML() -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(WiFiChillShieldConstants.daemonLabel)</string>
            <key>BundleProgram</key>
            <string>\(WiFiChillShieldConstants.daemonBundleProgram)</string>
            <key>RunAtLoad</key>
            <true/>
            <key>KeepAlive</key>
            <true/>
            <key>StandardOutPath</key>
            <string>\(WiFiChillShieldConstants.logPath)</string>
            <key>StandardErrorPath</key>
            <string>\(WiFiChillShieldConstants.logPath)</string>
            <key>ProcessType</key>
            <string>Interactive</string>
            <key>AssociatedBundleIdentifiers</key>
            <array>
                <string>\(WiFiChillShieldConstants.appBundleID)</string>
            </array>
        </dict>
        </plist>
        """
    }

    private static func runWithAdminPrivileges(_ shellScript: String) throws {
        let tempScript = FileManager.default.temporaryDirectory
            .appendingPathComponent("wifichillshield-helper-\(UUID().uuidString).sh")
        try shellScript.write(to: tempScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tempScript.path)
        defer { try? FileManager.default.removeItem(at: tempScript) }

        let quotedPath = shellQuoted(tempScript.path)
        let escapedForAppleScript = "/bin/bash \(quotedPath)"
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")

        let appleScriptSource = "do shell script \"\(escapedForAppleScript)\" with administrator privileges"
        guard let script = NSAppleScript(source: appleScriptSource) else {
            throw HelperInstallerError.scriptFailed("Failed to initialize authorization script.")
        }

        var errorDict: NSDictionary?
        _ = script.executeAndReturnError(&errorDict)
        if let errorDict {
            let errorNumber = (errorDict[NSAppleScript.errorNumber] as? Int) ?? 0
            if errorNumber == -128 {
                throw HelperInstallerError.authorizationCancelled
            }
            let message = (errorDict[NSAppleScript.errorMessage] as? String) ?? "Failed to execute privileged helper script."
            throw HelperInstallerError.scriptFailed(message)
        }
    }

    private static func shellQuoted(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
