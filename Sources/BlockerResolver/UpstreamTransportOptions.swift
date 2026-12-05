import Foundation

/// Tuning of the UDP sockets a `UDPUpstreamResolver` shares between its queries, and of the
/// retransmission of queries that get no answer (`retransmission`).
///
/// Engineering knobs, not user settings: the defaults are meant for a phone and are documented
/// in `docs/tunnel-performance.md` ("Options and defaults").
public struct UpstreamTransportOptions: Equatable, Sendable {
    /// Default number of UDP sockets per resolver.
    public static let defaultPoolSize = 4
    /// Default number of queries after which a socket is replaced.
    public static let defaultRotationQueryCount = 1000
    /// Default age, in seconds, after which a socket is replaced.
    public static let defaultRotationInterval: TimeInterval = 60

    /// Number of long-lived UDP sockets, created lazily and used round-robin. At least 1.
    public var poolSize: Int
    /// A socket that has carried this many queries is replaced (new source port) before it takes
    /// the next one. At least 1.
    public var rotationQueryCount: Int
    /// A socket older than this, in seconds, is replaced before it takes the next query. Checked
    /// only when a query is assigned, so an idle socket is not woken up to rotate. 0 or less
    /// rotates before every query.
    public var rotationInterval: TimeInterval
    /// Retransmission timer, limits and budget; see `RetransmissionOptions` for the defaults.
    public var retransmission: RetransmissionOptions

    public init(poolSize: Int = UpstreamTransportOptions.defaultPoolSize,
                rotationQueryCount: Int = UpstreamTransportOptions.defaultRotationQueryCount,
                rotationInterval: TimeInterval = UpstreamTransportOptions.defaultRotationInterval,
                retransmission: RetransmissionOptions = RetransmissionOptions()) {
        self.poolSize = max(1, poolSize)
        self.rotationQueryCount = max(1, rotationQueryCount)
        self.rotationInterval = rotationInterval
        self.retransmission = retransmission
    }
}
