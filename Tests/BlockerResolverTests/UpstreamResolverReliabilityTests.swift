import Foundation
import Network
import Testing
import BlockerCore
import BlockerTestSupport
@testable import BlockerResolver

// The UDP resolver against a local fake DNS server on 127.0.0.1 (real sockets, no internet):
// normal answers, TCP retry of truncated answers, in-flight limit, cancellation.

typealias ResolverError = UDPUpstreamResolver.ResolverError

func resolve(_ resolver: UDPUpstreamResolver, _ query: [UInt8],
                     on queue: DispatchQueue) async -> Result<UDPUpstreamResolver.Response, Error> {
    await withCheckedContinuation { continuation in
        queue.async { resolver.resolve(query) { continuation.resume(returning: $0) } }
    }
}

func resolverError(_ result: Result<UDPUpstreamResolver.Response, Error>) -> ResolverError? {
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

@Suite struct RealUpstreamTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["NETWORK_TESTS"] == "1"))
    func resolvesThroughRealUpstream() async throws {
        let queue = DispatchQueue(label: "test")
        let resolver = UDPUpstreamResolver(host: "1.1.1.1", queue: queue)
        let response: [UInt8] = try await withCheckedThrowingContinuation { continuation in
            queue.async {
                resolver.resolve(dnsQuery("www.apple.com")) { continuation.resume(with: $0.map(\.message)) }
            }
        }
        #expect(response[0] == 0x12 && response[1] == 0x34)
        #expect(response[2] & 0x80 != 0)
        let parsed = try #require(DNSResponse(payload: response))
        print("www.apple.com →", parsed.answers.map { "\(DNSRecordType.name($0.type)) \($0.value) ttl \($0.ttl)" })
        #expect(parsed.answers.contains { $0.type == DNSRecordType.a })
    }
}
