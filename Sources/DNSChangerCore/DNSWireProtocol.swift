import Foundation

/// Minimal RFC 1035 wire-format DNS utilities used by the local DoH proxy
/// and health checker.
public enum DNSWireProtocol {
    public static let headerLength = 12
    public static let maxUDPPacketSize = 4096

    public struct Header: Sendable, Equatable {
        public let transactionID: UInt16
        public let flags: UInt16
        public let questionCount: UInt16
        public let answerCount: UInt16
        public let authorityCount: UInt16
        public let additionalCount: UInt16

        public var isResponse: Bool { (flags & 0x8000) != 0 }
        public var rcode: UInt8 { UInt8(flags & 0x000F) }
        public var recursionDesired: Bool { (flags & 0x0100) != 0 }
    }

    public static func parseHeader(_ packet: Data) -> Header? {
        guard packet.count >= headerLength else { return nil }
        return packet.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            func u16(_ offset: Int) -> UInt16 {
                (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
            }
            return Header(
                transactionID: u16(0),
                flags: u16(2),
                questionCount: u16(4),
                answerCount: u16(6),
                authorityCount: u16(8),
                additionalCount: u16(10)
            )
        }
    }

    /// Rewrites the first two bytes (Transaction ID) of a DNS response to match the client's query ID.
    public static func settingTransactionID(_ txID: UInt16, in packet: Data) -> Data {
        guard packet.count >= 2 else { return packet }
        var copy = packet
        copy[copy.startIndex] = UInt8((txID >> 8) & 0xFF)
        copy[copy.index(after: copy.startIndex)] = UInt8(txID & 0xFF)
        return copy
    }

    /// Synthesizes a valid RFC 1035 SERVFAIL (RCODE = 2) response for a DNS query so local
    /// clients fail fast rather than waiting for UDP retries when upstream DoH is unavailable.
    public static func makeServFailResponse(for query: Data) -> Data? {
        guard let header = parseHeader(query) else { return nil }

        // Preserve QR=1, original Opcode (bits 11..14), original RD (bit 8), RA=1 (bit 7), RCODE=2 (SERVFAIL).
        let opcode = header.flags & 0x7800
        let rd = header.flags & 0x0100
        let responseFlags: UInt16 = 0x8000 | opcode | rd | 0x0080 | 0x0002

        // Echo the question section if we can cleanly find its end; otherwise return header-only SERVFAIL.
        let questionEnd = findQuestionSectionEnd(in: query, count: Int(header.questionCount))

        var response = Data(capacity: questionEnd ?? headerLength)
        appendUInt16(header.transactionID, to: &response)
        appendUInt16(responseFlags, to: &response)
        appendUInt16(questionEnd != nil ? header.questionCount : 0, to: &response)
        appendUInt16(0, to: &response) // ANCOUNT
        appendUInt16(0, to: &response) // NSCOUNT
        appendUInt16(0, to: &response) // ARCOUNT

        if let end = questionEnd, end > headerLength {
            response.append(query.subdata(in: headerLength..<end))
        }
        return response
    }

    /// Builds a minimal RFC 1035 DNS A-record query packet (used for DoH connectivity verification).
    public static func makeAQuery(domain: String, transactionID: UInt16 = 0x1A2B) -> Data {
        var data = Data()
        appendUInt16(transactionID, to: &data)
        appendUInt16(0x0100, to: &data) // Standard query, RD=1
        appendUInt16(1, to: &data)      // QDCOUNT = 1
        appendUInt16(0, to: &data)      // ANCOUNT = 0
        appendUInt16(0, to: &data)      // NSCOUNT = 0
        appendUInt16(0, to: &data)      // ARCOUNT = 0

        for label in domain.split(separator: ".") {
            let utf8 = Array(label.utf8)
            guard utf8.count <= 63 else { continue }
            data.append(UInt8(utf8.count))
            data.append(contentsOf: utf8)
        }
        data.append(0) // Root terminator
        appendUInt16(1, to: &data) // QTYPE = A
        appendUInt16(1, to: &data) // QCLASS = IN
        return data
    }

    private static func appendUInt16(_ value: UInt16, to data: inout Data) {
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private static func findQuestionSectionEnd(in packet: Data, count: Int) -> Int? {
        guard count > 0 else { return headerLength }
        return packet.withUnsafeBytes { raw -> Int? in
            let bytes = raw.bindMemory(to: UInt8.self)
            var offset = headerLength

            for _ in 0..<count {
                var guardSteps = 0
                while offset < bytes.count {
                    guardSteps += 1
                    if guardSteps > 128 { return nil }
                    let len = bytes[offset]
                    if len == 0 {
                        offset += 1
                        break
                    } else if (len & 0xC0) == 0xC0 {
                        // Compression pointer (2 bytes)
                        guard offset + 1 < bytes.count else { return nil }
                        offset += 2
                        break
                    } else if (len & 0xC0) != 0 {
                        return nil
                    } else {
                        offset += 1 + Int(len)
                    }
                }
                // QTYPE (2 bytes) + QCLASS (2 bytes)
                guard offset + 4 <= bytes.count else { return nil }
                offset += 4
            }
            return offset
        }
    }
}
