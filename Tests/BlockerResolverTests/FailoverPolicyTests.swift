import Foundation
import Testing
@testable import BlockerResolver

// The pure failover rule (fix 3, second part): when to leave the active upstream, when to probe
// the primary and when to return to it. Times are plain seconds.

// `#expect` cannot call mutating methods: their results go through these.
private func expectTrue(_ value: Bool, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(value, sourceLocation: sourceLocation)
}
private func expectFalse(_ value: Bool, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(!value, sourceLocation: sourceLocation)
}

@Suite struct FailoverPolicyTests {
    private func policy(_ count: Int = 2, threshold: Int = 3, probe: TimeInterval = 30) -> FailoverPolicy {
        FailoverPolicy(upstreamCount: count,
                       options: FailoverOptions(failureThreshold: threshold, probeInterval: probe))
    }

    @Test func defaults() {
        let options = FailoverOptions()
        #expect(options.failureThreshold == 3 && FailoverOptions.defaultFailureThreshold == 3)
        #expect(options.probeInterval == 30 && FailoverOptions.defaultProbeInterval == 30)
        #expect(options.retriesOnFallback)
        // Clamping.
        #expect(FailoverOptions(failureThreshold: 0).failureThreshold == 1)
        #expect(FailoverOptions(probeInterval: -1).probeInterval == 0)
        #expect(FailoverOptions(probeInterval: .nan).probeInterval == FailoverOptions.defaultProbeInterval)
    }

    @Test func switchesAfterKConsecutiveFailuresNeverOnOne() {
        var p = policy()
        #expect(p.activeIndex == 0)
        expectFalse(p.recordFailure(of: 0, sentAt: 0, at: 4))
        #expect(p.activeIndex == 0 && p.consecutiveFailures == 1)
        expectFalse(p.recordFailure(of: 0, sentAt: 1, at: 5))
        #expect(p.activeIndex == 0)
        expectTrue(p.recordFailure(of: 0, sentAt: 2, at: 6))
        #expect(p.activeIndex == 1 && p.failovers == 1 && p.consecutiveFailures == 0)
    }

    @Test func aSuccessResetsTheCount() {
        var p = policy()
        p.recordFailure(of: 0, sentAt: 0, at: 4)
        p.recordFailure(of: 0, sentAt: 1, at: 5)
        p.recordSuccess(of: 0, at: 5.5)
        #expect(p.consecutiveFailures == 0)
        p.recordFailure(of: 0, sentAt: 6, at: 10)
        p.recordFailure(of: 0, sentAt: 7, at: 11)
        #expect(p.activeIndex == 0 && p.failovers == 0)
    }

    @Test func aFailureOfAQuerySentBeforeALaterAnswerDoesNotCount() {
        // A burst: most queries answered at once, three slow names time out together 4 s later.
        // The upstream answered after they were sent: it is reachable, so no switch.
        var p = policy()
        p.recordSuccess(of: 0, at: 0.05)
        for _ in 0..<3 { expectFalse(p.recordFailure(of: 0, sentAt: 0, at: 4)) }
        #expect(p.activeIndex == 0 && p.consecutiveFailures == 0)
        // Queries sent after the last answer do count.
        for i in 0..<3 { p.recordFailure(of: 0, sentAt: 1 + Double(i), at: 5 + Double(i)) }
        #expect(p.activeIndex == 1)
    }

    @Test func failuresOfAnUpstreamThatIsNotActiveAreIgnored() {
        var p = policy()
        for i in 0..<3 { p.recordFailure(of: 0, sentAt: Double(i), at: 4 + Double(i)) }
        #expect(p.activeIndex == 1)
        // Late failures of queries still pending on the primary.
        for i in 0..<5 { expectFalse(p.recordFailure(of: 0, sentAt: 3 + Double(i), at: 7 + Double(i))) }
        #expect(p.activeIndex == 1 && p.failovers == 1)
    }

    @Test func singleUpstreamNeverSwitchesNorProbes() {
        var p = policy(1)
        for i in 0..<100 { expectFalse(p.recordFailure(of: 0, sentAt: Double(i), at: Double(i) + 4)) }
        #expect(p.activeIndex == 0 && p.failovers == 0)
        expectFalse(p.shouldProbe(at: 10_000))
    }

    @Test func probeAfterTheIntervalAndBackToThePrimaryOnSuccess() {
        var p = policy(probe: 30)
        for i in 0..<3 { p.recordFailure(of: 0, sentAt: Double(i), at: 10) }
        #expect(p.activeIndex == 1)
        expectFalse(p.shouldProbe(at: 39.9))
        expectTrue(p.shouldProbe(at: 40))
        #expect(p.isProbing)
        // One probe at a time.
        expectFalse(p.shouldProbe(at: 41))
        p.recordProbe(succeeded: true, at: 41)
        #expect(p.activeIndex == 0 && !p.isProbing)
        // Returning is not a failover, and no further probe is due.
        #expect(p.failovers == 1)
        expectFalse(p.shouldProbe(at: 1000))
    }

    @Test func aFailedProbeWaitsAnotherInterval() {
        var p = policy(probe: 30)
        for i in 0..<3 { p.recordFailure(of: 0, sentAt: Double(i), at: 10) }
        expectTrue(p.shouldProbe(at: 40))
        p.recordProbe(succeeded: false, at: 44)
        #expect(p.activeIndex == 1)
        expectFalse(p.shouldProbe(at: 73))
        expectTrue(p.shouldProbe(at: 74))
        p.probeCancelled()
        #expect(!p.isProbing)
        expectTrue(p.shouldProbe(at: 74))
    }

    @Test func aFallbackThatFailsTooMovesOnAndWrapsAround() {
        var p = policy(3)
        for i in 0..<3 { p.recordFailure(of: 0, sentAt: Double(i), at: 10) }
        #expect(p.activeIndex == 1)
        for i in 0..<3 { p.recordFailure(of: 1, sentAt: 10 + Double(i), at: 20) }
        #expect(p.activeIndex == 2 && p.failovers == 2)
        // Probing still targets the primary.
        expectTrue(p.shouldProbe(at: 50))
        p.recordProbe(succeeded: false, at: 50)
        for i in 0..<3 { p.recordFailure(of: 2, sentAt: 30 + Double(i), at: 60) }
        #expect(p.activeIndex == 0 && p.failovers == 3)
        // Back on the primary: nothing to probe.
        expectFalse(p.shouldProbe(at: 1000))
    }

    @Test func theFallbackStartsWithAFreshCount() {
        var p = policy()
        p.recordSuccess(of: 1, at: 0) // irrelevant: the fallback's own earlier answers
        for i in 0..<3 { p.recordFailure(of: 0, sentAt: 1 + Double(i), at: 10) }
        #expect(p.activeIndex == 1 && p.consecutiveFailures == 0)
        expectFalse(p.recordFailure(of: 1, sentAt: 11, at: 15))
        #expect(p.consecutiveFailures == 1)
    }
}
