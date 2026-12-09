import XCTest
@testable import WiFiChillShieldCore

final class IPCProtocolTests: XCTestCase {
    func testCommandAndStatusRoundTrip() throws {
        let commands: [DaemonCommand] = [
            .getStatus,
            .setEnabled(true),
            .setEnabled(false),
            .setDisableIPv6(true),
            .setDisableIPv6(false),
            .forceReprobe,
            .restoreAndPauseForQuit,
            .resumeFromAppLaunch,
            .reloadDaemon
        ]
        for command in commands {
            let line = try IPCFraming.encodeLine(command)
            XCTAssertEqual(line.last, 0x0A)
            let decoded = try IPCFraming.decodeLine(DaemonCommand.self, from: line.dropLast())
            XCTAssertEqual(decoded, command)
        }

        let status = DaemonStatus(
            state: .secureDNSActive,
            isEnabled: true,
            disableIPv6: true,
            primaryInterface: "en0",
            activeServices: [
                NetworkServiceInfo(
                    serviceID: "SVC-1",
                    userDefinedName: "Wi-Fi",
                    bsdInterface: "en0",
                    isWiFi: true,
                    ipv4Addresses: ["192.168.1.5"],
                    router: "192.168.1.1",
                    currentDNSServers: ["127.0.0.1"],
                    dhcpDNSServers: ["192.168.1.1"],
                    isIPv6Disabled: true
                )
            ],
            dohEndpoint: WiFiChillShieldConstants.primaryDoHEndpoint,
            queriesForwarded: 42,
            lastLatencyMs: 11.5,
            captivePortalURL: nil,
            lastError: nil,
            updatedAt: Date(timeIntervalSince1970: 1_764_730_000),
            daemonVersion: WiFiChillShieldConstants.daemonVersion
        )

        let msgLine = try IPCFraming.encodeLine(DaemonMessage.status(status))
        let decodedMsg = try IPCFraming.decodeLine(DaemonMessage.self, from: msgLine.dropLast())
        XCTAssertEqual(decodedMsg, .status(status))
    }

    func testBackwardsCompatibleDecodeOfV1StatusWithoutIPv6Fields() throws {
        // Build a real encoded status message, then strip `disableIPv6` and `isIPv6Disabled`
        // to simulate a v1.0.0 daemon talking to a v1.1.0 menu bar app.
        let status = DaemonStatus(
            state: .secureDNSActive,
            isEnabled: true,
            disableIPv6: false,
            primaryInterface: "en0",
            activeServices: [
                NetworkServiceInfo(
                    serviceID: "SVC-1",
                    userDefinedName: "Wi-Fi",
                    bsdInterface: "en0",
                    isWiFi: true,
                    ipv4Addresses: ["192.168.1.5"],
                    router: "192.168.1.1",
                    currentDNSServers: ["127.0.0.1"],
                    dhcpDNSServers: ["192.168.1.1"],
                    isIPv6Disabled: false
                )
            ],
            daemonVersion: "1.0.0"
        )
        let encoded = try IPCFraming.encodeLine(DaemonMessage.status(status)).dropLast()
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var statusWrapper = try XCTUnwrap(root["status"] as? [String: Any])
        var payload = try XCTUnwrap(statusWrapper["_0"] as? [String: Any])
        payload.removeValue(forKey: "disableIPv6")
        if var services = payload["activeServices"] as? [[String: Any]], !services.isEmpty {
            services[0].removeValue(forKey: "isIPv6Disabled")
            payload["activeServices"] = services
        }
        statusWrapper["_0"] = payload
        root["status"] = statusWrapper
        let legacyData = try JSONSerialization.data(withJSONObject: root)

        let decoded = try IPCFraming.decodeLine(DaemonMessage.self, from: legacyData)
        guard case .status(let decodedStatus) = decoded else {
            XCTFail("Expected .status")
            return
        }
        XCTAssertEqual(decodedStatus.state, .secureDNSActive)
        XCTAssertTrue(decodedStatus.isEnabled)
        XCTAssertFalse(decodedStatus.disableIPv6)
        XCTAssertEqual(decodedStatus.daemonVersion, "1.0.0")
        XCTAssertEqual(decodedStatus.activeServices.first?.isIPv6Disabled, false)
    }
}
