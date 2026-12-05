import Foundation
import Testing
import BlockerCore
import BlockerTestSupport
@testable import BlockerPlatform
import BlockerStorage

// T12, CNAME uncloaking (M1 in docs/tunnel-performance.md): a forwarded answer whose CNAME chain
// reaches a blocked name is replaced by the block answer.

private func makeContainer() -> SharedContainer {
    SharedContainer(baseURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
}

/// A container with one list ("trackers": `eulerian.net`) and the given configuration tweaks.
private func makeCore(_ container: SharedContainer, port: UInt16, sink: PacketSink,
                      configure: (inout FilterConfiguration) throws -> Void = { _ in }) throws -> DNSTunnelCore {
    try container.installList(id: "trackers", domains: CompactDomainSet(domains: ["eulerian.net"]))
    var configuration = FilterConfiguration(revision: 1, upstreamDNS: "127.0.0.1", logAllQueries: false)
    try configuration.upsertList(ListConfiguration(id: "trackers", name: "Trackers", domainCount: 1))
    try configure(&configuration)
    try container.saveConfiguration(configuration)
    return DNSTunnelCore(container: container, statusInterval: 60, maxInFlight: 128, upstreamPort: port,
                         upstreamTimeout: 2) { sink.append($0, $1) }
}

private let cloakedChain = ["metrics.site.example.cdn.net", "site.eulerian.net", "edge.eulerian.net"]

private func replies(_ sink: PacketSink) -> [DNSResponse] {
    sink.packets.compactMap { UDPPacket(parsing: [UInt8]($0)) }.compactMap { DNSResponse(payload: $0.payload) }
}

/// Answers every query with `cloakedChain` (or `chain`) after `delay`.
private func cloakingServer(chain: [String] = cloakedChain, delay: TimeInterval = 0) async throws -> FakeDNSServer {
    let respond: FakeDNSServer.Behavior = .answer { cnameAnswer(to: $0, chain: chain) }
    return try await FakeDNSServer.start(udp: delay > 0 ? .delayed(delay, respond) : respond)
}

@Suite struct CNAMEUncloakingDecisionTests {
    private let filter = DomainFilter(allowed: CompactDomainSet(domains: ["safe.example", "edge.eulerian.net"]),
                                      customBlocked: CompactDomainSet(domains: ["custom-tracker.net"]),
                                      sources: [FilterSource(id: "trackers", domains: CompactDomainSet(domains: ["eulerian.net"]))])

    private func block(_ name: String, _ chain: [String]) -> (target: String, reason: BlockReason)? {
        DNSTunnelCore.cnameBlock(in: cnameAnswer(to: dnsQuery(name), chain: chain), queriedName: name,
                                 filter: filter, at: Date())
    }

    @Test func firstBlockedTargetWins() {
        let hit = block("metrics.site.example", ["a.cdn.net", "site.eulerian.net", "custom-tracker.net"])
        #expect(hit?.target == "site.eulerian.net")
        #expect(hit?.reason == .list(id: "trackers"))
        #expect(block("m.site.example", ["x.custom-tracker.net"])?.reason == .customRule)
    }

    @Test func allowlistedQueriedNameOrEarlierTargetSkips() {
        #expect(block("safe.example", ["site.eulerian.net"]) == nil)
        #expect(block("m.safe.example", ["site.eulerian.net"]) == nil)
        // The chain is followed in order: an allowlisted target before any blocked one decides.
        #expect(block("m.site.example", ["edge.eulerian.net", "custom-tracker.net"]) == nil)
    }

    @Test func noCNAMEOrNothingBlockedOrMalformed() {
        #expect(DNSTunnelCore.cnameBlock(in: answer(to: dnsQuery("a.example"), count: 2), queriedName: "a.example",
                                         filter: filter, at: Date()) == nil)
        #expect(block("a.example", ["b.cdn.net", "c.cdn.net"]) == nil)
        let valid = cnameAnswer(to: dnsQuery("a.example"), chain: ["site.eulerian.net"])
        for cut in [13, 30, 45, 57] {
            #expect(DNSTunnelCore.cnameBlock(in: Array(valid[..<cut]), queriedName: "a.example",
                                             filter: filter, at: Date()) == nil)
        }
        #expect(DNSTunnelCore.cnameBlock(in: [], queriedName: "a.example", filter: filter, at: Date()) == nil)
    }
}

@Suite struct CNAMEUncloakingCoreTests {
    @Test func blockedTargetGetsTheBlockAnswer() async throws {
        let server = try await cloakingServer()
        defer { server.stop() }
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let sink = PacketSink()
        let core = try makeCore(container, port: server.port, sink: sink)
        core.start()
        core.handle(packets: [udpPacket("metrics.site.example", id: 0x4242)])
        await waitUntil { sink.count == 1 }
        let status = core.sync { $0 }
        core.stop()

        let reply = try #require(replies(sink).first)
        #expect(reply.id == 0x4242)
        // `.nullIP` (the default mode): a single 0.0.0.0 answer instead of the chain.
        #expect(reply.answers.count == 1 && reply.answers.first?.value == "0.0.0.0")
        #expect(status.blocked == 1 && status.blockedViaCNAME == 1)
        #expect(status.forwarded == 0 && status.totalQueries == 1)
        // Logged although `logAllQueries` is off: blocks are always logged.
        let event = try #require(container.recentEvents(limit: 10).first)
        #expect(event.action == .blocked && event.domain == "metrics.site.example")
        #expect(event.reason == "trackers" && event.cnameTarget == "site.eulerian.net")
        #expect(event.upstream == "127.0.0.1" && event.latency != nil)
        #expect(event.answers?.first?.value == "0.0.0.0")
    }

    @Test func nxdomainModeAndBuiltInTargets() async throws {
        let server = try await cloakingServer(chain: ["x.cdn.net", "mask.icloud.com"])
        defer { server.stop() }
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let sink = PacketSink()
        let core = try makeCore(container, port: server.port, sink: sink) {
            $0.responseMode = .nullIP
            $0.setBuiltInSet(.privateRelay, enabled: true)
        }
        core.start()
        core.handle(packets: [udpPacket("alias.example")])
        await waitUntil { sink.count == 1 }
        core.stop()
        // Built-in sets answer NXDOMAIN even through a CNAME and with `.nullIP`.
        #expect(replies(sink).first?.responseCode == 3)
        #expect(container.recentEvents(limit: 5).first?.reason == "builtin.private-relay")
    }

    @Test func allowlistedQueriedNamePassesTheUpstreamAnswer() async throws {
        let server = try await cloakingServer()
        defer { server.stop() }
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let sink = PacketSink()
        let core = try makeCore(container, port: server.port, sink: sink) { try $0.allow("site.example") }
        core.start()
        core.handle(packets: [udpPacket("metrics.site.example")])
        await waitUntil { sink.count == 1 }
        let status = core.sync { $0 }
        core.stop()
        #expect(replies(sink).first?.answers.count == cloakedChain.count + 1)
        #expect(status.forwarded == 1 && status.blocked == 0 && status.blockedViaCNAME == 0)
    }

    @Test func optionOffPassesTheUpstreamAnswer() async throws {
        let server = try await cloakingServer()
        defer { server.stop() }
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let sink = PacketSink()
        let core = try makeCore(container, port: server.port, sink: sink) { $0.setCNAMEUncloaking(false) }
        core.start()
        core.handle(packets: [udpPacket("metrics.site.example")])
        await waitUntil { sink.count == 1 }
        let status = core.sync { $0 }
        core.stop()
        #expect(replies(sink).first?.answers.count == cloakedChain.count + 1)
        #expect(status.forwarded == 1 && status.blockedViaCNAME == 0)
        #expect(container.recentEvents(limit: 5).isEmpty) // logAllQueries off: nothing logged
    }

    @Test func chainWithoutBlockedTargetsIsUnchanged() async throws {
        let chain = ["a.cdn.net", "b.cdn.net", "c.cdn.net"]
        let server = try await cloakingServer(chain: chain)
        defer { server.stop() }
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let sink = PacketSink()
        let core = try makeCore(container, port: server.port, sink: sink)
        core.start()
        let query = dnsQuery("www.example", id: 0x1234)
        core.handle(packets: [Data(ipPacket(payload: query))])
        await waitUntil { sink.count == 1 }
        let status = core.sync { $0 }
        core.stop()
        let packet = try #require(UDPPacket(parsing: [UInt8](sink.packets[0])))
        #expect(packet.payload == cnameAnswer(to: query, chain: chain))
        #expect(status.forwarded == 1 && status.blocked == 0)
    }

    @Test func malformedAnswerIsUnchanged() async throws {
        // The answer stops inside the first CNAME's RDATA: no target can be read.
        let server = try await FakeDNSServer.start(udp: .answer { query in
            let full = cnameAnswer(to: query, chain: ["site.eulerian.net"])
            return Array(full[..<(query.count + 16)])
        })
        defer { server.stop() }
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let sink = PacketSink()
        let core = try makeCore(container, port: server.port, sink: sink)
        core.start()
        let query = dnsQuery("metrics.site.example")
        core.handle(packets: [Data(ipPacket(payload: query))])
        await waitUntil { sink.count == 1 }
        let status = core.sync { $0 }
        core.stop()
        let packet = try #require(UDPPacket(parsing: [UInt8](sink.packets[0])))
        #expect(packet.payload == Array(cnameAnswer(to: query, chain: ["site.eulerian.net"])[..<(query.count + 16)]))
        #expect(status.forwarded == 1 && status.blockedViaCNAME == 0)
    }

    @Test func coalescedCopiesGetOneBlockAnswer() async throws {
        let server = try await cloakingServer(delay: 0.2)
        defer { server.stop() }
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let sink = PacketSink()
        let core = try makeCore(container, port: server.port, sink: sink)
        core.start()
        let copy = udpPacket("metrics.site.example", id: 0x0707)
        core.handle(packets: [copy, copy, copy])
        await waitUntil { sink.count >= 1 }
        try await Task.sleep(nanoseconds: 200_000_000) // nothing else may follow
        let status = core.sync { $0 }
        core.stop()
        #expect(sink.count == 1)
        #expect(replies(sink).first?.answers.first?.value == "0.0.0.0")
        #expect(status.blocked == 1 && status.blockedViaCNAME == 1 && status.clientRetransmissions == 2)
        #expect(server.queriesReceived == 1)
        #expect(container.recentEvents(limit: 10).filter { $0.cnameTarget != nil }.count == 1)
    }

    @Test func reloadAppliesToTheNextAnswer() async throws {
        let server = try await cloakingServer()
        defer { server.stop() }
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let sink = PacketSink()
        let core = try makeCore(container, port: server.port, sink: sink) { $0.setCNAMEUncloaking(false) }
        core.start()
        core.handle(packets: [udpPacket("metrics.site.example", id: 1)])
        await waitUntil { sink.count == 1 }
        var configuration = container.loadConfiguration()
        configuration.setCNAMEUncloaking(true)
        configuration.revision += 1
        try container.saveConfiguration(configuration)
        core.reloadConfiguration()
        _ = core.sync { $0 }
        core.handle(packets: [udpPacket("metrics.site.example", id: 2)])
        await waitUntil { sink.count == 2 }
        let status = core.sync { $0 }
        core.stop()
        let answers = replies(sink)
        #expect(answers.first { $0.id == 1 }?.answers.count == cloakedChain.count + 1)
        #expect(answers.first { $0.id == 2 }?.answers.first?.value == "0.0.0.0")
        #expect(status.forwarded == 1 && status.blockedViaCNAME == 1)
    }
}
