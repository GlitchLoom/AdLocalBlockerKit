import Foundation
import Testing
import BlockerCore
import BlockerTestSupport
@testable import BlockerResolver

// Failover between configured upstreams (fix 3, second part) through fake transports: which host
// each query reaches, lazy fallbacks, probes, retry on the fallback, and the privacy rule (never
// a host that was not configured).

private let primary = "192.0.2.1"
private let fallback = "192.0.2.2"

/// Hosts that answer; changed by the tests while queries run. Read on the resolver's queue.
private final class Reachability: @unchecked Sendable {
    private let lock = NSLock()
    private var answering: Set<String>
    init(_ answering: Set<String>) { self.answering = answering }
    func set(_ host: String, answering value: Bool) {
        lock.lock(); defer { lock.unlock() }
        if value { answering.insert(host) } else { answering.remove(host) }
    }
    func answers(_ host: String) -> Bool { lock.lock(); defer { lock.unlock() }; return answering.contains(host) }
}

private func factory(_ reachability: Reachability) -> FakeDatagramTransportFactory {
    FakeDatagramTransportFactory { host, datagram in
        reachability.answers(host) ? [answer(to: datagram, count: 1)] : []
    }
}

private typealias Outcome = (host: String?, result: Result<UDPUpstreamResolver.Response, Error>)

private func resolve(_ set: UpstreamSet, _ query: [UInt8], on queue: DispatchQueue) async -> Outcome {
    await withCheckedContinuation { continuation in
        queue.async { set.resolve(query) { continuation.resume(returning: ($0, $1)) } }
    }
}

private func isSuccess(_ outcome: Outcome) -> Bool {
    if case .success = outcome.result { return true }
    return false
}

/// Short deadline; retransmission off so each failure is one datagram (they are tested apart).
private func makeSet(_ hosts: [String], _ factory: FakeDatagramTransportFactory, timeout: TimeInterval = 0.2,
                     failover: FailoverOptions = FailoverOptions(),
                     retransmission: RetransmissionOptions = .disabled) -> (UpstreamSet, DispatchQueue) {
    let queue = DispatchQueue(label: "upstream-set-test")
    let set = UpstreamSet(hosts: hosts, port: 53, timeout: timeout, queue: queue, transportFactory: factory,
                          transportOptions: UpstreamTransportOptions(poolSize: 1, retransmission: retransmission),
                          failoverOptions: failover)
    return (set, queue)
}

@Suite struct UpstreamSetTests {
    @Test func aHealthyPrimaryNeverCreatesTheFallback() async {
        let fakes = factory(Reachability([primary, fallback]))
        let (set, queue) = makeSet([primary, fallback], fakes)
        for i in 0..<10 {
            let outcome = await resolve(set, dnsQuery("a\(i).example"), on: queue)
            #expect(isSuccess(outcome) && outcome.host == primary)
        }
        #expect(fakes.hosts == [primary])
        #expect(queue.sync { set.createdResolverCount } == 1)
        #expect(queue.sync { set.activeHost } == primary)
    }

    @Test func aSilentPrimaryMovesTrafficToTheFallbackWithinKQueries() async {
        let fakes = factory(Reachability([fallback]))
        let (set, queue) = makeSet([primary, fallback], fakes)
        var hosts: [String?] = []
        var successes: [Bool] = []
        for i in 0..<6 {
            let outcome = await resolve(set, dnsQuery("q\(i).example"), on: queue)
            hosts.append(outcome.host)
            successes.append(isSuccess(outcome))
        }
        // K = 3 timeouts on the primary (a timeout leaves no time for a retry), then the fallback.
        #expect(hosts == [primary, primary, primary, fallback, fallback, fallback])
        #expect(successes == [false, false, false, true, true, true])
        #expect(queue.sync { set.failovers } == 1)
        #expect(queue.sync { set.activeHost } == fallback)
        #expect(fakes.transports(for: primary).first?.sent.count == 3)
        #expect(fakes.transports(for: fallback).first?.sent.count == 3)
    }

    @Test func aProbeBringsTrafficBackToThePrimary() async throws {
        let reachability = Reachability([fallback])
        let fakes = factory(reachability)
        let (set, queue) = makeSet([primary, fallback], fakes,
                                   failover: FailoverOptions(failureThreshold: 1, probeInterval: 0.3))
        _ = await resolve(set, dnsQuery("down.example"), on: queue)
        #expect(queue.sync { set.activeHost } == fallback)

        // Before the interval: no probe, queries stay on the fallback.
        #expect(await resolve(set, dnsQuery("early.example"), on: queue).host == fallback)
        #expect(queue.sync { set.probesSent } == 0)

        // The primary recovers; after the interval the next query triggers a probe but still goes
        // to the fallback itself.
        reachability.set(primary, answering: true)
        try await Task.sleep(nanoseconds: 350_000_000)
        #expect(await resolve(set, dnsQuery("trigger.example"), on: queue).host == fallback)
        #expect(queue.sync { set.probesSent } == 1)
        await waitUntil { queue.sync { set.activeHost } == primary }
        let probe = try #require(fakes.transports(for: primary).first?.sent.last)
        #expect(DNSMessage.firstQuestion(probe) == DNSMessage.firstQuestion(UpstreamSet.probeQuery))
        #expect(probe.count == UpstreamSet.probeQuery.count) // `. NS`: nothing about the user's queries

        #expect(await resolve(set, dnsQuery("back.example"), on: queue).host == primary)
        #expect(queue.sync { set.failovers } == 1)
    }

    @Test func aFailedProbeKeepsTheFallback() async throws {
        let fakes = factory(Reachability([fallback]))
        let (set, queue) = makeSet([primary, fallback], fakes,
                                   failover: FailoverOptions(failureThreshold: 1, probeInterval: 0.1))
        _ = await resolve(set, dnsQuery("down.example"), on: queue)
        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(await resolve(set, dnsQuery("trigger.example"), on: queue).host == fallback)
        await waitUntil { queue.sync { !set.policy.isProbing } }
        #expect(queue.sync { set.probesSent } == 1)
        #expect(queue.sync { set.activeHost } == fallback)
    }

    @Test func aSingleSilentUpstreamNeverContactsAnotherHost() async {
        let fakes = factory(Reachability([]))
        let (set, queue) = makeSet([primary], fakes, failover: FailoverOptions(failureThreshold: 1, probeInterval: 0))
        for i in 0..<8 {
            let outcome = await resolve(set, dnsQuery("q\(i).example"), on: queue)
            #expect(!isSuccess(outcome) && outcome.host == primary)
        }
        #expect(fakes.hosts == [primary])
        #expect(queue.sync { set.failovers } == 0)
        #expect(queue.sync { set.probesSent } == 0)
        #expect(queue.sync { set.activeHost } == primary)
    }

    @Test func fastFailuresAreRetriedOnTheFallbackWithinTheDeadline() async throws {
        let fakes = factory(Reachability([fallback]))
        let (set, queue) = makeSet([primary, fallback], fakes, timeout: 2)
        final class Box: @unchecked Sendable { var outcomes: [Outcome] = [] } // queue only
        let box = Box()
        queue.sync {
            for i in 0..<5 { set.resolve(dnsQuery("r\(i).example")) { box.outcomes.append(($0, $1)) } }
        }
        let transport = try #require(fakes.transports(for: primary).first)
        await waitUntil { transport.sent.count == 5 }
        // ICMP port unreachable: the primary's transport fails its 5 queries at once.
        transport.failReceive(FakeTransportError("unreachable"))
        await waitUntil { queue.sync { box.outcomes.count == 5 } }
        let outcomes = queue.sync { box.outcomes }
        // The first two failures are final; the third switches, and it and the remaining two are
        // retried on the fallback, which answers.
        #expect(outcomes.filter { !isSuccess($0) }.map(\.host) == [primary, primary])
        #expect(outcomes.filter(isSuccess).map(\.host) == [fallback, fallback, fallback])
        #expect(queue.sync { set.retriedOnFallback } == 3)
        #expect(fakes.transports(for: fallback).first?.sent.count == 3)
    }

    @Test func noRetryWhenDisabled() async throws {
        let fakes = factory(Reachability([fallback]))
        let (set, queue) = makeSet([primary, fallback], fakes, timeout: 2,
                                   failover: FailoverOptions(retriesOnFallback: false))
        final class Box: @unchecked Sendable { var outcomes: [Outcome] = [] }
        let box = Box()
        queue.sync {
            for i in 0..<5 { set.resolve(dnsQuery("r\(i).example")) { box.outcomes.append(($0, $1)) } }
        }
        let transport = try #require(fakes.transports(for: primary).first)
        await waitUntil { transport.sent.count == 5 }
        transport.failReceive(FakeTransportError("unreachable"))
        await waitUntil { queue.sync { box.outcomes.count == 5 } }
        #expect(queue.sync { box.outcomes }.allSatisfy { !isSuccess($0) && $0.host == primary })
        #expect(fakes.transports(for: fallback).isEmpty)
        #expect(queue.sync { set.activeHost } == fallback)
    }

    @Test func pendingQueriesFinishWhereTheyWereSent() async throws {
        // Nobody answers by itself: the test delivers the primary's late answer by hand.
        let fakes = FakeDatagramTransportFactory { _, _ in [] }
        let (set, queue) = makeSet([primary, fallback], fakes, timeout: 0.3,
                                   failover: FailoverOptions(failureThreshold: 1, retriesOnFallback: false))
        final class Box: @unchecked Sendable { var outcomes: [String: Outcome] = [:] } // queue only
        let box = Box()
        queue.sync { set.resolve(dnsQuery("first.example")) { box.outcomes["first"] = ($0, $1) } }
        try await Task.sleep(nanoseconds: 150_000_000)
        queue.sync { set.resolve(dnsQuery("second.example")) { box.outcomes["second"] = ($0, $1) } }
        // The first one times out: the fallback becomes active, the second stays on the primary.
        await waitUntil { queue.sync { box.outcomes["first"] != nil } }
        #expect(queue.sync { set.activeHost } == fallback)
        #expect(queue.sync { set.inFlightCount } == 1)
        let transport = try #require(fakes.transports(for: primary).first)
        transport.deliver(answer(to: transport.sent[1], count: 1))
        await waitUntil { queue.sync { box.outcomes["second"] != nil } }
        let second = try #require(queue.sync { box.outcomes["second"] })
        #expect(isSuccess(second) && second.host == primary)
        #expect(fakes.transports(for: fallback).isEmpty) // nothing was moved
        #expect(queue.sync { set.activeHost } == fallback)
    }

    @Test func cancelAllCancelsQueriesOnEveryResolverAndTheProbe() async throws {
        let fakes = FakeDatagramTransportFactory { _, _ in [] }
        let (set, queue) = makeSet([primary, fallback], fakes, timeout: 5,
                                   failover: FailoverOptions(failureThreshold: 1, probeInterval: 0))
        // Switch with one fast failure.
        final class Box: @unchecked Sendable { var outcomes: [Outcome] = [] }
        let box = Box()
        queue.sync { set.resolve(dnsQuery("x.example")) { box.outcomes.append(($0, $1)) } }
        let transport = try #require(fakes.transports(for: primary).first)
        await waitUntil { transport.sent.count == 1 }
        transport.failReceive(FakeTransportError("unreachable"))
        await waitUntil { queue.sync { set.activeHost == fallback } }
        await waitUntil { queue.sync { set.inFlightCount == 1 } } // retried on the fallback
        queue.sync {
            // This one triggers a probe (interval 0) and goes to the fallback.
            set.resolve(dnsQuery("y.example")) { box.outcomes.append(($0, $1)) }
        }
        #expect(queue.sync { set.probesSent } == 1)
        #expect(queue.sync { set.inFlightCount } == 2)
        queue.sync { set.cancelAll() }
        let outcomes = queue.sync { box.outcomes }
        #expect(outcomes.count == 2)
        for outcome in outcomes {
            guard case .failure(let error) = outcome.result else { Issue.record("not cancelled"); continue }
            #expect(error as? UDPUpstreamResolver.ResolverError == .cancelled)
        }
        #expect(queue.sync { set.inFlightCount } == 0)
        #expect(queue.sync { set.policy.isProbing } == false)
        #expect(fakes.transports.allSatisfy { $0.isCancelled })
    }

    @Test func overloadAndNoHosts() async {
        let fakes = FakeDatagramTransportFactory { _, _ in [] }
        let queue = DispatchQueue(label: "overload")
        let set = UpstreamSet(hosts: [primary], timeout: 1, maxInFlight: 1, queue: queue, transportFactory: fakes)
        queue.sync { set.resolve(dnsQuery("a.example")) { _, _ in } }
        let outcome = await resolve(set, dnsQuery("b.example"), on: queue)
        guard case .failure(let error) = outcome.result else { Issue.record("expected overload"); return }
        #expect(error as? UDPUpstreamResolver.ResolverError == .overloaded)
        queue.sync { set.cancelAll() }

        let empty = UpstreamSet(hosts: [], queue: queue, transportFactory: fakes)
        let none = await resolve(empty, dnsQuery("c.example"), on: queue)
        guard case .failure(let noHost) = none.result else { Issue.record("expected invalid host"); return }
        #expect(noHost as? UDPUpstreamResolver.ResolverError == .invalidHost)
        #expect(none.host == nil)
        #expect(queue.sync { empty.activeHost } == nil)
    }

    @Test func countersAreSummedOverTheResolvers() async {
        let fakes = factory(Reachability([fallback]))
        let (set, queue) = makeSet([primary, fallback], fakes, timeout: 0.3, failover: FailoverOptions(failureThreshold: 1),
                                   retransmission: RetransmissionOptions(minRTO: 0.05, initialRTO: 0.05, maxRTO: 0.1))
        _ = await resolve(set, dnsQuery("lost.example"), on: queue)
        #expect(queue.sync { set.retransmittedQueries } == 1) // on the primary
        let outcome = await resolve(set, dnsQuery("ok.example"), on: queue)
        #expect(outcome.host == fallback)
        fakes.transports(for: fallback).first?.deliver(answer(to: fakes.transports(for: fallback)[0].sent[0], count: 2))
        await waitUntil { queue.sync { set.droppedAnswers == 1 } } // a duplicate on the fallback
        #expect(queue.sync { set.droppedAnswers } == 1)
        #expect(queue.sync { set.retransmissionsSent } == queue.sync { set.resolverIfCreated(for: primary)!.retransmissionsSent })
    }
}
