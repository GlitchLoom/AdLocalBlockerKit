import Foundation

/// Tuning of the failover between the upstreams configured by the app (`UpstreamSet`).
///
/// Failover only ever moves traffic between resolvers the app configured: the SDK has no default
/// fallback, and with a single configured upstream nothing is ever sent anywhere else.
public struct FailoverOptions: Equatable, Sendable {
    /// Default of `failureThreshold`.
    public static let defaultFailureThreshold = 3
    /// Default of `probeInterval`, in seconds.
    public static let defaultProbeInterval: TimeInterval = 30

    /// Consecutive failed queries (no valid answer by the deadline after the retransmissions, or a
    /// transport error) after which the active upstream is abandoned for the next one. At least 1.
    ///
    /// Default 3. A single failed query is already three lost datagrams (the query and two
    /// retransmissions), but it can also be one name whose authoritative servers are dead, which
    /// some resolvers let time out. Three failures in a row, none of them followed by any answer
    /// from that upstream (see `FailoverPolicy`), is strong evidence that the resolver is
    /// unreachable; and since a page opens many queries at once, three come quickly: the switch
    /// happens within the first burst, about one deadline after the outage.
    public var failureThreshold: Int
    /// Seconds between two probes of the primary while a fallback is active. Default 30: a
    /// blocking network (hotel, office Wi-Fi) usually stays blocking for minutes, so probing more
    /// often only adds packets; returning within half a minute after it is reachable again is
    /// enough. A probe is sent only when a query arrives (no timer, no wake-ups when idle).
    public var probeInterval: TimeInterval
    /// Whether a query that failed on one upstream is sent once more to the newly active one, if
    /// enough of its deadline is left. Default true: it only ever uses a configured upstream.
    public var retriesOnFallback: Bool

    public init(failureThreshold: Int = FailoverOptions.defaultFailureThreshold,
                probeInterval: TimeInterval = FailoverOptions.defaultProbeInterval,
                retriesOnFallback: Bool = true) {
        self.failureThreshold = max(1, failureThreshold)
        self.probeInterval = probeInterval.isNaN ? Self.defaultProbeInterval : max(0, probeInterval)
        self.retriesOnFallback = retriesOnFallback
    }
}

/// The failover rule, as a pure value: which upstream is active, when to leave it, when to probe
/// the primary and when to return to it. `UpstreamSet` feeds it the outcomes of the queries;
/// times are seconds on any monotonic clock (the set uses uptime).
///
/// - Upstreams are indexed in configuration order; index 0 is the primary. New queries go to
///   `activeIndex`.
/// - **Leaving**: `failureThreshold` consecutive failures of the active upstream move to the next
///   one (wrapping around). A failure counts only if the upstream gave no valid answer since the
///   failed query was sent: an answer means it is reachable, and the failure is about that name
///   (failures of a burst all arrive together at the deadline, after the answers, so "consecutive
///   by completion" alone would switch on three slow names). Any answer from the active upstream
///   resets the count. Failures of other upstreams (queries still pending where they were sent)
///   are ignored. A single upstream never switches.
/// - **Returning**: while a fallback is active, the primary is probed at most every
///   `probeInterval` (one probe at a time); a successful probe makes it active again. A failed
///   probe waits another interval. Returning is not counted in `failovers`.
public struct FailoverPolicy: Equatable, Sendable {
    public let upstreamCount: Int
    public let options: FailoverOptions
    /// The upstream new queries go to.
    public private(set) var activeIndex = 0
    /// Failures of the active upstream counted since its last answer (or since it became active).
    public private(set) var consecutiveFailures = 0
    /// Switches away from an upstream because of failures.
    public private(set) var failovers = 0
    /// A probe of the primary is in flight.
    public private(set) var isProbing = false
    private var lastSuccessAt: [Double?]
    private var nextProbeAt: Double?

    public init(upstreamCount: Int, options: FailoverOptions = FailoverOptions()) {
        self.upstreamCount = max(0, upstreamCount)
        self.options = options
        self.lastSuccessAt = Array(repeating: nil, count: max(0, upstreamCount))
    }

    /// A valid answer from upstream `index` arrived at `now`.
    public mutating func recordSuccess(of index: Int, at now: Double) {
        guard lastSuccessAt.indices.contains(index) else { return }
        lastSuccessAt[index] = max(lastSuccessAt[index] ?? now, now)
        if index == activeIndex { consecutiveFailures = 0 }
    }

    /// A query sent to upstream `index` at `sentAt` failed at `now`. Returns true when this
    /// failure made another upstream active.
    @discardableResult
    public mutating func recordFailure(of index: Int, sentAt: Double, at now: Double) -> Bool {
        guard upstreamCount > 1, index == activeIndex else { return false }
        if let success = lastSuccessAt[index], success >= sentAt { return false }
        consecutiveFailures += 1
        guard consecutiveFailures >= options.failureThreshold else { return false }
        activeIndex = (activeIndex + 1) % upstreamCount
        consecutiveFailures = 0
        failovers += 1
        nextProbeAt = activeIndex == 0 ? nil : now + options.probeInterval
        return true
    }

    /// Whether a probe of the primary should be sent now. Returning true marks the probe as in
    /// flight: report its outcome with `recordProbe(succeeded:at:)` or `probeCancelled()`.
    public mutating func shouldProbe(at now: Double) -> Bool {
        guard activeIndex != 0, !isProbing, let due = nextProbeAt, now >= due else { return false }
        isProbing = true
        return true
    }

    /// Outcome of the probe started by `shouldProbe(at:)`.
    public mutating func recordProbe(succeeded: Bool, at now: Double) {
        isProbing = false
        guard activeIndex != 0 else { return }
        if succeeded {
            activeIndex = 0
            consecutiveFailures = 0
            nextProbeAt = nil
            recordSuccess(of: 0, at: now)
        } else {
            nextProbeAt = now + options.probeInterval
        }
    }

    /// The probe was cancelled (`cancelAll()`): the next query may start another one.
    public mutating func probeCancelled() {
        isProbing = false
    }
}
