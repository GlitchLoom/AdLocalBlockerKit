import Foundation
import Network
import Testing
import BlockerCore
import BlockerResolver
import BlockerTestSupport
@testable import BlockerPlatform
import BlockerStorage

extension Benchmarks {
    /// Parse + decide per query with a list the size of AdGuard DNS (~194k domains).
    @Test func decisionCost() throws {
        let listSize = 194_000
        let buildStart = now()
        let list = ListCompiler.synthetic(count: listSize)
        let buildMs = elapsedMs(since: buildStart)
        // The Firefox canary set comes first, as with the default configuration (T13).
        let filter = DomainFilter(allowed: .empty, customBlocked: .empty,
                                  sources: [BuiltInDomainSet.firefoxCanary.filterSource,
                                            FilterSource(id: "bench", domains: list.domains)])
        let processor = DNSRequestProcessor(filter: filter, mode: .nullIP)

        // 90 % misses (the common case: allowed, every parent domain is looked up) and 10 % hits
        // on subdomains of list entries. The hit names repeat `ListCompiler.synthetic`'s formula:
        // if it changes they become misses, which the `blocked` field makes visible.
        let names: [String] = (0..<10_000).map { i in
            if i % 10 == 0 {
                let j = i * 17 % listSize
                return "www.h\(String(j, radix: 36))-\(String(j &* 2_654_435_761 % 1_000_003, radix: 36)).synthetic\(j % 997).test"
            }
            return "img\(i).cdn\(i % 50).news-site\(i % 7).com"
        }
        let packets = names.map { ipPacket($0) }
        let iterations = 200_000
        let date = Date()

        var blocked = 0
        let parseStart = now()
        for i in 0..<iterations {
            guard let packet = UDPPacket(parsing: packets[i % packets.count]),
                  let query = DNSQuery(payload: packet.payload) else { continue }
            if case .block = filter.decide(query.name, at: date) { blocked += 1 }
        }
        let parseDecide = elapsedMs(since: parseStart) * 1000 / Double(iterations)

        var processed = 0
        let processStart = now()
        for i in 0..<iterations {
            if case .blocked = processor.process(packets[i % packets.count]) { processed += 1 }
        }
        let process = elapsedMs(since: processStart) * 1000 / Double(iterations)

        report("decision", [("list", "\(list.domains.count)"), ("listBuild", ms(buildMs)),
                            ("parse+decide", us(parseDecide) + "/query"),
                            ("processor.process", us(process) + "/query"),
                            ("blocked", percent(blocked, of: iterations)), ("iterations", "\(iterations)")])
        #expect(processed == blocked)
    }

    /// CNAME uncloaking (T12) cost per forwarded answer: reading the CNAME chain and deciding the
    /// queried name plus each target, with the ~194k list and the canary set. `chain=3` is the
    /// worst common case (no target blocked, so every name is looked up); `noCNAME` is what plain
    /// answers pay (the chain read only).
    @Test func cnameUncloakingCost() throws {
        let list = ListCompiler.synthetic(count: 194_000)
        let filter = DomainFilter(allowed: .empty, customBlocked: .empty,
                                  sources: [BuiltInDomainSet.firefoxCanary.filterSource,
                                            FilterSource(id: "bench", domains: list.domains)])
        let names = (0..<1000).map { "img\($0).news-site\($0 % 7).com" }
        let chained = names.map { name in
            cnameAnswer(to: dnsQuery(name), chain: ["\(name).edgekey.net", "e\(name.count).a.akamaiedge.net",
                                                    "e\(name.count).dscb.akamaiedge.net"])
        }
        let plain = names.map { answer(to: dnsQuery($0), count: 2) }
        let iterations = 100_000
        let date = Date()

        func measure(_ answers: [[UInt8]]) -> (perAnswer: Double, blocked: Int) {
            var blocked = 0
            let start = now()
            for i in 0..<iterations {
                let index = i % answers.count
                if DNSTunnelCore.cnameBlock(in: answers[index], queriedName: names[index], filter: filter, at: date) != nil {
                    blocked += 1
                }
            }
            return (elapsedMs(since: start) * 1000 / Double(iterations), blocked)
        }
        let chain = measure(chained)
        let none = measure(plain)
        report("uncloak/answer", [("cnameChain3", us(chain.perAnswer) + "/answer"),
                                  ("noCNAME", us(none.perAnswer) + "/answer"),
                                  ("list", "\(list.domains.count)"), ("iterations", "\(iterations)")])
        #expect(chain.blocked == 0 && none.blocked == 0)
    }

    /// Serial-queue time to dispatch 150 forwarded queries: parse, decide, create and start one
    /// upstream connection each. The upstream never answers, so only the dispatch is measured.
    @Test func dispatchCost() async throws {
        let upstream = try await Upstream.fake(.silent)
        defer { upstream.stop() }
        var samples: [Double] = []
        for _ in 0..<5 {
            samples.append(try runCoreBurst(hostCount: 50, upstream: upstream, maxInFlight: 1024, waitForAnswers: false).dispatchMs)
        }
        let d = Distribution(samples)
        report("dispatch/core n=150", [("median", ms(d.median)), ("max", ms(d.max)),
                                       ("perQuery", us(d.median * 1000 / 150)), ("runs", "\(samples.count)"), ("maxInFlight", "1024")])
    }

    @Test func burstsThroughCoreFakeUpstream() async throws {
        let upstream = try await Upstream.fake()
        defer { upstream.stop() }
        try await coreBursts(upstream)
    }

    @Test(.enabled(if: Gate.network, "set NETWORK_TESTS=1 for the real upstream"))
    func burstsThroughCoreRealUpstream() async throws {
        try await coreBursts(.real)
    }

    /// The first burst in the process pays Network.framework's cold start (path evaluation,
    /// first flows), so a single host is measured cold first, then every size warm.
    private func coreBursts(_ upstream: Upstream) async throws {
        let cold = try runCoreBurst(hostCount: 1, upstream: upstream)
        report("burst/core/\(upstream.label) n=3 cold", cold.fields)
        for hosts in burstHostCounts {
            let result = try runCoreBurst(hostCount: hosts, upstream: upstream)
            report("burst/core/\(upstream.label) n=\(hosts * typesPerHost.count)", result.fields)
            if upstream.server == nil { try await Task.sleep(nanoseconds: 300_000_000) }
        }
    }

    /// Fix 3: a burst of 150 queries through the core against a fake resolver that drops 20 % of
    /// the datagrams it receives (seeded, so the same indexes every run), with the resolver's
    /// retransmission on (default options) and off. Several runs, each on a fresh server.
    @Test func lossyBurstThroughCore() async throws {
        for (label, retransmission) in [("on", RetransmissionOptions()), ("off", RetransmissionOptions.disabled)] {
            var results: [BurstResult] = []
            for run in 0..<3 {
                let upstream = try await Upstream.fake(.dropping(.fraction(0.2, seed: UInt64(run + 1)),
                                                                 .answer { answer(to: $0, count: 1) }))
                results.append(try runCoreBurst(hostCount: 50, upstream: upstream,
                                                transportOptions: UpstreamTransportOptions(retransmission: retransmission)))
                upstream.stop()
            }
            // Pooled latencies of the runs; counts summed.
            var pooled = BurstResult(total: results.reduce(0) { $0 + $1.total })
            pooled.latencies = results.flatMap(\.latencies)
            pooled.unanswered = results.reduce(0) { $0 + $1.unanswered }
            pooled.servfail = results.reduce(0) { $0 + $1.servfail }
            pooled.status.upstreamFailures = results.reduce(0) { $0 + $1.status.upstreamFailures }
            pooled.status.upstreamRetransmissions = results.reduce(0) { $0 + $1.status.upstreamRetransmissions }
            pooled.upstreamReceived = results.reduce(0) { $0 + ($1.upstreamReceived ?? 0) }
            pooled.upstreamAnswered = results.reduce(0) { $0 + ($1.upstreamAnswered ?? 0) }
            pooled.dispatchMs = Distribution(results.map(\.dispatchMs)).median
            report("burst/core/fake-loss20 n=150 retransmission=\(label)", pooled.fields + [("runs", "\(results.count)")])
        }
    }

    @Test func burstsThroughSharedSocketFakeUpstream() async throws {
        let upstream = try await Upstream.fake()
        defer { upstream.stop() }
        try await sharedSocketBursts(upstream)
    }

    @Test(.enabled(if: Gate.network, "set NETWORK_TESTS=1 for the real upstream"))
    func burstsThroughSharedSocketRealUpstream() async throws {
        try await sharedSocketBursts(.real)
    }

    private func sharedSocketBursts(_ upstream: Upstream) async throws {
        for hosts in burstHostCounts {
            let probe = SharedSocketProbe(upstream: upstream)
            try await probe.start()
            let receivedBefore = upstream.server?.queriesReceived ?? 0
            let (latencies, total) = probe.burst(hostCount: hosts)
            probe.stop()
            var fields = Distribution(latencies).msFields
            let unanswered = total - latencies.count
            fields.append(("unanswered", "\(unanswered) (\(percent(unanswered, of: total)))"))
            if let server = upstream.server { fields.append(("upstreamQueries", "\(server.queriesReceived - receivedBefore)")) }
            report("burst/shared-socket/\(upstream.label) n=\(total)", fields)
            if upstream.server == nil { try await Task.sleep(nanoseconds: 300_000_000) }
        }
    }

    @Test func threadsDuringBurstFakeUpstream() async throws {
        let upstream = try await Upstream.fake()
        defer { upstream.stop() }
        try await threadsDuringBurst(upstream)
    }

    @Test(.enabled(if: Gate.network, "set NETWORK_TESTS=1 for the real upstream"))
    func threadsDuringBurstRealUpstream() async throws {
        try await threadsDuringBurst(.real)
    }

    private func threadsDuringBurst(_ upstream: Upstream) async throws {
        let sampler = ThreadSampler()
        sampler.start()
        defer { sampler.stop() }
        try await Task.sleep(nanoseconds: 500_000_000) // let the process settle
        let before = threadCount()
        sampler.resetPeak()
        let result = try runCoreBurst(hostCount: 50, upstream: upstream)
        let peak = sampler.peak
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let after = threadCount()
        report("threads/core/\(upstream.label) n=150",
               [("before", "\(before)"), ("peak", "\(peak)"), ("after1s", "\(after)"),
                ("answered", "\(result.total - result.unanswered)/\(result.total)"),
                ("note", "includes-sampler-thread\(upstream.server == nil ? "" : "+fake-server-queue")")])
    }
}

extension Benchmarks {
    /// Time the DNS queue is held by one reload of a list the size of AdGuard DNS (~194k):
    /// "before" is what the reload used to run on the DNS queue (read `config.json`, map the
    /// lists, build the filter, then swap); "after" is only the swap (plus the flush snapshot),
    /// the loading having moved to the reload queue. Probes (blocked queries) sent while reloads
    /// run show the latency a client actually sees.
    @Test func reloadDNSQueueTime() throws {
        let container = temporaryContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let count = 194_000
        try container.install(ListCompiler.synthetic(count: count), id: "bench")
        try container.saveConfiguration(FilterConfiguration(
            revision: 1, lists: [ListConfiguration(id: "bench", name: "bench", domainCount: count)],
            customBlocked: ["probe.example"], upstreamDNS: ""))
        let sink = PacketSink()
        let core = DNSTunnelCore(container: container, statusInterval: 60) { sink.append($0, $1) }
        core.start()
        _ = core.sync { $0 }

        let runs = 20
        var before: [Double] = []
        for _ in 0..<runs {
            let start = now()
            let configuration = container.loadConfiguration()
            _ = container.makeFilter(for: configuration)
            before.append(elapsedMs(since: start))
        }

        var after: [Double] = []
        var load: [Double] = []
        var probes: [Double] = []
        let probe = udpPacket("probe.example")
        for _ in 0..<runs {
            core.reloadConfiguration()
            // Probe the DNS queue while the reload loads and applies.
            for _ in 0..<5 {
                let expected = sink.count + 1
                let start = now()
                core.handle(packets: [probe])
                while sink.count < expected { usleep(50) }
                probes.append(elapsedMs(since: start))
            }
            after.append(Double(core.lastReloadApplyNanoseconds) / 1e6)
            load.append(core.sync { $0.lastReloadDuration } * 1000)
        }
        core.stop()
        let b = Distribution(before), a = Distribution(after), l = Distribution(load), p = Distribution(probes)
        report("reload/dns-queue list=\(count)",
               [("before(load+build on DNS queue) median", ms(b.median)), ("before max", ms(b.max)),
                ("after(swap+flush) median", String(format: "%.3fms", a.median)), ("after max", String(format: "%.3fms", a.max)),
                ("load(off-queue) median", ms(l.median)),
                ("probe latency median", String(format: "%.3fms", p.median)), ("probe max", String(format: "%.3fms", p.max)),
                ("runs", "\(runs)")])
        #expect(sink.count == probes.count)
    }
}

// MARK: - Failover (fix 3, second part)

/// Sends the tunnel's datagrams for each configured upstream to a local port instead, so two
/// fake servers on 127.0.0.1 can stand for a primary and a fallback with different addresses.
private struct LoopbackRemapFactory: DatagramTransportFactory {
    let ports: [String: UInt16]

    func makeTransport(host: String, port: UInt16) -> DatagramTransport {
        NWDatagramTransport(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: ports[host] ?? port)!)
    }
}

extension Benchmarks {
    /// Primary unusable, fallback a local fake answering everything. Waves of 10 queries every
    /// 100 ms for 10 s through `DNSTunnelCore` with the default failover options (K = 3, probe
    /// every 30 s) and the 4 s deadline. Reports when the traffic moved (`switchAt`, polled) and
    /// `recoveredAt`: the send time of the first wave from which every wave had ≥ 95 % of its
    /// queries answered. "silent": the primary drops everything (queries fail at the deadline);
    /// "unreachable": nothing listens on its port (ICMP port unreachable, fast failures retried on
    /// the fallback).
    @Test func failoverToFallback() async throws {
        for label in ["silent", "unreachable"] {
            let fallbackServer = try await FakeDNSServer.start(udp: .answer { answer(to: $0, count: 1) })
            let primaryServer = try await FakeDNSServer.start(udp: .silent)
            let primaryPort = primaryServer.port
            if label == "unreachable" { primaryServer.stop() }
            let result = try runFailover(primaryPort: primaryPort, fallbackPort: fallbackServer.port)
            var fields = result.fields
            fields.append(("primaryQueries", "\(primaryServer.queriesReceived)"))
            fields.append(("fallbackQueries", "\(fallbackServer.queriesReceived)"))
            report("failover/core/primary-\(label) fallback=fake waves=100x10", fields)
            primaryServer.stop()
            fallbackServer.stop()
        }
    }

    private struct FailoverResult {
        var switchAtMs: Double?
        var recoveredAtMs: Double?
        var answered = 0
        var total = 0
        var latenciesAfterRecovery: [Double] = []
        var status = TunnelStatus(startedAt: Date())

        var fields: [(String, String)] {
            let after = Distribution(latenciesAfterRecovery)
            return [("switchAt", switchAtMs.map(ms) ?? "never"), ("recoveredAt(95%)", recoveredAtMs.map(ms) ?? "never"),
                    ("answered", "\(answered)/\(total)"), ("afterRecovery median", ms(after.median)),
                    ("afterRecovery p90", ms(after.p90)), ("failovers", "\(status.upstreamFailovers)"),
                    ("active", status.activeUpstream ?? "nil"), ("upstreamFailures", "\(status.upstreamFailures)")]
        }
    }

    private func runFailover(primaryPort: UInt16, fallbackPort: UInt16) throws -> FailoverResult {
        let primaryHost = "192.0.2.1", fallbackHost = "192.0.2.2" // never contacted: remapped
        let container = temporaryContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        try container.saveConfiguration(FilterConfiguration(revision: 1, upstreams: [primaryHost, fallbackHost],
                                                            logAllQueries: false))
        let sink = PacketSink()
        let factory = LoopbackRemapFactory(ports: [primaryHost: primaryPort, fallbackHost: fallbackPort])
        let core = DNSTunnelCore(container: container, statusInterval: 60, maxInFlight: DNSTunnelCore.defaultMaxInFlight,
                                 upstreamPort: 53, upstreamTimeout: answerWindow,
                                 upstreamTransportFactory: factory) { sink.append($0, $1) }
        core.start()
        _ = core.sync { $0 }

        let waves = 100, perWave = 10
        var sendTimes: [UInt64] = []
        var result = FailoverResult(total: waves * perWave)
        let start = now()
        for wave in 0..<waves {
            let packets = (0..<perWave).map { i -> Data in
                let index = wave * perWave + i
                return udpPacket(burstHosts[index % burstHosts.count], id: UInt16(index + 1),
                                 type: typesPerHost[index % typesPerHost.count], sourcePort: UInt16(20_000 + index))
            }
            sendTimes.append(now())
            core.handle(packets: packets)
            if result.switchAtMs == nil, core.currentUpstreamsActive == fallbackHost { result.switchAtMs = elapsedMs(since: start) }
            let next = start + UInt64(wave + 1) * 100_000_000
            while now() < next { usleep(1_000) }
        }
        let deadline = Date().addingTimeInterval(answerWindow + 0.5)
        while sink.count < result.total, Date() < deadline { usleep(5_000) }
        core.stop()
        result.status = container.loadStatus() ?? result.status

        // Arrival time per client port (= query index).
        var arrival: [Int: UInt64] = [:]
        for (packet, time) in zip(sink.packets, sink.times) {
            guard let reply = UDPPacket(parsing: [UInt8](packet)),
                  DNSResponse(payload: reply.payload)?.responseCode != 2 else { continue }
            let index = Int(reply.destinationPort) - 20_000
            if arrival[index] == nil { arrival[index] = time }
        }
        result.answered = arrival.count
        let answeredPerWave = (0..<waves).map { wave in (0..<perWave).filter { arrival[wave * perWave + $0] != nil }.count }
        if let first = (0..<waves).first(where: { w in answeredPerWave[w...].allSatisfy { $0 * 100 >= perWave * 95 } }) {
            result.recoveredAtMs = elapsedMs(since: start, to: sendTimes[first])
            for wave in first..<waves {
                for i in 0..<perWave {
                    if let time = arrival[wave * perWave + i] { result.latenciesAfterRecovery.append(elapsedMs(since: sendTimes[wave], to: time)) }
                }
            }
        }
        return result
    }
}
