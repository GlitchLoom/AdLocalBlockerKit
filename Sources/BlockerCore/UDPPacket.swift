import Foundation

/// A UDP datagram encapsulated in IPv4 or IPv6, as delivered by `NEPacketFlow` (raw IP
/// packets, no link-layer header).
///
/// Only the fields needed to answer DNS are kept; everything else (TTL, DSCP, flow label, ...)
/// is dropped on parsing and regenerated with fixed values by `serialized()`.
///
/// Header offsets used (RFC 791, RFC 8200, RFC 768):
/// ```
/// IPv4: [0] version(4 bits) | IHL(4 bits, in 32-bit words)   [2..4) total length
///       [6..8) flags(3 bits) | fragment offset(13 bits)       [9] protocol (17 = UDP)
///       [10..12) header checksum   [12..16) source   [16..20) destination
/// IPv6: [0] version(4 bits) ...   [4..6) payload length   [6] next header   [7] hop limit
///       [8..24) source   [24..40) destination   (fixed 40-byte header)
/// UDP:  [0..2) source port   [2..4) destination port   [4..6) length (header + data)
///       [6..8) checksum
/// ```
public struct UDPPacket: Equatable, Sendable {
    public enum Version: Equatable, Sendable { case v4, v6 }

    public var version: Version
    public var source: [UInt8]       // 4 or 16 bytes
    public var destination: [UInt8]  // 4 or 16 bytes
    public var sourcePort: UInt16
    public var destinationPort: UInt16
    public var payload: [UInt8]

    public init(version: Version, source: [UInt8], destination: [UInt8], sourcePort: UInt16, destinationPort: UInt16, payload: [UInt8]) {
        self.version = version
        self.source = source
        self.destination = destination
        self.sourcePort = sourcePort
        self.destinationPort = destinationPort
        self.payload = payload
    }

    /// Parses a raw IP packet.
    ///
    /// Returns `nil` for anything that is not a complete UDP datagram (TCP and other protocols,
    /// IPv4 fragments, IPv6 extension headers, truncated packets). Checksums are not verified:
    /// packets come from the local stack through the tunnel, not from the wire. Bytes beyond the
    /// IP or UDP length fields (padding) are ignored.
    public init?(parsing p: [UInt8]) {
        guard let first = p.first else { return nil }
        let version: Version
        let source: [UInt8]
        let destination: [UInt8]
        let udpStart: Int
        let ipEnd: Int

        switch first >> 4 { // IP version is the high nibble of the first byte
        case 4:
            guard p.count >= 28 else { return nil }                   // minimal IPv4 + UDP headers
            let headerLength = Int(first & 0x0F) * 4                  // IHL counts 32-bit words
            let totalLength = Int(readBE16(p, 2))
            guard headerLength >= 20, totalLength >= headerLength + 8, totalLength <= p.count else { return nil }
            guard p[9] == 17 else { return nil }                      // UDP
            // 0x3FFF = More Fragments bit + 13-bit fragment offset; Don't Fragment is allowed.
            guard readBE16(p, 6) & 0x3FFF == 0 else { return nil }    // no fragments
            version = .v4
            source = Array(p[12..<16])
            destination = Array(p[16..<20])
            udpStart = headerLength
            ipEnd = totalLength
        case 6:
            guard p.count >= 48 else { return nil }                   // IPv6 header + UDP header
            // Extension headers are not walked: a packet that has them is rejected here.
            guard p[6] == 17 else { return nil }                      // next header = UDP
            let end = 40 + Int(readBE16(p, 4))                        // payload length excludes the fixed header
            guard end >= 48, end <= p.count else { return nil }
            version = .v6
            source = Array(p[8..<24])
            destination = Array(p[24..<40])
            udpStart = 40
            ipEnd = end
        default:
            return nil
        }

        let udpLength = Int(readBE16(p, udpStart + 4))
        guard udpLength >= 8, udpStart + udpLength <= ipEnd else { return nil }

        self.version = version
        self.source = source
        self.destination = destination
        self.sourcePort = readBE16(p, udpStart)
        self.destinationPort = readBE16(p, udpStart + 2)
        self.payload = Array(p[(udpStart + 8)..<(udpStart + udpLength)])
    }

    /// Builds the reply packet: same IP version, addresses and ports swapped, new payload.
    public func reply(with payload: [UInt8]) -> UDPPacket {
        UDPPacket(version: version, source: destination, destination: source,
                  sourcePort: destinationPort, destinationPort: sourcePort, payload: payload)
    }

    /// Serializes the packet as a raw IP packet ready for `NEPacketFlow.writePackets`.
    ///
    /// The UDP checksum is always computed (it is mandatory over IPv6), using the pseudo-header
    /// of the respective IP version. IPv4 packets get a 20-byte header without options,
    /// Don't Fragment set, TTL 64 and a valid header checksum; IPv6 packets get traffic class
    /// and flow label 0 and hop limit 64.
    ///
    /// - Note: The payload must fit in a single datagram (lengths are 16-bit); larger DNS
    ///   answers are expected to have been truncated by the resolver (TC bit).
    public func serialized() -> [UInt8] {
        let udpLength = 8 + payload.count
        var udp = [UInt8]()
        udp.reserveCapacity(udpLength)
        appendBE16(&udp, sourcePort)
        appendBE16(&udp, destinationPort)
        appendBE16(&udp, UInt16(udpLength))
        appendBE16(&udp, 0)                          // checksum placeholder, filled in below
        udp.append(contentsOf: payload)

        // Pseudo-header for the UDP checksum: IPv4 (RFC 768) is src, dst, zero, protocol,
        // UDP length (16 bits); IPv6 (RFC 8200 §8.1) is src, dst, UDP length (32 bits),
        // three zero bytes, next header.
        var pseudo = [UInt8]()
        pseudo.append(contentsOf: source)
        pseudo.append(contentsOf: destination)
        switch version {
        case .v4:
            pseudo.append(0)
            pseudo.append(17)
            appendBE16(&pseudo, UInt16(udpLength))
        case .v6:
            appendBE32(&pseudo, UInt32(udpLength))
            pseudo.append(contentsOf: [0, 0, 0, 17])
        }
        var checksum = InternetChecksum.finish(InternetChecksum.accumulate(udp, into: InternetChecksum.accumulate(pseudo)))
        // A computed 0 is sent as 0xFFFF: in UDP a zero checksum means "no checksum".
        if checksum == 0 { checksum = 0xFFFF }
        udp[6] = UInt8(checksum >> 8)
        udp[7] = UInt8(checksum & 0xFF)

        var out = [UInt8]()
        switch version {
        case .v4:
            out.reserveCapacity(20 + udpLength)
            out.append(0x45)                         // version 4, IHL 5 (20 bytes)
            out.append(0)                            // DSCP/ECN
            appendBE16(&out, UInt16(20 + udpLength)) // total length
            appendBE16(&out, 0)                      // identification
            appendBE16(&out, 0x4000)                 // Don't Fragment
            out.append(64)                           // TTL
            out.append(17)                           // UDP
            appendBE16(&out, 0)                      // checksum (computed below)
            out.append(contentsOf: source)
            out.append(contentsOf: destination)
            let headerChecksum = InternetChecksum.checksum(out)
            out[10] = UInt8(headerChecksum >> 8)
            out[11] = UInt8(headerChecksum & 0xFF)
        case .v6:
            out.reserveCapacity(40 + udpLength)
            out.append(contentsOf: [0x60, 0, 0, 0])  // version 6, traffic class 0, flow label 0
            appendBE16(&out, UInt16(udpLength))      // payload length
            out.append(17)                           // next header
            out.append(64)                           // hop limit
            out.append(contentsOf: source)
            out.append(contentsOf: destination)
        }
        out.append(contentsOf: udp)
        return out
    }
}
