import Foundation
import Testing
import BlockerCore
@testable import BlockerStorage

// `TunnelStatus` written by older extensions decodes with the new fields at their defaults.

@Suite struct TunnelStatusCompatibilityTests {
    @Test func decodesOldFormatWithoutNewCounters() throws {
        let old = #"{"startedAt":0,"updatedAt":10,"memoryFootprintBytes":1000,"peakMemoryFootprintBytes":2000,"totalQueries":5,"blocked":2,"forwarded":3,"upstreamFailures":1,"ignoredPackets":4,"loadedDomains":100,"configRevision":7,"lastReloadDuration":0.5}"#
        let status = try JSONDecoder().decode(TunnelStatus.self, from: Data(old.utf8))
        #expect(status.totalQueries == 5 && status.blocked == 2 && status.forwarded == 3)
        #expect(status.upstreamFailures == 1 && status.ignoredPackets == 4)
        #expect(status.configRevision == 7 && status.peakMemoryFootprintBytes == 2000)
        #expect(status.overloadedQueries == 0)
        #expect(status.tcpUpstreamRetries == 0)
        #expect(status.truncatedToClient == 0)
        #expect(status.rejectedTCP == 0)
        #expect(status.unparsedQueries == 0)
        #expect(status.clientRetransmissions == 0)
        #expect(status.upstreamMismatchedAnswers == 0)
        #expect(status.stoppedAt == nil)
        #expect(status.previousSessionStartedAt == nil && status.previousSessionEndedAt == nil)
        #expect(status.previousSessionEndedCleanly == nil)
        #expect(status.lastError == nil)

        // Written by the version before the visibility fields (it already had the reliability counters).
        let beforeVisibility = #"{"startedAt":0,"updatedAt":10,"totalQueries":5,"forwarded":5,"overloadedQueries":1,"tcpUpstreamRetries":2,"truncatedToClient":3,"rejectedTCP":4}"#
        let previous = try JSONDecoder().decode(TunnelStatus.self, from: Data(beforeVisibility.utf8))
        #expect(previous.overloadedQueries == 1 && previous.rejectedTCP == 4)
        #expect(previous.unparsedQueries == 0 && previous.clientRetransmissions == 0)
        #expect(previous.upstreamMismatchedAnswers == 0)
        #expect(previous.stoppedAt == nil && previous.previousSessionEndedCleanly == nil)
        // Such a status, found at start, counts as a session that did not stop cleanly.
        var next = TunnelStatus(startedAt: Date(timeIntervalSinceReferenceDate: 20))
        next.recordPreviousSession(previous)
        #expect(next.previousSessionStartedAt == Date(timeIntervalSinceReferenceDate: 0))
        #expect(next.previousSessionEndedAt == Date(timeIntervalSinceReferenceDate: 10))
        #expect(next.previousSessionEndedCleanly == false)

        // Written by the version before the shared upstream sockets (fix 1): no mismatch counter.
        let beforeSharedSockets = #"{"startedAt":0,"updatedAt":10,"stoppedAt":10,"unparsedQueries":1,"clientRetransmissions":2,"rejectedTCP":3}"#
        let shared = try JSONDecoder().decode(TunnelStatus.self, from: Data(beforeSharedSockets.utf8))
        #expect(shared.clientRetransmissions == 2 && shared.rejectedTCP == 3)
        #expect(shared.upstreamMismatchedAnswers == 0)

        let minimal = try JSONDecoder().decode(TunnelStatus.self, from: Data(#"{"startedAt":0,"updatedAt":0}"#.utf8))
        #expect(minimal == TunnelStatus(startedAt: Date(timeIntervalSinceReferenceDate: 0)))
    }

    @Test func roundTripsNewCounters() throws {
        var status = TunnelStatus(startedAt: Date(timeIntervalSince1970: 100))
        status.overloadedQueries = 1
        status.tcpUpstreamRetries = 2
        status.truncatedToClient = 3
        status.rejectedTCP = 4
        status.unparsedQueries = 5
        status.clientRetransmissions = 6
        status.upstreamMismatchedAnswers = 7
        status.stoppedAt = Date(timeIntervalSince1970: 200)
        status.previousSessionStartedAt = Date(timeIntervalSince1970: 10)
        status.previousSessionEndedAt = Date(timeIntervalSince1970: 50)
        status.previousSessionEndedCleanly = true
        status.lastError = "x"
        #expect(try JSONDecoder().decode(TunnelStatus.self, from: JSONEncoder().encode(status)) == status)
    }
}
