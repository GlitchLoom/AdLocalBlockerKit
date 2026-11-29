import Foundation
import Testing
import BlockerCore
@testable import BlockerPlatform

private func query(_ name: String, type: UInt16 = 1) -> [UInt8] {
    var p: [UInt8] = [0x12, 0x34, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0]
    for label in name.split(separator: ".") {
        p.append(UInt8(label.utf8.count))
        p.append(contentsOf: label.utf8)
    }
    p.append(0)
    p.append(contentsOf: [0, UInt8(type), 0, 1])
    return p
}

private func ipPacket(_ name: String, port: UInt16 = 53) -> [UInt8] {
    UDPPacket(version: .v4, source: [198, 18, 0, 1], destination: [198, 18, 0, 2],
              sourcePort: 50123, destinationPort: port, payload: query(name)).serialized()
}

private func temporaryContainer() -> SharedContainer {
    SharedContainer(baseURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
}

@Suite struct DNSRequestProcessorTests {
    let processor = DNSRequestProcessor(
        filter: DomainFilter(allowed: .empty, customBlocked: CompactDomainSet(domains: ["ads.example.com"]), sources: []),
        mode: .nullIP
    )

    @Test func blocksListedDomain() throws {
        guard case let .blocked(reply, domain, reason, type) = processor.process(ipPacket("x.ads.example.com")) else {
            Issue.record("atteso blocco"); return
        }
        #expect(domain == "x.ads.example.com")
        #expect(reason == .customRule)
        #expect(type == 1)
        #expect(reply.destinationPort == 50123)
        #expect(reply.source == [198, 18, 0, 2])
        let dns = reply.payload
        #expect(dns[0] == 0x12 && dns[1] == 0x34)
        #expect(dns[2] & 0x80 != 0)
        // The serialized packet must parse back to the same value.
        #expect(UDPPacket(parsing: reply.serialized()) == reply)
    }

    @Test func forwardsOtherDomains() {
        guard case let .forward(payload, request, parsed, allowlisted) = processor.process(ipPacket("www.apple.com")) else {
            Issue.record("atteso inoltro"); return
        }
        #expect(payload == query("www.apple.com"))
        #expect(request.destinationPort == 53)
        #expect(parsed?.name == "www.apple.com")
        #expect(parsed?.type == 1)
        #expect(!allowlisted)
    }

    @Test func ignoresNonDNS() {
        #expect(processor.process(ipPacket("a.com", port: 443)) == .ignored)
        #expect(processor.process([0x45]) == .ignored)
    }
}

@Suite struct SharedContainerTests {
    @Test func configurationAndListsRoundTrip() throws {
        let container = temporaryContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }

        try container.installList(id: "ads", domains: CompactDomainSet(domains: ["ads.example.com"]),
                                  exceptions: CompactDomainSet(domains: ["safe.ads.example.com"]))
        let config = FilterConfiguration(
            revision: 3,
            lists: [ListConfiguration(id: "ads", name: "Ads", domainCount: 1),
                    ListConfiguration(id: "missing", name: "Missing", domainCount: 10)],
            customBlocked: ["mine.example"], allowed: ["ok.ads.example.com"], responseMode: .nxdomain
        )
        try container.saveConfiguration(config)
        #expect(container.loadConfiguration() == config)

        let (filter, errors) = container.makeFilter(for: config)
        #expect(errors.count == 1)
        #expect(filter.decide("x.ads.example.com") == .block(.list(id: "ads")))
        #expect(filter.decide("ok.ads.example.com") == .allowlisted)
        #expect(filter.decide("safe.ads.example.com") == .allow)
        container.removeList(id: "ads")
        #expect(!FileManager.default.fileExists(atPath: container.listExceptionsURL(id: "ads").path))
    }

    @Test func eventsAreTrimmedAndReturnedNewestFirst() {
        let container = temporaryContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        for batch in 0..<40 {
            container.appendEvents((0..<500).map {
                QueryEvent(date: Date(), domain: "d\(batch)-\($0).example.com", action: .blocked, reason: "ads", queryType: 1)
            })
        }
        let recent = container.recentEvents(limit: 5)
        #expect(recent.first?.domain == "d39-499.example.com")
        // 20,000 events written: the file is trimmed whenever it exceeds 1 MB.
        let kept = container.recentEvents(limit: 100_000).count
        #expect(kept > 0 && kept < 20_000)
        let size = (try? FileManager.default.attributesOfItem(atPath: container.eventsURL.path))?[.size] as? Int ?? 0
        #expect(size <= 1024 * 1024 + 500 * 200)
    }

    @Test func readsOldConfigurationsAndEvents() throws {
        let container = temporaryContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        // Format written by the first version (no logAllQueries, exceptionCount or action).
        let oldConfig = #"{"allowed":[],"customBlocked":["x.example"],"lists":[{"domainCount":23,"id":"sample","isEnabled":true,"name":"Esempio","source":"bundle"}],"responseMode":"nullIP","revision":4,"upstreamDNS":"1.1.1.1"}"#
        try Data(oldConfig.utf8).write(to: container.configurationURL)
        let config = container.loadConfiguration()
        #expect(config.revision == 4)
        #expect(config.lists.first?.exceptionCount == 0)
        #expect(config.logAllQueries)

        let oldEvent = #"{"date":0,"domain":"ads.example.com","reason":"sample","queryType":1}"#
        try Data((oldEvent + "\n").utf8).write(to: container.eventsURL)
        #expect(container.recentEvents(limit: 1).first?.action == .blocked)
    }
}

@Suite struct QueryEventDetailsTests {
    @Test func detailsRoundTripAndOldEventsHaveNone() throws {
        let event = QueryEvent(date: Date(timeIntervalSince1970: 10), domain: "a.com", action: .allowed, queryType: 1,
                               ipVersion: 6, querySize: 40, responseSize: 80, responseCode: 3, truncated: true,
                               answers: [DNSRecord(name: "a.com", type: 5, ttl: 30, value: "b.com")],
                               upstream: "1.1.1.1", latency: 0.012, failure: nil)
        let decoded = try JSONDecoder().decode(QueryEvent.self, from: JSONEncoder().encode(event))
        #expect(decoded == event)

        let old = #"{"date":0,"domain":"a.com","action":"allowed","queryType":1}"#
        let oldEvent = try JSONDecoder().decode(QueryEvent.self, from: Data(old.utf8))
        #expect(!oldEvent.hasDetails)
        #expect(oldEvent.answers == nil && oldEvent.responseCode == nil)
    }
}

@Suite struct DNSTunnelCoreTests {
    @Test func blocksAndReportsStatus() throws {
        let container = temporaryContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        try container.saveConfiguration(FilterConfiguration(revision: 7, customBlocked: ["ads.example.com"],
                                                            upstreamDNS: "")) // no network: forwarding fails immediately

        final class Sink: @unchecked Sendable {
            var packets: [Data] = []
            var protocols: [NSNumber] = []
        }
        let sink = Sink()
        let core = DNSTunnelCore(container: container, statusInterval: 60) { packets, protocols in
            sink.packets += packets
            sink.protocols += protocols
        }
        core.start()
        core.handle(packets: [Data(ipPacket("ads.example.com")), Data(ipPacket("a.com", port: 80)),
                              Data(ipPacket("www.apple.com"))])
        _ = core.sync { $0 }
        let status = core.sync { $0 } // second pass: lets the failed forward complete
        core.stop()

        #expect(status.blocked == 1)
        #expect(status.ignoredPackets == 1)
        #expect(status.configRevision == 7)
        #expect(sink.packets.count == 1)
        #expect(sink.protocols.first == NSNumber(value: AF_INET))
        #expect(container.loadStatus()?.blocked == 1)
        let events = container.recentEvents(limit: 10)
        #expect(events.map(\.domain) == ["www.apple.com", "ads.example.com"])
        #expect(events.map(\.action) == [.allowed, .blocked])
        #expect(status.upstreamFailures == 1)

        // Request/response details
        let blocked = events[1]
        #expect(blocked.ipVersion == 4)
        #expect(blocked.responseCode == 0)
        #expect(blocked.answers == [DNSRecord(name: "ads.example.com", type: 1, ttl: 60, value: "0.0.0.0")])
        #expect((blocked.querySize ?? 0) > 0 && (blocked.responseSize ?? 0) > (blocked.querySize ?? 0))
        #expect(blocked.upstream == nil)
        let failed = events[0]
        #expect(failed.failure == "invalid resolver")
        #expect(failed.answers == nil)
        #expect(failed.hasDetails)
        #expect((container.loadStatus()?.memoryFootprintBytes ?? 0) > 0)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["NETWORK_TESTS"] == "1"))
    func resolvesThroughRealUpstream() async throws {
        let queue = DispatchQueue(label: "test")
        let resolver = UDPUpstreamResolver(host: "1.1.1.1", queue: queue)
        let response: [UInt8] = try await withCheckedThrowingContinuation { continuation in
            queue.async {
                resolver.resolve(query("www.apple.com")) { continuation.resume(with: $0.map(\.message)) }
            }
        }
        #expect(response[0] == 0x12 && response[1] == 0x34)
        #expect(response[2] & 0x80 != 0)
        let parsed = try #require(DNSResponse(payload: response))
        print("www.apple.com →", parsed.answers.map { "\(DNSRecordType.name($0.type)) \($0.value) ttl \($0.ttl)" })
        #expect(parsed.answers.contains { $0.type == DNSRecordType.a })
    }
}

@Suite struct ConfigurationEditingTests {
    @Test func blockAndAllowAreExclusive() throws {
        var c = FilterConfiguration()
        try c.block("Example.COM.")
        #expect(c.customBlocked == ["example.com"])
        try c.allow("example.com")
        #expect(c.customBlocked.isEmpty)
        #expect(c.allowed == ["example.com"])
        try c.block("example.com")
        try c.block("example.com")
        #expect(c.customBlocked == ["example.com"])
        #expect(c.allowed.isEmpty)
        #expect(throws: ConfigurationError.invalidDomain("not a domain")) { try c.block("not a domain") }
    }

    @Test func listsAreUpsertedAndEdited() throws {
        var c = FilterConfiguration()
        c.upsertList(ListConfiguration(id: "a", name: "A", domainCount: 10, source: "https://x"))
        try c.setList("a", enabled: false)
        try c.setSchedule(Schedule(startMinute: 0, endMinute: 60), forList: "a")
        c.upsertList(ListConfiguration(id: "a", name: "Renamed?", domainCount: 20, exceptionCount: 2))
        let list = try #require(c.list(id: "a"))
        #expect(list.name == "A")              // name, state and schedule are kept
        #expect(!list.isEnabled)
        #expect(list.schedule != nil)
        #expect(list.domainCount == 20)
        #expect(list.exceptionCount == 2)
        #expect(list.source == "https://x")
        #expect(throws: ConfigurationError.unknownList("b")) { try c.setList("b", enabled: true) }
        c.removeList("a")
        #expect(c.lists.isEmpty)
    }

    @Test func upstreamValidation() throws {
        var c = FilterConfiguration()
        try c.setUpstreamDNS(" 9.9.9.9 ")
        #expect(c.upstreamDNS == "9.9.9.9")
        #expect(throws: ConfigurationError.invalidUpstream("")) { try c.setUpstreamDNS("") }
    }
}

@Suite struct ListCompilerTests {
    @Test func compilesDomainsAndExceptions() {
        let list = ListCompiler.compile("||ads.example.com^\n@@||ok.ads.example.com^\nexample.com##.ad\n")
        #expect(list.domains.count == 1)
        #expect(list.exceptions.count == 1)
        #expect(list.skippedLines == 1)
    }

    @Test func syntheticListHasRequestedSize() {
        #expect(ListCompiler.synthetic(count: 1000).domains.count == 1000)
        #expect(ListCompiler.synthetic(count: -5).domains.count == 0)
    }

    @Test func installsCompiledListInContainer() throws {
        let container = SharedContainer(baseURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        try container.install(ListCompiler.compile("||ads.example.com^\n@@||ok.ads.example.com^"), id: "l")
        var config = FilterConfiguration()
        config.upsertList(ListConfiguration(id: "l", name: "L", domainCount: 1))
        let (filter, errors) = container.makeFilter(for: config)
        #expect(errors.isEmpty)
        #expect(filter.decide("x.ads.example.com") == .block(.list(id: "l")))
        #expect(filter.decide("ok.ads.example.com") == .allow)
    }

    @Test func downloaderRejectsPlainHTTP() async {
        await #expect(throws: ListDownloadError.insecureURL) {
            try await ListDownloader(userAgent: "Test").download(URL(string: "http://example.com/list.txt")!)
        }
    }
}
