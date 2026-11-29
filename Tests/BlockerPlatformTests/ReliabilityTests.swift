import Foundation
import Testing
import BlockerCore
@testable import BlockerPlatform

// Compatibility of TunnelStatus files written by older extensions.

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
        #expect(status.lastError == nil)

        let minimal = try JSONDecoder().decode(TunnelStatus.self, from: Data(#"{"startedAt":0,"updatedAt":0}"#.utf8))
        #expect(minimal == TunnelStatus(startedAt: Date(timeIntervalSinceReferenceDate: 0)))
    }

    @Test func roundTripsNewCounters() throws {
        var status = TunnelStatus(startedAt: Date(timeIntervalSince1970: 100))
        status.overloadedQueries = 1
        status.tcpUpstreamRetries = 2
        status.truncatedToClient = 3
        status.rejectedTCP = 4
        status.lastError = "x"
        #expect(try JSONDecoder().decode(TunnelStatus.self, from: JSONEncoder().encode(status)) == status)
    }
}
