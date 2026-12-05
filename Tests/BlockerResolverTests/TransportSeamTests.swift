import Foundation
import Testing
import BlockerCore
import BlockerTestSupport
@testable import BlockerResolver

// UDPUpstreamResolver driven through an injected FakeDatagramTransport: no socket is opened (the
// TCP retry, which still uses NWConnection, is not exercised here). The shared-socket logic
// itself (id rewriting, validation, rotation, replacement) is in SharedTransportTests.

@Suite struct TransportSeamTests {
    private func makeResolver(_ factory: FakeDatagramTransportFactory, timeout: TimeInterval = 2,
                              maxInFlight: Int = 128) -> (UDPUpstreamResolver, DispatchQueue) {
        let queue = DispatchQueue(label: "test")
        let resolver = UDPUpstreamResolver(host: "192.0.2.53", port: 5353, timeout: timeout,
                                           maxInFlight: maxInFlight, queue: queue, transportFactory: factory)
        return (resolver, queue)
    }

    @Test func answersThroughTheTransport() async throws {
        let factory = FakeDatagramTransportFactory(responder: { [answer(to: $0, count: 1)] })
        let (resolver, queue) = makeResolver(factory)
        let query = dnsQuery("a.example")

        let response = try await resolve(resolver, query, on: queue).get()
        // The answer carries the client's id again, whatever id went on the wire.
        #expect(response == UDPUpstreamResolver.Response(message: answer(to: query, count: 1)))
        let transport = try #require(factory.transports.first)
        #expect(factory.transports.count == 1)
        #expect(transport.host == "192.0.2.53" && transport.port == 5353)
        let sent = try #require(transport.sent.first)
        #expect(transport.sent.count == 1)
        #expect(sent == DNSMessage.withTransactionID(query, dnsID(sent)))
        #expect(!transport.isCancelled) // pooled: it stays open for the next queries
        #expect(queue.sync { resolver.inFlightCount } == 0)
        #expect(queue.sync { resolver.openTransportCount } == 1)
    }

    @Test func sendsOnlyOnceReadyAndCompletesOnce() async throws {
        let factory = FakeDatagramTransportFactory(startsReady: false)
        let (resolver, queue) = makeResolver(factory)
        final class Results: @unchecked Sendable { var values: [Result<UDPUpstreamResolver.Response, Error>] = [] }
        let results = Results() // touched on `queue` only
        let query = dnsQuery("b.example")
        queue.sync { resolver.resolve(query) { results.values.append($0) } }
        let transport = try #require(factory.transports.first)
        #expect(transport.isStarted)

        transport.setState(.preparing)
        transport.setViability(true)     // a viable path changes nothing
        transport.setBetterPath(false)
        queue.sync {}
        #expect(transport.sent.isEmpty)  // nothing goes out before `.ready`

        transport.setState(.ready)
        await waitUntil { transport.sent.count == 1 }
        let sent = transport.sent[0]
        transport.deliver(answer(to: sent, count: 2))
        transport.deliver(answer(to: sent, count: 3)) // duplicate: dropped and counted
        await waitUntil { queue.sync { resolver.droppedAnswers == 1 } }
        let values = queue.sync { results.values }
        #expect(values.count == 1)
        let first = try #require(values.first).get()
        #expect(first.message == answer(to: query, count: 2))
        #expect(factory.transports.count == 1)
    }

    @Test func timesOutWithoutAnswer() async throws {
        let factory = FakeDatagramTransportFactory()
        let (resolver, queue) = makeResolver(factory, timeout: 0.1)
        #expect(resolverError(await resolve(resolver, dnsQuery("a.example"), on: queue)) == .timeout)
        let transport = try #require(factory.transports.first)
        #expect(transport.sent.count == 1)
        #expect(!transport.isCancelled)
        // A late answer is dropped and counted.
        transport.deliver(answer(to: transport.sent[0], count: 1))
        await waitUntil { queue.sync { resolver.droppedAnswers == 1 } }
        #expect(queue.sync { resolver.droppedAnswers } == 1)
    }

    @Test func failedStateFailsTheQuery() async throws {
        let factory = FakeDatagramTransportFactory(startsReady: false)
        let (resolver, queue) = makeResolver(factory)
        let failure = FakeTransportError("no route")
        final class Box: @unchecked Sendable { var result: Result<UDPUpstreamResolver.Response, Error>? }
        let box = Box() // touched on `queue` only
        queue.sync { resolver.resolve(dnsQuery("a.example")) { box.result = $0 } }
        let transport = try #require(factory.transports.first)
        transport.setState(.waiting(FakeTransportError("waiting"))) // not a failure for UDP
        transport.setState(.failed(failure))
        await waitUntil { queue.sync { box.result != nil } }

        let result = try #require(queue.sync { box.result })
        guard case .failure(let error) = result else { Issue.record("expected a failure"); return }
        #expect(error as? FakeTransportError == failure)
        #expect(transport.sent.isEmpty)
        #expect(transport.isCancelled)
        #expect(queue.sync { resolver.inFlightCount } == 0)
    }

    @Test func receiveAndSendErrorsFailTheQuery() async throws {
        // An empty datagram cannot be matched on a shared socket: dropped, the query times out.
        let emptyFactory = FakeDatagramTransportFactory(responder: { _ in [[]] })
        let (emptyResolver, emptyQueue) = makeResolver(emptyFactory, timeout: 0.2)
        #expect(resolverError(await resolve(emptyResolver, dnsQuery("a.example"), on: emptyQueue)) == .timeout)
        #expect(emptyQueue.sync { emptyResolver.droppedAnswers } == 1)

        let sendFactory = FakeDatagramTransportFactory(sendError: FakeTransportError("send"))
        let (sendResolver, sendQueue) = makeResolver(sendFactory)
        let sendResult = await resolve(sendResolver, dnsQuery("a.example"), on: sendQueue)
        guard case .failure(let sendError) = sendResult else { Issue.record("expected a failure"); return }
        #expect(sendError as? FakeTransportError == FakeTransportError("send"))

        let receiveFactory = FakeDatagramTransportFactory()
        let (receiveResolver, receiveQueue) = makeResolver(receiveFactory)
        async let pending = resolve(receiveResolver, dnsQuery("a.example"), on: receiveQueue)
        await waitUntil { receiveFactory.transports.first?.sent.count == 1 }
        receiveFactory.transports.first?.failReceive(FakeTransportError("receive"))
        guard case .failure(let receiveError) = await pending else { Issue.record("expected a failure"); return }
        #expect(receiveError as? FakeTransportError == FakeTransportError("receive"))
        // The transport that failed to receive is discarded; the next query opens a new one.
        #expect(receiveFactory.transports.first?.isCancelled == true)
        async let next = resolve(receiveResolver, dnsQuery("b.example"), on: receiveQueue)
        await waitUntil { receiveFactory.transports.count == 2 && receiveFactory.transports[1].sent.count == 1 }
        let second = try #require(receiveFactory.transports.last)
        second.deliver(answer(to: second.sent[0], count: 1))
        #expect((try? await next.get()) != nil)
    }

    @Test func cancelAllCancelsTheTransports() async throws {
        let factory = FakeDatagramTransportFactory()
        let (resolver, queue) = makeResolver(factory, timeout: 30, maxInFlight: 2)
        final class Errors: @unchecked Sendable { var values: [ResolverError?] = [] }
        let errors = Errors() // touched on `queue` only
        queue.sync {
            for i in 0..<3 { resolver.resolve(dnsQuery("q\(i).example")) { errors.values.append(resolverError($0)) } }
        }
        #expect(factory.transports.count == 2) // pool of 4, round-robin: the overloaded query opens none
        await waitUntil { queue.sync { errors.values.count == 1 } }
        queue.sync { resolver.cancelAll() }
        #expect(queue.sync { errors.values } == [.overloaded, .cancelled, .cancelled])
        #expect(factory.transports.allSatisfy { $0.isCancelled })
    }
}
