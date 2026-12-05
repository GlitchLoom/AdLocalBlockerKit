import Foundation

/// When and how much a `UDPUpstreamResolver` retransmits queries that got no answer (fix 3 of
/// `docs/tunnel-performance.md`). Part of `UpstreamTransportOptions` (`retransmission`).
///
/// Engineering knobs, not user settings; retransmissions go only to the configured resolver.
public struct RetransmissionOptions: Equatable, Sendable {
    /// Default floor of the retransmission timeout: 300 ms (the doc's `max(300 ms, …)`). A cached
    /// answer from a nearby resolver takes 10–50 ms; below a few hundred milliseconds a
    /// retransmission would often race an answer that is merely slow.
    public static let defaultMinRTO: TimeInterval = 0.3
    /// Default timeout before the first RTT sample: 500 ms. It must stay well below the ~1 s
    /// after which the client's own resolver retries (otherwise the client's retransmission,
    /// coalesced by the tunnel, would come first and the retransmission would be useless) and
    /// above the time of most uncached lookups, so a cold resolver is not hit twice. One answer
    /// is enough to switch to the measured value.
    public static let defaultInitialRTO: TimeInterval = 0.5
    /// Default ceiling of the timeout (also of the backoff): 2 s, half the default 4 s deadline.
    public static let defaultMaxRTO: TimeInterval = 2
    /// Default number of retransmissions per query.
    public static let defaultMaxRetransmits = 2
    /// Default budget: queries that may be in retransmission at the same time.
    public static let defaultMaxRetransmittingQueries = 32
    /// Lowest accepted `minRTO` (10 ms), so a misconfiguration cannot turn into a send loop.
    public static let lowestRTO: TimeInterval = 0.01
    /// Highest accepted `maxRetransmits`.
    public static let retransmitLimit = 5

    /// Retransmit at all. On by default; off restores the behavior before fix 3 (one send, then
    /// the deadline).
    public var isEnabled: Bool
    /// Floor of the timeout, in seconds (at least `lowestRTO`).
    public var minRTO: TimeInterval
    /// Timeout before the resolver has an RTT sample, in seconds (clamped to `minRTO ... maxRTO`).
    public var initialRTO: TimeInterval
    /// Ceiling of the timeout, in seconds (at least `minRTO`).
    public var maxRTO: TimeInterval
    /// Retransmissions per query (0 ... `retransmitLimit`), all within the query's deadline.
    public var maxRetransmits: Int
    /// **Budget**: how many queries may be in retransmission at once (at least 1). A query enters
    /// it with its first retransmission and leaves it when it completes (answer, deadline,
    /// failure, cancel); its second retransmission needs no new place. A query due while the
    /// budget is full waits (first come, first served) and is retransmitted when a place frees,
    /// if it is still unanswered and before its deadline. This works like a congestion window:
    /// a resolver that answers frees places quickly and retransmissions keep flowing; one that
    /// drops everything (rate limiting, outage) gets at most `maxRetransmittingQueries ×
    /// (1 + maxRetransmits)` extra datagrams per deadline instead of twice the burst.
    public var maxRetransmittingQueries: Int

    public init(isEnabled: Bool = true,
                minRTO: TimeInterval = RetransmissionOptions.defaultMinRTO,
                initialRTO: TimeInterval = RetransmissionOptions.defaultInitialRTO,
                maxRTO: TimeInterval = RetransmissionOptions.defaultMaxRTO,
                maxRetransmits: Int = RetransmissionOptions.defaultMaxRetransmits,
                maxRetransmittingQueries: Int = RetransmissionOptions.defaultMaxRetransmittingQueries) {
        self.isEnabled = isEnabled
        let floor = minRTO.isFinite ? max(Self.lowestRTO, minRTO) : Self.defaultMinRTO
        let ceiling = maxRTO.isFinite ? max(floor, maxRTO) : max(floor, Self.defaultMaxRTO)
        self.minRTO = floor
        self.maxRTO = ceiling
        self.initialRTO = initialRTO.isFinite ? min(max(initialRTO, floor), ceiling) : min(max(Self.defaultInitialRTO, floor), ceiling)
        self.maxRetransmits = min(max(0, maxRetransmits), Self.retransmitLimit)
        self.maxRetransmittingQueries = max(1, maxRetransmittingQueries)
    }

    /// Retransmission off.
    public static let disabled = RetransmissionOptions(isEnabled: false)
}
