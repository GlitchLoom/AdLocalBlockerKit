import Foundation
import Testing
import BlockerCore
import BlockerTestSupport
@testable import BlockerPlatform
import BlockerStorage

// T13, coverage options (M3–M5 in docs/tunnel-performance.md): the built-in domain sets enabled
// by `FilterConfiguration`, answered with NXDOMAIN whatever the response mode.

private func makeContainer() -> SharedContainer {
    SharedContainer(baseURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
}

private func decision(_ name: String, _ configuration: FilterConfiguration,
                      container: SharedContainer = makeContainer()) -> FilterDecision {
    container.makeFilter(for: configuration).filter.decide(name)
}

@Suite struct BuiltInCoverageFilterTests {
    @Test func eachOptionOnAndOff() {
        let cases: [(BuiltInDomainSet, String)] = [(.firefoxCanary, "use-application-dns.net"),
                                                   (.dohResolvers, "dns.google"),
                                                   (.dohResolvers, "mozilla.cloudflare-dns.com"),
                                                   (.privateRelay, "mask.icloud.com"),
                                                   (.privateRelay, "mask-h2.icloud.com")]
        for (set, name) in cases {
            var configuration = FilterConfiguration()
            for other in BuiltInDomainSet.allCases { configuration.setBuiltInSet(other, enabled: false) }
            #expect(decision(name, configuration) == .allow)
            configuration.setBuiltInSet(set, enabled: true)
            #expect(decision(name, configuration) == .block(.list(id: set.id)))
        }
        // Defaults: only the canary.
        #expect(decision("use-application-dns.net", FilterConfiguration()) == .block(.list(id: "builtin.firefox-canary")))
        #expect(decision("dns.google", FilterConfiguration()) == .allow)
        #expect(decision("mask.icloud.com", FilterConfiguration()) == .allow)
    }

    @Test func allowlistAndCustomRulesWinAndBuiltInsComeBeforeLists() throws {
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        try container.installList(id: "app-list", domains: CompactDomainSet(domains: ["icloud.com", "dns.google"]))
        var configuration = FilterConfiguration(blockKnownDoHResolvers: true, blockPrivateRelay: true)
        try configuration.upsertList(ListConfiguration(id: "app-list", name: "App", domainCount: 2))
        // Before the app's list: the reason is the built-in set.
        #expect(decision("mask.icloud.com", configuration, container: container) == .block(.list(id: "builtin.private-relay")))
        #expect(decision("www.icloud.com", configuration, container: container) == .block(.list(id: "app-list")))
        try configuration.block("dns.google")
        #expect(decision("dns.google", configuration, container: container) == .block(.customRule))
        try configuration.allow("mask.icloud.com")
        #expect(decision("mask.icloud.com", configuration, container: container) == .allowlisted)
        try configuration.allow("use-application-dns.net")
        #expect(decision("use-application-dns.net", configuration, container: container) == .allowlisted)
    }

    @Test func loadedDomainsExcludeBuiltInSets() throws {
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        try container.installList(id: "l", domains: CompactDomainSet(domains: ["a.example", "b.example"]))
        var configuration = FilterConfiguration(customBlocked: ["c.example"], blockKnownDoHResolvers: true,
                                                blockPrivateRelay: true)
        try configuration.upsertList(ListConfiguration(id: "l", name: "L", domainCount: 2))
        let filter = container.makeFilter(for: configuration).filter
        #expect(filter.totalDomains > 3)
        #expect(DNSTunnelCore.userDomainCount(filter) == 3)
    }

    @Test func builtInBlocksAnswerNXDOMAINWhateverTheMode() throws {
        var configuration = FilterConfiguration(responseMode: .nullIP, blockPrivateRelay: true)
        try configuration.block("ads.example")
        let processor = DNSRequestProcessor(filter: makeContainer().makeFilter(for: configuration).filter, mode: .nullIP)
        for name in ["use-application-dns.net", "mask.icloud.com"] {
            guard case let .blocked(reply, _, reason, _) = processor.process(ipPacket(name)) else {
                Issue.record("\(name) not blocked"); continue
            }
            #expect(BuiltInDomainSet(listID: reason.identifier) != nil)
            let response = try #require(DNSResponse(payload: reply.payload))
            #expect(response.responseCode == 3 && response.answers.isEmpty)
        }
        // Other blocks keep the configured mode.
        guard case let .blocked(reply, _, _, _) = processor.process(ipPacket("ads.example")) else {
            Issue.record("custom rule not applied"); return
        }
        #expect(DNSResponse(payload: reply.payload)?.answers.first?.value == "0.0.0.0")
        #expect(DNSRequestProcessor.mode(for: .customRule, configured: .nullIP) == .nullIP)
        #expect(DNSRequestProcessor.mode(for: .list(id: "builtin.doh-resolvers"), configured: .nullIP) == .nxdomain)
    }
}

@Suite struct BuiltInCoverageCoreTests {
    @Test func reloadAppliesTheOptions() async throws {
        let server = try await FakeDNSServer.start(udp: .answer { answer(to: $0, count: 1) })
        defer { server.stop() }
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        try container.saveConfiguration(FilterConfiguration(revision: 1, upstreamDNS: "127.0.0.1"))
        let sink = PacketSink()
        let core = DNSTunnelCore(container: container, statusInterval: 60, maxInFlight: 64, upstreamPort: server.port,
                                 upstreamTimeout: 2) { sink.append($0, $1) }
        core.start()
        // Defaults: the canary is blocked at once, Private Relay is forwarded.
        core.handle(packets: [udpPacket("use-application-dns.net", id: 1), udpPacket("mask.icloud.com", id: 2)])
        await waitUntil { sink.count == 2 }

        var configuration = container.loadConfiguration()
        configuration.setBuiltInSet(.firefoxCanary, enabled: false)
        configuration.setBuiltInSet(.privateRelay, enabled: true)
        configuration.revision += 1
        try container.saveConfiguration(configuration)
        core.reloadConfiguration()
        let loaded = core.sync { $0 }
        core.handle(packets: [udpPacket("use-application-dns.net", id: 3), udpPacket("mask.icloud.com", id: 4)])
        await waitUntil { sink.count == 4 }
        let status = core.sync { $0 }
        core.stop()

        #expect(loaded.loadedDomains == 0) // built-in sets are not counted
        let codes = Dictionary(uniqueKeysWithValues: sink.packets.compactMap { UDPPacket(parsing: [UInt8]($0)) }
            .compactMap { DNSResponse(payload: $0.payload) }.map { ($0.id, $0.responseCode) })
        #expect(codes == [1: 3, 2: 0, 3: 0, 4: 3])
        #expect(status.blocked == 2 && status.forwarded == 2)
        let reasons = container.recentEvents(limit: 10).filter { $0.action == .blocked }.map(\.reason)
        #expect(Set(reasons) == ["builtin.firefox-canary", "builtin.private-relay"])
    }
}
