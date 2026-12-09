import XCTest
@testable import WiFiChillShieldCore

final class ProtectionStateMachineTests: XCTestCase {
    private func makeWiFiSnapshot(
        profileID: String = "wifi-profile-A",
        router: String = "192.168.1.1",
        ip: String = "192.168.1.10",
        currentDNS: [String] = [],
        captive: CaptiveNetworkState = CaptiveNetworkState()
    ) -> NetworkSnapshot {
        NetworkSnapshot(
            primaryServiceID: "SVC-WIFI",
            primaryInterface: "en0",
            primaryRouter: router,
            activeServices: [
                NetworkServiceInfo(
                    serviceID: "SVC-WIFI",
                    userDefinedName: "Wi-Fi",
                    bsdInterface: "en0",
                    isWiFi: true,
                    ipv4Addresses: [ip],
                    router: router,
                    currentDNSServers: currentDNS,
                    dhcpDNSServers: [router]
                )
            ],
            wifiProfileID: profileID,
            wifiAutoJoinTimestamp: "2026-12-03T10:00:00Z",
            captiveState: captive
        )
    }

    func testCleanConnectTransitionsToSecureDNS() {
        var sm = ProtectionStateMachine()

        // 1. Network comes online
        let a1 = sm.handle(.networkSnapshotUpdated(makeWiFiSnapshot()))
        XCTAssertEqual(sm.state, .probingLocalDNS)
        XCTAssertEqual(a1, [.cancelTimers, .revertToLocalDNS, .restoreIPv6, .flushSystemDNSCache, .resetDoHConnections, .runCaptiveProbe])

        // 2. Captive probe clear -> verify DoH
        let a2 = sm.handle(.captiveProbeCompleted(.clear))
        XCTAssertEqual(sm.state, .verifyingDoH)
        XCTAssertEqual(a2, [.cancelTimers, .runDoHVerification])

        // 3. DoH verify succeeds -> apply 127.0.0.1 DNS
        let a3 = sm.handle(.dohVerifyCompleted(success: true, errorMessage: nil))
        XCTAssertEqual(sm.state, .secureDNSActive)
        XCTAssertEqual(a3, [.cancelTimers, .applySecureDNS, .flushSystemDNSCache, .scheduleHealthCheck(seconds: 60.0)])
    }

    func testCaptivePortalFlowStaysOnLocalDNSThenActivatesAfterLogin() {
        var sm = ProtectionStateMachine()

        _ = sm.handle(.networkSnapshotUpdated(makeWiFiSnapshot()))
        XCTAssertEqual(sm.state, .probingLocalDNS)

        // Captive portal redirect detected -> stay on local DHCP DNS & schedule re-probe
        let a1 = sm.handle(.captiveProbeCompleted(.captiveDetected(redirectURL: "http://hotel.local/login")))
        XCTAssertEqual(sm.state, .captivePortalWaiting)
        XCTAssertEqual(sm.captivePortalURL, "http://hotel.local/login")
        XCTAssertEqual(a1, [.cancelTimers, .scheduleCaptiveReprobe(seconds: 2.0)])
        XCTAssertFalse(a1.contains(.applySecureDNS))

        // User completes login; next probe is clear -> verify DoH (portal URL preserved until DoH succeeds)
        let a2 = sm.handle(.captiveProbeCompleted(.clear))
        XCTAssertEqual(sm.state, .verifyingDoH)
        XCTAssertEqual(sm.captivePortalURL, "http://hotel.local/login")
        XCTAssertEqual(a2, [.cancelTimers, .runDoHVerification])

        // DoH verified -> secure DNS active & portal URL cleared
        let a3 = sm.handle(.dohVerifyCompleted(success: true, errorMessage: nil))
        XCTAssertEqual(sm.state, .secureDNSActive)
        XCTAssertNil(sm.captivePortalURL)
        XCTAssertTrue(a3.contains(.applySecureDNS))
    }

    func testSwitchingWiFiAutoRevertsToLocalDNSForNewCaptiveCheck() {
        var sm = ProtectionStateMachine()
        _ = sm.handle(.networkSnapshotUpdated(makeWiFiSnapshot(profileID: "home-wifi")))
        _ = sm.handle(.captiveProbeCompleted(.clear))
        _ = sm.handle(.dohVerifyCompleted(success: true, errorMessage: nil))
        XCTAssertEqual(sm.state, .secureDNSActive)

        // Updating currentDNSServers to 127.0.0.1 on the SAME network must NOT re-trigger probing
        let sameNetwork = sm.handle(.networkSnapshotUpdated(makeWiFiSnapshot(profileID: "home-wifi", currentDNS: ["127.0.0.1"])))
        XCTAssertEqual(sm.state, .secureDNSActive)
        XCTAssertEqual(sameNetwork, [])

        // Switching to a cafe Wi-Fi (different ProfileID) MUST immediately revert to local DHCP DNS
        let cafeSwitch = sm.handle(.networkSnapshotUpdated(makeWiFiSnapshot(profileID: "cafe-wifi", router: "10.0.0.1", ip: "10.0.0.42")))
        XCTAssertEqual(sm.state, .probingLocalDNS)
        XCTAssertEqual(cafeSwitch, [.cancelTimers, .revertToLocalDNS, .restoreIPv6, .flushSystemDNSCache, .resetDoHConnections, .runCaptiveProbe])
    }

    func testMidSessionCaptiveExpiryRevertsToLocalDNS() {
        var sm = ProtectionStateMachine()
        _ = sm.handle(.networkSnapshotUpdated(makeWiFiSnapshot()))
        _ = sm.handle(.captiveProbeCompleted(.clear))
        _ = sm.handle(.dohVerifyCompleted(success: true, errorMessage: nil))
        XCTAssertEqual(sm.state, .secureDNSActive)

        // Health check fails (e.g. hotel Wi-Fi session expired)
        let actions = sm.handle(.healthCheckFailed)
        XCTAssertEqual(sm.state, .probingLocalDNS)
        XCTAssertTrue(actions.contains(.revertToLocalDNS))
        XCTAssertTrue(actions.contains(.runCaptiveProbe))
    }

    func testDoHBlockedDoesNotApplyLocalProxyDNS() {
        var sm = ProtectionStateMachine()
        _ = sm.handle(.networkSnapshotUpdated(makeWiFiSnapshot()))
        _ = sm.handle(.captiveProbeCompleted(.clear))

        let actions = sm.handle(.dohVerifyCompleted(success: false, errorMessage: "TLS timeout"))
        XCTAssertEqual(sm.state, .captivePortalWaiting)
        XCTAssertEqual(sm.lastError, "TLS timeout")
        XCTAssertFalse(actions.contains(.applySecureDNS))
        XCTAssertTrue(actions.contains(.revertToLocalDNS))
    }

    func testPauseQuitAndResumeOnNextLaunch() {
        var sm = ProtectionStateMachine()
        _ = sm.handle(.networkSnapshotUpdated(makeWiFiSnapshot()))
        _ = sm.handle(.captiveProbeCompleted(.clear))
        _ = sm.handle(.dohVerifyCompleted(success: true, errorMessage: nil))
        XCTAssertEqual(sm.state, .secureDNSActive)

        // App quits -> restores local DNS without marking userExplicitlyPaused
        let quitActions = sm.handle(.restoreAndPauseForQuit)
        XCTAssertEqual(sm.state, .pausedLocalDNS)
        XCTAssertFalse(sm.userExplicitlyPaused)
        XCTAssertTrue(quitActions.contains(.revertToLocalDNS))

        // App launches again -> automatically resumes protection
        let resumeActions = sm.handle(.resumeFromAppLaunch)
        XCTAssertTrue(sm.isEnabled)
        XCTAssertEqual(sm.state, .probingLocalDNS)
        XCTAssertTrue(resumeActions.contains(.runCaptiveProbe))

        // User explicitly pauses -> relaunch stays paused
        _ = sm.handle(.setEnabled(false))
        XCTAssertTrue(sm.userExplicitlyPaused)
        let stayPaused = sm.handle(.resumeFromAppLaunch)
        XCTAssertFalse(sm.isEnabled)
        XCTAssertEqual(stayPaused, [])
    }

    func testCaptiveWaitingOnUIClearingTriggersImmediateProbe() {
        var sm = ProtectionStateMachine()
        let captiveOn = makeWiFiSnapshot(captive: CaptiveNetworkState(stage: "Captive", waitingOnUI: true))
        _ = sm.handle(.networkSnapshotUpdated(captiveOn))
        _ = sm.handle(.captiveProbeCompleted(.captiveDetected(redirectURL: nil)))
        XCTAssertEqual(sm.state, .captivePortalWaiting)

        let captiveCleared = makeWiFiSnapshot(captive: CaptiveNetworkState(stage: "Online", waitingOnUI: false))
        let actions = sm.handle(.networkSnapshotUpdated(captiveCleared))
        XCTAssertEqual(sm.state, .probingLocalDNS)
        XCTAssertEqual(actions, [.cancelTimers, .runCaptiveProbe])
    }

    func testOfflineAndProxyBindError() {
        var sm = ProtectionStateMachine()
        _ = sm.handle(.networkSnapshotUpdated(makeWiFiSnapshot()))
        _ = sm.handle(.networkSnapshotUpdated(NetworkSnapshot()))
        XCTAssertEqual(sm.state, .offline)

        let errActions = sm.handle(.proxyBindFailed("Port 53 in use"))
        XCTAssertEqual(sm.state, .error("Port 53 in use"))
        XCTAssertTrue(errActions.contains(.revertToLocalDNS))
        XCTAssertTrue(errActions.contains(.restoreIPv6))
    }

    func testDisableIPv6AppliesWhenSecureAndRestoresOnCaptiveSwitchOrToggleOff() {
        var sm = ProtectionStateMachine(disableIPv6: true)

        // 1. Probing restores IPv6 so captive portals load normally
        let probeActions = sm.handle(.networkSnapshotUpdated(makeWiFiSnapshot()))
        XCTAssertTrue(probeActions.contains(.restoreIPv6))
        XCTAssertFalse(probeActions.contains(.applyIPv6Disabled))

        // 2. Captive clear + DoH verified -> applies both secure DNS and IPv6 disabled
        _ = sm.handle(.captiveProbeCompleted(.clear))
        let activeActions = sm.handle(.dohVerifyCompleted(success: true, errorMessage: nil))
        XCTAssertEqual(sm.state, .secureDNSActive)
        XCTAssertEqual(
            activeActions,
            [.cancelTimers, .applySecureDNS, .applyIPv6Disabled, .flushSystemDNSCache, .scheduleHealthCheck(seconds: 60.0)]
        )

        // 3. Toggling disableIPv6 off while active immediately restores IPv6
        let toggleOffActions = sm.handle(.setDisableIPv6(false))
        XCTAssertFalse(sm.disableIPv6)
        XCTAssertEqual(toggleOffActions, [.restoreIPv6, .flushSystemDNSCache])

        // 4. Toggling disableIPv6 back on while active immediately disables IPv6
        let toggleOnActions = sm.handle(.setDisableIPv6(true))
        XCTAssertTrue(sm.disableIPv6)
        XCTAssertEqual(toggleOnActions, [.applyIPv6Disabled, .flushSystemDNSCache])

        // 5. Switching to a new Wi-Fi restores IPv6 while probing the new network
        let switchActions = sm.handle(.networkSnapshotUpdated(makeWiFiSnapshot(profileID: "airport-wifi")))
        XCTAssertTrue(switchActions.contains(.restoreIPv6))
        XCTAssertTrue(switchActions.contains(.revertToLocalDNS))

        // 6. Pausing restores IPv6
        _ = sm.handle(.captiveProbeCompleted(.clear))
        _ = sm.handle(.dohVerifyCompleted(success: true, errorMessage: nil))
        let pauseActions = sm.handle(.setEnabled(false))
        XCTAssertTrue(pauseActions.contains(.restoreIPv6))
    }

    func testCaptiveReprobeBacksOffAndResetsOnForceReprobe() {
        var sm = ProtectionStateMachine()
        _ = sm.handle(.networkSnapshotUpdated(makeWiFiSnapshot()))

        let a1 = sm.handle(.captiveProbeCompleted(.captiveDetected(redirectURL: nil)))
        let a2 = sm.handle(.captiveProbeCompleted(.captiveDetected(redirectURL: nil)))
        let a3 = sm.handle(.captiveProbeCompleted(.captiveDetected(redirectURL: nil)))
        XCTAssertEqual(a1, [.cancelTimers, .scheduleCaptiveReprobe(seconds: 2.0)])
        XCTAssertEqual(a2, [.cancelTimers, .scheduleCaptiveReprobe(seconds: 3.0)])
        XCTAssertEqual(a3, [.cancelTimers, .scheduleCaptiveReprobe(seconds: 5.0)])

        // Force reprobe resets backoff back to initial interval
        _ = sm.handle(.forceReprobe)
        let afterReset = sm.handle(.captiveProbeCompleted(.captiveDetected(redirectURL: nil)))
        XCTAssertEqual(afterReset, [.cancelTimers, .scheduleCaptiveReprobe(seconds: 2.0)])
    }
}
