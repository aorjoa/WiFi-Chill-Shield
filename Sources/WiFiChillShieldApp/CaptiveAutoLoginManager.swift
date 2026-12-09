import Foundation
import WebKit
import Network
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

private enum AutoLoginLog {
    private static let logURL: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/WiFiChillShield", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("autologin.log")
    }()

    static func write(_ message: String) {
        let line = "[\(Date().ISO8601Format())] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: logURL.path),
           let size = attrs[.size] as? UInt64, size > 262_144 {
            try? fm.removeItem(at: logURL)
        }
        if fm.fileExists(atPath: logURL.path),
           let handle = try? FileHandle(forWritingTo: logURL) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.close()
        } else {
            try? data.write(to: logURL, options: .atomic)
        }
    }
}

/// Runs silent background WebKit auto-sign-in for AIS WiFi and True WiFi whenever
/// `wifichillshieldd` detects a captive portal (`.captivePortalWaiting`).
/// Routes WebKit traffic through an ephemeral `ScopedHTTPProxy` bound to the active Wi-Fi
/// interface (`en0`) so requests succeed even while macOS isolates unscoped traffic during
/// Captive Network Assistant (`-1009`).
@MainActor
final class CaptiveAutoLoginManager: NSObject, ObservableObject, WKNavigationDelegate {
    @Published private(set) var uiStatus: CaptiveAutoLoginUIStatus = .idle

    let interfaceRegistry: ScopedInterfaceRegistry
    private let store: CaptiveAutoLoginStore
    private let onTriggerReprobe: () -> Void

    private var attemptTracker = CaptiveAutoLoginAttemptTracker()
    private var scopedProxy: ScopedHTTPProxy?
    private var webView: WKWebView?
    private var launchTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var inspectTask: Task<Void, Never>?
    private var didSubmitInCurrentRun = false
    private var didConfirmInCurrentRun = false
    private var activeProvider: CaptiveProvider?
    private var inspectionAttempts = 0
    private var transientRetryCount = 0
    private var lastPortalURLString: String?
    private var lastPrimaryInterface: String?
    private var autoRetryCooldownUntil: Date?

    private let maxTransientRetries = 3
    private let failedAutoRetryCooldownSeconds: TimeInterval = 30.0

    init(
        store: CaptiveAutoLoginStore,
        interfaceRegistry: ScopedInterfaceRegistry = ScopedInterfaceRegistry(),
        onTriggerReprobe: @escaping () -> Void
    ) {
        self.store = store
        self.interfaceRegistry = interfaceRegistry
        self.onTriggerReprobe = onTriggerReprobe
        super.init()
        interfaceRegistry.start()
    }

    func observeDaemonStatus(_ status: DaemonStatus) {
        // Always prefer the Wi-Fi interface (e.g. en0) for captive portals even when USB/LAN is also active
        lastPrimaryInterface = status.activeServices.first(where: \.isWiFi)?.bsdInterface ?? status.primaryInterface
        if let url = status.captivePortalURL, !url.isEmpty {
            lastPortalURLString = url
        }

        switch status.state {
        case .captivePortalWaiting:
            guard store.hasAnyConfiguredEnabledProvider else {
                if uiStatus != .idle {
                    tearDownWebView()
                    uiStatus = .idle
                }
                return
            }
            if let cooldown = autoRetryCooldownUntil, Date() < cooldown {
                return
            }
            if attemptTracker.shouldAttempt(for: status.state) {
                transientRetryCount = 0
                startAutoLogin(
                    portalURLString: status.captivePortalURL,
                    primaryInterface: lastPrimaryInterface
                )
            }

        case .secureDNSActive:
            let completedProvider = activeProvider
            attemptTracker.observeNonCaptiveState(status.state)
            autoRetryCooldownUntil = nil
            tearDownWebView()
            if let completedProvider, didSubmitInCurrentRun {
                AutoLoginLog.write("Auto sign-in succeeded for \(completedProvider.displayName); 1.1.1.1 DoH active")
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
            transientRetryCount = 0
            uiStatus = .idle

        case .probingLocalDNS, .verifyingDoH, .error:
            break
        }
    }

    func retryNow(portalURLString: String?, primaryInterface: String? = nil) {
        guard store.hasAnyConfiguredEnabledProvider else {
            uiStatus = .needsManualAction(provider: nil, reason: "Enable AIS WiFi or True WiFi in Settings first.")
            return
        }
        let iface = primaryInterface ?? lastPrimaryInterface
        lastPrimaryInterface = iface
        transientRetryCount = 0
        autoRetryCooldownUntil = nil
        attemptTracker.resetForManualRetry()
        _ = attemptTracker.shouldAttempt(for: .captivePortalWaiting)
        startAutoLogin(portalURLString: portalURLString, primaryInterface: iface)
    }

    // MARK: - Private WebKit Flow

    private func startAutoLogin(portalURLString: String?, primaryInterface: String?) {
        tearDownWebView()
        didSubmitInCurrentRun = false
        didConfirmInCurrentRun = false
        activeProvider = nil
        inspectionAttempts = 0
        lastPortalURLString = portalURLString
        uiStatus = .checkingPortal

        let targetURL = portalURLString.flatMap(URL.init(string:))
            ?? URL(string: WiFiChillShieldConstants.captiveProbeURL)!

        launchTask = Task { [weak self] in
            guard let self else { return }
            await self.launchScopedWebView(targetURL: targetURL, primaryInterface: primaryInterface)
        }
    }

    private func launchScopedWebView(targetURL: URL, primaryInterface: String?) async {
        let config = WKWebViewConfiguration()
        let dataStore = WKWebsiteDataStore.nonPersistent()
        config.websiteDataStore = dataStore
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        var proxyPortDescription = "none"
        if #available(macOS 14.0, *) {
            let nwIface = interfaceRegistry.interface(named: primaryInterface)
                ?? interfaceRegistry.anyWiFiInterface()
            let proxy = ScopedHTTPProxy(
                targetInterface: nwIface,
                fallbackInterfaceType: nwIface == nil ? .wifi : nil
            )
            do {
                let port = try await proxy.start()
                if Task.isCancelled {
                    proxy.stop()
                    return
                }
                if let nwPort = NWEndpoint.Port(rawValue: port) {
                    let endpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)
                    dataStore.proxyConfigurations = [ProxyConfiguration(httpCONNECTProxy: endpoint)]
                    self.scopedProxy = proxy
                    proxyPortDescription = "127.0.0.1:\(port) -> \(nwIface?.name ?? "wifi")"
                } else {
                    proxy.stop()
                }
            } catch {
                AutoLoginLog.write("Scoped proxy failed to start (falling back to direct WebKit): \(error.localizedDescription)")
            }
        }

        guard !Task.isCancelled else { return }

        AutoLoginLog.write(
            "Starting auto-login (attempt \(transientRetryCount + 1)/\(maxTransientRetries + 1), proxy: \(proxyPortDescription), url: \(targetURL.absoluteString))"
        )

        // Give the off-screen WebView realistic dimensions so responsive form visibility checks pass.
        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 1024, height: 768), configuration: config)
        wv.navigationDelegate = self
        wv.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
        self.webView = wv

        var request = URLRequest(url: targetURL)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = 14.0
        wv.load(request)

        timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 18_000_000_000)
            guard !Task.isCancelled, let self else { return }
            if !self.didSubmitInCurrentRun {
                let provider = self.activeProvider
                AutoLoginLog.write("Auto-login timed out waiting for login form (last URL: \(self.webView?.url?.absoluteString ?? "nil"))")
                self.tearDownWebView()
                self.uiStatus = .needsManualAction(
                    provider: provider,
                    reason: "Could not detect an AIS or True WiFi login form automatically."
                )
            }
        }
    }

    private func tearDownWebView() {
        launchTask?.cancel()
        launchTask = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        inspectTask?.cancel()
        inspectTask = nil
        webView?.navigationDelegate = nil
        webView?.stopLoading()
        webView = nil
        scopedProxy?.stop()
        scopedProxy = nil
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
        let nsError = error as NSError
        AutoLoginLog.write("Navigation error (domain: \(nsError.domain), code: \(nsError.code)): \(error.localizedDescription)")

        guard !didSubmitInCurrentRun else {
            // Post-submit navigation sometimes redirects to an unreachable page right as internet unlocks;
            // trigger an immediate captive probe instead of failing.
            onTriggerReprobe()
            return
        }

        // Retry transient load errors (e.g. DHCP still settling when joining Wi-Fi) without burning
        // the single-submission guard, since no credentials were sent.
        let transientCodes: Set<Int> = [
            NSURLErrorNotConnectedToInternet,
            NSURLErrorTimedOut,
            NSURLErrorCannotFindHost,
            NSURLErrorCannotConnectToHost,
            NSURLErrorNetworkConnectionLost,
            NSURLErrorDNSLookupFailed
        ]
        if nsError.domain == NSURLErrorDomain,
           transientCodes.contains(nsError.code),
           transientRetryCount < maxTransientRetries {
            transientRetryCount += 1
            let delaySeconds = UInt64(transientRetryCount + 1)
            AutoLoginLog.write("Transient load error \(nsError.code); retrying in \(delaySeconds)s...")
            tearDownWebView()
            uiStatus = .checkingPortal
            launchTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: delaySeconds * 1_000_000_000)
                guard !Task.isCancelled, let self else { return }
                let url = self.lastPortalURLString.flatMap(URL.init(string:))
                    ?? URL(string: WiFiChillShieldConstants.captiveProbeURL)!
                await self.launchScopedWebView(targetURL: url, primaryInterface: self.lastPrimaryInterface)
            }
            return
        }

        let provider = activeProvider
        autoRetryCooldownUntil = Date().addingTimeInterval(failedAutoRetryCooldownSeconds)
        tearDownWebView()
        uiStatus = .needsManualAction(
            provider: provider,
            reason: "Portal failed to load: \(error.localizedDescription)"
        )
    }

    private func handlePageFinishedLoading() {
        guard let wv = webView else { return }
        if didSubmitInCurrentRun {
            let loadedURL = wv.url
            AutoLoginLog.write("Post-submit page finished loading (\(loadedURL?.absoluteString ?? "nil"))")

            // Handle 2-step confirmation page (e.g. AIS WiFi `https://wifi.ais.co.th/confirmlogin?l=th`)
            if CaptivePortalMatcher.isConfirmationPage(url: loadedURL), !didConfirmInCurrentRun {
                didConfirmInCurrentRun = true
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 450_000_000)
                    await self?.submitConfirmationStep()
                }
                return
            }

            onTriggerReprobe()
            return
        }
        scheduleInspection(delayNs: 500_000_000)
    }

    private func submitConfirmationStep() async {
        guard let wv = webView else { return }
        do {
            let raw = try await wv.evaluateJavaScript(CaptiveLoginScriptBuilder.confirmContinuationScript)
            if let str = raw as? String,
               let data = str.data(using: .utf8),
               let res = try? JSONDecoder().decode(PortalSubmitPayload.self, from: data) {
                AutoLoginLog.write("Confirmation step result: \(res.status) (\(res.detail ?? ""))")
            }
            // Give the 2-step confirmation a full post-submit verification window
            if let provider = activeProvider {
                schedulePostSubmitVerification(for: provider)
            } else {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                onTriggerReprobe()
            }
        } catch {
            AutoLoginLog.write("Confirmation step JS error: \(error.localizedDescription)")
        }
    }

    private func schedulePostSubmitVerification(for provider: CaptiveProvider) {
        timeoutTask?.cancel()
        timeoutTask = Task { [weak self] in
            for delayNs in [1_500_000_000 as UInt64, 3_000_000_000, 4_000_000_000, 5_000_000_000] {
                try? await Task.sleep(nanoseconds: delayNs)
                guard !Task.isCancelled, let self else { return }
                if case .submitted = self.uiStatus {
                    self.onTriggerReprobe()
                } else {
                    return
                }
            }
            guard !Task.isCancelled, let self else { return }
            if case .submitted(let p) = self.uiStatus {
                AutoLoginLog.write("Post-submit verification timed out for \(p.displayName)")
                self.tearDownWebView()
                self.uiStatus = .needsManualAction(
                    provider: p,
                    reason: "\(p.displayName) sign-in did not complete — check credentials or open the login page."
                )
            }
        }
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
            if let host = currentURL?.host?.lowercased(),
               host == "captive.apple.com",
               (info.title.localizedCaseInsensitiveContains("Success") || info.bodySnippet.localizedCaseInsensitiveContains("Success")) {
                AutoLoginLog.write("Captive probe already returned Success over scoped proxy; triggering immediate daemon reprobe")
                tearDownWebView()
                onTriggerReprobe()
                return
            }

            let matchedProvider = CaptivePortalMatcher.match(
                url: currentURL,
                pageTitle: info.title,
                bodySnippet: info.bodySnippet
            )

            AutoLoginLog.write(
                "Inspected page (#\(inspectionAttempts + 1)): url=\(currentURL?.absoluteString ?? "nil"), title=\"\(info.title)\", hasPassword=\(info.hasPasswordField), hasCaptcha=\(info.hasCaptcha), matched=\(matchedProvider?.displayName ?? "none")"
            )

            // If a JS redirect or SPA is still mounting the login form, poll briefly up to 6 times.
            if (matchedProvider == nil || !info.hasPasswordField) && inspectionAttempts < 6 {
                inspectionAttempts += 1
                scheduleInspection(delayNs: 800_000_000)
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
                AutoLoginLog.write("Aborting auto-login for \(provider.displayName): CAPTCHA detected")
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

            AutoLoginLog.write("Submit result for \(provider.displayName): \(submitResult.status) (\(submitResult.detail ?? ""))")

            switch CaptiveLoginScriptResult(rawValue: submitResult.status) {
            case .submitted:
                didSubmitInCurrentRun = true
                uiStatus = .submitted(provider)
                schedulePostSubmitVerification(for: provider)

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
            AutoLoginLog.write("JS evaluation error: \(error.localizedDescription)")
            tearDownWebView()
            uiStatus = .needsManualAction(
                provider: provider,
                reason: "Auto sign-in error: \(error.localizedDescription)"
            )
        }
    }
}
