import Foundation
import Testing
import BlockerCore
import BlockerResolver
import BlockerTestSupport
@testable import BlockerPlatform
import BlockerStorage

// Fix 2 (coalesce client retransmissions) and fix 4 (in-flight cap 512) of
// docs/tunnel-performance.md, through `DNSTunnelCore` against a local `FakeDNSServer`.

private func makeContainer() -> SharedContainer {
    SharedContainer(baseURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
}

private func makeCore(_ container: SharedContainer, port: UInt16, timeout: TimeInterval = 3,
                      maxInFlight: Int = 128, logAllQueries: Bool = true, sink: PacketSink) throws -> DNSTunnelCore {
    try container.saveConfiguration(FilterConfiguration(revision: 1, upstreamDNS: "127.0.0.1", logAllQueries: logAllQueries))
    return DNSTunnelCore(container: container, statusInterval: 60, maxInFlight: maxInFlight,
                         upstreamPort: port, upstreamTimeout: timeout) { sink.append($0, $1) }
}

@Suite struct RetransmissionCoalescingTests {
    @Test func threeCopiesWhilePendingAreForwardedAndAnsweredOnce() async throws {
        let server = try await FakeDNSServer.start(udp: .delayed(0.4, .answer { answer(to: $0, count: 1) }))
        defer { server.stop() }
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let sink = PacketSink()
        let core = try makeCore(container, port: server.port, sink: sink)
        core.start()
        core.handle(packets: [udpPacket("slow.example")])
        core.handle(packets: [udpPacket("slow.example"), udpPacket("Slow.Example")])
        #expect(core.sync { $0.clientRetransmissions } == 2)
        await waitUntil { sink.count >= 1 }
        try await Task.sleep(nanoseconds: 300_000_000) // room for an unwanted second reply
        let status = core.sync { $0 }
        core.stop()

        #expect(server.queriesReceived == 1)
        #expect(sink.count == 1)
        #expect(status.clientRetransmissions == 2)
        #expect(status.totalQueries == 3 && status.forwarded == 1)
        let reply = try #require(sink.packets.first.flatMap { UDPPacket(parsing: [UInt8]($0)) })
        #expect(dnsID(reply.payload) == 0x1234)
        #expect(reply.destinationPort == 50123)
        // One event per forwarded upstream query, not per copy.
        let events = container.recentEvents(limit: 10)
        #expect(events.count == 1)
        #expect(events.first?.domain == "slow.example")
    }

    @Test func sameIdFromDifferentClientPortsIsForwardedTwice() async throws {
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
        #expect(server.queriesReceived == 2)
        #expect(sink.count == 2)
        #expect(status.clientRetransmissions == 0)
        let ports = Set(sink.packets.compactMap { UDPPacket(parsing: [UInt8]($0))?.destinationPort })
        #expect(ports == [50000, 50001])
    }

    @Test func copyAfterTheAnswerStartsANewForward() async throws {
        let server = try await FakeDNSServer.start(udp: .answer { answer(to: $0, count: 1) })
        defer { server.stop() }
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let sink = PacketSink()
        let core = try makeCore(container, port: server.port, sink: sink)
        core.start()
        core.handle(packets: [udpPacket("a.example")])
        await waitUntil { sink.count == 1 }
        core.handle(packets: [udpPacket("a.example")])
        await waitUntil { sink.count == 2 }
        let status = core.sync { $0 }
        core.stop()
        #expect(server.queriesReceived == 2)
        #expect(status.clientRetransmissions == 0)
        #expect(status.forwarded == 2)
    }

    @Test func firstCopyTimingOutCountsOneFailureAndWritesNothing() async throws {
        let server = try await FakeDNSServer.start(udp: .silent)
        defer { server.stop() }
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let sink = PacketSink()
        let core = try makeCore(container, port: server.port, timeout: 0.4, sink: sink)
        core.start()
        core.handle(packets: [udpPacket("lost.example")])
        core.handle(packets: [udpPacket("lost.example"), udpPacket("lost.example")])
        await waitUntil { core.sync { $0.upstreamFailures } == 1 }
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(core.pendingClientQueryCount == 0)
        // The key is free again: the client's next retry is forwarded anew.
        core.handle(packets: [udpPacket("lost.example")])
        await waitUntil { server.queriesReceived == 2 }
        let status = core.sync { $0 }
        core.stop()

        #expect(sink.count == 0)
        #expect(status.upstreamFailures == 1)
        #expect(status.clientRetransmissions == 2)
        #expect(server.queriesReceived == 2)
        let failures = container.recentEvents(limit: 10).filter { $0.failure != nil }
        #expect(failures.count == 1)
        #expect(failures.first?.failure == "timeout")
    }

    @Test func stopDropsCoalescedCopiesWithoutWriting() async throws {
        let server = try await FakeDNSServer.start(udp: .delayed(0.3, .answer { answer(to: $0, count: 1) }))
        defer { server.stop() }
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let sink = PacketSink()
        let core = try makeCore(container, port: server.port, sink: sink)
        core.start()
        core.handle(packets: [udpPacket("a.example"), udpPacket("a.example"), udpPacket("a.example")])
        #expect(core.sync { $0.clientRetransmissions } == 2)
        core.stop()
        try await Task.sleep(nanoseconds: 500_000_000) // past the server's answer
        #expect(sink.count == 0)
        #expect(core.pendingClientQueryCount == 0)
        let status = try #require(container.loadStatus())
        #expect(status.upstreamFailures == 0 && status.forwarded == 0)
        #expect(container.recentEvents(limit: 10).isEmpty)
    }

    @Test func coalescedCopiesAreNotLoggedWhenLoggingIsOff() async throws {
        let server = try await FakeDNSServer.start(udp: .delayed(0.3, .answer { answer(to: $0, count: 1) }))
        defer { server.stop() }
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let sink = PacketSink()
        let core = try makeCore(container, port: server.port, logAllQueries: false, sink: sink)
        core.start()
        core.handle(packets: [udpPacket("a.example"), udpPacket("a.example")])
        await waitUntil { sink.count == 1 }
        _ = core.sync { $0 }
        core.stop()
        #expect(container.recentEvents(limit: 10).isEmpty)
        #expect(container.loadStatus()?.clientRetransmissions == 1)
    }
}

@Suite struct InFlightCapTests {
    @Test func defaultCapIs512() {
        #expect(DNSTunnelCore.defaultMaxInFlight == 512)
        #expect(DNSTunnelCore.defaultMaxInFlight < UDPUpstreamResolver.maxInFlightLimit)
    }

    @Test func burstOf300ForwardedQueriesIsNotOverloaded() async throws {
        let server = try await FakeDNSServer.start(udp: .answer { answer(to: $0, count: 1) })
        defer { server.stop() }
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let sink = PacketSink()
        let core = try makeCore(container, port: server.port, maxInFlight: DNSTunnelCore.defaultMaxInFlight, sink: sink)
        core.start()
        // Distinct names and ids: no copy is a retransmission of another.
        let packets = (0..<300).map { udpPacket("host\($0).example", id: UInt16($0 + 1)) }
        core.handle(packets: packets)
        await waitUntil(10) { sink.count == 300 }
        let status = core.sync { $0 }
        core.stop()
        #expect(sink.count == 300)
        #expect(status.overloadedQueries == 0)
        #expect(status.forwarded == 300 && status.upstreamFailures == 0)
        #expect(status.clientRetransmissions == 0)
        #expect(server.queriesReceived == 300)
        let rcodes = sink.packets.compactMap { UDPPacket(parsing: [UInt8]($0)).flatMap { DNSResponse(payload: $0.payload)?.responseCode } }
        #expect(rcodes.count == 300 && rcodes.allSatisfy { $0 == 0 })
    }
}
