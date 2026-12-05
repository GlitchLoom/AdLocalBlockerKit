import Foundation

/// Round-trip time estimator of one upstream resolver, used to decide when a query that got no
/// answer is sent again (fix 3 of `docs/tunnel-performance.md`). Pure value, no clock: the
/// resolver measures and feeds the samples.
///
/// Smoothing follows RFC 6298 (alpha = 1/8, beta = 1/4): the first sample R sets SRTT = R and
/// RTTVAR = R/2; each later sample R' updates RTTVAR = 3/4·RTTVAR + 1/4·|SRTT − R'| (with the old
/// SRTT), then SRTT = 7/8·SRTT + 1/8·R'.
///
/// **Karn's rule**: an answer to a query that was retransmitted cannot be attributed to one of
/// its sends, so it is not a sample (`addSample(_:retransmitted: true)` does nothing).
///
/// **RTO** = `max(2·SRTT, SRTT + 4·RTTVAR)`, clamped to `minRTO ... maxRTO` (`initialRTO`,
/// clamped too, before the first sample). The two terms cover the two ways a DNS resolver is
/// slow: `2·SRTT` (the doc's rule) keeps the timer well above the mean when latency is steady
/// (RTTVAR then decays towards 0 and the RFC term alone would fire right at the mean); the RFC
/// term `SRTT + 4·RTTVAR` grows when latency is spread out (cache hits mixed with recursive
/// lookups), which avoids retransmitting queries the resolver is still working on.
public struct RTTEstimator: Equatable, Sendable {
    /// Gain of the smoothed RTT (RFC 6298).
    public static let alpha = 0.125
    /// Gain of the RTT variation (RFC 6298).
    public static let beta = 0.25

    public let minRTO: TimeInterval
    public let initialRTO: TimeInterval
    public let maxRTO: TimeInterval
    /// SRTT, in seconds; nil before the first sample.
    public private(set) var smoothedRTT: TimeInterval?
    /// RTTVAR, in seconds; 0 before the first sample.
    public private(set) var rttVariance: TimeInterval = 0
    /// Samples taken so far (retransmitted and invalid ones excluded).
    public private(set) var sampleCount = 0

    public init(minRTO: TimeInterval, initialRTO: TimeInterval, maxRTO: TimeInterval) {
        self.minRTO = max(0, minRTO)
        self.maxRTO = max(self.minRTO, maxRTO)
        self.initialRTO = initialRTO
    }

    public init(options: RetransmissionOptions) {
        self.init(minRTO: options.minRTO, initialRTO: options.initialRTO, maxRTO: options.maxRTO)
    }

    /// Adds the round-trip time of an answered query, in seconds. Ignored when the query was
    /// retransmitted (Karn's rule) and for negative or non-finite values.
    public mutating func addSample(_ rtt: TimeInterval, retransmitted: Bool = false) {
        guard !retransmitted, rtt.isFinite, rtt >= 0 else { return }
        if let srtt = smoothedRTT {
            rttVariance = (1 - Self.beta) * rttVariance + Self.beta * abs(srtt - rtt)
            smoothedRTT = (1 - Self.alpha) * srtt + Self.alpha * rtt
        } else {
            smoothedRTT = rtt
            rttVariance = rtt / 2
        }
        sampleCount += 1
    }

    /// Current retransmission timeout, in seconds.
    public var rto: TimeInterval {
        guard let srtt = smoothedRTT else { return clamp(initialRTO) }
        return clamp(max(2 * srtt, srtt + 4 * rttVariance))
    }

    /// The timeout before retransmission number `backoff + 1`: `rto` doubled `backoff` times
    /// (exponential backoff, RFC 6298 §5.5), clamped to `maxRTO`.
    public func rto(backoff: Int) -> TimeInterval {
        let base = rto
        guard backoff > 0 else { return base }
        return clamp(base * pow(2, Double(min(backoff, 30))))
    }

    private func clamp(_ value: TimeInterval) -> TimeInterval {
        min(max(value, minRTO), maxRTO)
    }
}
