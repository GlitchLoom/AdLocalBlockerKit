import Foundation
import Testing
import BlockerCore
import BlockerTestSupport
@testable import BlockerResolver

// The shared-socket resolver (fix 1 in docs/tunnel-performance.md): id rewriting, answer
// validation, rotation, replacement on network changes, cancellation. Mostly through
// FakeDatagramTransport (no sockets); the last suite uses FakeDNSServer on 127.0.0.1.

/// Collects resolver completions; touched on the resolver's queue only.
private final class Completions: @unchecked Sendable {
    var results: [Int: Result<UDPUpstreamResolver.Response, Error>] = [:]
    var count = 0
}

@Suite struct SharedTransportTests {
    private func makeResolver(_ factory: FakeDatagramTransportFactory, timeout: TimeInterval = 5,
                              maxInFlight: Int = 128,
                              options: UpstreamTransportOptions = UpstreamTransportOptions())
        -> (UDPUpstreamResolver, DispatchQueue) {
        let queue = DispatchQueue(label: "test")
        let resolver = UDPUpstreamResolver(host: "192.0.2.53", port: 53, timeout: timeout, maxInFlight: maxInFlight,
                                           queue: queue, transportFactory: factory, transportOptions: options)
        return (resolver, queue)
    }

    /// Starts `queries` on the queue; completion `i` lands in `completions.results[i]`.
    private func start(_ queries: [[UInt8]], on resolver: UDPUpstreamResolver, queue: DispatchQueue,
                       into completions: Completions, offset: Int = 0) {
        queue.sync {
            for (i, query) in queries.enumerated() {
                resolver.resolve(query) { result in
                    completions.results[offset + i] = result
                    completions.count += 1
                }
            }
        }
    }

    /// The datagram sent for the query asking `name` (any transport), and its transport.
    private func sent(_ name: String, in factory: FakeDatagramTransportFactory) -> (FakeDatagramTransport, [UInt8])? {
        for transport in factory.transports {
            if let datagram = transport.sent.last(where: { DNSMessage.firstQuestion($0)?.name == name }) {
                return (transport, datagram)
            }
        }
        return nil
    }

    private func message(_ completions: Completions, _ index: Int, queue: DispatchQueue) -> [UInt8]? {
        queue.sync { try? completions.results[index]?.get().message }
    }

    // MARK: Ids and validation

    @Test func sameClientIDFromTwoClientsIsAnsweredSeparately() async throws {
        let factory = FakeDatagramTransportFactory()
        let (resolver, queue) = makeResolver(factory, options: UpstreamTransportOptions(poolSize: 1))
        let completions = Completions()
        // Same id; the second pair even has the same question (two clients, one name).
        let queries = [dnsQuery("a.example", id: 7), dnsQuery("b.example", id: 7), dnsQuery("c.example", id: 9)]
        start(queries + [dnsQuery("c.example", id: 9)], on: resolver, queue: queue, into: completions)
        let transport = try #require(factory.transports.first)
        await waitUntil { transport.sent.count == 4 }
        let wire = transport.sent
        #expect(Set(wire.map(dnsID)).count == 4) // every pending query has its own id on the wire

        // Answers in reverse order, each built from what went on the wire.
        for (i, datagram) in wire.enumerated().reversed() { transport.deliver(answer(to: datagram, count: i + 1)) }
        await waitUntil { queue.sync { completions.count == 4 } }
        for i in 0..<4 {
            let expected = answer(to: i < 3 ? queries[i] : queries[2], count: i + 1)
            #expect(message(completions, i, queue: queue) == expected)
        }
        #expect(queue.sync { resolver.droppedAnswers } == 0)
    }

    @Test func outOfOrderAnswersReachTheirQueries() async throws {
        let factory = FakeDatagramTransportFactory()
        let (resolver, queue) = makeResolver(factory)
        let completions = Completions()
        let queries = (0..<20).map { dnsQuery("host\($0).example", id: 0x1234) }
        start(queries, on: resolver, queue: queue, into: completions)
        await waitUntil { factory.transports.reduce(0) { $0 + $1.sent.count } == 20 }
        #expect(factory.transports.count == 4) // the default pool, used round-robin
        for i in [7, 19, 0, 3, 12, 1, 18, 2, 4, 5, 6, 8, 9, 10, 11, 13, 14, 15, 16, 17] {
            let (transport, datagram) = try #require(sent("host\(i).example", in: factory))
            transport.deliver(answer(to: datagram, count: i % 3 + 1))
        }
        await waitUntil { queue.sync { completions.count == 20 } }
        for i in 0..<20 { #expect(message(completions, i, queue: queue) == answer(to: queries[i], count: i % 3 + 1)) }
    }

    @Test func rejectsWrongIDQuestionTransportAndNonResponses() async throws {
        let factory = FakeDatagramTransportFactory()
        let (resolver, queue) = makeResolver(factory, options: UpstreamTransportOptions(poolSize: 2))
        let completions = Completions()
        start([dnsQuery("a.example"), dnsQuery("b.example")], on: resolver, queue: queue, into: completions)
        await waitUntil { factory.transports.count == 2 && factory.transports.allSatisfy { $0.sent.count == 1 } }
        let (first, a) = try #require(sent("a.example", in: factory))
        let (second, b) = try #require(sent("b.example", in: factory))
        #expect(first !== second)

        let aID = dnsID(a)
        var unknownID = aID &+ 1
        while unknownID == dnsID(b) { unknownID &+= 1 }
        first.deliver(DNSMessage.withTransactionID(answer(to: a, count: 1), unknownID))          // unknown id
        first.deliver(answer(to: DNSMessage.withTransactionID(dnsQuery("z.example"), aID), count: 1)) // other question
        first.deliver(answer(to: DNSMessage.withTransactionID(a, aID), count: 1, truncated: false)
            .enumerated().map { $0.offset == 2 ? $0.element & 0x7F : $0.element })            // QR clear: not a response
        first.deliver(a)                                                                       // the query echoed back
        second.deliver(answer(to: a, count: 1))                                                // right answer, wrong transport
        first.deliver([0, 1, 2])                                                               // garbage
        await waitUntil { queue.sync { resolver.droppedAnswers == 6 } }
        #expect(queue.sync { completions.count } == 0)
        #expect(queue.sync { resolver.droppedAnswers } == 6)

        // The genuine answers still complete their queries, with the name compared case-insensitively.
        var upper = answer(to: a, count: 2)
        upper[13] = UInt8(ascii: "A")
        first.deliver(upper)
        second.deliver(answer(to: b, count: 1))
        await waitUntil { queue.sync { completions.count == 2 } }
        #expect(message(completions, 0, queue: queue) == DNSMessage.withTransactionID(upper, 0x1234))
        #expect(message(completions, 1, queue: queue) == answer(to: dnsQuery("b.example"), count: 1))
    }

    @Test func duplicateAndLateAnswersAreDropped() async throws {
        let factory = FakeDatagramTransportFactory()
        let (resolver, queue) = makeResolver(factory, timeout: 0.2, options: UpstreamTransportOptions(poolSize: 1))
        let completions = Completions()
        start([dnsQuery("a.example"), dnsQuery("late.example")], on: resolver, queue: queue, into: completions)
        let transport = try #require(factory.transports.first)
        await waitUntil { transport.sent.count == 2 }
        transport.deliver(answer(to: transport.sent[0], count: 1))
        transport.deliver(answer(to: transport.sent[0], count: 1)) // duplicate
        await waitUntil { queue.sync { completions.count == 2 } } // the second one times out
        #expect(resolverError(try #require(queue.sync { completions.results[1] })) == .timeout)
        transport.deliver(answer(to: transport.sent[1], count: 1)) // after the timeout
        await waitUntil { queue.sync { resolver.droppedAnswers == 2 } }
        #expect(queue.sync { completions.count } == 2)
        #expect(queue.sync { resolver.droppedAnswers } == 2)
        #expect(queue.sync { resolver.inFlightCount } == 0)
    }

    @Test func wireIDsAreRandomAndNeverCollideAmongPending() async throws {
        let factory = FakeDatagramTransportFactory()
        let (resolver, queue) = makeResolver(factory)
        let completions = Completions()
        var wireIDs: [UInt16] = []
        for round in 0..<5 {
            // 128 pending at once (the cap), all with the same client id.
            let queries = (0..<128).map { dnsQuery("r\(round)-\($0).example", id: 0x1234) }
            let before = factory.transports.map(\.sent.count) // sends of earlier rounds
            start(queries, on: resolver, queue: queue, into: completions, offset: round * 128)
            await waitUntil { factory.transports.reduce(0) { $0 + $1.sent.count } == (round + 1) * 128 }
            let datagrams = factory.transports.enumerated().flatMap { i, transport in
                transport.sent.dropFirst(i < before.count ? before[i] : 0)
            }
            #expect(Set(datagrams.map(dnsID)).count == 128)
            wireIDs += datagrams.map(dnsID)
            for (i, transport) in factory.transports.enumerated() {
                for datagram in transport.sent.dropFirst(i < before.count ? before[i] : 0) {
                    transport.deliver(answer(to: datagram, count: 1))
                }
            }
            await waitUntil { queue.sync { completions.count == (round + 1) * 128 } }
        }
        #expect(queue.sync { completions.count } == 640)
        #expect(wireIDs.filter { $0 == 0x1234 }.count <= 2) // 640 draws of 65536: client id ~never kept
        #expect(Set(wireIDs).count > 600)                   // random, not a counter reused per round
        let answers = (0..<640).compactMap { message(completions, $0, queue: queue) }
        #expect(answers.count == 640 && answers.allSatisfy { dnsID($0) == 0x1234 })
    }

    // MARK: Rotation

    @Test func rotatesAfterNQueriesWithoutLosingPendingOnes() async throws {
        let factory = FakeDatagramTransportFactory()
        let (resolver, queue) = makeResolver(factory, options: UpstreamTransportOptions(poolSize: 1, rotationQueryCount: 2))
        let completions = Completions()
        start([dnsQuery("a.example"), dnsQuery("b.example"), dnsQuery("c.example")], on: resolver, queue: queue,
              into: completions)
        await waitUntil { factory.transports.count == 2 && factory.transports[1].sent.count == 1 }
        let (old, new) = (factory.transports[0], factory.transports[1])
        #expect(old.sent.count == 2)
        #expect(!old.isCancelled) // still waiting for its answers
        #expect(queue.sync { (resolver.rotatedTransports, resolver.openTransportCount) } == (1, 2))

        old.deliver(answer(to: old.sent[0], count: 1))
        await waitUntil { queue.sync { completions.count == 1 } }
        #expect(!old.isCancelled)
        old.deliver(answer(to: old.sent[1], count: 1))
        new.deliver(answer(to: new.sent[0], count: 1))
        await waitUntil { queue.sync { completions.count == 3 } }
        #expect(old.isCancelled) // drained, then cancelled
        #expect(!new.isCancelled)
        #expect(queue.sync { resolver.openTransportCount } == 1)
        for (i, name) in ["a.example", "b.example", "c.example"].enumerated() {
            #expect(message(completions, i, queue: queue) == answer(to: dnsQuery(name), count: 1))
        }
    }

    @Test func rotatesAfterTSecondsAndClosesAnIdleOldTransportAtOnce() async throws {
        let factory = FakeDatagramTransportFactory(responder: { [answer(to: $0, count: 1)] })
        let (resolver, queue) = makeResolver(factory, options: UpstreamTransportOptions(poolSize: 1, rotationInterval: 0.3))
        #expect((try? await resolve(resolver, dnsQuery("a.example"), on: queue).get()) != nil)
        #expect((try? await resolve(resolver, dnsQuery("b.example"), on: queue).get()) != nil)
        #expect(factory.transports.count == 1) // younger than T
        try await Task.sleep(nanoseconds: 400_000_000)
        #expect((try? await resolve(resolver, dnsQuery("c.example"), on: queue).get()) != nil)
        #expect(factory.transports.count == 2)
        #expect(factory.transports[0].isCancelled) // nothing pending: cancelled right away
        #expect(queue.sync { resolver.rotatedTransports } == 1)
    }

    // MARK: Network changes

    enum PathEvent: String, CaseIterable { case failed, notViable, betterPath }

    @Test(arguments: PathEvent.allCases)
    func replacesTransportAndResendsPendingQueries(event: PathEvent) async throws {
        let factory = FakeDatagramTransportFactory()
        let (resolver, queue) = makeResolver(factory, options: UpstreamTransportOptions(poolSize: 1))
        let completions = Completions()
        start([dnsQuery("a.example", id: 1), dnsQuery("b.example", id: 2)], on: resolver, queue: queue, into: completions)
        let old = try #require(factory.transports.first)
        await waitUntil { old.sent.count == 2 }
        switch event {
        case .failed: old.setState(.failed(FakeTransportError("gone")))
        case .notViable: old.setViability(false)
        case .betterPath: old.setBetterPath(true)
        }
        await waitUntil { factory.transports.count == 2 && factory.transports[1].sent.count == 2 }
        let new = factory.transports[1]
        #expect(old.isCancelled)
        #expect(new.sent == old.sent) // same queries, same wire ids
        #expect(queue.sync { (resolver.replacedTransports, resolver.openTransportCount) } == (1, 1))

        for datagram in new.sent.reversed() { new.deliver(answer(to: datagram, count: 1)) }
        await waitUntil { queue.sync { completions.count == 2 } }
        #expect(message(completions, 0, queue: queue) == answer(to: dnsQuery("a.example", id: 1), count: 1))
        #expect(message(completions, 1, queue: queue) == answer(to: dnsQuery("b.example", id: 2), count: 1))
    }

    @Test func replacementWaitsForReadyBeforeResending() async throws {
        let factory = FakeDatagramTransportFactory(startsReady: false)
        let (resolver, queue) = makeResolver(factory, options: UpstreamTransportOptions(poolSize: 1))
        let completions = Completions()
        start([dnsQuery("a.example")], on: resolver, queue: queue, into: completions)
        let old = try #require(factory.transports.first)
        old.setState(.ready)
        await waitUntil { old.sent.count == 1 }
        old.setBetterPath(true)
        await waitUntil { factory.transports.count == 2 }
        let new = factory.transports[1]
        queue.sync {}
        #expect(new.sent.isEmpty)
        new.setState(.ready)
        await waitUntil { new.sent.count == 1 }
        new.deliver(answer(to: new.sent[0], count: 1))
        await waitUntil { queue.sync { completions.count == 1 } }
        #expect(message(completions, 0, queue: queue) == answer(to: dnsQuery("a.example"), count: 1))
    }

    @Test func repeatedFailuresEventuallyFailTheQuery() async throws {
        let factory = FakeDatagramTransportFactory()
        let (resolver, queue) = makeResolver(factory, options: UpstreamTransportOptions(poolSize: 1))
        let completions = Completions()
        start([dnsQuery("a.example")], on: resolver, queue: queue, into: completions)
        for attempt in 0...UDPUpstreamResolver.maxMovesAfterFailure {
            await waitUntil { factory.transports.count == attempt + 1 && factory.transports[attempt].sent.count == 1 }
            factory.transports[attempt].setState(.failed(FakeTransportError("down \(attempt)")))
        }
        await waitUntil { queue.sync { completions.count == 1 } }
        let result = try #require(queue.sync { completions.results[0] })
        guard case .failure(let error) = result else { Issue.record("expected a failure"); return }
        #expect(error as? FakeTransportError == FakeTransportError("down \(UDPUpstreamResolver.maxMovesAfterFailure)"))
        #expect(factory.transports.count == UDPUpstreamResolver.maxMovesAfterFailure + 1)
        #expect(queue.sync { resolver.openTransportCount } == 0)
    }

    @Test func idleTransportEventsOpenNothingUntilTheNextQuery() async throws {
        let factory = FakeDatagramTransportFactory(responder: { [answer(to: $0, count: 1)] })
        let (resolver, queue) = makeResolver(factory, options: UpstreamTransportOptions(poolSize: 1))
        _ = try await resolve(resolver, dnsQuery("a.example"), on: queue).get()
        factory.transports[0].setViability(false)
        await waitUntil { factory.transports[0].isCancelled }
        queue.sync {}
        #expect(factory.transports.count == 1)
        #expect(queue.sync { resolver.openTransportCount } == 0)
        _ = try await resolve(resolver, dnsQuery("b.example"), on: queue).get()
        #expect(factory.transports.count == 2)
    }

    @Test func waitingPausesSendingUntilReady() async throws {
        let factory = FakeDatagramTransportFactory()
        let (resolver, queue) = makeResolver(factory, options: UpstreamTransportOptions(poolSize: 1))
        let completions = Completions()
        start([dnsQuery("a.example")], on: resolver, queue: queue, into: completions)
        let transport = try #require(factory.transports.first)
        await waitUntil { transport.sent.count == 1 }
        transport.setState(.waiting(FakeTransportError("no path")))
        queue.sync {}
        start([dnsQuery("b.example")], on: resolver, queue: queue, into: completions, offset: 1)
        #expect(transport.sent.count == 1)
        #expect(!transport.isCancelled && factory.transports.count == 1) // `.waiting` is not a failure
        transport.setState(.ready)
        await waitUntil { transport.sent.count == 2 }
        for datagram in transport.sent { transport.deliver(answer(to: datagram, count: 1)) }
        await waitUntil { queue.sync { completions.count == 2 } }
        #expect(message(completions, 1, queue: queue) == answer(to: dnsQuery("b.example"), count: 1))
    }

    // MARK: Cancellation and lifetime

    @Test func cancelAllCancelsPoolAndDrainingTransports() async throws {
        let factory = FakeDatagramTransportFactory()
        let (resolver, queue) = makeResolver(factory, options: UpstreamTransportOptions(poolSize: 2, rotationQueryCount: 1))
        let completions = Completions()
        // Rotation after every query: two pool transports and one draining.
        start((0..<3).map { dnsQuery("q\($0).example") }, on: resolver, queue: queue, into: completions)
        #expect(factory.transports.count == 3)
        #expect(queue.sync { resolver.openTransportCount } == 3)
        await waitUntil { factory.transports.allSatisfy { $0.sent.count == 1 } }
        queue.sync {
            resolver.cancelAll()
            #expect(completions.count == 3) // synchronously
            #expect(completions.results.values.allSatisfy { resolverError($0) == .cancelled })
            #expect(resolver.openTransportCount == 0)
        }
        #expect(factory.transports.allSatisfy { $0.isCancelled })
    }

    @Test func releasedIdleResolverCancelsItsTransports() async throws {
        let factory = FakeDatagramTransportFactory(responder: { [answer(to: $0, count: 1)] })
        let queue = DispatchQueue(label: "test")
        weak var weakResolver: UDPUpstreamResolver?
        do {
            // Each query's timeout keeps the resolver alive until it fires, so keep it short.
            let resolver = UDPUpstreamResolver(host: "192.0.2.53", timeout: 0.1, queue: queue, transportFactory: factory)
            weakResolver = resolver
            _ = try await resolve(resolver, dnsQuery("a.example"), on: queue).get()
        }
        queue.sync {}
        await waitUntil { weakResolver == nil }
        #expect(weakResolver == nil) // transports do not keep it alive
        #expect(factory.transports.allSatisfy { $0.isCancelled })
    }

    @Test func maxInFlightIsCappedToHalfTheIDSpace() {
        let resolver = UDPUpstreamResolver(host: "192.0.2.53", maxInFlight: 1_000_000, queue: DispatchQueue(label: "test"),
                                           transportFactory: FakeDatagramTransportFactory())
        #expect(resolver.maxInFlight == UDPUpstreamResolver.maxInFlightLimit)
        #expect(UpstreamTransportOptions() == UpstreamTransportOptions(poolSize: 4, rotationQueryCount: 1000,
                                                                       rotationInterval: 60))
        #expect(UpstreamTransportOptions(poolSize: 0, rotationQueryCount: 0).poolSize == 1)
    }
}

@Suite struct SharedSocketFakeServerTests {
    @Test func concurrentQueriesWithTheSameIDOverRealSockets() async throws {
        // 100 queries with one client id, spread over the 4 pooled sockets.
        let server = try await FakeDNSServer.start(udp: .answer { answer(to: $0, count: 1) })
        defer { server.stop() }
        let queue = DispatchQueue(label: "test")
        let resolver = UDPUpstreamResolver(host: "127.0.0.1", port: server.port, timeout: 3, queue: queue)
        let names = (0..<100).map { "n\($0).example" }
        let responses = try await withThrowingTaskGroup(of: (Int, [UInt8]).self) { group in
            for (i, name) in names.enumerated() {
                group.addTask { (i, try await resolve(resolver, dnsQuery(name, id: 0xABCD), on: queue).get().message) }
            }
            var all: [Int: [UInt8]] = [:]
            for try await (i, message) in group { all[i] = message }
            return all
        }
        for (i, name) in names.enumerated() { #expect(responses[i] == answer(to: dnsQuery(name, id: 0xABCD), count: 1)) }
        #expect(server.queriesReceived == 100)
        #expect(queue.sync { (resolver.droppedAnswers, resolver.openTransportCount) } == (0, 4))
        queue.sync { resolver.cancelAll() }
    }
}
