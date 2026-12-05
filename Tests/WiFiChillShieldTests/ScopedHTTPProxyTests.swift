import XCTest
import Network
import WebKit
@testable import WiFiChillShieldCore

final class ScopedHTTPProxyTests: XCTestCase {
    func testParseConnectRequest() {
        let raw = Data("CONNECT wifi.ais.co.th:443 HTTP/1.1\r\nHost: wifi.ais.co.th:443\r\n\r\n".utf8)
        let parsed = ScopedHTTPProxy.parseProxyHeader(raw)
        XCTAssertEqual(parsed, .connect(host: "wifi.ais.co.th", port: 443, trailingData: Data()))
    }

    func testParsePlainHTTPProxyRequestRewritesAbsoluteURIAndStripsProxyHeaders() {
        let raw = Data("""
        GET http://captive.apple.com/hotspot-detect.html?foo=1 HTTP/1.1\r
        Host: captive.apple.com\r
        Proxy-Connection: keep-alive\r
        User-Agent: TestAgent\r
        \r\n
        """.utf8)

        guard case .httpForward(let host, let port, let rewritten) = ScopedHTTPProxy.parseProxyHeader(raw) else {
            XCTFail("Expected .httpForward")
            return
        }
        XCTAssertEqual(host, "captive.apple.com")
        XCTAssertEqual(port, 80)

        let rewrittenStr = String(data: rewritten, encoding: .utf8) ?? ""
        XCTAssertTrue(rewrittenStr.hasPrefix("GET /hotspot-detect.html?foo=1 HTTP/1.1\r\n"))
        XCTAssertFalse(rewrittenStr.contains("Proxy-Connection"))
        XCTAssertTrue(rewrittenStr.contains("Connection: close"))
        XCTAssertTrue(rewrittenStr.contains("User-Agent: TestAgent"))
    }

    @MainActor
    func testWKWebViewLoadsPortalThroughScopedHTTPProxy() async throws {
        guard #available(macOS 14.0, *) else {
            throw XCTSkip("Requires macOS 14+ ProxyConfiguration")
        }

        // 1. Start a tiny local HTTP server simulating a captive portal page
        let serverParams = NWParameters.tcp
        serverParams.allowLocalEndpointReuse = true
        serverParams.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let serverListener = try NWListener(using: serverParams)
        let serverQueue = DispatchQueue(label: "com.wifichillshield.tests.mock-portal-http")

        let portalHTML = """
        <!doctype html>
        <html>
        <head><title>AIS SUPER WiFi</title></head>
        <body><h1>@ AIS SUPER WiFi</h1><form><input name="mobile" type="tel"/><input type="password"/></form></body>
        </html>
        """
        let httpResponse = Data(
            "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(portalHTML.utf8.count)\r\nConnection: close\r\n\r\n\(portalHTML)".utf8
        )

        let portalPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            let lock = NSLock()
            nonisolated(unsafe) var done = false
            serverListener.stateUpdateHandler = { state in
                if case .ready = state, let port = serverListener.port?.rawValue {
                    if lock.withLock({ let ok = !done; done = true; return ok }) {
                        cont.resume(returning: port)
                    }
                }
            }
            serverListener.newConnectionHandler = { conn in
                conn.start(queue: serverQueue)
                conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { _, _, _, _ in
                    conn.send(content: httpResponse, completion: .contentProcessed { _ in
                        conn.cancel()
                    })
                }
            }
            serverListener.start(queue: serverQueue)
        }
        defer { serverListener.cancel() }

        // 2. Start ScopedHTTPProxy (no interface restriction for loopback unit test)
        let proxy = ScopedHTTPProxy(targetInterface: nil, fallbackInterfaceType: nil)
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }
        XCTAssertGreaterThan(proxyPort, 0)

        // 3. Configure WKWebView to route through ScopedHTTPProxy
        let config = WKWebViewConfiguration()
        let dataStore = WKWebsiteDataStore.nonPersistent()
        let proxyEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: proxyPort)!)
        dataStore.proxyConfigurations = [ProxyConfiguration(httpCONNECTProxy: proxyEndpoint)]
        config.websiteDataStore = dataStore

        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
        let navHelper = ProxyNavDelegate()
        wv.navigationDelegate = navHelper

        let targetURL = URL(string: "http://127.0.0.1:\(portalPort)/login")!
        try await navHelper.load(URLRequest(url: targetURL), in: wv)

        let title = try await wv.evaluateJavaScript("document.title") as? String
        XCTAssertEqual(title, "AIS SUPER WiFi")
    }
}

@MainActor
private final class ProxyNavDelegate: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Error>?

    func load(_ request: URLRequest, in webView: WKWebView) async throws {
        try await withCheckedThrowingContinuation { cont in
            self.continuation = cont
            webView.load(request)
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

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in
            self.continuation?.resume(throwing: error)
            self.continuation = nil
        }
    }
}
