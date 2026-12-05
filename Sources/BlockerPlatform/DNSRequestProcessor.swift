import Foundation
import BlockerCore

/// Decides what to do with one IP packet read from the tunnel. Pure logic with no I/O, so it is
/// fully testable on macOS.
///
/// Data flow inside the extension:
/// ```
/// packetFlow → DNSTunnelCore.handle(packets:) → DNSRequestProcessor.process(_:)
///   .ignored  → counted and dropped
///   .blocked  → synthetic reply written straight back to the tunnel
///   .forward  → UDPUpstreamResolver → request.reply(with: response) → written to the tunnel
///   .resetTCP → TCP RST written back to the tunnel
/// ```
/// Only the fake DNS server addresses are routed into the tunnel, so almost every packet is a
/// DNS query; anything else is ignored.
///
/// DNS over TCP: a client retries over TCP after a truncated (TC) answer. The tunnel has no TCP
/// stack, so such segments are answered with a reset, which makes the client give up at once
/// instead of hanging until its timeout. The resolver already retries truncated answers over TCP
/// upstream, so clients rarely need TCP at all.
/// TODO: a real DNS-over-TCP responder inside the tunnel (minimal TCP state machine) is a later step.
public struct DNSRequestProcessor: Sendable {
    public enum Outcome: Equatable {
        /// Not a DNS query (e.g. another port or protocol, malformed IP): dropped.
        case ignored
        /// Blocked domain: `reply` is a complete IP packet to write back to the tunnel right away.
        case blocked(reply: UDPPacket, domain: String, reason: BlockReason, queryType: UInt16)
        /// To be forwarded to the upstream resolver; wrap the response with `request.reply(with:)`.
        /// `allowlisted` is true when an "always allow" rule let the query through.
        /// `query` is `nil` when the DNS payload could not be parsed; otherwise it provides the
        /// client's UDP size limit and the synthetic truncated and error responses.
        case forward(payload: [UInt8], request: UDPPacket, query: DNSQuery?, allowlisted: Bool)
        /// A TCP segment to port 53: `reply` is the complete IP packet of the RST to write back.
        /// Segments that must not be answered (RSTs, malformed ones) are `.ignored` instead.
        case resetTCP(reply: [UInt8])
    }

    public let filter: DomainFilter
    public let mode: BlockResponseMode

    /// The answer mode for a block with `reason`: names blocked by a built-in coverage set
    /// (`BuiltInDomainSet`, ids with the `"builtin."` prefix) always get NXDOMAIN, whatever the
    /// configured mode, because that is the signal Firefox's canary check and Apple's Private
    /// Relay network check expect; every other block uses `configured`.
    public static func mode(for reason: BlockReason, configured: BlockResponseMode) -> BlockResponseMode {
        if case .list(let id) = reason, BuiltInDomainSet.isBuiltIn(id: id) { return .nxdomain }
        return configured
    }

    public init(filter: DomainFilter, mode: BlockResponseMode) {
        self.filter = filter
        self.mode = mode
    }

    /// Classifies a raw IP packet.
    ///
    /// - Parameters:
    ///   - bytes: A complete IPv4 or IPv6 packet as read from the tunnel.
    ///   - now: Time used to evaluate list schedules; injectable for tests.
    /// - Returns: What the caller should do with the packet.
    public func process(_ bytes: [UInt8], now: Date = Date()) -> Outcome {
        switch IPPacket.ipProtocol(of: bytes) {
        case IPPacket.udp:
            break
        case IPPacket.tcp:
            guard let segment = TCPSegment(parsing: bytes), segment.destinationPort == 53,
                  let reset = segment.resetReply() else { return .ignored }
            return .resetTCP(reply: reset)
        default:
            return .ignored
        }
        guard let packet = UDPPacket(parsing: bytes), packet.destinationPort == 53 else { return .ignored }
        guard let query = DNSQuery(payload: packet.payload) else {
            // A query we cannot parse is forwarded untouched instead of being dropped: failing
            // open avoids breaking resolution for DNS features the parser does not understand.
            return .forward(payload: packet.payload, request: packet, query: nil, allowlisted: false)
        }
        let decision = filter.decide(query.name, at: now)
        if case .block(let reason) = decision {
            return .blocked(reply: packet.reply(with: query.blockedResponse(mode: Self.mode(for: reason, configured: mode))),
                            domain: query.name, reason: reason, queryType: query.type)
        }
        return .forward(payload: packet.payload, request: packet, query: query,
                        allowlisted: decision == .allowlisted)
    }
}
