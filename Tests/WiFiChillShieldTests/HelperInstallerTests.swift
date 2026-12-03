import XCTest
@testable import WiFiChillShieldApp
@testable import WiFiChillShieldCore

final class HelperInstallerTests: XCTestCase {
    func testLaunchDaemonPlistIsValidXMLWithExpectedKeys() throws {
        let xml = HelperInstaller.launchDaemonPlistXML()
        let data = Data(xml.utf8)
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        )

        XCTAssertEqual(plist["Label"] as? String, WiFiChillShieldConstants.daemonLabel)
        XCTAssertEqual(plist["ProgramArguments"] as? [String], [WiFiChillShieldConstants.daemonInstallPath])
        XCTAssertEqual(plist["RunAtLoad"] as? Bool, true)
        XCTAssertEqual(plist["KeepAlive"] as? Bool, true)
        XCTAssertEqual(plist["StandardOutPath"] as? String, WiFiChillShieldConstants.logPath)
        XCTAssertEqual(plist["StandardErrorPath"] as? String, WiFiChillShieldConstants.logPath)
    }

    func testInstallAndUninstallScriptsPassBashSyntaxCheck() throws {
        let installScript = HelperInstaller.installShellScript(
            sourceBinaryPath: "/Applications/My DNS's App/WiFi Chill Shield.app/Contents/Library/HelperTools/wifichillshieldd",
            sourcePlistPath: "/tmp/test daemon's.plist"
        )
        try assertValidBashSyntax(installScript, label: "installShellScript")

        let uninstallScript = HelperInstaller.uninstallShellScript()
        try assertValidBashSyntax(uninstallScript, label: "uninstallShellScript")
    }

    private func assertValidBashSyntax(_ script: String, label: String) throws {
        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wifichillshield-syntax-\(UUID().uuidString).sh")
        try script.write(to: tmpURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = ["-n", tmpURL.path]
        let stderrPipe = Pipe()
        proc.standardError = stderrPipe
        try proc.run()
        proc.waitUntilExit()

        let errOutput = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertEqual(proc.terminationStatus, 0, "\(label) failed bash -n syntax check: \(errOutput)")
    }
}
