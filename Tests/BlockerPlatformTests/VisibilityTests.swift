import Foundation
import Testing
import BlockerCore
import BlockerTestSupport
@testable import BlockerPlatform
import BlockerStorage

// Visibility of the coverage gaps (docs/tunnel-performance.md, M2): unparsed queries, client
// retransmissions, session boundaries. Behavior of filtering and forwarding must not change.

/// A DNS header with no question: `DNSQuery` cannot parse it, so it is forwarded unchanged.
private let malformedPayload: [UInt8] = [0x12, 0x34, 0x01, 0x00, 0, 0, 0, 0, 0, 0, 0, 0]

private func makeContainer() -> SharedContainer {
    SharedContainer(baseURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
}

private func makeCore(_ container: SharedContainer, upstream: String = "127.0.0.1", port: UInt16 = 53,
                      logAllQueries: Bool = true, sink: PacketSink) throws -> DNSTunnelCore {
    try container.saveConfiguration(FilterConfiguration(revision: 1, upstreamDNS: upstream, logAllQueries: logAllQueries))
    return DNSTunnelCore(container: container, statusInterval: 60, maxInFlight: 128,
                         upstreamPort: port, upstreamTimeout: 3) { sink.append($0, $1) }
}

private func key(_ name: String, id: UInt16 = 0x1234, type: UInt16 = DNSRecordType.a,
                 version: UDPPacket.Version = .v4, sourcePort: UInt16 = 50123) -> PendingClientQueries.Key? {
    UDPPacket(parsing: ipPacket(name, id: id, type: type, version: version, sourcePort: sourcePort))
        .flatMap(PendingClientQueries.Key.init(request:))
}

@Suite struct PendingClientQueriesTests {
    @Test func keyComparesNameCaseInsensitively() throws {
        let mixed = try #require(key("Ads.Example.COM"))
        #expect(mixed == key("ads.example.com"))
    }

    @Test func keyDistinguishesClientIdAndQuestion() throws {
        let base = try #require(key("a.example"))
        #expect(base != key("a.example", sourcePort: 50124))
        #expect(base != key("a.example", version: .v6))
        #expect(base != key("a.example", id: 0x1235))
        #expect(base != key("a.example", type: DNSRecordType.aaaa))
        #expect(base != key("b.example"))
    }

    @Test func keyNeedsACompleteQuestion() throws {
        let header = try #require(UDPPacket(parsing: ipPacket(payload: malformedPayload)))
        #expect(PendingClientQueries.Key(request: header) == nil)
        var cut = dnsQuery("a.example")
        cut.removeLast(2) // no QCLASS
        let truncated = try #require(UDPPacket(parsing: ipPacket(payload: cut)))
        #expect(PendingClientQueries.Key(request: truncated) == nil)
    }

    @Test func keyFromQueryMatchesKeyFromPacket() throws {
        let packet = try #require(UDPPacket(parsing: ipPacket("Mixed.Example")))
        let query = try #require(DNSQuery(payload: packet.payload))
        #expect(PendingClientQueries.Key(request: packet, question: query.question) == key("mixed.example"))
    }

    @Test func countsCopiesAndStaysBounded() throws {
        let a = try #require(key("a.example"))
        let b = try #require(key("b.example"))
        var table = PendingClientQueries(capacity: 2)
        #expect(!table.contains(a))
        let c = try #require(key("c.example"))
        let joinedEarly = table.coalesce(a)
        #expect(!joinedEarly) // not pending: nothing to join
        let first = table.insert(a)
        let duplicate = table.insert(a)
        #expect(first && !duplicate) // one registration per key
        let joined = [table.coalesce(a), table.coalesce(a)]
        #expect(joined == [true, true])
        #expect(table.count == 1) // copies take no registration
        let second = table.insert(b)
        let third = table.insert(c)
        #expect(second && !third) // full
        #expect(table.count == 2 && !table.contains(c))
        let copies = table.remove(a)
        #expect(copies == 2) // the two coalesced copies
        #expect(!table.contains(a) && table.count == 1)
        let missing = table.remove(a)
        #expect(missing == nil) // removing a missing key is harmless
        #expect(table.count == 1)
        let again = table.insert(c)
        #expect(again)
        table.removeAll()
        #expect(table.count == 0 && !table.contains(b) && !table.contains(c))
    }
}

@Suite struct DNSTunnelCoreVisibilityTests {
    @Test(arguments: [true, false])
    func unparsedQueryIsCountedAndLogged(logAllQueries: Bool) async throws {
        let server = try await FakeDNSServer.start(udp: .answer { answer(to: $0, count: 0) })
        defer { server.stop() }
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let sink = PacketSink()
        let core = try makeCore(container, port: server.port, logAllQueries: logAllQueries, sink: sink)
        core.start()
        core.handle(packets: [Data(ipPacket(payload: malformedPayload))])
        await waitUntil { sink.count == 1 }
        _ = core.sync { $0 }
        core.stop()

        let status = try #require(container.loadStatus())
        #expect(status.unparsedQueries == 1)
        #expect(status.totalQueries == 1 && status.forwarded == 1)
        #expect(status.clientRetransmissions == 0)
        #expect(server.queriesReceived == 1)
        let events = container.recentEvents(limit: 10)
        #expect(events.count == 1)
        let event = try #require(events.first)
        #expect(event.unparsed == true)
        #expect(event.domain.isEmpty)
        #expect(event.queryType == 0)
        #expect(event.action == .allowed)
        #expect(event.failure == nil)
    }

    @Test func parsedQueriesAreNotMarkedUnparsed() async throws {
        let server = try await FakeDNSServer.start(udp: .answer { answer(to: $0, count: 1) })
        defer { server.stop() }
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let sink = PacketSink()
        let core = try makeCore(container, port: server.port, sink: sink)
        core.start()
        core.handle(packets: [udpPacket("a.example")])
        await waitUntil { sink.count == 1 }
        _ = core.sync { $0 }
        core.stop()
        #expect(container.loadStatus()?.unparsedQueries == 0)
        #expect(container.recentEvents(limit: 1).first?.unparsed == nil)
    }

    @Test func retransmissionWhilePendingIsCountedAndCoalesced() async throws {
        let server = try await FakeDNSServer.start(udp: .delayed(0.4, .answer { answer(to: $0, count: 1) }))
        defer { server.stop() }
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let sink = PacketSink()
        let core = try makeCore(container, port: server.port, sink: sink)
        core.start()
        core.handle(packets: [udpPacket("slow.example")])
        // Same client, id and question; the name differs only in case.
        core.handle(packets: [udpPacket("SLOW.example")])
        #expect(core.sync { $0.clientRetransmissions } == 1)
        #expect(core.pendingClientQueryCount == 1) // the copy joined the pending query
        await waitUntil { sink.count == 1 }
        try await Task.sleep(nanoseconds: 200_000_000) // no second reply arrives
        let status = core.sync { $0 }
        core.stop()

        #expect(status.clientRetransmissions == 1)
        #expect(status.forwarded == 1 && status.totalQueries == 2)
        #expect(server.queriesReceived == 1) // coalesced: forwarded once
        #expect(sink.count == 1)
        #expect(core.pendingClientQueryCount == 0)
    }

    @Test func differentClientPortsWithTheSameIdAreNotRetransmissions() async throws {
        let server = try await FakeDNSServer.start(udp: .delayed(0.3, .answer { answer(to: $0, count: 1) }))
        defer { server.stop() }
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let sink = PacketSink()
        let core = try makeCore(container, port: server.port, sink: sink)
        core.start()
        core.handle(packets: [udpPacket("a.example", sourcePort: 50000), udpPacket("a.example", sourcePort: 50001)])
        await waitUntil { sink.count == 2 }
        let status = core.sync { $0 }
        core.stop()
        #expect(status.clientRetransmissions == 0)
        #expect(server.queriesReceived == 2)
    }

    @Test func repeatAfterTheAnswerIsNotARetransmission() async throws {
        let server = try await FakeDNSServer.start(udp: .answer { answer(to: $0, count: 1) })
        defer { server.stop() }
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let sink = PacketSink()
        let core = try makeCore(container, port: server.port, sink: sink)
        core.start()
        core.handle(packets: [udpPacket("a.example")])
        await waitUntil { sink.count == 1 }
        #expect(core.pendingClientQueryCount == 0)
        core.handle(packets: [udpPacket("a.example")])
        await waitUntil { sink.count == 2 }
        let status = core.sync { $0 }
        core.stop()
        #expect(status.clientRetransmissions == 0)
        #expect(server.queriesReceived == 2)
    }

    @Test func unparsedAndOverloadedQueriesAreNotTracked() async throws {
        let server = try await FakeDNSServer.start(udp: .silent)
        defer { server.stop() }
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        try container.saveConfiguration(FilterConfiguration(revision: 1, upstreamDNS: "127.0.0.1"))
        let sink = PacketSink()
        let core = DNSTunnelCore(container: container, statusInterval: 60, maxInFlight: 1,
                                 upstreamPort: server.port, upstreamTimeout: 30) { sink.append($0, $1) }
        core.start()
        core.handle(packets: [udpPacket("a.example"), udpPacket("b.example"), Data(ipPacket(payload: malformedPayload))])
        #expect(core.pendingClientQueryCount == 1) // only the query the resolver accepted
        core.stop()
        #expect(core.pendingClientQueryCount == 0)
    }

    @Test func stopRecordsStoppedAt() throws {
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let core = try makeCore(container, upstream: "", sink: PacketSink())
        core.start()
        #expect(core.sync { $0.stoppedAt } == nil)
        #expect(container.loadStatus()?.stoppedAt == nil) // the start flush has no stop time
        let before = Date()
        core.stop()
        let status = try #require(container.loadStatus())
        let stoppedAt = try #require(status.stoppedAt)
        #expect(stoppedAt >= before.addingTimeInterval(-1))
        #expect(stoppedAt <= status.updatedAt)
    }

    @Test func firstSessionHasNoPreviousSession() throws {
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let core = try makeCore(container, upstream: "", sink: PacketSink())
        core.start()
        let status = core.sync { $0 }
        core.stop()
        #expect(status.previousSessionStartedAt == nil)
        #expect(status.previousSessionEndedAt == nil)
        #expect(status.previousSessionEndedCleanly == nil)
    }

    @Test func previousSessionThatWasKilledIsReportedAsUnclean() throws {
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        // What a session killed by jetsam leaves behind: its last periodic flush, no stop time.
        var crashed = TunnelStatus(startedAt: Date(timeIntervalSince1970: 1_000))
        crashed.updatedAt = Date(timeIntervalSince1970: 1_500)
        container.saveStatus(crashed)

        let core = try makeCore(container, upstream: "", sink: PacketSink())
        core.start()
        let status = core.sync { $0 }
        core.stop()
        #expect(status.previousSessionStartedAt == Date(timeIntervalSince1970: 1_000))
        #expect(status.previousSessionEndedAt == Date(timeIntervalSince1970: 1_500))
        #expect(status.previousSessionEndedCleanly == false)
        #expect(container.loadStatus()?.previousSessionEndedCleanly == false)
    }

    @Test func previousSessionThatStoppedIsReportedAsClean() throws {
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let first = try makeCore(container, upstream: "", sink: PacketSink())
        first.start()
        first.stop()
        let firstStatus = try #require(container.loadStatus())

        let second = try makeCore(container, upstream: "", sink: PacketSink())
        second.start()
        let status = second.sync { $0 }
        second.stop()
        #expect(status.previousSessionStartedAt == firstStatus.startedAt)
        #expect(status.previousSessionEndedAt == firstStatus.stoppedAt)
        #expect(status.previousSessionEndedCleanly == true)
        #expect(status.stoppedAt == nil) // the new session is still running at that point
    }
}
