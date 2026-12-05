import Foundation
import Testing
import BlockerCore
@testable import BlockerStorage

private func temporaryContainer() -> SharedContainer {
    SharedContainer(baseURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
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
        #expect(oldEvent.unparsed == nil)

        // Written by the version with details but before `unparsed`.
        let detailed = #"{"date":0,"domain":"a.com","action":"allowed","queryType":1,"ipVersion":4,"querySize":30,"truncated":true,"upstream":"1.1.1.1","latency":0.01}"#
        let detailedEvent = try JSONDecoder().decode(QueryEvent.self, from: Data(detailed.utf8))
        #expect(detailedEvent.hasDetails && detailedEvent.truncated == true)
        #expect(detailedEvent.unparsed == nil)
    }

    @Test func unparsedFlagRoundTripsAndIsOmittedWhenNil() throws {
        let unparsed = QueryEvent(date: Date(timeIntervalSince1970: 10), domain: "", action: .allowed, queryType: 0,
                                  ipVersion: 4, unparsed: true)
        #expect(try JSONDecoder().decode(QueryEvent.self, from: JSONEncoder().encode(unparsed)) == unparsed)
        let parsed = QueryEvent(date: Date(timeIntervalSince1970: 10), domain: "a.com", action: .allowed, queryType: 1)
        let json = String(decoding: try JSONEncoder().encode(parsed), as: UTF8.self)
        #expect(!json.contains("unparsed"))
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
        try c.upsertList(ListConfiguration(id: "a", name: "A", domainCount: 10, source: "https://x"))
        try c.setList("a", enabled: false)
        try c.setSchedule(Schedule(startMinute: 0, endMinute: 60), forList: "a")
        try c.upsertList(ListConfiguration(id: "a", name: "Renamed?", domainCount: 20, exceptionCount: 2))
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
        try config.upsertList(ListConfiguration(id: "l", name: "L", domainCount: 1))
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
