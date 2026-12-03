import Foundation
import AppKit
import WiFiChillShieldCore

enum HelperInstallerError: Error, LocalizedError {
    case daemonBinaryNotFound
    case authorizationCancelled
    case scriptFailed(String)

    var errorDescription: String? {
        switch self {
        case .daemonBinaryNotFound:
            return "Could not locate bundled wifichillshieldd binary inside WiFi Chill Shield.app."
        case .authorizationCancelled:
            return "Administrator authorization was cancelled."
        case .scriptFailed(let detail):
            return detail
        }
    }
}

/// Installs and uninstalls the privileged LaunchDaemon (`wifichillshieldd`) via a one-time
/// native macOS administrator authorization dialog.
enum HelperInstaller {
    static func isHelperInstalled() -> Bool {
        FileManager.default.fileExists(atPath: WiFiChillShieldConstants.launchDaemonPlistPath) &&
        FileManager.default.fileExists(atPath: WiFiChillShieldConstants.daemonInstallPath)
    }

    static func locateBundledDaemonBinary() -> URL? {
        let fm = FileManager.default
        // 1. Standard .app bundle location: Contents/Library/HelperTools/wifichillshieldd
        let helperURL = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Library/HelperTools/wifichillshieldd")
        if fm.isExecutableFile(atPath: helperURL.path) {
            return helperURL
        }
        // 2. Sibling binary fallback (for `swift run` during local development)
        if let execURL = Bundle.main.executableURL {
            let sibling = execURL.deletingLastPathComponent().appendingPathComponent("wifichillshieldd")
            if fm.isExecutableFile(atPath: sibling.path) {
                return sibling
            }
        }
        return nil
    }

    static func installShellScript(sourceBinaryPath: String, sourcePlistPath: String) -> String {
        let srcBin = shellQuoted(sourceBinaryPath)
        let dstDir = shellQuoted(WiFiChillShieldConstants.supportDirectory)
        let dstBin = shellQuoted(WiFiChillShieldConstants.daemonInstallPath)
        let srcPlist = shellQuoted(sourcePlistPath)
        let dstPlist = shellQuoted(WiFiChillShieldConstants.launchDaemonPlistPath)
        let label = shellQuoted(WiFiChillShieldConstants.daemonLabel)

        return """
        #!/bin/bash
        set -euo pipefail
        /bin/mkdir -p \(dstDir)
        /bin/launchctl bootout system/com.dnschanger.daemon 2>/dev/null || true
        /bin/rm -f /Library/LaunchDaemons/com.dnschanger.daemon.plist /var/run/dnschangerd.sock
        /bin/rm -rf '/Library/Application Support/DNSChanger'
        /bin/launchctl bootout system/\(label) 2>/dev/null || true
        /bin/cp -f \(srcBin) \(dstBin)
        /usr/sbin/chown root:wheel \(dstBin)
        /bin/chmod 755 \(dstBin)
        /bin/cp -f \(srcPlist) \(dstPlist)
        /usr/sbin/chown root:wheel \(dstPlist)
        /bin/chmod 644 \(dstPlist)
        /bin/launchctl bootstrap system \(dstPlist)
        /bin/launchctl kickstart -k system/\(label)
        """
    }

    static func uninstallShellScript() -> String {
        let dstDir = shellQuoted(WiFiChillShieldConstants.supportDirectory)
        let dstPlist = shellQuoted(WiFiChillShieldConstants.launchDaemonPlistPath)
        let label = shellQuoted(WiFiChillShieldConstants.daemonLabel)
        let sock = shellQuoted(WiFiChillShieldConstants.socketPath)

        return """
        #!/bin/bash
        set -euo pipefail
        /bin/launchctl bootout system/\(label) 2>/dev/null || true
        /bin/sleep 0.4
        /bin/rm -f \(dstPlist) \(sock)
        /bin/rm -rf \(dstDir)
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

    static func installHelper() throws {
        guard let sourceBinary = locateBundledDaemonBinary() else {
            throw HelperInstallerError.daemonBinaryNotFound
        }

        let plistContent = launchDaemonPlistXML()
        let tempPlist = FileManager.default.temporaryDirectory
            .appendingPathComponent("com.wifichillshield.daemon.\(UUID().uuidString).plist")
        try plistContent.write(to: tempPlist, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tempPlist) }

        let shellScript = installShellScript(sourceBinaryPath: sourceBinary.path, sourcePlistPath: tempPlist.path)
        try runWithAdminPrivileges(shellScript)
    }

    static func uninstallHelper() throws {
        // Bootout daemon (triggers SIGTERM -> DNS + IPv6 restore), and defensively restore any 127.0.0.1 DNS.
        let shellScript = uninstallShellScript()
        try runWithAdminPrivileges(shellScript)
    }

    private static func runWithAdminPrivileges(_ shellScript: String) throws {
        // Write script to a temporary file and invoke /bin/bash directly to avoid
        // AppleScript newline/semicolon escaping issues with multi-line shell syntax.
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

    static func launchDaemonPlistXML() -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(WiFiChillShieldConstants.daemonLabel)</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(WiFiChillShieldConstants.daemonInstallPath)</string>
            </array>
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
        </dict>
        </plist>
        """
    }
}
