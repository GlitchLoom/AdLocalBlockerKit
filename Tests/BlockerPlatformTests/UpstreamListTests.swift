import Foundation
import Testing
import BlockerCore
import BlockerResolver
import BlockerTestSupport
@testable import BlockerPlatform
import BlockerStorage

// Fix 3, second part: the upstream list in `FilterConfiguration` (lenient decoding, encoding
// readable by older extensions, editing) and failover through `DNSTunnelCore` (events, status,
// reload, and the privacy rule: a single configured upstream is the only host ever contacted).

private let primary = "192.0.2.1"
private let fallback = "192.0.2.2"

/// Hosts that answer; read on the core's queue by the fake transports.
private final class Reachability: @unchecked Sendable {
    private let lock = NSLock()
    private var answering: Set<String>
    init(_ answering: Set<String>) { self.answering = answering }
    func answers(_ host: String) -> Bool { lock.lock(); defer { lock.unlock() }; return answering.contains(host) }
}

@Suite struct UpstreamFailoverCoreTests {
    private func makeCore(_ container: SharedContainer, upstreams: [String], answering: Set<String>,
                          sink: PacketSink) throws -> (DNSTunnelCore, FakeDatagramTransportFactory) {
        try container.saveConfiguration(FilterConfiguration(revision: 1, upstreams: upstreams))
        let reachability = Reachability(answering)
        let factory = FakeDatagramTransportFactory { host, datagram in
            reachability.answers(host) ? [answer(to: datagram, count: 1)] : []
        }
        let core = DNSTunnelCore(container: container, statusInterval: 60, maxInFlight: 128, upstreamPort: 53,
                                 upstreamTimeout: 0.2,
                                 upstreamTransportOptions: UpstreamTransportOptions(retransmission: .disabled),
                                 upstreamTransportFactory: factory) { sink.append($0, $1) }
        return (core, factory)
    }

    private func makeContainer() -> SharedContainer {
        SharedContainer(baseURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    }

    @Test func aSilentPrimaryMovesTrafficToTheFallbackAndEventsNameIt() async throws {
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let sink = PacketSink()
        let (core, factory) = try makeCore(container, upstreams: [primary, fallback], answering: [fallback], sink: sink)
        core.start()
        #expect(core.sync { $0.activeUpstream } == primary)
        // Three queries time out on the primary (nothing written: `.silence`)...
        core.handle(packets: (0..<3).map { udpPacket("lost\($0).example", sourcePort: UInt16(50_000 + $0)) })
        await waitUntil { core.inFlightCount == 0 }
        #expect(sink.count == 0)
        // ...then traffic goes to the fallback.
        core.handle(packets: (0..<2).map { udpPacket("ok\($0).example", sourcePort: UInt16(51_000 + $0)) })
        await waitUntil { sink.count == 2 }
        #expect(sink.count == 2)
        core.stop()

        let status = try #require(container.loadStatus())
        #expect(status.activeUpstream == fallback)
        #expect(status.upstreamFailovers == 1)
        #expect(status.upstreamFailures == 3 && status.forwarded == 2)
        let events = container.recentEvents(limit: 10)
        #expect(events.filter { $0.failure != nil }.map(\.upstream) == [primary, primary, primary])
        #expect(events.filter { $0.failure == nil }.map(\.upstream) == [fallback, fallback])
        #expect(factory.hosts == [primary, fallback])
    }

    @Test func aSingleSilentUpstreamIsTheOnlyHostEverContacted() async throws {
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let sink = PacketSink()
        let (core, factory) = try makeCore(container, upstreams: [primary], answering: [], sink: sink)
        core.start()
        for round in 0..<3 {
            core.handle(packets: (0..<5).map { udpPacket("q\(round)-\($0).example", sourcePort: UInt16(50_000 + round * 10 + $0)) })
            await waitUntil { core.inFlightCount == 0 }
        }
        core.stop()
        #expect(factory.hosts == [primary])
        let status = try #require(container.loadStatus())
        #expect(status.upstreamFailures == 15)
        #expect(status.activeUpstream == primary && status.upstreamFailovers == 0)
    }

    @Test func reloadRebuildsTheSetOnlyWhenTheListChanges() async throws {
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let sink = PacketSink()
        let (core, _) = try makeCore(container, upstreams: [primary, fallback], answering: [fallback], sink: sink)
        core.start()
        core.handle(packets: (0..<3).map { udpPacket("lost\($0).example", sourcePort: UInt16(50_000 + $0)) })
        await waitUntil { core.inFlightCount == 0 }
        let first = core.currentUpstreams
        #expect(first.hosts == [primary, fallback])

        // Same list, other settings: same set, failover state kept.
        try container.saveConfiguration(FilterConfiguration(revision: 2, upstreams: [primary, fallback], logAllQueries: false))
        core.reloadConfiguration()
        #expect(core.sync { $0.configRevision } == 2)
        #expect(core.currentUpstreams.identity == first.identity)
        #expect(core.sync { $0.activeUpstream } == fallback)

        // Another order: a new set (starting on its primary); failovers keep counting.
        try container.saveConfiguration(FilterConfiguration(revision: 3, upstreams: [fallback, primary]))
        core.reloadConfiguration()
        #expect(core.sync { $0.configRevision } == 3)
        #expect(core.currentUpstreams.identity != first.identity)
        #expect(core.currentUpstreams.hosts == [fallback, primary])
        #expect(core.sync { $0.activeUpstream } == fallback)
        core.stop()
        #expect(container.loadStatus()?.upstreamFailovers == 1)
    }
}
