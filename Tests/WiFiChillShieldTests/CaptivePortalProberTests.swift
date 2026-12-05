import XCTest
@testable import WiFiChillShieldCore

private final class MockCaptiveURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class CaptivePortalProberTests: XCTestCase {
    private func makeProber() -> AppleCaptivePortalProber {
        AppleCaptivePortalProber(
            probeURL: URL(string: "http://captive.apple.com/hotspot-detect.html")!,
            timeout: 2.0,
            sessionConfigurationFactory: {
                let config = URLSessionConfiguration.ephemeral
                config.protocolClasses = [MockCaptiveURLProtocol.self]
                return config
            }
        )
    }

    override func tearDown() {
        MockCaptiveURLProtocol.handler = nil
        super.tearDown()
    }

    func testWaitingOnUIFallsBackToCaptiveWhenHTTPBlocked() async {
        MockCaptiveURLProtocol.handler = { _ in
            throw URLError(.notConnectedToInternet)
        }
        let prober = makeProber()
        let result = await prober.probe(captiveState: CaptiveNetworkState(stage: "Captive", waitingOnUI: true))
        XCTAssertEqual(result, .captiveDetected(redirectURL: nil))
    }

    func testAppleSuccessClearsEvenIfWaitingOnUILags() async {
        MockCaptiveURLProtocol.handler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            let body = Data("<HTML><HEAD><TITLE>Success</TITLE></HEAD><BODY>Success</BODY></HTML>".utf8)
            return (response, body)
        }
        let prober = makeProber()
        let result = await prober.probe(captiveState: CaptiveNetworkState(stage: "Captive", waitingOnUI: true))
        XCTAssertEqual(result, .clear)
    }

    func testAppleSuccessBodyReturnsClear() async {
        MockCaptiveURLProtocol.handler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            let body = Data("<HTML><HEAD><TITLE>Success</TITLE></HEAD><BODY>Success</BODY></HTML>".utf8)
            return (response, body)
        }
        let prober = makeProber()
        let result = await prober.probe(captiveState: CaptiveNetworkState())
        XCTAssertEqual(result, .clear)
    }

    func testCaptiveRedirectReturnsCaptiveDetectedWithLocation() async {
        MockCaptiveURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": "http://wifi.airport.local/portal"]
            )!
            return (response, Data())
        }
        let prober = makeProber()
        let result = await prober.probe(captiveState: CaptiveNetworkState())
        XCTAssertEqual(result, .captiveDetected(redirectURL: "http://wifi.airport.local/portal"))
    }

    func testCaptiveLoginHTMLWith200ReturnsCaptiveDetected() async {
        MockCaptiveURLProtocol.handler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            let body = Data("<html><body><h1>Sign in to Hotel Wi-Fi</h1></body></html>".utf8)
            return (response, body)
        }
        let prober = makeProber()
        let result = await prober.probe(captiveState: CaptiveNetworkState())
        XCTAssertEqual(result, .captiveDetected(redirectURL: nil))
    }

    func testNetworkTimeoutReturnsUnreachable() async {
        MockCaptiveURLProtocol.handler = { _ in
            throw URLError(.timedOut)
        }
        let prober = makeProber()
        let result = await prober.probe(captiveState: CaptiveNetworkState())
        if case .unreachable = result {
            // Expected
        } else {
            XCTFail("Expected .unreachable, got \(result)")
        }
    }

    func testRawHTTPParserDetectsSuccessRedirectAndPortalHTML() {
        let successRaw = Data("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n<HTML><HEAD><TITLE>Success</TITLE></HEAD><BODY>Success</BODY></HTML>".utf8)
        XCTAssertEqual(AppleCaptivePortalProber.parseRawHTTPResponse(successRaw), .clear)

        let redirectRaw = Data("HTTP/1.1 302 Found\r\nLocation: https://wifi.ais.co.th/\r\nConnection: close\r\n\r\n".utf8)
        XCTAssertEqual(
            AppleCaptivePortalProber.parseRawHTTPResponse(redirectRaw),
            .captiveDetected(redirectURL: "https://wifi.ais.co.th/")
        )

        let portalRaw = Data("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n<html><body>AIS SUPER WiFi Login</body></html>".utf8)
        XCTAssertEqual(
            AppleCaptivePortalProber.parseRawHTTPResponse(portalRaw),
            .captiveDetected(redirectURL: nil)
        )
    }
}
