import Foundation

// Internal helpers for the big-endian ("network byte order") fields used by IP, UDP and DNS.
// Callers are responsible for bounds checking: these functions trap on out-of-range offsets.

/// Reads a big-endian `UInt16` at `offset` (requires `offset + 1 < bytes.count`).
@inline(__always)
func readBE16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
    UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
}

/// Appends `value` in big-endian order (2 bytes).
@inline(__always)
func appendBE16(_ bytes: inout [UInt8], _ value: UInt16) {
    bytes.append(UInt8(value >> 8))
    bytes.append(UInt8(value & 0xFF))
}

/// Appends `value` in big-endian order (4 bytes).
@inline(__always)
func appendBE32(_ bytes: inout [UInt8], _ value: UInt32) {
    bytes.append(UInt8((value >> 24) & 0xFF))
    bytes.append(UInt8((value >> 16) & 0xFF))
    bytes.append(UInt8((value >> 8) & 0xFF))
    bytes.append(UInt8(value & 0xFF))
}

/// Internet checksum (RFC 1071): the one's complement of the one's-complement sum of all
/// 16-bit big-endian words.
///
/// Split into `accumulate` and `finish` so that several buffers (e.g. the UDP pseudo-header and
/// the UDP datagram) can be summed without concatenating them first. A received header that
/// includes its checksum field verifies correctly when `checksum` returns 0.
enum InternetChecksum {
    /// Adds the 16-bit words of `bytes` to `initial` without folding carries.
    ///
    /// A `UInt64` accumulator cannot overflow for any realistic packet size, so the carries can
    /// be folded once at the end. An odd trailing byte is padded with a zero low byte, as the
    /// RFC requires. When chaining buffers, every buffer except the last must have even length.
    static func accumulate(_ bytes: [UInt8], into initial: UInt64 = 0) -> UInt64 {
        var sum = initial
        var i = 0
        while i + 1 < bytes.count {
            sum += UInt64(bytes[i]) << 8 | UInt64(bytes[i + 1])
            i += 2
        }
        if i < bytes.count { sum += UInt64(bytes[i]) << 8 }
        return sum
    }

    /// Folds the carries back into 16 bits (end-around carry) and returns the complement.
    static func finish(_ sum: UInt64) -> UInt16 {
        var s = sum
        while s >> 16 != 0 { s = (s & 0xFFFF) + (s >> 16) }
        return ~UInt16(s)
    }

    /// Checksum of a single buffer.
    static func checksum(_ bytes: [UInt8]) -> UInt16 {
        finish(accumulate(bytes))
    }
}

/// Reads a big-endian `UInt32` at `offset` (requires `offset + 3 < bytes.count`).
@inline(__always)
func readBE32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
    UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16
        | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
}

/// Shared IP-layer serialization used by `UDPPacket` and `TCPSegment`.
enum IPSerialization {
    /// Checksum of a transport segment (UDP or TCP) whose checksum field is still 0, over the
    /// pseudo-header of its IP version: IPv4 (RFC 768 / RFC 9293 §3.1) is src, dst, zero,
    /// protocol, length (16 bits); IPv6 (RFC 8200 §8.1) is src, dst, length (32 bits), three
    /// zero bytes, next header.
    static func transportChecksum(_ segment: [UInt8], version: UDPPacket.Version,
                                  source: [UInt8], destination: [UInt8], protocolNumber: UInt8) -> UInt16 {
        var pseudo = [UInt8]()
        pseudo.reserveCapacity(40)
        pseudo.append(contentsOf: source)
        pseudo.append(contentsOf: destination)
        switch version {
        case .v4:
            pseudo.append(0)
            pseudo.append(protocolNumber)
            appendBE16(&pseudo, UInt16(segment.count))
        case .v6:
            appendBE32(&pseudo, UInt32(segment.count))
            pseudo.append(contentsOf: [0, 0, 0, protocolNumber])
        }
        return InternetChecksum.finish(InternetChecksum.accumulate(segment, into: InternetChecksum.accumulate(pseudo)))
    }

    /// Prepends an IP header to an already checksummed transport segment.
    ///
    /// IPv4 gets a 20-byte header without options, Don't Fragment set, TTL 64 and a valid
    /// header checksum; IPv6 gets traffic class and flow label 0 and hop limit 64.
    static func wrap(_ segment: [UInt8], version: UDPPacket.Version,
                     source: [UInt8], destination: [UInt8], protocolNumber: UInt8) -> [UInt8] {
        var out = [UInt8]()
        switch version {
        case .v4:
            out.reserveCapacity(20 + segment.count)
            out.append(0x45)                              // version 4, IHL 5 (20 bytes)
            out.append(0)                                 // DSCP/ECN
            appendBE16(&out, UInt16(20 + segment.count))  // total length
            appendBE16(&out, 0)                           // identification
            appendBE16(&out, 0x4000)                      // Don't Fragment
            out.append(64)                                // TTL
            out.append(protocolNumber)
            appendBE16(&out, 0)                           // checksum (computed below)
            out.append(contentsOf: source)
            out.append(contentsOf: destination)
            let headerChecksum = InternetChecksum.checksum(out)
            out[10] = UInt8(headerChecksum >> 8)
            out[11] = UInt8(headerChecksum & 0xFF)
        case .v6:
            out.reserveCapacity(40 + segment.count)
            out.append(contentsOf: [0x60, 0, 0, 0])       // version 6, traffic class 0, flow label 0
            appendBE16(&out, UInt16(segment.count))       // payload length
            out.append(protocolNumber)                    // next header
            out.append(64)                                // hop limit
            out.append(contentsOf: source)
            out.append(contentsOf: destination)
        }
        out.append(contentsOf: segment)
        return out
    }
}

/// Cheap inspection of raw IP packets, to dispatch them before full parsing.
public enum IPPacket {
    /// IP protocol number of TCP.
    public static let tcp: UInt8 = 6
    /// IP protocol number of UDP.
    public static let udp: UInt8 = 17

    /// The transport protocol number of a raw IP packet: the IPv4 `protocol` field or the IPv6
    /// fixed header's `next header` field (extension headers are not walked, so an IPv6 packet
    /// with them reports the first extension header's number).
    ///
    /// Returns `nil` when the packet is shorter than the fixed IP header or the version is
    /// neither 4 nor 6. Nothing else is validated: use `UDPPacket(parsing:)` or
    /// `TCPSegment(parsing:)` for that.
    public static func ipProtocol(of packet: [UInt8]) -> UInt8? {
        guard let first = packet.first else { return nil }
        switch first >> 4 {
        case 4: return packet.count >= 20 ? packet[9] : nil
        case 6: return packet.count >= 40 ? packet[6] : nil
        default: return nil
        }
    }
}
