import Foundation
import Testing
import BlockerCore
import BlockerResolver
import BlockerTestSupport
@testable import BlockerPlatform
import BlockerStorage

// Fix 3 in DNSTunnelCore: what the client gets when the upstream does not answer by the deadline
// (`FilterConfiguration.deadlineResponse`), and the retransmission counter in `TunnelStatus`.

private func makeContainer() -> SharedContainer {
    SharedContainer(baseURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
}

private func makeCore(_ container: SharedContainer, port: UInt16, timeout: TimeInterval = 0.4,
                      deadlineResponse: DeadlineResponse, sink: PacketSink,
                      options: UpstreamTransportOptions = UpstreamTransportOptions()) throws -> DNSTunnelCore {
    try container.saveConfiguration(FilterConfiguration(revision: 1, upstreamDNS: "127.0.0.1",
                                                        deadlineResponse: deadlineResponse))
    return DNSTunnelCore(container: container, statusInterval: 60, maxInFlight: 128, upstreamPort: port,
                         upstreamTimeout: timeout, upstreamTransportOptions: options) { sink.append($0, $1) }
}

private func replies(_ sink: PacketSink) -> [UDPPacket] {
    sink.packets.compactMap { UDPPacket(parsing: [UInt8]($0)) }
}

@Suite struct DeadlineResponseCoreTests {
    @Test func servfailAtTheDeadlineOncePerKey() async throws {
        let server = try await FakeDNSServer.start(udp: .silent)
        defer { server.stop() }
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let sink = PacketSink()
        let core = try makeCore(container, port: server.port, deadlineResponse: .servfail, sink: sink)
        core.start()
        // Three copies of one query (coalesced) and another client's query.
        core.handle(packets: [udpPacket("lost.example", id: 0x0A0A), udpPacket("lost.example", id: 0x0A0A),
                              udpPacket("lost.example", id: 0x0A0A),
                              udpPacket("other.example", id: 0x0B0B, sourcePort: 50_200)])
        await waitUntil { sink.count == 2 }
        try await Task.sleep(nanoseconds: 300_000_000) // nothing else may follow
        let status = core.sync { $0 }
        core.stop()

        #expect(sink.count == 2)
        let written = replies(sink)
        #expect(written.allSatisfy { DNSResponse(payload: $0.payload)?.responseCode == 2 })
        #expect(Set(written.map { dnsID($0.payload) }) == [0x0A0A, 0x0B0B])
        #expect(Set(written.map(\.destinationPort)) == [50_123, 50_200])
        #expect(status.upstreamFailures == 2)
        #expect(status.forwarded == 0)
        #expect(status.clientRetransmissions == 2)
        // The event still records the failure, as with `.silence`.
        let failures = container.recentEvents(limit: 10).filter { $0.failure != nil }
        #expect(failures.count == 2 && failures.allSatisfy { $0.failure == "timeout" })
    }

    @Test func silenceWritesNothing() async throws {
        let server = try await FakeDNSServer.start(udp: .silent)
        defer { server.stop() }
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let sink = PacketSink()
        let core = try makeCore(container, port: server.port, deadlineResponse: .silence, sink: sink)
        core.start()
        core.handle(packets: [udpPacket("lost.example")])
        await waitUntil { core.sync { $0.upstreamFailures } == 1 }
        try await Task.sleep(nanoseconds: 100_000_000)
        core.stop()
        #expect(sink.count == 0)
    }

    @Test func nothingIsWrittenAfterStop() async throws {
        let server = try await FakeDNSServer.start(udp: .silent)
        defer { server.stop() }
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let sink = PacketSink()
        let core = try makeCore(container, port: server.port, deadlineResponse: .servfail, sink: sink)
        core.start()
        core.handle(packets: [udpPacket("lost.example")])
        _ = core.sync { $0 }
        core.stop()
        try await Task.sleep(nanoseconds: 600_000_000) // past the deadline
        #expect(sink.count == 0)
        #expect(container.loadStatus()?.upstreamFailures == 0)
    }

    @Test func reloadAppliesTheNewSetting() async throws {
        let server = try await FakeDNSServer.start(udp: .silent)
        defer { server.stop() }
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let sink = PacketSink()
        let core = try makeCore(container, port: server.port, deadlineResponse: .silence, sink: sink)
        core.start()
        core.handle(packets: [udpPacket("first.example")])
        await waitUntil { core.sync { $0.upstreamFailures } == 1 }
        #expect(sink.count == 0)

        var configuration = container.loadConfiguration()
        configuration.setDeadlineResponse(.servfail)
        configuration.revision += 1
        try container.saveConfiguration(configuration)
        core.reloadConfiguration()
        #expect(core.sync { $0.configRevision } == 2)
        core.handle(packets: [udpPacket("second.example", id: 0x0C0C)])
        await waitUntil { sink.count == 1 }
        core.stop()
        let reply = try #require(replies(sink).first)
        #expect(DNSResponse(payload: reply.payload)?.responseCode == 2)
        #expect(dnsID(reply.payload) == 0x0C0C)
    }

    @Test func retransmissionsAreCountedInTheStatus() async throws {
        // The first datagram is lost; the retransmission is answered.
        let server = try await FakeDNSServer.start(udp: .dropping(.indexes([0]), .answer { answer(to: $0, count: 1) }))
        defer { server.stop() }
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let sink = PacketSink()
        let options = UpstreamTransportOptions(retransmission: RetransmissionOptions(minRTO: 0.05, initialRTO: 0.05))
        let core = try makeCore(container, port: server.port, timeout: 2, deadlineResponse: .silence,
                                sink: sink, options: options)
        core.start()
        core.handle(packets: [udpPacket("a.example")])
        await waitUntil { sink.count == 1 }
        core.stop()
        let reply = try #require(replies(sink).first)
        #expect(DNSResponse(payload: reply.payload)?.answers.count == 1)
        #expect(server.queriesReceived == 2)
        let status = try #require(container.loadStatus())
        #expect(status.upstreamRetransmissions == 1)
        #expect(status.forwarded == 1 && status.upstreamFailures == 0)
    }
}
