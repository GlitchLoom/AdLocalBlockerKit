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
    /// The requestor's UDP payload size advertised by an EDNS OPT record (RFC 6891 §6.1.2):
    /// the CLASS field of the first record of type 41 with the root owner name found in the
    /// additional section. `nil` when there is no OPT record or the sections after the first
    /// question cannot be walked. The raw value is kept (it may be below 512).
    public let ednsUDPPayloadSize: Int?

    /// Raw bytes of the first question (QNAME + QTYPE + QCLASS), echoed back verbatim in
    /// synthesized responses as RFC 1035 requires.
    private let questionSection: [UInt8]

    /// Parses the header and the first question of a DNS message.
    ///
    /// Returns `nil` when the message is shorter than a header, is a response (QR set), has no
    /// question, uses a compression pointer in the question name (never legitimate in a query),
    /// exceeds the 255-byte name limit, or is truncated. The remaining sections are only walked,
    /// leniently, to find an EDNS OPT record: a malformed tail sets `ednsUDPPayloadSize` to
    /// `nil` but never fails the parse.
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
        self.ednsUDPPayloadSize = Self.findEDNSPayloadSize(p, afterFirstQuestion: index + 4)
    }

    /// The largest DNS response, in bytes, this client accepts over UDP: the EDNS payload size,
    /// or 512 without EDNS. Values below 512 count as 512 (RFC 6891 §6.2.5).
    public var maxUDPResponseSize: Int {
        max(512, ednsUDPPayloadSize ?? 512)
    }

    /// Walks the remaining questions and the answer, authority and additional records, and
    /// returns the CLASS of the first OPT record in the additional section. Returns `nil` on
    /// any bounds violation. Every record consumes at least 11 bytes, so the walk is bounded
    /// by the payload length whatever the counts say. No allocations.
    private static func findEDNSPayloadSize(_ p: [UInt8], afterFirstQuestion start: Int) -> Int? {
        let questions = Int(readBE16(p, 4))
        let answers = Int(readBE16(p, 6))
        let authorities = Int(readBE16(p, 8))
        let additionals = Int(readBE16(p, 10))
        guard additionals > 0 else { return nil }

        var index = start
        for _ in 1..<questions {
            guard let end = skipName(p, from: index), end + 4 <= p.count else { return nil }
            index = end + 4
        }
        let total = answers + authorities + additionals
        for record in 0..<total {
            let isRootOwner = index < p.count && p[index] == 0
            guard let nameEnd = skipName(p, from: index), nameEnd + 10 <= p.count else { return nil }
            let type = readBE16(p, nameEnd)
            let rdLength = Int(readBE16(p, nameEnd + 8))
            if record >= answers + authorities, type == 41, isRootOwner {
                return Int(readBE16(p, nameEnd + 2))
            }
            index = nameEnd + 10 + rdLength
            guard index <= p.count else { return nil }
        }
        return nil
    }

    /// Returns the offset just past an encoded name starting at `index` (labels ending with a
    /// zero byte, or a 2-byte compression pointer). Pointers are not followed: the length of a
    /// name in the message does not depend on their target. `nil` when out of bounds or a
    /// reserved label type (0b01 / 0b10) is found.
    private static func skipName(_ p: [UInt8], from start: Int) -> Int? {
        var index = start
        while index < p.count {
            let length = Int(p[index])
            switch length & 0xC0 {
            case 0:
                if length == 0 { return index + 1 }
                index += 1 + length
            case 0xC0:
                return index + 2 <= p.count ? index + 2 : nil
            default:
                return nil
            }
        }
        return nil
    }

    /// Builds a synthetic response with the given RCODE and no records (e.g. SERVFAIL = 2,
    /// which the tunnel sends when it is overloaded).
    ///
    /// Same ID and echoed question as `blockedResponse(mode:)`; flags copy opcode and RD, set
    /// QR and RA; ANCOUNT, NSCOUNT and ARCOUNT are 0. Only the low 4 bits of `rcode` are used.
    public func errorResponse(rcode: UInt8) -> [UInt8] {
        emptyResponse(extraFlags: UInt16(rcode & 0x0F))
    }

    /// Builds a NOERROR response with the TC bit set and no records, telling the client that the
    /// answer did not fit in UDP and that it should retry over TCP (RFC 1035 §4.2.1, RFC 7766).
    public func truncatedResponse() -> [UInt8] {
        emptyResponse(extraFlags: 0x0200)
    }

    /// Header (QDCOUNT = 1, other counts 0) plus the echoed question.
    private func emptyResponse(extraFlags: UInt16) -> [UInt8] {
        let responseFlags: UInt16 = 0x8000 | (flags & 0x7800) | (flags & 0x0100) | 0x0080 | extraFlags
        var out = [UInt8]()
        out.reserveCapacity(12 + questionSection.count)
        appendBE16(&out, id)
        appendBE16(&out, responseFlags)
        appendBE16(&out, 1)  // QDCOUNT
        appendBE16(&out, 0)  // ANCOUNT
        appendBE16(&out, 0)  // NSCOUNT
        appendBE16(&out, 0)  // ARCOUNT
        out.append(contentsOf: questionSection)
        return out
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
