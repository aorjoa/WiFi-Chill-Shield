import AppKit
import SwiftUI
import WebKit
import Network
import WiFiChillShieldCore

/// Native in-app Captive Portal browser window routed through `ScopedHTTPProxy` (`requiredInterface = en0`).
/// Solves two browser limitations when clicking "Open Captive Login Page":
/// 1. Default browsers with HTTPS-First upgrade `http://captive.apple.com/hotspot-detect.html` to
///    `https://captive.apple.com/...`, which fails because Apple's captive endpoint is HTTP-only.
/// 2. Default browsers make unscoped connections that macOS rejects with `-1009` during Captive Isolation.
@MainActor
final class CaptivePortalWindowController: NSObject, NSWindowDelegate, WKNavigationDelegate {
    private let interfaceRegistry: ScopedInterfaceRegistry
    private let onPageLoaded: () -> Void

    private var window: NSWindow?
    private var webView: WKWebView?
    private var scopedProxy: ScopedHTTPProxy?
    private var urlField: NSTextField?
    private var launchTask: Task<Void, Never>?

    init(interfaceRegistry: ScopedInterfaceRegistry, onPageLoaded: @escaping () -> Void) {
        self.interfaceRegistry = interfaceRegistry
        self.onPageLoaded = onPageLoaded
        super.init()
    }

    func open(portalURLString: String?, primaryInterface: String?) {
        close()

        let targetURL = portalURLString.flatMap(URL.init(string:))
            ?? URL(string: WiFiChillShieldConstants.captiveProbeURL)!

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 680),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = "WiFi Chill Shield — Captive Portal Login"
        win.center()
        win.delegate = self
        win.isReleasedWhenClosed = false
        self.window = win

        let container = NSView(frame: win.contentView?.bounds ?? .zero)
        container.autoresizingMask = [.width, .height]

        // Slim top toolbar with Back, Reload, current URL, and Open in Browser
        let toolbarHeight: CGFloat = 38
        let toolbar = NSView(frame: NSRect(x: 0, y: container.bounds.height - toolbarHeight, width: container.bounds.width, height: toolbarHeight))
        toolbar.autoresizingMask = [.width, .minYMargin]

        let backBtn = NSButton(title: "◀", target: self, action: #selector(goBack))
        backBtn.bezelStyle = .rounded
        backBtn.frame = NSRect(x: 10, y: 6, width: 32, height: 26)

        let reloadBtn = NSButton(title: "↻", target: self, action: #selector(reloadPage))
        reloadBtn.bezelStyle = .rounded
        reloadBtn.frame = NSRect(x: 46, y: 6, width: 32, height: 26)

        let openExtBtn = NSButton(title: "Safari", target: self, action: #selector(openCurrentInDefaultBrowser))
        openExtBtn.bezelStyle = .rounded
        openExtBtn.frame = NSRect(x: container.bounds.width - 74, y: 6, width: 64, height: 26)
        openExtBtn.autoresizingMask = [.minXMargin]

        let addressField = NSTextField(labelWithString: targetURL.absoluteString)
        addressField.font = .systemFont(ofSize: 11)
        addressField.textColor = .secondaryLabelColor
        addressField.lineBreakMode = .byTruncatingMiddle
        addressField.frame = NSRect(x: 86, y: 11, width: container.bounds.width - 168, height: 16)
        addressField.autoresizingMask = [.width]
        self.urlField = addressField

        let divider = NSBox(frame: NSRect(x: 0, y: 0, width: container.bounds.width, height: 1))
        divider.boxType = .separator
        divider.autoresizingMask = [.width]

        toolbar.addSubview(backBtn)
        toolbar.addSubview(reloadBtn)
        toolbar.addSubview(addressField)
        toolbar.addSubview(openExtBtn)
        toolbar.addSubview(divider)
        container.addSubview(toolbar)
        win.contentView = container

        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        launchTask = Task { [weak self] in
            guard let self else { return }
            await self.attachScopedWebView(to: container, toolbarHeight: toolbarHeight, targetURL: targetURL, primaryInterface: primaryInterface)
        }
    }

    func close() {
        launchTask?.cancel()
        launchTask = nil
        webView?.navigationDelegate = nil
        webView?.stopLoading()
        webView?.removeFromSuperview()
        webView = nil
        scopedProxy?.stop()
        scopedProxy = nil
        if let win = window {
            win.delegate = nil
            win.orderOut(nil)
            window = nil
        }
        urlField = nil
    }

    // MARK: - Private

    private func attachScopedWebView(
        to container: NSView,
        toolbarHeight: CGFloat,
        targetURL: URL,
        primaryInterface: String?
    ) async {
        let config = WKWebViewConfiguration()
        let dataStore = WKWebsiteDataStore.nonPersistent()
        config.websiteDataStore = dataStore
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        if #available(macOS 14.0, *) {
            let nwIface = interfaceRegistry.interface(named: primaryInterface)
                ?? interfaceRegistry.anyWiFiInterface()
            let proxy = ScopedHTTPProxy(
                targetInterface: nwIface,
                fallbackInterfaceType: nwIface == nil ? .wifi : nil
            )
            if let port = try? await proxy.start(), !Task.isCancelled, let nwPort = NWEndpoint.Port(rawValue: port) {
                let endpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)
                dataStore.proxyConfigurations = [ProxyConfiguration(httpCONNECTProxy: endpoint)]
                self.scopedProxy = proxy
            } else {
                proxy.stop()
            }
        }

        guard !Task.isCancelled, window != nil else { return }

        let wvFrame = NSRect(x: 0, y: 0, width: container.bounds.width, height: container.bounds.height - toolbarHeight)
        let wv = WKWebView(frame: wvFrame, configuration: config)
        wv.autoresizingMask = [.width, .height]
        wv.navigationDelegate = self
        wv.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
        container.addSubview(wv)
        self.webView = wv

        var request = URLRequest(url: targetURL)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        wv.load(request)
    }

    @objc private func goBack() {
        webView?.goBack()
    }

    @objc private func reloadPage() {
        if let wv = webView {
            if wv.url != nil {
                wv.reload()
            } else if let url = URL(string: WiFiChillShieldConstants.captiveProbeURL) {
                wv.load(URLRequest(url: url))
            }
        }
    }

    @objc private func openCurrentInDefaultBrowser() {
        guard let url = webView?.url else { return }
        // Avoid sending http://captive.apple.com directly to browsers that force HTTPS
        if url.host?.lowercased() == "captive.apple.com" {
            return
        }
        NSWorkspace.shared.open(url)
    }

    // MARK: - NSWindowDelegate & WKNavigationDelegate

    func windowWillClose(_ notification: Notification) {
        close()
    }

    nonisolated func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        Task { @MainActor [weak self] in
            self?.urlField?.stringValue = webView.url?.absoluteString ?? ""
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor [weak self] in
            self?.urlField?.stringValue = webView.url?.absoluteString ?? ""
            self?.onPageLoaded()
        }
    }
}
