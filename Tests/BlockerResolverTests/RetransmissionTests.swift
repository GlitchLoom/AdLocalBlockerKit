import Foundation
import Testing
import BlockerCore
import BlockerTestSupport
@testable import BlockerResolver

// Retransmission of unanswered queries (fix 3): timer, limits, deadline, duplicates, Karn's rule
// and budget, through fake transports; then loss against FakeDNSServer over real sockets.

/// Short timers so the tests run fast: first retransmission after 50 ms, the second 100 ms later.
private let fastRetransmission = RetransmissionOptions(minRTO: 0.05, initialRTO: 0.05, maxRTO: 0.4)

private final class Results: @unchecked Sendable {
    var values: [Result<UDPUpstreamResolver.Response, Error>] = [] // touched on the queue only
}

@Suite struct RetransmissionTests {
    private func makeResolver(_ factory: FakeDatagramTransportFactory, timeout: TimeInterval = 2,
                              retransmission: RetransmissionOptions = fastRetransmission,
                              poolSize: Int = 1) -> (UDPUpstreamResolver, DispatchQueue) {
        let queue = DispatchQueue(label: "test")
        let options = UpstreamTransportOptions(poolSize: poolSize, retransmission: retransmission)
        let resolver = UDPUpstreamResolver(host: "192.0.2.53", port: 53, timeout: timeout, queue: queue,
                                           transportFactory: factory, transportOptions: options)
        return (resolver, queue)
    }

    @Test func unansweredQueryIsRetransmittedAndTheAnswerAccepted() async throws {
        let factory = FakeDatagramTransportFactory()
        let (resolver, queue) = makeResolver(factory)
        let results = Results()
        let query = dnsQuery("lost.example")
        queue.sync { resolver.resolve(query) { results.values.append($0) } }
        let transport = try #require(factory.transports.first)
        await waitUntil { transport.sent.count == 2 }
        // Same transport, same rewritten id, same bytes.
        #expect(transport.sent.count == 2)
        #expect(transport.sent[1] == transport.sent[0])
        #expect(queue.sync { resolver.retransmittedQueries } == 1)

        transport.deliver(answer(to: transport.sent[1], count: 2))
        transport.deliver(answer(to: transport.sent[0], count: 3)) // the other copy: duplicate
        await waitUntil { queue.sync { resolver.droppedAnswers == 1 } }
        let values = queue.sync { results.values }
        #expect(values.count == 1)
        #expect(try values[0].get().message == answer(to: query, count: 2))
        // Karn's rule: an answer to a retransmitted query is not an RTT sample.
        #expect(queue.sync { resolver.rttEstimator.sampleCount } == 0)
        #expect(queue.sync { resolver.retransmittingQueryCount } == 0)
        // No further retransmission once answered.
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(transport.sent.count == 2)
    }

    @Test func atMostTwoRetransmitsThenTimeoutAtTheDeadline() async throws {
        let factory = FakeDatagramTransportFactory()
        let (resolver, queue) = makeResolver(factory, timeout: 0.6)
        let started = Date()
        let result = await resolve(resolver, dnsQuery("silent.example"), on: queue)
        let elapsed = Date().timeIntervalSince(started)
        #expect(resolverError(result) == .timeout)
        #expect(elapsed >= 0.59) // the deadline is not shortened
        let transport = try #require(factory.transports.first)
        #expect(transport.sent.count == 3)
        #expect(Set(transport.sent).count == 1)
        #expect(queue.sync { resolver.retransmissionsSent } == 2)
        #expect(queue.sync { resolver.retransmittedQueries } == 1)
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(transport.sent.count == 3)
    }

    @Test func noRetransmissionAfterTheDeadline() async throws {
        // The second retransmission (at 50 + 100 ms) would fall after a 120 ms deadline.
        let factory = FakeDatagramTransportFactory()
        let (resolver, queue) = makeResolver(factory, timeout: 0.12)
        #expect(resolverError(await resolve(resolver, dnsQuery("a.example"), on: queue)) == .timeout)
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(factory.transports.first?.sent.count == 2)
    }

    @Test func disabledRetransmissionSendsOnce() async throws {
        let factory = FakeDatagramTransportFactory()
        var options = fastRetransmission
        options.isEnabled = false
        let (resolver, queue) = makeResolver(factory, timeout: 0.3, retransmission: options)
        #expect(resolverError(await resolve(resolver, dnsQuery("a.example"), on: queue)) == .timeout)
        #expect(factory.transports.first?.sent.count == 1)
        #expect(queue.sync { resolver.retransmittedQueries } == 0)
    }

    @Test func answeredWithoutRetransmissionGivesAnRTTSample() async throws {
        let factory = FakeDatagramTransportFactory(responder: { [answer(to: $0, count: 1)] })
        let (resolver, queue) = makeResolver(factory)
        _ = try await resolve(resolver, dnsQuery("a.example"), on: queue).get()
        #expect(queue.sync { resolver.rttEstimator.sampleCount } == 1)
        // A loopback-fast answer: the RTO falls to its floor.
        #expect(queue.sync { resolver.rttEstimator.rto } == fastRetransmission.minRTO)
        #expect(factory.transports.first?.sent.count == 1)
    }

    @Test func firstSampleRearmsTheQueriesOfTheColdBurst() async throws {
        // Before any sample the timer is 500 ms; the first answer brings it to 50 ms, and the
        // query sent in the same burst is retransmitted with the measured timeout.
        let factory = FakeDatagramTransportFactory()
        let options = RetransmissionOptions(minRTO: 0.05, initialRTO: 0.5, maxRTO: 0.5)
        let (resolver, queue) = makeResolver(factory, timeout: 3, retransmission: options)
        let started = Date()
        queue.sync {
            resolver.resolve(dnsQuery("answered.example")) { _ in }
            resolver.resolve(dnsQuery("lost.example")) { _ in }
        }
        let transport = try #require(factory.transports.first)
        await waitUntil { transport.sent.count == 2 }
        transport.deliver(answer(to: transport.sent[0], count: 1))
        await waitUntil { transport.sent.count == 3 }
        #expect(transport.sent.count == 3)
        #expect(Date().timeIntervalSince(started) < 0.4)
        #expect(transport.sent[2] == transport.sent[1])
        queue.sync { resolver.cancelAll() }
    }

    @Test func noRetransmissionWhileTheTransportWaits() async throws {
        let factory = FakeDatagramTransportFactory()
        let (resolver, queue) = makeResolver(factory)
        queue.sync { resolver.resolve(dnsQuery("a.example")) { _ in } }
        let transport = try #require(factory.transports.first)
        await waitUntil { transport.sent.count == 1 }
        transport.setState(.waiting(FakeTransportError("offline")))
        try await Task.sleep(nanoseconds: 250_000_000)
        #expect(transport.sent.count == 1)
        transport.setState(.ready)
        await waitUntil { transport.sent.count == 2 }
        #expect(transport.sent.count == 2)
        queue.sync { resolver.cancelAll() }
    }

    @Test func budgetLimitsQueriesInRetransmission() async throws {
        let factory = FakeDatagramTransportFactory()
        var options = fastRetransmission
        options.maxRetransmittingQueries = 2
        let (resolver, queue) = makeResolver(factory, timeout: 3, retransmission: options)
        let results = Results()
        queue.sync {
            for i in 0..<6 { resolver.resolve(dnsQuery("q\(i).example")) { results.values.append($0) } }
        }
        let transport = try #require(factory.transports.first)
        // Two queries take the budget and use both their retransmissions; four wait.
        await waitUntil { transport.sent.count == 10 }
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(transport.sent.count == 6 + 2 * 2)
        #expect(queue.sync { resolver.retransmittedQueries } == 2)
        #expect(queue.sync { resolver.retransmittingQueryCount } == 2)
        #expect(queue.sync { resolver.queriesWaitingForRetransmissionBudget } == 4)

        // Answering one frees a place: the first waiting query is retransmitted at once.
        let retransmitted = transport.sent[6]
        transport.deliver(answer(to: retransmitted, count: 1))
        await waitUntil { transport.sent.count == 11 }
        #expect(transport.sent.count == 11)
        #expect(queue.sync { resolver.retransmittedQueries } == 3)
        #expect(queue.sync { resolver.queriesWaitingForRetransmissionBudget } == 3)

        // A waiting query answered by its first send leaves the queue.
        let waitingIDs = Set(transport.sent[0..<6].map(dnsID)).subtracting(transport.sent[6...].map(dnsID))
        let waiting = try #require(transport.sent[0..<6].first { waitingIDs.contains(dnsID($0)) })
        transport.deliver(answer(to: waiting, count: 1))
        await waitUntil { queue.sync { resolver.queriesWaitingForRetransmissionBudget == 2 } }
        #expect(queue.sync { resolver.queriesWaitingForRetransmissionBudget } == 2)

        // Cancelling frees everything and retransmits nothing more.
        let sentBefore = transport.sent.count
        queue.sync { resolver.cancelAll() }
        #expect(queue.sync { resolver.retransmittingQueryCount } == 0)
        #expect(queue.sync { resolver.queriesWaitingForRetransmissionBudget } == 0)
        #expect(transport.sent.count == sentBefore)
        #expect(queue.sync { results.values.count } == 6)
    }

    @Test func requeuedQueriesKeepTheirDeadline() async throws {
        // Budget 1, deadline 0.4 s: the waiting query never gets a place before its deadline
        // (the holder keeps it until its own deadline) and times out normally.
        let factory = FakeDatagramTransportFactory()
        var options = fastRetransmission
        options.maxRetransmittingQueries = 1
        let (resolver, queue) = makeResolver(factory, timeout: 0.4, retransmission: options)
        let results = Results()
        queue.sync { for i in 0..<2 { resolver.resolve(dnsQuery("q\(i).example")) { results.values.append($0) } } }
        await waitUntil { queue.sync { results.values.count == 2 } }
        let errors = queue.sync { results.values.map(resolverError) }
        #expect(errors == [.timeout, .timeout])
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(factory.transports.first?.sent.count == 2 + 2)
        #expect(queue.sync { resolver.queriesWaitingForRetransmissionBudget } == 0)
    }
}

/// Loss against a real socket server: the "Done when" of fix 3.
@Suite struct RetransmissionFakeServerTests {
    private struct Outcome {
        var latencies: [Double] = []
        var failures = 0
        var p90: Double {
            let sorted = latencies.sorted()
            guard !sorted.isEmpty else { return .infinity }
            return sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.9 + 0.5))]
        }
        var median: Double {
            let sorted = latencies.sorted()
            return sorted.isEmpty ? .infinity : sorted[sorted.count / 2]
        }
    }

    /// 100 concurrent queries with the default retransmission options.
    private func run(_ policy: FakeDNSServer.DropPolicy, count: Int = 100,
                     retransmission: RetransmissionOptions = RetransmissionOptions()) async throws -> (Outcome, Int) {
        let server = try await FakeDNSServer.start(udp: .dropping(policy, .answer { answer(to: $0, count: 1) }))
        defer { server.stop() }
        let queue = DispatchQueue(label: "test")
        let resolver = UDPUpstreamResolver(host: "127.0.0.1", port: server.port, timeout: 4, queue: queue,
                                           transportOptions: UpstreamTransportOptions(retransmission: retransmission))
        final class Box: @unchecked Sendable { var outcome = Outcome(); var done = 0 } // on `queue` only
        let box = Box()
        let started = DispatchTime.now().uptimeNanoseconds
        queue.sync {
            for i in 0..<count {
                resolver.resolve(dnsQuery("host\(i).example", id: UInt16(i))) { result in
                    box.done += 1
                    if case .success = result {
                        box.outcome.latencies.append(Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9)
                    } else {
                        box.outcome.failures += 1
                    }
                }
            }
        }
        await waitUntil(6) { queue.sync { box.done == count } }
        return (queue.sync { box.outcome }, server.queriesReceived)
    }

    @Test func twentyPercentLossKeepsP90UnderOneSecond() async throws {
        let (outcome, received) = try await run(.fraction(0.2, seed: 42))
        #expect(outcome.latencies.count >= 97, "answered \(outcome.latencies.count)/100")
        #expect(outcome.p90 < 1, "p90 \(outcome.p90)")
        #expect(received > 100) // retransmissions went out
    }

    @Test func withoutRetransmissionTheSameLossWaitsForTheDeadline() async throws {
        let (outcome, received) = try await run(.fraction(0.2, seed: 42), retransmission: .disabled)
        #expect(received == 100)
        #expect(outcome.failures > 5)
    }

    @Test func everySecondDatagramLost() async throws {
        // Half of every round is lost: ~50 first answers, ~25 after one retransmission, ~12 after
        // two; the rest reach the deadline.
        let (outcome, received) = try await run(.everyKth(2))
        #expect(outcome.latencies.count >= 80, "answered \(outcome.latencies.count)/100")
        #expect(outcome.median < 1, "median \(outcome.median)")
        #expect(received <= 100 * 3)
    }
}
