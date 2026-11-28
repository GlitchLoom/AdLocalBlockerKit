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
/// ```
/// Only the fake DNS server addresses are routed into the tunnel, so almost every packet is a
/// DNS query; anything else is ignored.
public struct DNSRequestProcessor: Sendable {
    public enum Outcome: Equatable {
        /// Not a UDP DNS query (e.g. another port, TCP, malformed IP): dropped.
        case ignored
        /// Blocked domain: `reply` is a complete IP packet to write back to the tunnel right away.
        case blocked(reply: UDPPacket, domain: String, reason: BlockReason, queryType: UInt16)
        /// To be forwarded to the upstream resolver; wrap the response with `request.reply(with:)`.
        /// `allowlisted` is true when an "always allow" rule let the query through.
        /// `domain` is `nil` when the DNS payload could not be parsed.
        case forward(payload: [UInt8], request: UDPPacket, domain: String?, queryType: UInt16, allowlisted: Bool)
    }

    public let filter: DomainFilter
    public let mode: BlockResponseMode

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
        guard let packet = UDPPacket(parsing: bytes), packet.destinationPort == 53 else { return .ignored }
        guard let query = DNSQuery(payload: packet.payload) else {
            // A query we cannot parse is forwarded untouched instead of being dropped: failing
            // open avoids breaking resolution for DNS features the parser does not understand.
            return .forward(payload: packet.payload, request: packet, domain: nil, queryType: 0, allowlisted: false)
        }
        let decision = filter.decide(query.name, at: now)
        if case .block(let reason) = decision {
            return .blocked(reply: packet.reply(with: query.blockedResponse(mode: mode)),
                            domain: query.name, reason: reason, queryType: query.type)
        }
        return .forward(payload: packet.payload, request: packet, domain: query.name,
                        queryType: query.type, allowlisted: decision == .allowlisted)
    }
}
