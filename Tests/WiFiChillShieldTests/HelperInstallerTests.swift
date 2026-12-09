import XCTest
@testable import WiFiChillShieldApp
@testable import WiFiChillShieldCore

final class HelperInstallerTests: XCTestCase {
    func testLaunchDaemonPlistUsesBundleProgramAndAssociatedBundleIdentifiers() throws {
        let xml = HelperInstaller.launchDaemonPlistXML()
        let data = Data(xml.utf8)
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        )

        XCTAssertEqual(plist["Label"] as? String, WiFiChillShieldConstants.daemonLabel)
        XCTAssertNotEqual(
            WiFiChillShieldConstants.daemonLabel,
            WiFiChillShieldConstants.legacyDaemonLabel,
            "Built-in SMAppService daemon label must differ from legacy /Library/LaunchDaemons label to avoid BTM collision"
        )
        XCTAssertEqual(plist["BundleProgram"] as? String, WiFiChillShieldConstants.daemonBundleProgram)
        XCTAssertEqual(plist["AssociatedBundleIdentifiers"] as? [String], [WiFiChillShieldConstants.appBundleID])
        XCTAssertEqual(plist["RunAtLoad"] as? Bool, true)
        XCTAssertEqual(plist["KeepAlive"] as? Bool, true)
        XCTAssertEqual(plist["StandardOutPath"] as? String, WiFiChillShieldConstants.logPath)
        XCTAssertEqual(plist["StandardErrorPath"] as? String, WiFiChillShieldConstants.logPath)
    }

    func testRemoveLegacyExternalHelperScriptPassesBashSyntaxCheck() throws {
        let script = HelperInstaller.removeLegacyExternalHelperScript()
        try assertValidBashSyntax(script, label: "removeLegacyExternalHelperScript")
    }

    func testTransientRegistrationErrorDetection() {
        let posixEperm = NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
        XCTAssertTrue(HelperInstaller.isTransientRegistrationError(posixEperm))

        let wrapped = HelperInstallerError.registrationFailed(
            "The operation couldn't be completed. Operation not permitted"
        )
        XCTAssertTrue(HelperInstaller.isTransientRegistrationError(wrapped))

        let nonTransient = HelperInstallerError.registrationFailed("Invalid plist format")
        XCTAssertFalse(HelperInstaller.isTransientRegistrationError(nonTransient))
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
