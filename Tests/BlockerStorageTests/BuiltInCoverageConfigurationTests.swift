import Foundation
import Testing
import BlockerCore
@testable import BlockerStorage

// T13, coverage options: defaults, old configurations, editing and reserved list ids. The filter
// and tunnel behavior is tested in BlockerPlatformTests (BuiltInCoverageTests.swift).

private func makeContainer() -> SharedContainer {
    SharedContainer(baseURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
}

@Suite struct BuiltInCoverageConfigurationTests {
    @Test func defaults() {
        let configuration = FilterConfiguration()
        #expect(configuration.blockFirefoxCanary)
        #expect(!configuration.blockKnownDoHResolvers)
        #expect(!configuration.blockPrivateRelay)
        #expect(configuration.enabledBuiltInSets == [.firefoxCanary])
    }

    @Test func oldConfigurationReadsTheDefaults() throws {
        let old = #"{"revision":7,"lists":[],"customBlocked":["ads.example"],"allowed":[],"responseMode":"nxdomain","upstreamDNS":"9.9.9.9","logAllQueries":true,"deadlineResponse":"servfail"}"#
        let configuration = try JSONDecoder().decode(FilterConfiguration.self, from: Data(old.utf8))
        #expect(configuration.blockFirefoxCanary && !configuration.blockKnownDoHResolvers && !configuration.blockPrivateRelay)
        #expect(configuration.revision == 7 && configuration.customBlocked == ["ads.example"])
        #expect(configuration.deadlineResponse == .servfail)
    }

    @Test func editsRoundTrip() throws {
        var configuration = FilterConfiguration()
        configuration.setBuiltInSet(.firefoxCanary, enabled: false)
        configuration.setBuiltInSet(.dohResolvers, enabled: true)
        configuration.setBuiltInSet(.privateRelay, enabled: true)
        #expect(configuration.enabledBuiltInSets == [.dohResolvers, .privateRelay])
        #expect(BuiltInDomainSet.allCases.map(configuration.isEnabled) == [false, true, true])
        let data = try JSONEncoder().encode(configuration)
        let json = String(decoding: data, as: UTF8.self)
        #expect(json.contains(#""blockPrivateRelay":true"#) && json.contains(#""blockFirefoxCanary":false"#))
        #expect(try JSONDecoder().decode(FilterConfiguration.self, from: data) == configuration)
    }

    @Test func reservedListIDsAreRejected() throws {
        var configuration = FilterConfiguration()
        #expect(throws: ReservedListIDError(id: "builtin.x")) {
            try configuration.upsertList(ListConfiguration(id: "builtin.x", name: "X", domainCount: 1))
        }
        #expect(configuration.lists.isEmpty)
        #expect(throws: ReservedListIDError(id: "builtin.firefox-canary")) {
            try FilterConfiguration.validateListID("builtin.firefox-canary")
        }
        // Only the prefix is reserved.
        try configuration.upsertList(ListConfiguration(id: "my-builtin.x", name: "X", domainCount: 1))
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        #expect(throws: ReservedListIDError(id: "builtin.y")) {
            try container.installList(id: "builtin.y", domains: CompactDomainSet(domains: ["a.example"]))
        }
        #expect(!FileManager.default.fileExists(atPath: container.listURL(id: "builtin.y").path))
    }
}
