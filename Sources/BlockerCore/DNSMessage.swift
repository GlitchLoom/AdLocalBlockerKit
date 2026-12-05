import Foundation

/// The identity of a DNS question: name, type and class (RFC 1035 §4.1.2).
///
/// Used to match an upstream answer to the query it belongs to and to recognize client
/// retransmissions. Two questions that differ only in ASCII letter case are equal, because DNS
/// names compare case-insensitively (RFC 4343).
public struct DNSQuestion: Hashable, Sendable {
    /// The name with ASCII letters lowercased and no trailing dot (empty for the root).
    /// Non-ASCII bytes are kept and decoded as UTF-8 (invalid sequences become U+FFFD), exactly
    /// like `DNSQuery.name`.
    public let name: String
    public let type: UInt16
    public let qclass: UInt16

    /// Creates a question. `name` is stored as given: callers comparing it with parsed
    /// questions should pass it lowercased and without a trailing dot.
    public init(name: String, type: UInt16, qclass: UInt16) {
        self.name = name
        self.type = type
        self.qclass = qclass
    }
}

/// Header-level helpers that work on any DNS message (query or response) without parsing it
/// fully. They are on the forwarding hot path: no allocations except the returned values.
public enum DNSMessage {
    /// The 16-bit transaction ID (bytes 0–1), or `nil` when the message is shorter than a
    /// DNS header (12 bytes).
    @inlinable
    public static func transactionID(_ message: [UInt8]) -> UInt16? {
        guard message.count >= 12 else { return nil }
        return UInt16(message[0]) << 8 | UInt16(message[1])
    }

    /// A copy of `message` with the transaction ID replaced by `id`.
    ///
    /// Never traps: a message shorter than a DNS header (12 bytes) is returned unchanged, so
    /// callers that need a valid result should check `transactionID(_:)` first.
    @inlinable
    public static func withTransactionID(_ message: [UInt8], _ id: UInt16) -> [UInt8] {
        guard message.count >= 12 else { return message }
        var copy = message
        copy[0] = UInt8(id >> 8)
        copy[1] = UInt8(id & 0xFF)
        return copy
    }

    /// `true` when the message has a full header with the QR bit set.
    @inlinable
    public static func isResponse(_ message: [UInt8]) -> Bool {
        message.count >= 12 && message[2] & 0x80 != 0
    }

    /// Maximum number of compression pointers followed while reading a name; also breaks
    /// pointer loops (same limit as `DNSResponse.readName`).
    static let maximumPointerJumps = 16

    /// The first question of a query or a response.
    ///
    /// The name may use compression pointers (legitimate in responses); they are followed at most
    /// 16 times. ASCII letters are lowercased. Returns `nil` when the message is shorter than a
    /// header, QDCOUNT is 0, the name runs past the end, uses a reserved label type, exceeds 255
    /// bytes, follows too many pointers, or QTYPE/QCLASS are missing.
    ///
    /// Allocation-light: the name is assembled in a stack buffer and only the returned `String`
    /// is allocated (and not even that for names up to 15 bytes).
    public static func firstQuestion(_ message: [UInt8]) -> DNSQuestion? {
        let p = message
        guard p.count >= 12, readBE16(p, 4) >= 1 else { return nil }

        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 255) { buffer -> DNSQuestion? in
            guard let (written, fieldsStart) = readLowercasedName(p, at: 12, into: buffer),
                  fieldsStart + 4 <= p.count else { return nil }
            let name = String(decoding: UnsafeBufferPointer(rebasing: buffer[0..<written]), as: UTF8.self)
            return DNSQuestion(name: name, type: readBE16(p, fieldsStart), qclass: readBE16(p, fieldsStart + 2))
        }
    }

    /// The target names of the CNAME records in the answer section of a response, in the order
    /// they appear (for a well-formed chain: from the queried name's alias towards the final
    /// canonical name).
    ///
    /// Used for CNAME uncloaking: each target can be checked with `DomainFilter.decide`. Names are
    /// ASCII-lowercased and have no trailing dot, like `DNSQuestion.name`; compression pointers are
    /// followed at most 16 times per name. Records of any other type (A, AAAA, HTTPS, DNAME, …)
    /// are skipped; DNAME synthesis is out of scope because resolvers also return the synthesized
    /// CNAME. Owner names are not checked against the chain.
    ///
    /// Every answer record is walked (independently of `DNSResponse`'s diagnostic cap), but at
    /// most `limit` targets are returned. The walk stops at the first malformed or truncated
    /// record and returns the targets read so far; it never traps. Returns `[]` for messages
    /// that are not responses (QR = 0), have a malformed question section, or for `limit <= 0`.
    /// Empty (root) targets are skipped.
    ///
    /// Cost: one pass over the message bytes; allocates only the result array and its strings.
    public static func cnameTargets(_ response: [UInt8], limit: Int = 16) -> [String] {
        let p = response
        guard limit > 0, isResponse(p) else { return [] }
        let questionCount = Int(readBE16(p, 4))
        let answerCount = Int(readBE16(p, 6))
        guard answerCount > 0 else { return [] }

        var index = 12
        for _ in 0..<questionCount {
            guard let next = skipName(p, at: index), next + 4 <= p.count else { return [] }
            index = next + 4
        }

        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 255) { buffer -> [String] in
            var targets: [String] = []
            for _ in 0..<answerCount {
                // Fixed part after the owner name: TYPE(2) CLASS(2) TTL(4) RDLENGTH(2).
                guard let next = skipName(p, at: index), next + 10 <= p.count else { break }
                let type = readBE16(p, next)
                let length = Int(readBE16(p, next + 8))
                let rdata = next + 10
                guard rdata + length <= p.count else { break }
                if type == DNSRecordType.cname {
                    // The target must lie inside RDATA (pointers may lead elsewhere).
                    guard let (written, end) = readLowercasedName(p, at: rdata, into: buffer),
                          end <= rdata + length else { break }
                    if written > 0 {
                        targets.append(String(decoding: UnsafeBufferPointer(rebasing: buffer[0..<written]),
                                              as: UTF8.self))
                        if targets.count >= limit { break }
                    }
                }
                index = rdata + length
            }
            return targets
        }
    }

    // MARK: - Name reading (internal)

    /// Reads a possibly compressed name at `start` into `buffer` (capacity at least 254),
    /// dotted, ASCII-lowercased, without trailing dot.
    ///
    /// - Returns: The number of bytes written and the index right after the name in its original
    ///   position (after the first pointer, if one was followed). `nil` if the name runs past the
    ///   end, uses a reserved label type, exceeds 255 wire bytes, or follows more than 16 pointers
    ///   (which also breaks pointer loops).
    static func readLowercasedName(_ p: [UInt8], at start: Int,
                                   into buffer: UnsafeMutableBufferPointer<UInt8>) -> (Int, Int)? {
        var written = 0
        var index = start
        var end: Int?      // offset right after the name in its original position
        var jumps = 0
        while true {
            guard index >= 0, index < p.count else { return nil }
            let length = Int(p[index])
            if length == 0 {
                index += 1
                break
            }
            switch length & 0xC0 {
            case 0xC0:
                guard index + 1 < p.count, jumps < maximumPointerJumps else { return nil }
                if end == nil { end = index + 2 }
                index = (length & 0x3F) << 8 | Int(p[index + 1])
                jumps += 1
                continue
            case 0:
                break
            default:
                return nil // reserved label types 0b01 / 0b10
            }
            guard index + 1 + length <= p.count else { return nil }
            // Dotted text length: labels plus separators; the wire limit of 255 bytes
            // (RFC 1035 §2.3.4) bounds it to 254, so the buffer never overflows.
            let needed = written + (written > 0 ? 1 : 0) + length
            guard needed <= 254, needed <= buffer.count else { return nil }
            if written > 0 {
                buffer[written] = UInt8(ascii: ".")
                written += 1
            }
            for offset in (index + 1)...(index + length) {
                let byte = p[offset]
                buffer[written] = (byte >= 0x41 && byte <= 0x5A) ? byte | 0x20 : byte
                written += 1
            }
            index += 1 + length
        }
        return (written, end ?? index)
    }

    /// The index right after the name at `start` without decoding it: labels are skipped and a
    /// compression pointer ends the name (it is not followed). `nil` if the name runs past the
    /// end or uses a reserved label type.
    static func skipName(_ p: [UInt8], at start: Int) -> Int? {
        var index = start
        while true {
            guard index < p.count else { return nil }
            let length = Int(p[index])
            switch length & 0xC0 {
            case 0xC0:
                return index + 1 < p.count ? index + 2 : nil
            case 0:
                if length == 0 { return index + 1 }
                index += 1 + length
            default:
                return nil
            }
        }
    }

    /// `string` with ASCII letters lowercased; returns `string` itself (no allocation) when it
    /// has no uppercase ASCII letter.
    static func asciiLowercased(_ string: String) -> String {
        guard string.utf8.contains(where: { $0 >= 0x41 && $0 <= 0x5A }) else { return string }
        return String(decoding: string.utf8.map { ($0 >= 0x41 && $0 <= 0x5A) ? $0 | 0x20 : $0 }, as: UTF8.self)
    }
}

public extension DNSQuery {
    /// The first question as a `DNSQuestion` (ASCII-lowercased name), built from the fields
    /// already parsed: equal to `DNSMessage.firstQuestion(_:)` of the same payload.
    var question: DNSQuestion {
        DNSQuestion(name: DNSMessage.asciiLowercased(name), type: type, qclass: qclass)
    }
}
