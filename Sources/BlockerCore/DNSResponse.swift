import Foundation

/// One resource record of a DNS answer, already turned into readable text.
public struct DNSRecord: Codable, Equatable, Sendable {
    /// Owner name (without trailing dot).
    public var name: String
    public var type: UInt16
    public var ttl: UInt32
    /// Readable value: IP address, target name, TXT text, or a short summary for other types.
    public var value: String

    public init(name: String, type: UInt16, ttl: UInt32, value: String) {
        self.name = name
        self.type = type
        self.ttl = ttl
        self.value = value
    }
}

/// DNS response codes (RFC 1035 / 6895), the common ones.
public enum DNSResponseCode {
    /// Mnemonic of an RCODE ("NOERROR", "NXDOMAIN", ...), or "RCODE n" for others.
    public static func name(_ code: UInt16) -> String {
        switch code {
        case 0: return "NOERROR"
        case 1: return "FORMERR"
        case 2: return "SERVFAIL"
        case 3: return "NXDOMAIN"
        case 4: return "NOTIMP"
        case 5: return "REFUSED"
        default: return "RCODE \(code)"
        }
    }
}

public extension DNSRecordType {
    static let ns: UInt16 = 2
    static let cname: UInt16 = 5
    static let soa: UInt16 = 6
    static let ptr: UInt16 = 12
    static let mx: UInt16 = 15
    static let txt: UInt16 = 16
    static let srv: UInt16 = 33
    static let svcb: UInt16 = 64

    /// Mnemonic of a record type ("A", "AAAA", "HTTPS", …), or "TYPEn".
    static func name(_ type: UInt16) -> String {
        switch type {
        case a: return "A"
        case ns: return "NS"
        case cname: return "CNAME"
        case soa: return "SOA"
        case ptr: return "PTR"
        case mx: return "MX"
        case txt: return "TXT"
        case aaaa: return "AAAA"
        case srv: return "SRV"
        case svcb: return "SVCB"
        case https: return "HTTPS"
        default: return "TYPE\(type)"
        }
    }
}

/// Read-only view of a DNS response: header flags and the answer section.
/// Authority and additional sections are skipped.
public struct DNSResponse: Equatable, Sendable {
    public let id: UInt16
    /// RCODE: the low 4 bits of the flags (extended RCODEs from EDNS are not combined).
    public let responseCode: UInt16
    /// TC bit: the answer did not fit in UDP and the client should retry over TCP.
    public let isTruncated: Bool
    public let answers: [DNSRecord]

    /// Parses the header and at most `maximumAnswers` answer records.
    ///
    /// Returns `nil` when the payload is shorter than a DNS header, is not a response (QR = 0)
    /// or has a malformed question section. A malformed or truncated *answer* does not fail the
    /// whole parse: the answers decoded so far are kept and the rest are dropped, because this
    /// view is used for diagnostics, not for forwarding.
    ///
    /// - Parameters:
    ///   - p: The DNS message (UDP payload).
    ///   - maximumAnswers: Upper bound on decoded records, to cap work and memory per response.
    public init?(payload p: [UInt8], maximumAnswers: Int = 16) {
        guard p.count >= 12 else { return nil }
        let flags = readBE16(p, 2)
        guard flags & 0x8000 != 0 else { return nil } // must be a response
        let questionCount = Int(readBE16(p, 4))
        let answerCount = Int(readBE16(p, 6))

        var index = 12
        for _ in 0..<questionCount {
            // Skip QNAME, then QTYPE + QCLASS (4 bytes).
            guard let (_, next) = Self.readName(p, at: index), next + 4 <= p.count else { return nil }
            index = next + 4
        }

        var answers: [DNSRecord] = []
        for _ in 0..<answerCount where answers.count < maximumAnswers {
            // Fixed part after the owner name: TYPE(2) CLASS(2) TTL(4) RDLENGTH(2).
            guard let (name, next) = Self.readName(p, at: index), next + 10 <= p.count else { break }
            let type = readBE16(p, next)
            let ttl = UInt32(readBE16(p, next + 4)) << 16 | UInt32(readBE16(p, next + 6))
            let length = Int(readBE16(p, next + 8))
            let start = next + 10
            guard start + length <= p.count else { break }
            answers.append(DNSRecord(name: name, type: type, ttl: ttl,
                                     value: Self.describe(type: type, message: p, start: start, length: length)))
            index = start + length
        }

        self.id = readBE16(p, 0)
        self.responseCode = flags & 0x000F
        self.isTruncated = flags & 0x0200 != 0
        self.answers = answers
    }

    // MARK: - Decoding helpers

    /// Reads a possibly compressed name (RFC 1035 §4.1.4).
    ///
    /// - Returns: The dotted name (empty for the root) and the index right after the name in
    ///   its original position, i.e. after the first pointer if one was followed, not after the
    ///   labels it pointed to. `nil` if the name runs past the end of the message, uses a
    ///   reserved label type, or follows more than 16 pointers (which also breaks pointer loops).
    static func readName(_ p: [UInt8], at start: Int) -> (String, Int)? {
        var labels: [String] = []
        var index = start
        var end: Int?
        var jumps = 0
        while true {
            guard index < p.count else { return nil }
            let length = Int(p[index])
            if length == 0 {
                index += 1
                break
            }
            if length & 0xC0 == 0xC0 {
                // Pointer: the low 6 bits of this byte and the next byte form a 14-bit offset
                // from the start of the message.
                guard index + 1 < p.count, jumps < 16 else { return nil }
                if end == nil { end = index + 2 }
                index = (length & 0x3F) << 8 | Int(p[index + 1])
                jumps += 1
                continue
            }
            guard length & 0xC0 == 0, index + 1 + length <= p.count else { return nil }
            labels.append(String(decoding: p[(index + 1)..<(index + 1 + length)], as: UTF8.self))
            index += 1 + length
        }
        return (labels.joined(separator: "."), end ?? index)
    }

    /// Turns RDATA into the readable text stored in `DNSRecord.value`.
    ///
    /// Needs the whole message (not just the RDATA) because names inside RDATA may be
    /// compressed pointers into earlier parts of the message. Unknown or malformed data is
    /// summarized as "`length` byte".
    static func describe(type: UInt16, message p: [UInt8], start: Int, length: Int) -> String {
        let rdata = Array(p[start..<(start + length)])
        switch type {
        case DNSRecordType.a where length == 4:
            return rdata.map(String.init).joined(separator: ".")
        case DNSRecordType.aaaa where length == 16:
            return Self.ipv6String(rdata)
        case DNSRecordType.cname, DNSRecordType.ns, DNSRecordType.ptr:
            return readName(p, at: start)?.0 ?? "\(length) byte"
        case DNSRecordType.mx where length > 2:
            // PREFERENCE(2) followed by the exchange name.
            let target = readName(p, at: start + 2)?.0 ?? "?"
            return "\(readBE16(p, start)) \(target)"
        case DNSRecordType.txt:
            // One or more length-prefixed character-strings, concatenated.
            var parts: [String] = []
            var i = 0
            while i < rdata.count {
                let n = Int(rdata[i])
                guard i + 1 + n <= rdata.count else { break }
                parts.append(String(decoding: rdata[(i + 1)..<(i + 1 + n)], as: UTF8.self))
                i += 1 + n
            }
            return parts.joined()
        case DNSRecordType.https, DNSRecordType.svcb:
            // SvcPriority(2) and TargetName (RFC 9460); SvcParams are not decoded.
            guard length >= 3, let (target, _) = readName(p, at: start + 2) else { return "\(length) byte" }
            let priority = readBE16(p, start)
            return "\(priority) \(target.isEmpty ? "." : target)"
        default:
            return "\(length) byte"
        }
    }

    /// RFC 5952 text form of an IPv6 address: lowercase hex without leading zeros, and the
    /// longest run of two or more zero groups (the first one on ties) replaced by "::".
    ///
    /// - Returns: An empty string if `bytes` is not exactly 16 bytes long.
    public static func ipv6String(_ bytes: [UInt8]) -> String {
        guard bytes.count == 16 else { return "" }
        let groups = stride(from: 0, to: 16, by: 2).map { UInt16(bytes[$0]) << 8 | UInt16(bytes[$0 + 1]) }
        var bestStart = -1, bestLength = 0, runStart = -1
        for (i, g) in groups.enumerated() {
            if g == 0 {
                if runStart < 0 { runStart = i }
                let length = i - runStart + 1
                if length > bestLength { bestStart = runStart; bestLength = length }
            } else {
                runStart = -1
            }
        }
        let hex = groups.map { String($0, radix: 16) }
        // RFC 5952 §4.2.2: a single zero group is never shortened to "::".
        guard bestLength >= 2 else { return hex.joined(separator: ":") }
        let head = hex[0..<bestStart].joined(separator: ":")
        let tail = hex[(bestStart + bestLength)...].joined(separator: ":")
        return head + "::" + tail
    }
}
