import Foundation

/// How to answer a query for a blocked domain.
public enum BlockResponseMode: String, Codable, CaseIterable, Sendable {
    /// A → `0.0.0.0`, AAAA → `::`, any other type → NOERROR with no answers ("NODATA").
    /// This is the most common choice: many apps do not retry, whereas some treat NXDOMAIN
    /// as a transient failure and keep re-querying.
    case nullIP
    /// NXDOMAIN ("name does not exist") for every query type.
    case nxdomain
}

/// DNS resource record type codes (RFC 1035, RFC 3596, RFC 9460).
/// More constants and `name(_:)` are defined in `DNSResponse.swift`.
public enum DNSRecordType {
    public static let a: UInt16 = 1
    public static let aaaa: UInt16 = 28
    public static let https: UInt16 = 65
}

/// The first question of a DNS query (RFC 1035 §4.1). That is all we need to decide whether to
/// block: in practice clients always send exactly one question.
///
/// DNS header layout (12 bytes, big endian):
/// ```
/// [0..2)   ID
/// [2..4)   flags: QR(15) opcode(14-11) AA(10) TC(9) RD(8) RA(7) Z(6-4) RCODE(3-0)
/// [4..6)   QDCOUNT   [6..8) ANCOUNT   [8..10) NSCOUNT   [10..12) ARCOUNT
/// [12..)   question: QNAME (length-prefixed labels, 0-terminated), QTYPE, QCLASS
/// ```
public struct DNSQuery: Equatable, Sendable {
    public let id: UInt16
    public let flags: UInt16
    /// The name as it appears in the query (no trailing dot, not normalized: case is preserved).
    public let name: String
    public let type: UInt16
    public let qclass: UInt16

    /// Raw bytes of the first question (QNAME + QTYPE + QCLASS), echoed back verbatim in
    /// synthesized responses as RFC 1035 requires.
    private let questionSection: [UInt8]

    /// Parses the header and the first question of a DNS message.
    ///
    /// Returns `nil` when the message is shorter than a header, is a response (QR set), has no
    /// question, uses a compression pointer in the question name (never legitimate in a query),
    /// exceeds the 255-byte name limit, or is truncated. Any further sections (e.g. an EDNS
    /// OPT record in ARCOUNT) are ignored.
    public init?(payload p: [UInt8]) {
        guard p.count >= 12 else { return nil }
        let flags = readBE16(p, 2)
        guard flags & 0x8000 == 0 else { return nil } // must be a query (QR = 0)
        guard readBE16(p, 4) >= 1 else { return nil } // at least one question

        var index = 12
        var labels: [String] = []
        var nameLength = 0
        while true {
            guard index < p.count else { return nil }
            let length = Int(p[index])
            if length == 0 { index += 1; break }
            // The top two bits mark a pointer (0b11) or reserved label types: none of them
            // belong in a query's question.
            guard length & 0xC0 == 0 else { return nil }
            guard index + 1 + length <= p.count else { return nil }
            nameLength += length + 1
            guard nameLength <= 255 else { return nil }
            labels.append(String(decoding: p[(index + 1)..<(index + 1 + length)], as: UTF8.self))
            index += 1 + length
        }
        guard index + 4 <= p.count else { return nil } // QTYPE + QCLASS

        self.id = readBE16(p, 0)
        self.flags = flags
        self.name = labels.joined(separator: ".")
        self.type = readBE16(p, index)
        self.qclass = readBE16(p, index + 2)
        self.questionSection = Array(p[12..<(index + 4)])
    }

    /// Builds a synthetic response for a blocked domain.
    ///
    /// The response echoes the query's ID and question. With `.nullIP`, A/AAAA queries of class
    /// IN get one unspecified-address answer (TTL 60 s, so unblocking takes effect quickly);
    /// every other case gets no answer records. Additional records from the query (such as
    /// EDNS OPT) are not echoed: ARCOUNT is 0.
    ///
    /// - Returns: The DNS payload, ready to be wrapped with `UDPPacket.reply(with:)`.
    public func blockedResponse(mode: BlockResponseMode) -> [UInt8] {
        let isAddressQuery = (type == DNSRecordType.a || type == DNSRecordType.aaaa) && qclass == 1
        let includeAnswer = mode == .nullIP && isAddressQuery
        let rcode: UInt16 = mode == .nxdomain ? 3 : 0

        // QR=1, opcode (0x7800) and RD (0x0100) copied from the query, RA=1 (0x0080), RCODE.
        let responseFlags: UInt16 = 0x8000 | (flags & 0x7800) | (flags & 0x0100) | 0x0080 | rcode

        var out = [UInt8]()
        appendBE16(&out, id)
        appendBE16(&out, responseFlags)
        appendBE16(&out, 1)                       // QDCOUNT
        appendBE16(&out, includeAnswer ? 1 : 0)   // ANCOUNT
        appendBE16(&out, 0)                       // NSCOUNT
        appendBE16(&out, 0)                       // ARCOUNT
        out.append(contentsOf: questionSection)

        if includeAnswer {
            out.append(contentsOf: [0xC0, 0x0C])  // compression pointer to the question name at offset 12
            appendBE16(&out, type)
            appendBE16(&out, 1)                   // IN
            appendBE32(&out, 60)                  // TTL
            let rdata = [UInt8](repeating: 0, count: type == DNSRecordType.a ? 4 : 16)
            appendBE16(&out, UInt16(rdata.count))
            out.append(contentsOf: rdata)
        }
        return out
    }
}
