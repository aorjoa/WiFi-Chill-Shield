import XCTest
import Darwin
@testable import WiFiChillShieldCore

private actor MockDoHTransport: DoHTransport {
    var shouldFail = false
    var receivedQueries: [Data] = []

    func setShouldFail(_ fail: Bool) {
        shouldFail = fail
    }

    func forward(query: Data) async throws -> (response: Data, endpoint: String, latencyMs: Double) {
        receivedQueries.append(query)
        if shouldFail {
            throw DoHError.allEndpointsFailed(lastError: "Simulated upstream failure")
        }
        guard let header = DNSWireProtocol.parseHeader(query) else {
            throw DoHError.invalidQuery
        }
        // Build a synthetic NOERROR response echoing the original Transaction ID
        var reply = query
        reply[reply.startIndex + 2] = 0x81 // QR=1, RD=1
        reply[reply.startIndex + 3] = 0x80 // RA=1, RCODE=0
        let normalized = DNSWireProtocol.settingTransactionID(header.transactionID, in: reply)
        return (normalized, "https://1.1.1.1/dns-query", 4.2)
    }

    func verifyConnectivity() async throws -> String {
        if shouldFail { throw DoHError.allEndpointsFailed(lastError: "Mock fail") }
        return "https://1.1.1.1/dns-query"
    }

    func resetConnections() async {}
}

final class LocalDNSProxyTests: XCTestCase {
    func testUDPAndTCPForwardingOnEphemeralPort() async throws {
        let transport = MockDoHTransport()
        let proxy = LocalDNSProxy(port: 0, transport: transport)
        try proxy.start()
        defer { proxy.stop() }

        let port = proxy.boundPort
        XCTAssertGreaterThan(port, 0)

        // 1. Test UDP query -> response
        let udpQuery = DNSWireProtocol.makeAQuery(domain: "example.com", transactionID: 0x3344)
        let udpResponse = try sendUDPQuery(udpQuery, port: port)
        let udpHeader = DNSWireProtocol.parseHeader(udpResponse)
        XCTAssertEqual(udpHeader?.transactionID, 0x3344)
        XCTAssertEqual(udpHeader?.isResponse, true)
        XCTAssertEqual(udpHeader?.rcode, 0)

        // 2. Test TCP query -> length-prefixed response
        let tcpQuery = DNSWireProtocol.makeAQuery(domain: "cloudflare.com", transactionID: 0x5566)
        let tcpResponse = try sendTCPQuery(tcpQuery, port: port)
        let tcpHeader = DNSWireProtocol.parseHeader(tcpResponse)
        XCTAssertEqual(tcpHeader?.transactionID, 0x5566)
        XCTAssertEqual(tcpHeader?.isResponse, true)
        XCTAssertEqual(tcpHeader?.rcode, 0)

        XCTAssertEqual(proxy.stats.queriesForwarded, 2)

        // 3. Test upstream failure returns fast SERVFAIL (RCODE = 2)
        await transport.setShouldFail(true)
        let failQuery = DNSWireProtocol.makeAQuery(domain: "fail.test", transactionID: 0x7788)
        let failResponse = try sendUDPQuery(failQuery, port: port)
        let failHeader = DNSWireProtocol.parseHeader(failResponse)
        XCTAssertEqual(failHeader?.transactionID, 0x7788)
        XCTAssertEqual(failHeader?.isResponse, true)
        XCTAssertEqual(failHeader?.rcode, 2)
    }

    func testCacheServesRepeatedQueriesWithoutExtraUpstreamDoHRequests() async throws {
        let transport = MockDoHTransport()
        let proxy = LocalDNSProxy(port: 0, transport: transport)
        try proxy.start()
        defer { proxy.stop() }

        let port = proxy.boundPort
        let q1 = DNSWireProtocol.makeAQuery(domain: "cache-test.example.com", transactionID: 0x1111)
        let r1 = try sendUDPQuery(q1, port: port)
        XCTAssertEqual(DNSWireProtocol.parseHeader(r1)?.transactionID, 0x1111)

        // Second query for the same domain with a different Transaction ID should hit the in-memory cache
        let q2 = DNSWireProtocol.makeAQuery(domain: "CACHE-TEST.example.com", transactionID: 0x2222)
        let r2 = try sendUDPQuery(q2, port: port)
        XCTAssertEqual(DNSWireProtocol.parseHeader(r2)?.transactionID, 0x2222)
        XCTAssertEqual(DNSWireProtocol.parseHeader(r2)?.isResponse, true)

        let upstreamCallsBeforeClear = await transport.receivedQueries.count
        XCTAssertEqual(upstreamCallsBeforeClear, 1)

        // Clearing cache forces a fresh upstream query
        proxy.clearCache()
        let q3 = DNSWireProtocol.makeAQuery(domain: "cache-test.example.com", transactionID: 0x3333)
        let r3 = try sendUDPQuery(q3, port: port)
        XCTAssertEqual(DNSWireProtocol.parseHeader(r3)?.transactionID, 0x3333)
        let upstreamCallsAfterClear = await transport.receivedQueries.count
        XCTAssertEqual(upstreamCallsAfterClear, 2)
    }

    func testLiveCloudflareDoHConnectivity() async throws {
        let client = CloudflareDoHClient(requestTimeout: 5.0)
        let endpoint = try await client.verifyConnectivity()
        XCTAssertTrue(endpoint.contains("1.1.1.1") || endpoint.contains("1.0.0.1"))
    }

    // MARK: - Socket Helpers

    private func sendUDPQuery(_ query: Data, port: UInt16) throws -> Data {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { Darwin.close(fd) }

        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let sent = query.withUnsafeBytes { raw in
            withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    sendto(fd, raw.baseAddress!, query.count, 0, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        XCTAssertEqual(sent, query.count)

        var buffer = [UInt8](repeating: 0, count: 4096)
        let received = recvfrom(fd, &buffer, buffer.count, 0, nil, nil)
        XCTAssertGreaterThan(received, 0)
        return Data(buffer[0..<received])
    }

    private func sendTCPQuery(_ query: Data, port: UInt16) throws -> Data {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { Darwin.close(fd) }

        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(res, 0)

        var framed = Data(capacity: 2 + query.count)
        framed.append(UInt8((query.count >> 8) & 0xFF))
        framed.append(UInt8(query.count & 0xFF))
        framed.append(query)

        _ = framed.withUnsafeBytes { raw in
            Darwin.write(fd, raw.baseAddress!, framed.count)
        }

        var lenBuf = [UInt8](repeating: 0, count: 2)
        let lenRead = Darwin.read(fd, &lenBuf, 2)
        XCTAssertEqual(lenRead, 2)
        let respLen = (Int(lenBuf[0]) << 8) | Int(lenBuf[1])

        var respBuf = [UInt8](repeating: 0, count: respLen)
        var total = 0
        while total < respLen {
            let n = respBuf.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress!.advanced(by: total), respLen - total)
            }
            XCTAssertGreaterThan(n, 0)
            total += n
        }
        return Data(respBuf)
    }
}
