import Foundation
import Network
import Testing
import BlockerCore
@testable import BlockerPlatform

// Reliability of forwarding: TCP retry of truncated answers, in-flight limit, truncation towards
// the client, TCP resets, stop lifecycle, status compatibility. Everything runs against a local
// fake DNS server on 127.0.0.1: no internet needed.

private typealias ResolverError = UDPUpstreamResolver.ResolverError

private func dnsQuery(_ name: String, id: UInt16 = 0x1234) -> [UInt8] {
    var p: [UInt8] = [UInt8(id >> 8), UInt8(id & 0xFF), 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0]
    for label in name.split(separator: ".") {
        p.append(UInt8(label.utf8.count))
        p.append(contentsOf: label.utf8)
    }
    p.append(contentsOf: [0, 0, 1, 0, 1]) // root, type A, class IN
    return p
}

private func udpPacket(_ name: String, version: UDPPacket.Version = .v4) -> Data {
    let prefix: [UInt8] = [0xfd, 0, 0xad, 0x10, 0x0c, 0xa1, 0, 0, 0, 0, 0, 0, 0, 0, 0]
    var source: [UInt8] = [198, 18, 0, 1]
    var destination: [UInt8] = [198, 18, 0, 2]
    if version == .v6 {
        source = prefix + [1]
        destination = prefix + [2]
    }
    return Data(UDPPacket(version: version, source: source, destination: destination,
                          sourcePort: 50123, destinationPort: 53, payload: dnsQuery(name)).serialized())
}

/// IPv4 + TCP segment without options or payload (checksums are not verified by the parser).
private func tcpPacket(destinationPort: UInt16 = 53, flags: UInt8 = 0x02, sequence: UInt32 = 1000) -> [UInt8] {
    var p: [UInt8] = [0x45, 0, 0, 40, 0, 0, 0x40, 0, 64, 6, 0, 0, 198, 18, 0, 1, 198, 18, 0, 2]
    p += [0xC3, 0x50, UInt8(destinationPort >> 8), UInt8(destinationPort & 0xFF)]
    p += [UInt8(sequence >> 24), UInt8((sequence >> 16) & 0xFF), UInt8((sequence >> 8) & 0xFF), UInt8(sequence & 0xFF)]
    p += [0, 0, 0, 0, 0x50, flags, 0xFF, 0xFF, 0, 0, 0, 0]
    return p
}

/// A response to `query` with `count` A records; `truncated` sets the TC bit.
private func answer(to query: [UInt8], count: Int, truncated: Bool = false) -> [UInt8] {
    var p: [UInt8] = [query[0], query[1], 0x81 | (truncated ? 0x02 : 0), 0x80, 0, 1,
                      UInt8(count >> 8), UInt8(count & 0xFF), 0, 0, 0, 0]
    p += query[12...]
    for i in 0..<count {
        p += [0xC0, 0x0C, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 10, 0, UInt8(i >> 8), UInt8(i & 0xFF)]
    }
    return p
}

/// Polls `condition` until it holds or the timeout expires.
private func waitUntil(_ timeout: TimeInterval = 3, _ condition: () -> Bool) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition(), Date() < deadline {
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
}

/// Collects what the core writes; the writer runs on the core's queue.
private final class PacketSink: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [(Data, NSNumber)] = []

    func append(_ packets: [Data], _ protocols: [NSNumber]) {
        lock.lock(); defer { lock.unlock() }
        storage += zip(packets, protocols).map { ($0, $1) }
    }

    var packets: [Data] { lock.lock(); defer { lock.unlock() }; return storage.map(\.0) }
    var protocols: [NSNumber] { lock.lock(); defer { lock.unlock() }; return storage.map(\.1) }
}

/// Minimal DNS server on 127.0.0.1, UDP and TCP on the same port.
private final class FakeDNSServer: @unchecked Sendable {
    enum Behavior {
        /// Answers with the bytes returned for the query.
        case answer(@Sendable ([UInt8]) -> [UInt8])
        /// Receives but never answers (UDP) / closes the connection at once (TCP).
        case silent
        /// No listener at all (TCP only: connections are refused).
        case absent
    }

    private let queue = DispatchQueue(label: "fake-dns-server")
    private var listeners: [NWListener] = []
    private var connections: [NWConnection] = []
    private(set) var port: UInt16 = 0

    static func start(udp: Behavior, tcp: Behavior = .absent) async throws -> FakeDNSServer {
        // TCP and UDP port spaces are separate, so the UDP port is almost always free for TCP;
        // retry with a new port otherwise.
        var lastError: Error?
        for _ in 0..<5 {
            let server = FakeDNSServer()
            do {
                let udpListener = try await server.listen(tcp: false, port: .any, behavior: udp)
                server.port = udpListener.port?.rawValue ?? 0
                if case .absent = tcp {} else {
                    _ = try await server.listen(tcp: true, port: NWEndpoint.Port(rawValue: server.port)!, behavior: tcp)
                }
                return server
            } catch {
                server.stop()
                lastError = error
            }
        }
        throw lastError!
    }

    func stop() {
        queue.sync {
            listeners.forEach { $0.cancel() }
            connections.forEach { $0.cancel() }
            listeners.removeAll()
            connections.removeAll()
        }
    }

    private func listen(tcp isTCP: Bool, port: NWEndpoint.Port, behavior: Behavior) async throws -> NWListener {
        let parameters: NWParameters = isTCP ? .tcp : .udp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [self] connection in
            connections.append(connection)
            connection.start(queue: queue)
            if isTCP { serveTCP(connection, behavior) } else { serveUDP(connection, behavior) }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            final class Once: @unchecked Sendable { var done = false } // touched on `queue` only
            let once = Once()
            listener.stateUpdateHandler = { state in
                guard !once.done else { return }
                switch state {
                case .ready: once.done = true; continuation.resume()
                case .failed(let error): once.done = true; continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
        queue.sync { listeners.append(listener) }
        return listener
    }

    private func serveUDP(_ connection: NWConnection, _ behavior: Behavior) {
        connection.receiveMessage { [self] data, _, _, error in
            guard let data, error == nil else { return }
            if case .answer(let respond) = behavior {
                connection.send(content: Data(respond([UInt8](data))), completion: .idempotent)
            }
            serveUDP(connection, behavior)
        }
    }

    private func serveTCP(_ connection: NWConnection, _ behavior: Behavior) {
        guard case .answer(let respond) = behavior else {
            connection.cancel()
            return
        }
        connection.receive(minimumIncompleteLength: 2, maximumLength: 2) { prefix, _, _, _ in
            guard let prefix, prefix.count == 2 else { return }
            let length = Int(prefix[prefix.startIndex]) << 8 | Int(prefix[prefix.startIndex + 1])
            connection.receive(minimumIncompleteLength: length, maximumLength: length) { body, _, _, _ in
                guard let body else { return }
                let response = respond([UInt8](body))
                connection.send(content: Data([UInt8(response.count >> 8), UInt8(response.count & 0xFF)] + response),
                                completion: .idempotent)
            }
        }
    }
}

private func resolve(_ resolver: UDPUpstreamResolver, _ query: [UInt8],
                     on queue: DispatchQueue) async -> Result<UDPUpstreamResolver.Response, Error> {
    await withCheckedContinuation { continuation in
        queue.async { resolver.resolve(query) { continuation.resume(returning: $0) } }
    }
}

private func resolverError(_ result: Result<UDPUpstreamResolver.Response, Error>) -> ResolverError? {
    if case .failure(let error) = result { return error as? ResolverError }
    return nil
}

@Suite struct UpstreamResolverReliabilityTests {
    @Test func returnsNormalAnswer() async throws {
        let server = try await FakeDNSServer.start(udp: .answer { answer(to: $0, count: 1) })
        defer { server.stop() }
        let queue = DispatchQueue(label: "test")
        let resolver = UDPUpstreamResolver(host: "127.0.0.1", port: server.port, timeout: 3, queue: queue)

        let response = try await resolve(resolver, dnsQuery("a.example"), on: queue).get()
        #expect(response.tcpRetry == nil)
        let parsed = try #require(DNSResponse(payload: response.message))
        #expect(parsed.id == 0x1234)
        #expect(parsed.answers.count == 1)
        #expect(queue.sync { resolver.inFlightCount } == 0)
    }

    @Test func retriesTruncatedAnswerOverTCP() async throws {
        let server = try await FakeDNSServer.start(udp: .answer { answer(to: $0, count: 0, truncated: true) },
                                                   tcp: .answer { answer(to: $0, count: 100) })
        defer { server.stop() }
        let queue = DispatchQueue(label: "test")
        let resolver = UDPUpstreamResolver(host: "127.0.0.1", port: server.port, timeout: 3, queue: queue)

        let response = try await resolve(resolver, dnsQuery("big.example"), on: queue).get()
        #expect(response.tcpRetry == .succeeded)
        #expect(response.message == answer(to: dnsQuery("big.example"), count: 100))
        let parsed = try #require(DNSResponse(payload: response.message))
        #expect(!parsed.isTruncated)
    }

    @Test(arguments: [false, true])
    func returnsTruncatedAnswerWhenTCPFails(refused: Bool) async throws {
        let server = try await FakeDNSServer.start(udp: .answer { answer(to: $0, count: 0, truncated: true) },
                                                   tcp: refused ? .absent : .silent)
        defer { server.stop() }
        let queue = DispatchQueue(label: "test")
        let resolver = UDPUpstreamResolver(host: "127.0.0.1", port: server.port, timeout: 2, queue: queue)

        let response = try await resolve(resolver, dnsQuery("big.example"), on: queue).get()
        #expect(response.tcpRetry == .failed)
        #expect(response.message == answer(to: dnsQuery("big.example"), count: 0, truncated: true))
        #expect(queue.sync { resolver.inFlightCount } == 0)
    }

    @Test func tcpRetryCanBeDisabled() async throws {
        let server = try await FakeDNSServer.start(udp: .answer { answer(to: $0, count: 0, truncated: true) },
                                                   tcp: .answer { answer(to: $0, count: 100) })
        defer { server.stop() }
        let queue = DispatchQueue(label: "test")
        let resolver = UDPUpstreamResolver(host: "127.0.0.1", port: server.port, timeout: 2,
                                           retriesTruncatedOverTCP: false, queue: queue)
        let response = try await resolve(resolver, dnsQuery("big.example"), on: queue).get()
        #expect(response.tcpRetry == nil)
        #expect(DNSResponse(payload: response.message)?.isTruncated == true)
    }

    @Test func limitsQueriesInFlightAndCancelsThem() async throws {
        let server = try await FakeDNSServer.start(udp: .silent)
        defer { server.stop() }
        let queue = DispatchQueue(label: "test")
        let resolver = UDPUpstreamResolver(host: "127.0.0.1", port: server.port, timeout: 30, maxInFlight: 4, queue: queue)

        final class Results: @unchecked Sendable { var errors: [ResolverError?] = [] } // touched on `queue` only
        let results = Results()
        queue.sync {
            for i in 0..<6 {
                resolver.resolve(dnsQuery("q\(i).example")) { results.errors.append(resolverError($0)) }
            }
            #expect(resolver.inFlightCount == 4)
            #expect(results.errors.isEmpty) // completions are always asynchronous
        }
        await waitUntil { queue.sync { results.errors.count == 2 } }
        queue.sync {
            #expect(results.errors == [.overloaded, .overloaded])
            #expect(resolver.inFlightCount == 4)
            resolver.cancelAll()
            #expect(resolver.inFlightCount == 0)
            #expect(results.errors.count == 6)
            #expect(results.errors.dropFirst(2).allSatisfy { $0 == .cancelled })
        }
        // A free slot is usable again.
        queue.sync { resolver.resolve(dnsQuery("again.example")) { results.errors.append(resolverError($0)) } }
        #expect(queue.sync { resolver.inFlightCount } == 1)
        queue.sync { resolver.cancelAll() }
    }
}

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

@Suite struct TunnelStatusCompatibilityTests {
    @Test func decodesOldFormatWithoutNewCounters() throws {
        let old = #"{"startedAt":0,"updatedAt":10,"memoryFootprintBytes":1000,"peakMemoryFootprintBytes":2000,"totalQueries":5,"blocked":2,"forwarded":3,"upstreamFailures":1,"ignoredPackets":4,"loadedDomains":100,"configRevision":7,"lastReloadDuration":0.5}"#
        let status = try JSONDecoder().decode(TunnelStatus.self, from: Data(old.utf8))
        #expect(status.totalQueries == 5 && status.blocked == 2 && status.forwarded == 3)
        #expect(status.upstreamFailures == 1 && status.ignoredPackets == 4)
        #expect(status.configRevision == 7 && status.peakMemoryFootprintBytes == 2000)
        #expect(status.overloadedQueries == 0)
        #expect(status.tcpUpstreamRetries == 0)
        #expect(status.truncatedToClient == 0)
        #expect(status.rejectedTCP == 0)
        #expect(status.lastError == nil)

        let minimal = try JSONDecoder().decode(TunnelStatus.self, from: Data(#"{"startedAt":0,"updatedAt":0}"#.utf8))
        #expect(minimal == TunnelStatus(startedAt: Date(timeIntervalSinceReferenceDate: 0)))
    }

    @Test func roundTripsNewCounters() throws {
        var status = TunnelStatus(startedAt: Date(timeIntervalSince1970: 100))
        status.overloadedQueries = 1
        status.tcpUpstreamRetries = 2
        status.truncatedToClient = 3
        status.rejectedTCP = 4
        status.lastError = "x"
        #expect(try JSONDecoder().decode(TunnelStatus.self, from: JSONEncoder().encode(status)) == status)
    }
}
