import XCTest
import WebKit
@testable import WiFiChillShieldApp
@testable import WiFiChillShieldCore

private final class InMemoryPasswordStore: PasswordStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [CaptiveProvider: String] = [:]

    func savePassword(_ password: String, for provider: CaptiveProvider) throws {
        lock.withLock {
            if password.isEmpty {
                storage.removeValue(forKey: provider)
            } else {
                storage[provider] = password
            }
        }
    }

    func loadPassword(for provider: CaptiveProvider) -> String? {
        lock.withLock { storage[provider] }
    }

    func deletePassword(for provider: CaptiveProvider) {
        lock.withLock { _ = storage.removeValue(forKey: provider) }
    }
}

@MainActor
private final class TestWebViewLoader: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Error>?

    func loadHTML(_ html: String, baseURL: URL, in webView: WKWebView) async throws {
        webView.navigationDelegate = self
        try await withCheckedThrowingContinuation { cont in
            self.continuation = cont
            webView.loadHTMLString(html, baseURL: baseURL)
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            self.continuation?.resume()
            self.continuation = nil
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in
            self.continuation?.resume(throwing: error)
            self.continuation = nil
        }
    }
}

@MainActor
final class CaptiveAutoLoginAppTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var passwordStore: InMemoryPasswordStore!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "com.wifichillshield.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        passwordStore = InMemoryPasswordStore()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        passwordStore = nil
        try await super.tearDown()
    }

    // MARK: - CaptiveAutoLoginStore Tests

    func testStoreSaveReloadAndClearCredentials() throws {
        let store = CaptiveAutoLoginStore(userDefaults: defaults, passwordStore: passwordStore)
        XCTAssertFalse(store.hasAnyConfiguredEnabledProvider)
        XCTAssertNil(store.credentials(for: .aisWiFi))

        try store.save(provider: .aisWiFi, isEnabled: true, username: "  0812345678  ", password: "secret*388")
        XCTAssertTrue(store.hasAnyConfiguredEnabledProvider)
        XCTAssertEqual(store.enabledProviderNames, ["AIS WiFi"])

        let creds = store.credentials(for: .aisWiFi)
        XCTAssertEqual(creds?.username, "0812345678")
        XCTAssertEqual(creds?.password, "secret*388")

        // Reload in a fresh store instance sharing the same UserDefaults + PasswordStore
        let reloaded = CaptiveAutoLoginStore(userDefaults: defaults, passwordStore: passwordStore)
        XCTAssertEqual(reloaded.setting(for: .aisWiFi).username, "0812345678")
        XCTAssertEqual(reloaded.password(for: .aisWiFi), "secret*388")
        XCTAssertTrue(reloaded.hasSavedPassword[.aisWiFi] == true)

        // Disabling keeps stored username/password but stops returning active credentials
        try reloaded.save(provider: .aisWiFi, isEnabled: false, username: "0812345678", password: "secret*388")
        XCTAssertNil(reloaded.credentials(for: .aisWiFi))
        XCTAssertEqual(reloaded.password(for: .aisWiFi), "secret*388")

        // Clearing wipes both defaults and password store
        reloaded.clear(provider: .aisWiFi)
        XCTAssertEqual(reloaded.setting(for: .aisWiFi).username, "")
        XCTAssertEqual(reloaded.password(for: .aisWiFi), "")
        XCTAssertFalse(reloaded.hasSavedPassword[.aisWiFi] == true)
    }

    func testStoreRequiresBothUsernameAndPasswordWhenEnabled() throws {
        let store = CaptiveAutoLoginStore(userDefaults: defaults, passwordStore: passwordStore)

        try store.save(provider: .trueWiFi, isEnabled: true, username: "user@truehisp", password: "")
        XCTAssertNil(store.credentials(for: .trueWiFi))
        XCTAssertFalse(store.hasAnyConfiguredEnabledProvider)

        try store.save(provider: .trueWiFi, isEnabled: true, username: "   ", password: "pw")
        XCTAssertNil(store.credentials(for: .trueWiFi))
    }

    // MARK: - Live WKWebView Mock Portal DOM Tests

    private func makeTestWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        return WKWebView(frame: CGRect(x: 0, y: 0, width: 1024, height: 768), configuration: config)
    }

    func testWebViewFillsAndSubmitsMockAISWiFiPortal() async throws {
        let html = """
        <!doctype html>
        <html>
        <head><title>AIS SUPER WiFi Login</title></head>
        <body>
          <h1>@ AIS SUPER WiFi</h1>
          <form id="aisForm" onsubmit="event.preventDefault(); window.__submitted = { user: document.getElementById('mobile').value, pass: document.getElementById('pwd').value, agreed: document.getElementById('terms').checked };">
            <input id="mobile" name="mobile" type="tel" />
            <input id="pwd" name="password" type="password" />
            <input id="terms" type="checkbox" />
            <button type="submit">เข้าสู่ระบบ</button>
          </form>
        </body>
        </html>
        """

        let wv = makeTestWebView()
        let loader = TestWebViewLoader()
        try await loader.loadHTML(html, baseURL: URL(string: "https://wifi.ais.co.th/login")!, in: wv)

        // 1. Inspect portal
        let inspectRaw = try await wv.evaluateJavaScript(CaptiveLoginScriptBuilder.inspectionScript) as? String
        let inspectData = try XCTUnwrap(inspectRaw?.data(using: .utf8))
        let inspectObj = try XCTUnwrap(JSONSerialization.jsonObject(with: inspectData) as? [String: Any])
        XCTAssertEqual(inspectObj["hasPasswordField"] as? Bool, true)
        XCTAssertEqual(inspectObj["hasCaptcha"] as? Bool, false)
        XCTAssertEqual(
            CaptivePortalMatcher.match(
                url: URL(string: inspectObj["url"] as? String ?? ""),
                pageTitle: inspectObj["title"] as? String,
                bodySnippet: inspectObj["bodySnippet"] as? String
            ),
            .aisWiFi
        )

        // 2. Fill & submit with tricky password characters
        let password = #"A!s"p@ss'123\ok"#
        let fillScript = try CaptiveLoginScriptBuilder.fillAndSubmitScript(
            provider: .aisWiFi,
            username: "0812345678",
            password: password
        )
        let submitRaw = try await wv.evaluateJavaScript(fillScript) as? String
        let submitData = try XCTUnwrap(submitRaw?.data(using: .utf8))
        let submitObj = try XCTUnwrap(JSONSerialization.jsonObject(with: submitData) as? [String: Any])
        XCTAssertEqual(submitObj["status"] as? String, CaptiveLoginScriptResult.submitted.rawValue)

        // 3. Verify the form received exact values and checked the terms checkbox
        let capturedRaw = try await wv.evaluateJavaScript("JSON.stringify(window.__submitted || null)") as? String
        let capturedData = try XCTUnwrap(capturedRaw?.data(using: .utf8))
        let captured = try XCTUnwrap(JSONSerialization.jsonObject(with: capturedData) as? [String: Any])
        XCTAssertEqual(captured["user"] as? String, "0812345678")
        XCTAssertEqual(captured["pass"] as? String, password)
        XCTAssertEqual(captured["agreed"] as? Bool, true)
    }

    func testWebViewFillsAndSubmitsMockTrueWiFiPortalPreservingHiddenFields() async throws {
        let html = """
        <!doctype html>
        <html>
        <head><title>TRUEWIFI Portal</title></head>
        <body>
          <form onsubmit="event.preventDefault(); window.__trueSub = { u: document.getElementById('txtUser').value, p: document.getElementById('txtPass').value, vlan: document.querySelector('input[name=VLAN]').value };">
            <input type="hidden" name="VLAN" value="851" />
            <input id="txtUser" name="txtUser" type="text" />
            <input id="txtPass" name="password" type="password" />
            <input type="submit" value="Sign In" />
          </form>
        </body>
        </html>
        """

        let wv = makeTestWebView()
        let loader = TestWebViewLoader()
        try await loader.loadHTML(html, baseURL: URL(string: "https://portal.trueinternet.co.th/wifiauthen/login.do")!, in: wv)

        let fillScript = try CaptiveLoginScriptBuilder.fillAndSubmitScript(
            provider: .trueWiFi,
            username: "0898765432@truehisp",
            password: "truePass99!"
        )
        let submitRaw = try await wv.evaluateJavaScript(fillScript) as? String
        let submitData = try XCTUnwrap(submitRaw?.data(using: .utf8))
        let submitObj = try XCTUnwrap(JSONSerialization.jsonObject(with: submitData) as? [String: Any])
        XCTAssertEqual(submitObj["status"] as? String, CaptiveLoginScriptResult.submitted.rawValue)

        let capturedRaw = try await wv.evaluateJavaScript("JSON.stringify(window.__trueSub || null)") as? String
        let capturedData = try XCTUnwrap(capturedRaw?.data(using: .utf8))
        let captured = try XCTUnwrap(JSONSerialization.jsonObject(with: capturedData) as? [String: Any])
        XCTAssertEqual(captured["u"] as? String, "0898765432@truehisp")
        XCTAssertEqual(captured["p"] as? String, "truePass99!")
        XCTAssertEqual(captured["vlan"] as? String, "851")
    }

    func testWebViewAbortsWhenCaptchaIsPresent() async throws {
        let html = """
        <!doctype html>
        <html>
        <head><title>AIS WiFi Login</title></head>
        <body>
          <form onsubmit="event.preventDefault(); window.__didSubmit = true;">
            <input name="username" type="text" />
            <input name="password" type="password" />
            <div class="g-recaptcha" data-sitekey="test-key"></div>
            <button type="submit">Login</button>
          </form>
        </body>
        </html>
        """

        let wv = makeTestWebView()
        let loader = TestWebViewLoader()
        try await loader.loadHTML(html, baseURL: URL(string: "https://wifi.ais.co.th/login")!, in: wv)

        let inspectRaw = try await wv.evaluateJavaScript(CaptiveLoginScriptBuilder.inspectionScript) as? String
        let inspectData = try XCTUnwrap(inspectRaw?.data(using: .utf8))
        let inspectObj = try XCTUnwrap(JSONSerialization.jsonObject(with: inspectData) as? [String: Any])
        XCTAssertEqual(inspectObj["hasCaptcha"] as? Bool, true)

        let fillScript = try CaptiveLoginScriptBuilder.fillAndSubmitScript(
            provider: .aisWiFi,
            username: "0812345678",
            password: "secret"
        )
        let submitRaw = try await wv.evaluateJavaScript(fillScript) as? String
        let submitData = try XCTUnwrap(submitRaw?.data(using: .utf8))
        let submitObj = try XCTUnwrap(JSONSerialization.jsonObject(with: submitData) as? [String: Any])
        XCTAssertEqual(submitObj["status"] as? String, CaptiveLoginScriptResult.captchaDetected.rawValue)

        let didSubmit = try await wv.evaluateJavaScript("Boolean(window.__didSubmit)") as? Bool
        XCTAssertEqual(didSubmit, false, "Auto-login must never submit when a CAPTCHA is detected")
    }

    func testWebViewClicksConfirmOnAISConfirmLoginPageAndSkipsCancel() async throws {
        let html = """
        <!doctype html>
        <html>
        <head><title>AIS SUPER WiFi</title></head>
        <body>
          <p>บัญชีของคุณกำลังใช้งานอยู่ ต้องการยืนยันเข้าสู่ระบบหรือไม่</p>
          <button id="cancelBtn" onclick="window.__clicked = 'cancel'">ยกเลิก</button>
          <button id="confirmBtn" onclick="window.__clicked = 'confirm'">ยืนยัน</button>
        </body>
        </html>
        """

        let confirmURL = URL(string: "https://wifi.ais.co.th/confirmlogin?l=th")!
        XCTAssertTrue(CaptivePortalMatcher.isConfirmationPage(url: confirmURL))

        let wv = makeTestWebView()
        let loader = TestWebViewLoader()
        try await loader.loadHTML(html, baseURL: confirmURL, in: wv)

        let raw = try await wv.evaluateJavaScript(CaptiveLoginScriptBuilder.confirmContinuationScript) as? String
        let data = try XCTUnwrap(raw?.data(using: .utf8))
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(obj["status"] as? String, CaptiveLoginScriptResult.submitted.rawValue)

        let clicked = try await wv.evaluateJavaScript("window.__clicked") as? String
        XCTAssertEqual(clicked, "confirm")
    }
}
