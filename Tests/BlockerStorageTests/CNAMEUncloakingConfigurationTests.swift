import Foundation
import Testing
import BlockerCore
@testable import BlockerStorage

// T12, CNAME uncloaking: the `cnameUncloaking` setting and the fields it adds to the stored
// models. The tunnel behavior is tested in BlockerPlatformTests (CNAMEUncloakingTests.swift).

@Suite struct CNAMEUncloakingConfigurationTests {
    @Test func oldConfigurationEnablesUncloaking() throws {
        let old = #"{"revision":3,"lists":[],"customBlocked":[],"allowed":[],"responseMode":"nullIP","upstreamDNS":"1.1.1.1"}"#
        let configuration = try JSONDecoder().decode(FilterConfiguration.self, from: Data(old.utf8))
        #expect(configuration.cnameUncloaking)
        #expect(FilterConfiguration().cnameUncloaking)
        var edited = configuration
        edited.setCNAMEUncloaking(false)
        #expect(try JSONDecoder().decode(FilterConfiguration.self, from: JSONEncoder().encode(edited)) == edited)
        // A wrong type from a broken or newer file reads as the default.
        let wrong = #"{"revision":3,"cnameUncloaking":"yes"}"#
        #expect(try JSONDecoder().decode(FilterConfiguration.self, from: Data(wrong.utf8)).cnameUncloaking)
    }

    @Test func oldEventAndStatusReadWithoutTheNewFields() throws {
        let event = #"{"date":0,"domain":"a.example","action":"blocked","reason":"ads","queryType":1}"#
        #expect(try JSONDecoder().decode(QueryEvent.self, from: Data(event.utf8)).cnameTarget == nil)
        let status = #"{"startedAt":0,"updatedAt":1,"blocked":4,"forwarded":7}"#
        let decoded = try JSONDecoder().decode(TunnelStatus.self, from: Data(status.utf8))
        #expect(decoded.blockedViaCNAME == 0 && decoded.blocked == 4)
        var updated = decoded
        updated.blockedViaCNAME = 2
        #expect(try JSONDecoder().decode(TunnelStatus.self, from: JSONEncoder().encode(updated)) == updated)
    }
}
