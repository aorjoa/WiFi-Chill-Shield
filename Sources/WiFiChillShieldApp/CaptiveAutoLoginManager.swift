import Foundation
import WebKit
import WiFiChillShieldCore

enum CaptiveAutoLoginUIStatus: Equatable {
    case idle
    case checkingPortal
    case signingIn(CaptiveProvider)
    case submitted(CaptiveProvider)
    case succeeded(CaptiveProvider)
    case needsManualAction(provider: CaptiveProvider?, reason: String)

    var isBusy: Bool {
        switch self {
        case .checkingPortal, .signingIn, .submitted:
            return true
        default:
            return false
        }
    }
}

private struct PortalInspectionPayload: Decodable {
    let url: String
    let title: String
    let bodySnippet: String
    let hasPasswordField: Bool
    let hasCaptcha: Bool
}

private struct PortalSubmitPayload: Decodable {
    let status: String
    let detail: String?
}

/// Runs silent background WebKit auto-sign-in for AIS WiFi and True WiFi whenever
/// `wifichillshieldd` detects a captive portal (`.captivePortalWaiting`).
@MainActor
final class CaptiveAutoLoginManager: NSObject, ObservableObject, WKNavigationDelegate {
    @Published private(set) var uiStatus: CaptiveAutoLoginUIStatus = .idle

    private let store: CaptiveAutoLoginStore
    private let onTriggerReprobe: () -> Void

    private var attemptTracker = CaptiveAutoLoginAttemptTracker()
    private var webView: WKWebView?
    private var timeoutTask: Task<Void, Never>?
    private var inspectTask: Task<Void, Never>?
    private var didSubmitInCurrentRun = false
    private var activeProvider: CaptiveProvider?
    private var inspectionAttempts = 0

    init(store: CaptiveAutoLoginStore, onTriggerReprobe: @escaping () -> Void) {
        self.store = store
        self.onTriggerReprobe = onTriggerReprobe
        super.init()
    }

    func observeDaemonStatus(_ status: DaemonStatus) {
        switch status.state {
        case .captivePortalWaiting:
            guard store.hasAnyConfiguredEnabledProvider else {
                if uiStatus != .idle {
                    tearDownWebView()
                    uiStatus = .idle
                }
                return
            }
            if attemptTracker.shouldAttempt(for: status.state) {
                startAutoLogin(portalURLString: status.captivePortalURL)
            }

        case .secureDNSActive:
            let completedProvider = activeProvider
            attemptTracker.observeNonCaptiveState(status.state)
            tearDownWebView()
            if let completedProvider, didSubmitInCurrentRun {
                uiStatus = .succeeded(completedProvider)
                didSubmitInCurrentRun = false
                activeProvider = nil
            } else if case .succeeded = uiStatus {
                // Keep brief success display until next session
            } else {
                uiStatus = .idle
            }

        case .offline, .pausedLocalDNS:
            attemptTracker.observeNonCaptiveState(status.state)
            tearDownWebView()
            didSubmitInCurrentRun = false
            activeProvider = nil
            uiStatus = .idle

        case .probingLocalDNS, .verifyingDoH, .error:
            break
        }
    }

    func retryNow(portalURLString: String?) {
        guard store.hasAnyConfiguredEnabledProvider else {
            uiStatus = .needsManualAction(provider: nil, reason: "Enable AIS WiFi or True WiFi in Settings first.")
            return
        }
        attemptTracker.resetForManualRetry()
        _ = attemptTracker.shouldAttempt(for: .captivePortalWaiting)
        startAutoLogin(portalURLString: portalURLString)
    }

    // MARK: - Private WebKit Flow

    private func startAutoLogin(portalURLString: String?) {
        tearDownWebView()
        didSubmitInCurrentRun = false
        activeProvider = nil
        inspectionAttempts = 0
        uiStatus = .checkingPortal

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        // Give the off-screen WebView realistic dimensions so responsive form visibility checks pass.
        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 1024, height: 768), configuration: config)
        wv.navigationDelegate = self
        wv.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
        self.webView = wv

        let targetURL = portalURLString.flatMap(URL.init(string:))
            ?? URL(string: WiFiChillShieldConstants.captiveProbeURL)!
        var request = URLRequest(url: targetURL)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = 12.0
        wv.load(request)

        timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard !Task.isCancelled, let self else { return }
            if !self.didSubmitInCurrentRun {
                let provider = self.activeProvider
                self.tearDownWebView()
                self.uiStatus = .needsManualAction(
                    provider: provider,
                    reason: "Could not detect an AIS or True WiFi login form automatically."
                )
            }
        }
    }

    private func tearDownWebView() {
        timeoutTask?.cancel()
        timeoutTask = nil
        inspectTask?.cancel()
        inspectTask = nil
        webView?.navigationDelegate = nil
        webView?.stopLoading()
        webView = nil
    }

    // MARK: - WKNavigationDelegate

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor [weak self] in
            self?.handlePageFinishedLoading()
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        // Ignore cancelled navigations caused by redirects
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        Task { @MainActor [weak self] in
            self?.handleNavigationError(error)
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        Task { @MainActor [weak self] in
            self?.handleNavigationError(error)
        }
    }

    private func handleNavigationError(_ error: Error) {
        guard !didSubmitInCurrentRun else {
            // Post-submit navigation sometimes redirects to an unreachable page right as internet unlocks;
            // trigger an immediate captive probe instead of failing.
            onTriggerReprobe()
            return
        }
        let provider = activeProvider
        tearDownWebView()
        uiStatus = .needsManualAction(
            provider: provider,
            reason: "Portal failed to load: \(error.localizedDescription)"
        )
    }

    private func handlePageFinishedLoading() {
        guard webView != nil else { return }
        if didSubmitInCurrentRun {
            // Login form finished submitting/navigating: tell daemon to re-probe captive.apple.com now.
            onTriggerReprobe()
            return
        }
        scheduleInspection(delayNs: 450_000_000)
    }

    private func scheduleInspection(delayNs: UInt64) {
        inspectTask?.cancel()
        inspectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled, let self else { return }
            await self.inspectCurrentPageAndAttemptLogin()
        }
    }

    private func inspectCurrentPageAndAttemptLogin() async {
        guard let wv = webView, !didSubmitInCurrentRun else { return }

        do {
            let raw = try await wv.evaluateJavaScript(CaptiveLoginScriptBuilder.inspectionScript)
            guard let jsonStr = raw as? String,
                  let data = jsonStr.data(using: .utf8),
                  let info = try? JSONDecoder().decode(PortalInspectionPayload.self, from: data) else {
                return
            }

            let currentURL = URL(string: info.url) ?? wv.url
            let matchedProvider = CaptivePortalMatcher.match(
                url: currentURL,
                pageTitle: info.title,
                bodySnippet: info.bodySnippet
            )

            // If a JS redirect or SPA is still mounting the login form, poll briefly up to 4 times.
            if (matchedProvider == nil || !info.hasPasswordField) && inspectionAttempts < 4 {
                inspectionAttempts += 1
                scheduleInspection(delayNs: 700_000_000)
                return
            }

            guard let provider = matchedProvider else {
                tearDownWebView()
                uiStatus = .idle
                return
            }

            activeProvider = provider

            guard let creds = store.credentials(for: provider) else {
                tearDownWebView()
                uiStatus = .needsManualAction(
                    provider: provider,
                    reason: "\(provider.displayName) detected — configure auto sign-in in Settings or sign in manually."
                )
                return
            }

            if info.hasCaptcha {
                tearDownWebView()
                uiStatus = .needsManualAction(
                    provider: provider,
                    reason: "\(provider.displayName) requires a CAPTCHA — please open the login page manually."
                )
                return
            }

            uiStatus = .signingIn(provider)
            let script = try CaptiveLoginScriptBuilder.fillAndSubmitScript(
                provider: provider,
                username: creds.username,
                password: creds.password
            )
            let submitRaw = try await wv.evaluateJavaScript(script)
            guard let submitStr = submitRaw as? String,
                  let submitData = submitStr.data(using: .utf8),
                  let submitResult = try? JSONDecoder().decode(PortalSubmitPayload.self, from: submitData) else {
                tearDownWebView()
                uiStatus = .needsManualAction(
                    provider: provider,
                    reason: "Unexpected response while submitting \(provider.displayName) login form."
                )
                return
            }

            switch CaptiveLoginScriptResult(rawValue: submitResult.status) {
            case .submitted:
                didSubmitInCurrentRun = true
                uiStatus = .submitted(provider)
                timeoutTask?.cancel()
                timeoutTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    guard !Task.isCancelled, let self else { return }
                    self.onTriggerReprobe()

                    try? await Task.sleep(nanoseconds: 9_000_000_000)
                    guard !Task.isCancelled else { return }
                    if case .submitted(let p) = self.uiStatus {
                        self.tearDownWebView()
                        self.uiStatus = .needsManualAction(
                            provider: p,
                            reason: "\(p.displayName) sign-in did not complete — check credentials or open the login page."
                        )
                    }
                }

            case .captchaDetected:
                tearDownWebView()
                uiStatus = .needsManualAction(
                    provider: provider,
                    reason: "\(provider.displayName) requires a CAPTCHA — please sign in manually."
                )

            case .formNotFound, .none:
                tearDownWebView()
                uiStatus = .needsManualAction(
                    provider: provider,
                    reason: "\(provider.displayName) login form could not be matched automatically."
                )
            }
        } catch {
            let provider = activeProvider
            tearDownWebView()
            uiStatus = .needsManualAction(
                provider: provider,
                reason: "Auto sign-in error: \(error.localizedDescription)"
            )
        }
    }
}
