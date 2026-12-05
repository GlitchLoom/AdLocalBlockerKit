import Foundation
import Testing
import BlockerCore
@testable import BlockerStorage

// Fix 3, second part: the upstream list in `FilterConfiguration` (lenient decoding, encoding
// readable by older extensions, editing). Failover through `DNSTunnelCore` is tested in
// BlockerPlatformTests (UpstreamListTests.swift).

private let primary = "192.0.2.1"

@Suite struct UpstreamListConfigurationTests {
    @Test func anOldConfigurationReadsAsAListOfOne() throws {
        let old = #"{"allowed":[],"customBlocked":[],"lists":[],"responseMode":"nullIP","revision":4,"upstreamDNS":"9.9.9.9"}"#
        let configuration = try JSONDecoder().decode(FilterConfiguration.self, from: Data(old.utf8))
        #expect(configuration.upstreams == ["9.9.9.9"])
        #expect(configuration.upstreamDNS == "9.9.9.9")
        // Neither key: the previous default primary.
        let bare = try JSONDecoder().decode(FilterConfiguration.self, from: Data("{}".utf8))
        #expect(bare.upstreams == ["1.1.1.1"])
    }

    @Test func theListWinsOverTheSingleString() throws {
        let both = #"{"upstreamDNS":"9.9.9.9","upstreams":["1.1.1.1","1.0.0.1"]}"#
        let configuration = try JSONDecoder().decode(FilterConfiguration.self, from: Data(both.utf8))
        #expect(configuration.upstreams == ["1.1.1.1", "1.0.0.1"])
        #expect(configuration.upstreamDNS == "1.1.1.1")
        // Blank entries and duplicates are dropped; an empty list falls back to `upstreamDNS`.
        let messy = #"{"upstreamDNS":"9.9.9.9","upstreams":[" 1.1.1.1 ","","1.1.1.1","DNS.example","dns.example"]}"#
        #expect(try JSONDecoder().decode(FilterConfiguration.self, from: Data(messy.utf8)).upstreams
                == ["1.1.1.1", "DNS.example"])
        let empty = #"{"upstreamDNS":"9.9.9.9","upstreams":[]}"#
        #expect(try JSONDecoder().decode(FilterConfiguration.self, from: Data(empty.utf8)).upstreams == ["9.9.9.9"])
        let wrongType = #"{"upstreamDNS":"9.9.9.9","upstreams":"1.1.1.1"}"#
        #expect(try JSONDecoder().decode(FilterConfiguration.self, from: Data(wrongType.utf8)).upstreams == ["9.9.9.9"])
    }

    @Test func encodingStaysReadableByAnOlderExtension() throws {
        let configuration = FilterConfiguration(revision: 3, upstreams: ["9.9.9.9", "149.112.112.112"])
        let data = try JSONEncoder().encode(configuration)
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["upstreamDNS"] as? String == "9.9.9.9")
        #expect(json["upstreams"] as? [String] == ["9.9.9.9", "149.112.112.112"])
        // What an extension built before fix 3 decodes: only the single string.
        struct OlderConfiguration: Decodable { let revision: Int; let upstreamDNS: String }
        let older = try JSONDecoder().decode(OlderConfiguration.self, from: data)
        #expect(older.upstreamDNS == "9.9.9.9" && older.revision == 3)
        #expect(try JSONDecoder().decode(FilterConfiguration.self, from: data) == configuration)
    }

    @Test func initializerAndSourceCompatibility() {
        #expect(FilterConfiguration().upstreams == ["1.1.1.1"])
        #expect(FilterConfiguration(upstreamDNS: "9.9.9.9").upstreams == ["9.9.9.9"])
        #expect(FilterConfiguration(upstreamDNS: "9.9.9.9", upstreams: ["1.1.1.1"]).upstreams == ["1.1.1.1"])
        #expect(FilterConfiguration(upstreamDNS: "9.9.9.9", upstreams: []).upstreams == ["9.9.9.9"])
        var configuration = FilterConfiguration(upstreams: ["1.1.1.1", "1.0.0.1"])
        configuration.upstreamDNS = "9.9.9.9" // replaces the list, like setUpstreamDNS
        #expect(configuration.upstreams == ["9.9.9.9"])
    }

    @Test func editingValidatesTrimsAndRemovesDuplicates() throws {
        var configuration = FilterConfiguration()
        try configuration.setUpstreams([" 1.1.1.1", "1.0.0.1 ", "1.1.1.1", "Dns.Example", "dns.example"])
        #expect(configuration.upstreams == ["1.1.1.1", "1.0.0.1", "Dns.Example"])
        #expect(configuration.upstreamDNS == "1.1.1.1")

        let before = configuration
        #expect(throws: ConfigurationError.invalidUpstream("")) { try configuration.setUpstreams([]) }
        #expect(throws: ConfigurationError.invalidUpstream("  ")) { try configuration.setUpstreams(["9.9.9.9", "  "]) }
        #expect(throws: ConfigurationError.invalidUpstream("")) { try configuration.setUpstreams(["9.9.9.9", ""]) }
        #expect(throws: ConfigurationError.invalidUpstream("9.9.9.9 1.1.1.1")) {
            try configuration.setUpstreams(["9.9.9.9 1.1.1.1"])
        }
        #expect(configuration == before)

        // `setUpstreamDNS` sets a single-element list (fallbacks removed).
        try configuration.setUpstreamDNS(" 9.9.9.9 ")
        #expect(configuration.upstreams == ["9.9.9.9"])
        #expect(throws: ConfigurationError.invalidUpstream(" ")) { try configuration.setUpstreamDNS(" ") }
        #expect(configuration.upstreams == ["9.9.9.9"])
    }

    @Test func anOldStatusReadsWithoutFailoverFields() throws {
        let old = #"{"startedAt":0,"updatedAt":10,"upstreamRetransmissions":2}"#
        let status = try JSONDecoder().decode(TunnelStatus.self, from: Data(old.utf8))
        #expect(status.activeUpstream == nil)
        #expect(status.upstreamFailovers == 0)
        #expect(status.upstreamRetransmissions == 2)
        var updated = status
        updated.activeUpstream = "1.0.0.1"
        updated.upstreamFailovers = 2
        #expect(try JSONDecoder().decode(TunnelStatus.self, from: JSONEncoder().encode(updated)) == updated)
    }
}
