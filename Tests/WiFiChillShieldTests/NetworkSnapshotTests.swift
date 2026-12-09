import XCTest
@testable import WiFiChillShieldCore

final class NetworkSnapshotTests: XCTestCase {
    func testFingerprintIgnoresCurrentDNSAndIPv6ToggleToAvoidLoops() {
        let baseService = NetworkServiceInfo(
            serviceID: "SVC-WIFI",
            userDefinedName: "Wi-Fi",
            bsdInterface: "en0",
            isWiFi: true,
            ipv4Addresses: ["192.168.1.10"],
            router: "192.168.1.1",
            currentDNSServers: [],
            dhcpDNSServers: ["192.168.1.1"],
            isIPv6Disabled: false
        )
        let securedService = NetworkServiceInfo(
            serviceID: "SVC-WIFI",
            userDefinedName: "Wi-Fi",
            bsdInterface: "en0",
            isWiFi: true,
            ipv4Addresses: ["192.168.1.10"],
            router: "192.168.1.1",
            currentDNSServers: ["127.0.0.1"],
            dhcpDNSServers: ["192.168.1.1"],
            isIPv6Disabled: true
        )

        let snap1 = NetworkSnapshot(
            primaryServiceID: "SVC-WIFI",
            primaryInterface: "en0",
            primaryRouter: "192.168.1.1",
            activeServices: [baseService],
            wifiProfileID: "profile-A",
            wifiAutoJoinTimestamp: "12/09/2026 15:00:00"
        )
        let snap2 = NetworkSnapshot(
            primaryServiceID: "SVC-WIFI",
            primaryInterface: "en0",
            primaryRouter: "192.168.1.1",
            activeServices: [securedService],
            wifiProfileID: "profile-A",
            wifiAutoJoinTimestamp: "12/09/2026 15:08:00"
        )

        XCTAssertEqual(snap1.networkFingerprint, snap2.networkFingerprint)
    }

    func testFingerprintChangesOnWiFiProfileRouterOrInterfaceChange() {
        let wifi = NetworkServiceInfo(
            serviceID: "SVC-WIFI",
            userDefinedName: "Wi-Fi",
            bsdInterface: "en0",
            isWiFi: true,
            ipv4Addresses: ["192.168.1.10"],
            router: "192.168.1.1"
        )
        let usb = NetworkServiceInfo(
            serviceID: "SVC-LAN",
            userDefinedName: "USB LAN",
            bsdInterface: "en8",
            isWiFi: false,
            ipv4Addresses: ["10.0.0.5"],
            router: "10.0.0.1"
        )

        let base = NetworkSnapshot(
            primaryServiceID: "SVC-WIFI",
            primaryInterface: "en0",
            primaryRouter: "192.168.1.1",
            activeServices: [wifi],
            wifiProfileID: "profile-A"
        )
        let differentWiFi = NetworkSnapshot(
            primaryServiceID: "SVC-WIFI",
            primaryInterface: "en0",
            primaryRouter: "192.168.1.1",
            activeServices: [wifi],
            wifiProfileID: "profile-B"
        )
        let addedInterface = NetworkSnapshot(
            primaryServiceID: "SVC-WIFI",
            primaryInterface: "en0",
            primaryRouter: "192.168.1.1",
            activeServices: [wifi, usb],
            wifiProfileID: "profile-A"
        )

        XCTAssertNotEqual(base.networkFingerprint, differentWiFi.networkFingerprint)
        XCTAssertNotEqual(base.networkFingerprint, addedInterface.networkFingerprint)
    }

    func testCaptiveNetworkStateDetection() {
        XCTAssertTrue(CaptiveNetworkState(stage: "Unknown", waitingOnUI: true).indicatesCaptivePortal)
        XCTAssertTrue(CaptiveNetworkState(stage: "Captive", waitingOnUI: false).indicatesCaptivePortal)
        XCTAssertTrue(CaptiveNetworkState(stage: "CaptivePortal", waitingOnUI: false).indicatesCaptivePortal)
        XCTAssertFalse(CaptiveNetworkState(stage: "Online", waitingOnUI: false).indicatesCaptivePortal)
        XCTAssertFalse(CaptiveNetworkState(stage: "Unknown", waitingOnUI: false).indicatesCaptivePortal)
        XCTAssertFalse(CaptiveNetworkState(stage: nil, waitingOnUI: false).indicatesCaptivePortal)
    }
}
