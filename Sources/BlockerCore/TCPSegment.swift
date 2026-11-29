import Foundation

/// A TCP segment encapsulated in IPv4 or IPv6, as delivered by `NEPacketFlow`.
///
/// The tunnel does not implement TCP: segments are parsed only so that they can be answered
/// with a reset (`resetReply()`), which makes a client falling back to DNS over TCP fail at
/// once instead of waiting for a timeout. Only header fields are kept; the payload itself is
/// not copied.
///
/// TCP header offsets used (RFC 9293 §3.1):
/// ```
/// [0..2) source port   [2..4) destination port   [4..8) sequence number
/// [8..12) acknowledgment number   [12] data offset (high 4 bits, in 32-bit words)
/// [13] flags: CWR ECE URG ACK PSH RST SYN FIN   [14..16) window   [16..18) checksum
/// [18..20) urgent pointer
/// ```
/// IP header limits are the same as `UDPPacket`: IPv4 without fragments (IHL respected),
/// IPv6 with the fixed header only (next header must be 6).
public struct TCPSegment: Equatable, Sendable {
    public typealias Version = UDPPacket.Version

    /// TCP control bits (byte 13 of the header).
    public struct Flags: OptionSet, Equatable, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }

        public static let fin = Flags(rawValue: 0x01)
        public static let syn = Flags(rawValue: 0x02)
        public static let rst = Flags(rawValue: 0x04)
        public static let psh = Flags(rawValue: 0x08)
        public static let ack = Flags(rawValue: 0x10)
    }

    public let version: Version
    public let source: [UInt8]       // 4 or 16 bytes
    public let destination: [UInt8]  // 4 or 16 bytes
    public let sourcePort: UInt16
    public let destinationPort: UInt16
    public let sequenceNumber: UInt32
    public let acknowledgmentNumber: UInt32
    public let flags: Flags
    /// Bytes of TCP data after the header and its options (data offset respected).
    public let payloadLength: Int

    /// Parses a raw IP packet.
    ///
    /// Returns `nil` for anything that is not a complete TCP segment: other protocols, IPv4
    /// fragments, IPv6 extension headers, a data offset below 5 words or beyond the packet,
    /// truncated packets. Checksums are not verified. Bytes beyond the IP length are ignored.
    public init?(parsing p: [UInt8]) {
        guard let first = p.first else { return nil }
        let version: Version
        let tcpStart: Int
        let ipEnd: Int

        switch first >> 4 {
        case 4:
            guard p.count >= 40 else { return nil }                   // minimal IPv4 + TCP headers
            let headerLength = Int(first & 0x0F) * 4
            let totalLength = Int(readBE16(p, 2))
            guard headerLength >= 20, totalLength >= headerLength + 20, totalLength <= p.count else { return nil }
            guard p[9] == IPPacket.tcp else { return nil }
            guard readBE16(p, 6) & 0x3FFF == 0 else { return nil }    // no fragments (DF allowed)
            version = .v4
            tcpStart = headerLength
            ipEnd = totalLength
        case 6:
            guard p.count >= 60 else { return nil }                   // IPv6 header + TCP header
            guard p[6] == IPPacket.tcp else { return nil }
            let end = 40 + Int(readBE16(p, 4))
            guard end >= 60, end <= p.count else { return nil }
            version = .v6
            tcpStart = 40
            ipEnd = end
        default:
            return nil
        }

        let dataOffset = Int(p[tcpStart + 12] >> 4) * 4
        guard dataOffset >= 20, tcpStart + dataOffset <= ipEnd else { return nil }

        self.version = version
        if version == .v4 {
            self.source = Array(p[12..<16])
            self.destination = Array(p[16..<20])
        } else {
            self.source = Array(p[8..<24])
            self.destination = Array(p[24..<40])
        }
        self.sourcePort = readBE16(p, tcpStart)
        self.destinationPort = readBE16(p, tcpStart + 2)
        self.sequenceNumber = readBE32(p, tcpStart + 4)
        self.acknowledgmentNumber = readBE32(p, tcpStart + 8)
        self.flags = Flags(rawValue: p[tcpStart + 13])
        self.payloadLength = ipEnd - tcpStart - dataOffset
    }

    /// Builds the raw IP packet of a reset answering this segment (RFC 9293 §3.10.7.1).
    ///
    /// - If this segment has RST set, returns `nil` (a reset is never answered).
    /// - If it has ACK, the reply is RST with `seq = acknowledgmentNumber` and no ACK.
    /// - Otherwise the reply is RST|ACK with `seq = 0` and
    ///   `ack = sequenceNumber + payloadLength (+1 for SYN) (+1 for FIN)`, modulo 2^32.
    ///
    /// Addresses and ports are swapped; the TCP header has no options and window 0. The IPv4
    /// header checksum and the TCP checksum (over the pseudo-header, protocol 6) are valid.
    public func resetReply() -> [UInt8]? {
        if flags.contains(.rst) { return nil }

        let seq: UInt32
        let ack: UInt32
        let replyFlags: Flags
        if flags.contains(.ack) {
            seq = acknowledgmentNumber
            ack = 0
            replyFlags = .rst
        } else {
            var length = UInt32(truncatingIfNeeded: payloadLength)
            if flags.contains(.syn) { length &+= 1 }
            if flags.contains(.fin) { length &+= 1 }
            seq = 0
            ack = sequenceNumber &+ length
            replyFlags = [.rst, .ack]
        }

        var tcp = [UInt8]()
        tcp.reserveCapacity(20)
        appendBE16(&tcp, destinationPort)
        appendBE16(&tcp, sourcePort)
        appendBE32(&tcp, seq)
        appendBE32(&tcp, ack)
        tcp.append(0x50)                  // data offset 5 words, no options
        tcp.append(replyFlags.rawValue)
        appendBE16(&tcp, 0)               // window
        appendBE16(&tcp, 0)               // checksum placeholder
        appendBE16(&tcp, 0)               // urgent pointer

        let checksum = IPSerialization.transportChecksum(tcp, version: version, source: destination,
                                                         destination: source, protocolNumber: IPPacket.tcp)
        tcp[16] = UInt8(checksum >> 8)
        tcp[17] = UInt8(checksum & 0xFF)
        return IPSerialization.wrap(tcp, version: version, source: destination,
                                    destination: source, protocolNumber: IPPacket.tcp)
    }
}
