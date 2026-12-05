import Foundation
import Testing
import BlockerCore
import BlockerTestSupport
@testable import BlockerPlatform
import BlockerStorage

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
        #expect(payload == dnsQuery("www.apple.com"))
        #expect(request.destinationPort == 53)
        #expect(parsed?.name == "www.apple.com")
        #expect(parsed?.type == 1)
        #expect(!allowlisted)
    }

    @Test func ignoresNonDNS() {
        #expect(processor.process(ipPacket("a.com", destinationPort: 443)) == .ignored)
        #expect(processor.process([0x45]) == .ignored)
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
        core.handle(packets: [Data(ipPacket("ads.example.com")), Data(ipPacket("a.com", destinationPort: 80)),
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

    @Test func queueIsUserInitiated() {
        let container = temporaryContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let core = DNSTunnelCore(container: container) { _, _ in }
        #expect(core.queueQoS == .userInitiated)
    }

    @Test func flushLeewayIsOneSecondCappedAtHalfTheInterval() {
        #expect(DNSTunnelCore.flushLeeway(for: 3) == .nanoseconds(1_000_000_000))
        #expect(DNSTunnelCore.flushLeeway(for: 60) == .nanoseconds(1_000_000_000))
        #expect(DNSTunnelCore.flushLeeway(for: 0.2) == .nanoseconds(100_000_000))
        #expect(DNSTunnelCore.flushLeeway(for: 0) == .nanoseconds(0))
    }

    @Test func periodicFlushHappensWithinIntervalPlusLeeway() async throws {
        let container = temporaryContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        try container.saveConfiguration(FilterConfiguration(revision: 1, customBlocked: ["ads.example.com"],
                                                            upstreamDNS: ""))
        let interval: TimeInterval = 0.2
        let core = DNSTunnelCore(container: container, statusInterval: interval) { _, _ in }
        let started = Date()
        core.start()
        // The reload flush at start writes `blocked == 0`; only the timer can write the block
        // before `stop()`.
        core.handle(packets: [Data(ipPacket("ads.example.com"))])
        #expect(core.sync { $0.blocked } == 1)

        // Interval + leeway (0.3 s), plus generous slack for a loaded test machine.
        let deadline = started.addingTimeInterval(interval * 1.5 + 1.0)
        while container.loadStatus()?.blocked != 1, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let elapsed = Date().timeIntervalSince(started)
        core.stop()
        #expect(container.loadStatus()?.blocked == 1)
        #expect(elapsed < interval * 1.5 + 1.0)
    }
}
