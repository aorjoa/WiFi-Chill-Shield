import XCTest
@testable import WiFiChillShieldCore

final class DNSWireProtocolTests: XCTestCase {
    func testMakeAQueryAndParseHeader() {
        let query = DNSWireProtocol.makeAQuery(domain: "one.one.one.one", transactionID: 0xBEEF)
        let header = DNSWireProtocol.parseHeader(query)
        XCTAssertNotNil(header)
        XCTAssertEqual(header?.transactionID, 0xBEEF)
        XCTAssertEqual(header?.isResponse, false)
        XCTAssertEqual(header?.recursionDesired, true)
        XCTAssertEqual(header?.questionCount, 1)
        XCTAssertEqual(header?.answerCount, 0)
    }

    func testParseHeaderRejectsShortPacket() {
        XCTAssertNil(DNSWireProtocol.parseHeader(Data([0x01, 0x02, 0x03])))
        XCTAssertNil(DNSWireProtocol.makeServFailResponse(for: Data([0x00, 0x01])))
    }

    func testSettingTransactionID() {
        let query = DNSWireProtocol.makeAQuery(domain: "example.com", transactionID: 0x1234)
        let rewritten = DNSWireProtocol.settingTransactionID(0xABCD, in: query)
        let header = DNSWireProtocol.parseHeader(rewritten)
        XCTAssertEqual(header?.transactionID, 0xABCD)
        XCTAssertEqual(rewritten.dropFirst(2), query.dropFirst(2))
    }

    func testMakeServFailPreservesTransactionIDAndQuestion() {
        let query = DNSWireProtocol.makeAQuery(domain: "cloudflare.com", transactionID: 0x4242)
        guard let servFail = DNSWireProtocol.makeServFailResponse(for: query) else {
            XCTFail("Expected SERVFAIL packet")
            return
        }
        let header = DNSWireProtocol.parseHeader(servFail)
        XCTAssertEqual(header?.transactionID, 0x4242)
        XCTAssertEqual(header?.isResponse, true)
        XCTAssertEqual(header?.rcode, 2) // SERVFAIL
        XCTAssertEqual(header?.questionCount, 1)
        XCTAssertEqual(header?.answerCount, 0)
        XCTAssertEqual(servFail.count, query.count)
    }
}
