import XCTest
@testable import WiFiChillShieldCore

private final class MockDoHURLProtocol: URLProtocol, @unchecked Sendable {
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

final class DoHClientTests: XCTestCase {
    override func tearDown() {
        MockDoHURLProtocol.handler = nil
        super.tearDown()
    }

    private func makeMockConfig() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDoHURLProtocol.self]
        return config
    }

    func testFailoverFromPrimaryToSecondaryAndRewritesTransactionID() async throws {
        let fakeResponse = DNSWireProtocol.makeAQuery(domain: "example.com", transactionID: 0x0000)
        var requestedHosts: [String] = []
        let lock = NSLock()

        MockDoHURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/dns-message")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/dns-message")

            let host = request.url?.host ?? ""
            lock.withLock { requestedHosts.append(host) }

            if host == "1.1.1.1" {
                let failResp = HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: "HTTP/2", headerFields: nil)!
                return (failResp, Data())
            } else {
                var okPacket = fakeResponse
                okPacket[2] = 0x81 // QR=1
                let okResp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/2", headerFields: nil)!
                return (okResp, okPacket)
            }
        }

        let client = CloudflareDoHClient(
            endpoints: [
                URL(string: "https://1.1.1.1/dns-query")!,
                URL(string: "https://1.0.0.1/dns-query")!
            ],
            requestTimeout: 2.0,
            failureThreshold: 3,
            sessionConfiguration: makeMockConfig()
        )

        let query = DNSWireProtocol.makeAQuery(domain: "example.com", transactionID: 0x99AA)
        let result = try await client.forward(query: query)

        XCTAssertEqual(result.endpoint, "https://1.0.0.1/dns-query")
        XCTAssertEqual(DNSWireProtocol.parseHeader(result.response)?.transactionID, 0x99AA)
        XCTAssertEqual(lock.withLock { requestedHosts }, ["1.1.1.1", "1.0.0.1"])
    }

    func testFailureThresholdCallbackFiresOnceAfterConsecutiveOutages() async throws {
        MockDoHURLProtocol.handler = { _ in
            throw URLError(.cannotConnectToHost)
        }

        let client = CloudflareDoHClient(
            endpoints: [URL(string: "https://1.1.1.1/dns-query")!],
            requestTimeout: 1.0,
            failureThreshold: 3,
            sessionConfiguration: makeMockConfig()
        )

        let expectation = expectation(description: "Failure threshold reached")
        let triggerCountLock = NSLock()
        nonisolated(unsafe) var triggerCount = 0

        await client.setFailureThresholdHandler {
            let count = triggerCountLock.withLock { () -> Int in
                triggerCount += 1
                return triggerCount
            }
            if count == 1 {
                expectation.fulfill()
            }
        }

        let query = DNSWireProtocol.makeAQuery(domain: "example.com", transactionID: 0x1122)
        for _ in 0..<4 {
            do {
                _ = try await client.forward(query: query)
                XCTFail("Expected forward to fail")
            } catch {
                // Expected
            }
        }

        await fulfillment(of: [expectation], timeout: 2.0)
        // Brief wait to ensure 4th failure did NOT double-fire the callback
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(triggerCountLock.withLock { triggerCount }, 1)
    }
}
