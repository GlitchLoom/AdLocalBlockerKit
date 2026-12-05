import Foundation
import Testing
@testable import BlockerResolver

// RTTEstimator: RFC 6298 smoothing (alpha 1/8, beta 1/4), Karn's rule, RTO formula and clamping.

@Suite struct RTTEstimatorTests {
    private func estimator(minRTO: TimeInterval = 0.3, initialRTO: TimeInterval = 0.5,
                           maxRTO: TimeInterval = 2) -> RTTEstimator {
        RTTEstimator(minRTO: minRTO, initialRTO: initialRTO, maxRTO: maxRTO)
    }

    @Test func initialRTOBeforeAnySample() {
        let e = estimator()
        #expect(e.smoothedRTT == nil)
        #expect(e.sampleCount == 0)
        #expect(e.rto == 0.5)
        // The initial value is clamped too.
        #expect(estimator(initialRTO: 0.1).rto == 0.3)
        #expect(estimator(initialRTO: 9).rto == 2)
    }

    @Test func firstSampleSetsSRTTAndHalfVariance() {
        var e = estimator()
        e.addSample(0.2)
        #expect(e.smoothedRTT == 0.2)
        #expect(isClose(e.rttVariance, 0.1))
        #expect(e.sampleCount == 1)
        // max(2 × 0.2, 0.2 + 4 × 0.1) = 0.6
        #expect(isClose(e.rto, 0.6))
    }

    @Test func laterSamplesAreSmoothed() throws {
        var e = estimator()
        e.addSample(0.2)
        e.addSample(0.4)
        // RTTVAR = 3/4 × 0.1 + 1/4 × |0.2 − 0.4| = 0.125 (computed with the old SRTT)
        // SRTT   = 7/8 × 0.2 + 1/8 × 0.4      = 0.225
        #expect(isClose(e.rttVariance, 0.125))
        #expect(isClose(try #require(e.smoothedRTT), 0.225))
        #expect(isClose(e.rto, 0.725))
        #expect(e.sampleCount == 2)
    }

    @Test func steadyRTTKeepsTwiceSRTT() throws {
        // With a constant RTT the variance decays: 2 × SRTT is what keeps the RTO above the mean.
        var e = estimator(minRTO: 0.01)
        for _ in 0..<200 { e.addSample(0.1) }
        #expect(isClose(try #require(e.smoothedRTT), 0.1))
        #expect(e.rttVariance < 0.001)
        #expect(isClose(e.rto, 0.2))
    }

    @Test func karnsRuleIgnoresRetransmittedSamples() {
        var e = estimator()
        e.addSample(1.5, retransmitted: true)
        #expect(e.smoothedRTT == nil && e.sampleCount == 0 && e.rto == 0.5)
        e.addSample(0.2)
        let before = e
        e.addSample(0.01, retransmitted: true)
        #expect(e == before)
    }

    @Test func invalidSamplesAreIgnored() {
        var e = estimator()
        e.addSample(-1)
        e.addSample(.nan)
        e.addSample(.infinity)
        #expect(e.sampleCount == 0)
    }

    @Test func rtoIsClampedAndBacksOff() {
        var fast = estimator()
        fast.addSample(0.005)
        #expect(fast.rto == 0.3) // floor: minRTO
        #expect(fast.rto(backoff: 1) == 0.6)
        #expect(fast.rto(backoff: 2) == 1.2)
        #expect(fast.rto(backoff: 3) == 2) // ceiling: maxRTO
        #expect(fast.rto(backoff: 60) == 2) // no overflow

        var slow = estimator()
        slow.addSample(5)
        #expect(slow.rto == 2)
    }

    @Test func optionsAreClamped() {
        let options = RetransmissionOptions(minRTO: -1, initialRTO: 0, maxRTO: -5, maxRetransmits: 9,
                                            maxRetransmittingQueries: 0)
        #expect(options.minRTO == RetransmissionOptions.lowestRTO)
        #expect(options.maxRTO >= options.minRTO)
        #expect(options.initialRTO >= options.minRTO && options.initialRTO <= options.maxRTO)
        #expect(options.maxRetransmits == RetransmissionOptions.retransmitLimit)
        #expect(options.maxRetransmittingQueries == 1)
        let defaults = RetransmissionOptions()
        #expect(defaults.isEnabled)
        #expect(defaults.minRTO == 0.3 && defaults.initialRTO == 0.5 && defaults.maxRTO == 2)
        #expect(defaults.maxRetransmits == 2 && defaults.maxRetransmittingQueries == 32)
        #expect(UpstreamTransportOptions().retransmission == defaults)
        let e = RTTEstimator(options: defaults)
        #expect(e.minRTO == 0.3 && e.initialRTO == 0.5 && e.maxRTO == 2)
    }

    private func isClose(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1e-9 }
}
