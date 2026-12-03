import XCTest
@testable import WiFiChillShieldCore

final class CaptiveAutoLoginTests: XCTestCase {
    func testMatcherIdentifiesAISWiFiByHostAndContent() {
        XCTAssertEqual(
            CaptivePortalMatcher.match(
                url: URL(string: "https://wifi.ais.co.th/login?mac=aa:bb"),
                pageTitle: nil,
                bodySnippet: nil
            ),
            .aisWiFi
        )
        XCTAssertEqual(
            CaptivePortalMatcher.match(
                url: URL(string: "http://192.168.10.1/portal"),
                pageTitle: "Login - AIS SUPER WiFi",
                bodySnippet: "Please enter your mobile number"
            ),
            .aisWiFi
        )
    }

    func testMatcherIdentifiesTrueWiFiByHostAndContent() {
        XCTAssertEqual(
            CaptivePortalMatcher.match(
                url: URL(string: "https://portal.trueinternet.co.th/wifiauthen/login.do?VLAN=851"),
                pageTitle: nil,
                bodySnippet: nil
            ),
            .trueWiFi
        )
        XCTAssertEqual(
            CaptivePortalMatcher.match(
                url: URL(string: "https://authen.truewifi.net/login"),
                pageTitle: nil,
                bodySnippet: nil
            ),
            .trueWiFi
        )
        XCTAssertEqual(
            CaptivePortalMatcher.match(
                url: URL(string: "http://10.10.0.1/gateway"),
                pageTitle: "Welcome",
                bodySnippet: "Sign in with your TrueMove H WiFi account"
            ),
            .trueWiFi
        )
    }

    func testMatcherReturnsNilForUnknownPortal() {
        XCTAssertNil(
            CaptivePortalMatcher.match(
                url: URL(string: "http://hotel-guest.local/login"),
                pageTitle: "Grand Hotel Wi-Fi",
                bodySnippet: "Enter room number and last name"
            )
        )
    }

    func testFillScriptSafelyEncodesComplexPasswordAndIncludesCaptchaGuard() throws {
        let trickyPassword = #"p@ss"word'with\slash</script>และไทย"# + "\nline2"
        let script = try CaptiveLoginScriptBuilder.fillAndSubmitScript(
            provider: .aisWiFi,
            username: "0812345678",
            password: trickyPassword
        )

        // Must contain escaped JSON strings and never raw `</script>`
        XCTAssertFalse(script.contains("</script>"))
        XCTAssertTrue(script.contains("<\\/script>"))
        XCTAssertTrue(script.contains("0812345678"))
        XCTAssertTrue(script.contains("captcha_detected"))
        XCTAssertTrue(script.contains("recaptcha"))
        XCTAssertTrue(script.contains("turnstile"))
        XCTAssertTrue(script.contains("HTMLInputElement.prototype"))
    }

    func testAttemptTrackerAllowsSingleAttemptPerCaptiveEpisode() {
        var tracker = CaptiveAutoLoginAttemptTracker()

        // First captivePortalWaiting triggers attempt
        XCTAssertTrue(tracker.shouldAttempt(for: .captivePortalWaiting))
        // Repeated captivePortalWaiting polls do NOT re-attempt (prevents account lockout)
        XCTAssertFalse(tracker.shouldAttempt(for: .captivePortalWaiting))
        XCTAssertFalse(tracker.shouldAttempt(for: .captivePortalWaiting))

        // Manual retry resets guard
        tracker.resetForManualRetry()
        XCTAssertTrue(tracker.shouldAttempt(for: .captivePortalWaiting))
        XCTAssertFalse(tracker.shouldAttempt(for: .captivePortalWaiting))

        // Transitioning to secureDNSActive resets for future captive sessions
        tracker.observeNonCaptiveState(.secureDNSActive)
        XCTAssertTrue(tracker.shouldAttempt(for: .captivePortalWaiting))

        // Transitioning to offline also resets
        tracker.observeNonCaptiveState(.offline)
        XCTAssertTrue(tracker.shouldAttempt(for: .captivePortalWaiting))
    }
}
