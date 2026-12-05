import Foundation
import Testing
import BlockerCore
@testable import BlockerStorage

// Fix 3: `FilterConfiguration.deadlineResponse` and the retransmission counter in `TunnelStatus`
// as stored models. The tunnel behavior is tested in BlockerPlatformTests (DeadlineResponseTests.swift).

@Suite struct DeadlineResponseConfigurationTests {
    @Test func oldConfigurationReadsAsSilence() throws {
        let old = #"{"allowed":[],"customBlocked":[],"lists":[],"responseMode":"nullIP","revision":4,"upstreamDNS":"9.9.9.9","logAllQueries":false}"#
        let configuration = try JSONDecoder().decode(FilterConfiguration.self, from: Data(old.utf8))
        #expect(configuration.deadlineResponse == .silence)
        #expect(configuration.revision == 4 && configuration.upstreamDNS == "9.9.9.9")
        #expect(FilterConfiguration().deadlineResponse == .silence)
    }

    @Test func unknownValueFromANewerVersionReadsAsSilence() throws {
        let newer = #"{"revision":2,"deadlineResponse":"refused"}"#
        let configuration = try JSONDecoder().decode(FilterConfiguration.self, from: Data(newer.utf8))
        #expect(configuration.deadlineResponse == .silence)
        #expect(configuration.revision == 2)
    }

    @Test func roundTripsAndEdits() throws {
        var configuration = FilterConfiguration()
        configuration.setDeadlineResponse(.servfail)
        #expect(configuration.deadlineResponse == .servfail)
        let data = try JSONEncoder().encode(configuration)
        #expect(String(decoding: data, as: UTF8.self).contains(#""deadlineResponse":"servfail""#))
        #expect(try JSONDecoder().decode(FilterConfiguration.self, from: data) == configuration)
        #expect(DeadlineResponse.allCases == [.silence, .servfail])
    }

    @Test func statusWithoutRetransmissionCounterReadsZero() throws {
        let old = #"{"startedAt":0,"updatedAt":10,"upstreamMismatchedAnswers":3,"clientRetransmissions":1}"#
        let status = try JSONDecoder().decode(TunnelStatus.self, from: Data(old.utf8))
        #expect(status.upstreamRetransmissions == 0)
        #expect(status.upstreamMismatchedAnswers == 3)
        var updated = status
        updated.upstreamRetransmissions = 9
        #expect(try JSONDecoder().decode(TunnelStatus.self, from: JSONEncoder().encode(updated)) == updated)
    }
}
