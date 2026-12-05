import Foundation
import Network
import Testing
import BlockerCore
import BlockerTestSupport
@testable import BlockerPlatform
import BlockerStorage

// Reliability of forwarding: TCP retry of truncated answers, in-flight limit, truncation towards
// the client, TCP resets, stop lifecycle, status compatibility. Everything runs against a local
// fake DNS server on 127.0.0.1: no internet needed.

@Suite struct DNSRequestProcessorTCPTests {
    let processor = DNSRequestProcessor(filter: .empty, mode: .nullIP)

    @Test func resetsTCPToDNSPortOnly() throws {
        guard case .resetTCP(let reply) = processor.process(tcpPacket()) else {
            Issue.record("expected a reset"); return
        }
        let reset = try #require(TCPSegment(parsing: reply))
        #expect(reset.flags.contains(.rst))
        #expect(reset.sourcePort == 53 && reset.destinationPort == 50000)
        #expect(reset.acknowledgmentNumber == 1001)
        #expect(processor.process(tcpPacket(destinationPort: 443)) == .ignored)
        #expect(processor.process(tcpPacket(flags: 0x04)) == .ignored) // never reset a reset
    }

    @Test func forwardCarriesParsedQuery() {
        guard case let .forward(_, _, query, _) = processor.process([UInt8](udpPacket("www.example.com"))) else {
            Issue.record("expected forward"); return
        }
        #expect(query?.name == "www.example.com")
        #expect(query?.maxUDPResponseSize == 512)
    }
}

@Suite struct DNSTunnelCoreReliabilityTests {
    private func makeCore(upstream: String, port: UInt16 = 53, timeout: TimeInterval = 3, maxInFlight: Int = 128,
                          blocked: [String] = []) throws -> (DNSTunnelCore, SharedContainer, PacketSink) {
        let container = SharedContainer(baseURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        try container.saveConfiguration(FilterConfiguration(revision: 1, customBlocked: blocked, upstreamDNS: upstream))
        let sink = PacketSink()
        let core = DNSTunnelCore(container: container, statusInterval: 60, maxInFlight: maxInFlight,
                                 upstreamPort: port, upstreamTimeout: timeout) { sink.append($0, $1) }
        return (core, container, sink)
    }

    @Test func responseLimitFollowsEDNSAndMTU() throws {
        let plain = try #require(DNSQuery(payload: dnsQuery("a.example")))
        #expect(DNSTunnelCore.responseLimit(for: plain, version: .v4) == 512)
        // Same query with an OPT record advertising 4096 bytes.
        var withEDNS = dnsQuery("a.example")
        withEDNS[11] = 1
        withEDNS += [0, 0, 41, 0x10, 0x00, 0, 0, 0, 0, 0, 0]
        let edns = try #require(DNSQuery(payload: withEDNS))
        #expect(DNSTunnelCore.responseLimit(for: edns, version: .v4) == 1472)
        #expect(DNSTunnelCore.responseLimit(for: edns, version: .v6) == 1452)
    }

    @Test func oversizedResponseIsTruncatedForTheClient() async throws {
        let server = try await FakeDNSServer.start(udp: .answer { query in
            answer(to: query, count: DNSQuery(payload: query)?.name.hasPrefix("big") == true ? 40 : 1)
        })
        defer { server.stop() }
        let (core, container, sink) = try makeCore(upstream: "127.0.0.1", port: server.port)
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        core.start()
        core.handle(packets: [udpPacket("big.example")])
        await waitUntil { sink.packets.count == 1 }
        core.handle(packets: [udpPacket("small.example", version: .v6)])
        await waitUntil { sink.packets.count == 2 }
        let status = core.sync { $0 }
        core.stop()

        try #require(sink.packets.count == 2)
        let big = try #require(UDPPacket(parsing: [UInt8](sink.packets[0])))
        let truncated = try #require(DNSResponse(payload: big.payload))
        #expect(truncated.isTruncated)
        #expect(truncated.answers.isEmpty)
        #expect(big.payload == DNSQuery(payload: dnsQuery("big.example"))?.truncatedResponse())
        let small = try #require(UDPPacket(parsing: [UInt8](sink.packets[1])))
        #expect(small.version == .v6)
        #expect(small.payload == answer(to: dnsQuery("small.example"), count: 1))
        #expect(sink.protocols == [NSNumber(value: AF_INET), NSNumber(value: AF_INET6)])
        #expect(status.truncatedToClient == 1)
        #expect(status.forwarded == 2)
        #expect(status.tcpUpstreamRetries == 0)
        let events = container.recentEvents(limit: 10)
        #expect(events.first { $0.domain == "big.example" }?.truncated == true)
    }

    @Test func countsTCPRetriesUpstream() async throws {
        let server = try await FakeDNSServer.start(udp: .answer { answer(to: $0, count: 0, truncated: true) },
                                                   tcp: .answer { answer(to: $0, count: 2) })
        defer { server.stop() }
        let (core, container, sink) = try makeCore(upstream: "127.0.0.1", port: server.port)
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        core.start()
        core.handle(packets: [udpPacket("a.example")])
        await waitUntil { sink.packets.count == 1 }
        let status = core.sync { $0 }
        core.stop()
        #expect(status.tcpUpstreamRetries == 1)
        #expect(status.truncatedToClient == 0)
        let reply = try #require(sink.packets.first.flatMap { UDPPacket(parsing: [UInt8]($0)) })
        #expect(DNSResponse(payload: reply.payload)?.answers.count == 2)
    }

    @Test func countsMismatchedUpstreamAnswersAcrossReloads() async throws {
        let server = try await FakeDNSServer.start(udp: .duplicate(.answer { answer(to: $0, count: 1) }))
        defer { server.stop() }
        let (core, container, sink) = try makeCore(upstream: "127.0.0.1", port: server.port)
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        core.start()
        core.handle(packets: [udpPacket("a.example", id: 0x0101), udpPacket("b.example", id: 0x0101, sourcePort: 50124)])
        await waitUntil { sink.packets.count == 2 && server.answersSent == 4 }
        try await Task.sleep(nanoseconds: 200_000_000) // let the duplicates reach the resolver
        // Both clients get their own answer with their own id; each duplicate is dropped.
        let replies = sink.packets.compactMap { UDPPacket(parsing: [UInt8]($0)) }
        #expect(Set(replies.compactMap { DNSMessage.firstQuestion($0.payload)?.name }) == ["a.example", "b.example"])
        #expect(replies.allSatisfy { dnsID($0.payload) == 0x0101 })
        // A reload to another upstream releases the resolver; its count is kept.
        try container.saveConfiguration(FilterConfiguration(revision: 2, upstreamDNS: "127.0.0.2"))
        core.reloadConfiguration()
        _ = core.sync { $0 }
        core.stop()
        #expect(container.loadStatus()?.upstreamMismatchedAnswers == 2)
        #expect(sink.packets.count == 2)
    }

    @Test func tcpSynToDNSPortIsReset() throws {
        let (core, container, sink) = try makeCore(upstream: "")
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        core.start()
        core.handle(packets: [Data(tcpPacket())])
        let status = core.sync { $0 }
        core.stop()

        #expect(status.rejectedTCP == 1)
        #expect(status.ignoredPackets == 0)
        #expect(status.totalQueries == 0)
        #expect(sink.protocols == [NSNumber(value: AF_INET)])
        let reset = try #require(sink.packets.first.flatMap { TCPSegment(parsing: [UInt8]($0)) })
        #expect(reset.flags.contains(.rst))
        #expect(reset.destinationPort == 50000)
    }

    @Test func overloadedQueryGetsServfail() async throws {
        let server = try await FakeDNSServer.start(udp: .silent)
        defer { server.stop() }
        let (core, container, sink) = try makeCore(upstream: "127.0.0.1", port: server.port, timeout: 30, maxInFlight: 1)
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        core.start()
        core.handle(packets: [udpPacket("first.example"), udpPacket("second.example")])
        await waitUntil { sink.packets.count == 1 }
        let status = core.sync { $0 }
        core.stop()

        let reply = try #require(sink.packets.first.flatMap { UDPPacket(parsing: [UInt8]($0)) })
        let response = try #require(DNSResponse(payload: reply.payload))
        #expect(response.responseCode == 2)
        #expect(reply.payload == DNSQuery(payload: dnsQuery("second.example"))?.errorResponse(rcode: 2))
        #expect(status.overloadedQueries == 1)
        #expect(status.upstreamFailures == 0)
        #expect(status.totalQueries == 2)
        #expect(sink.packets.count == 1) // the cancelled first query wrote nothing
    }

    @Test func stopCancelsPendingQueriesAndSilencesTheWriter() async throws {
        let server = try await FakeDNSServer.start(udp: .silent)
        defer { server.stop() }
        let (core, container, sink) = try makeCore(upstream: "127.0.0.1", port: server.port, timeout: 0.3,
                                                   blocked: ["ads.example"])
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        core.start()
        core.handle(packets: [udpPacket("a.example"), udpPacket("b.example"), udpPacket("c.example")])
        #expect(core.inFlightCount == 3)

        // A reload that switches the upstream retires the resolver with the pending queries.
        try container.saveConfiguration(FilterConfiguration(revision: 2, customBlocked: ["ads.example"], upstreamDNS: "localhost"))
        core.reloadConfiguration()
        _ = core.sync { $0 }
        #expect(core.inFlightCount == 3)

        core.stop()
        #expect(core.inFlightCount == 0)
        core.handle(packets: [udpPacket("ads.example")]) // would be blocked while running
        try await Task.sleep(nanoseconds: 800_000_000)   // well past the upstream timeout
        let status = core.sync { $0 }

        #expect(sink.packets.isEmpty)
        #expect(status.upstreamFailures == 0)
        #expect(status.blocked == 0)
        #expect(container.loadStatus()?.upstreamFailures == 0)
        #expect(container.loadStatus()?.configRevision == 2)
        #expect(container.recentEvents(limit: 10).allSatisfy { $0.failure == nil })
        core.stop() // idempotent
    }
}
