import Foundation
import Testing
import BlockerCore
import BlockerTestSupport
@testable import BlockerResolver

// Checks that every FakeDNSServer behavior does what it says, against the real
// UDPUpstreamResolver (shared sockets, id rewriting and answer validation, fix 1 in
// docs/tunnel-performance.md): wrong ids, wrong questions and duplicates are dropped.

@Suite struct FakeDNSServerBehaviorTests {
    private func makeResolver(_ server: FakeDNSServer, timeout: TimeInterval = 2) -> (UDPUpstreamResolver, DispatchQueue) {
        let queue = DispatchQueue(label: "test")
        return (UDPUpstreamResolver(host: "127.0.0.1", port: server.port, timeout: timeout, queue: queue), queue)
    }

    @Test func dropPoliciesAreDeterministic() {
        let everyThird = FakeDNSServer.DropPolicy.everyKth(3)
        #expect((0..<9).filter(everyThird.drops) == [2, 5, 8])
        #expect(!FakeDNSServer.DropPolicy.everyKth(0).drops(0))

        let seeded = FakeDNSServer.DropPolicy.fraction(0.2, seed: 42)
        let first = (0..<1000).filter(seeded.drops)
        #expect(first == (0..<1000).filter(FakeDNSServer.DropPolicy.fraction(0.2, seed: 42).drops))
        #expect(first != (0..<1000).filter(FakeDNSServer.DropPolicy.fraction(0.2, seed: 43).drops))
        #expect((150...250).contains(first.count))
        #expect((0..<100).filter(FakeDNSServer.DropPolicy.fraction(0, seed: 1).drops).isEmpty)
        #expect((0..<100).filter(FakeDNSServer.DropPolicy.fraction(1, seed: 1).drops).count == 100)
        #expect((0..<5).filter(FakeDNSServer.DropPolicy.indexes([1, 3]).drops) == [1, 3])
    }

    @Test func silentServerTimesOut() async throws {
        let server = try await FakeDNSServer.start(udp: .silent)
        defer { server.stop() }
        let (resolver, queue) = makeResolver(server, timeout: 0.2)
        let result = await resolve(resolver, dnsQuery("a.example"), on: queue)
        #expect(resolverError(result) == .timeout)
        #expect(server.queriesReceived == 1)
        #expect(server.answersSent == 0)
    }

    @Test func dropsEveryKthQuery() async throws {
        let server = try await FakeDNSServer.start(udp: .dropping(.everyKth(2), .answer { answer(to: $0, count: 1) }))
        defer { server.stop() }
        let (resolver, queue) = makeResolver(server, timeout: 0.3)
        var outcomes: [Bool] = []
        // Sequential, so the arrival order (and therefore the drop pattern) is fixed.
        for i in 0..<4 {
            let result = await resolve(resolver, dnsQuery("q\(i).example"), on: queue)
            outcomes.append((try? result.get()) != nil)
        }
        #expect(outcomes == [true, false, true, false])
        #expect(server.queriesReceived == 4)
        #expect(server.queriesDropped == 2)
        #expect(server.answersSent == 2)
    }

    @Test func delaysAnswers() async throws {
        let server = try await FakeDNSServer.start(udp: .delayed(0.25, .answer { answer(to: $0, count: 1) }))
        defer { server.stop() }
        let (resolver, queue) = makeResolver(server, timeout: 2)
        let started = Date()
        _ = try await resolve(resolver, dnsQuery("slow.example"), on: queue).get()
        #expect(Date().timeIntervalSince(started) >= 0.25)

        let (impatient, impatientQueue) = makeResolver(server, timeout: 0.1)
        #expect(resolverError(await resolve(impatient, dnsQuery("slow.example"), on: impatientQueue)) == .timeout)
    }

    @Test func wrongIDIsDropped() async throws {
        let server = try await FakeDNSServer.start(udp: .wrongID(.answer { answer(to: $0, count: 1) }))
        defer { server.stop() }
        let (resolver, queue) = makeResolver(server, timeout: 0.3)
        // The id does not belong to the pending query: dropped, counted, the query times out.
        #expect(resolverError(await resolve(resolver, dnsQuery("a.example", id: 0x1234), on: queue)) == .timeout)
        #expect(server.answersSent == 1)
        #expect(queue.sync { resolver.droppedAnswers } == 1)
    }

    @Test func wrongQuestionIsDropped() async throws {
        let server = try await FakeDNSServer.start(udp: .wrongQuestion(.answer { answer(to: $0, count: 1) }))
        defer { server.stop() }
        let (resolver, queue) = makeResolver(server, timeout: 0.3)
        // Right id, other name (x.example): dropped, counted, the query times out.
        #expect(resolverError(await resolve(resolver, dnsQuery("a.example"), on: queue)) == .timeout)
        #expect(server.answersSent == 1)
        #expect(queue.sync { resolver.droppedAnswers } == 1)
    }

    @Test func duplicateAnswerCompletesOnce() async throws {
        let server = try await FakeDNSServer.start(udp: .duplicate(.answer { answer(to: $0, count: 1) }))
        defer { server.stop() }
        let (resolver, queue) = makeResolver(server)
        final class Count: @unchecked Sendable { var value = 0 } // touched on `queue` only
        let completions = Count()
        queue.async { resolver.resolve(dnsQuery("a.example")) { _ in completions.value += 1 } }
        await waitUntil { server.answersSent == 2 }
        try await Task.sleep(nanoseconds: 200_000_000) // room for a second completion, if any
        #expect(server.answersSent == 2)
        #expect(queue.sync { completions.value } == 1)
        #expect(queue.sync { resolver.inFlightCount } == 0)
        #expect(queue.sync { resolver.droppedAnswers } == 1)
    }

    @Test func behaviorsCompose() async throws {
        let server = try await FakeDNSServer.start(
            udp: .dropping(.indexes([0]), .delayed(0.05, .duplicate(.answer { answer(to: $0, count: 1) }))))
        defer { server.stop() }
        let (resolver, queue) = makeResolver(server, timeout: 0.3)
        #expect(resolverError(await resolve(resolver, dnsQuery("a.example"), on: queue)) == .timeout)
        _ = try await resolve(resolver, dnsQuery("b.example"), on: queue).get()
        await waitUntil { server.answersSent == 2 }
        #expect(server.queriesReceived == 2 && server.queriesDropped == 1 && server.answersSent == 2)
    }
}
