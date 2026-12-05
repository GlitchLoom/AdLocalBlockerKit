import Foundation
import BlockerCore

/// Forwards DNS queries to an ordered list of upstreams configured by the app (primary first),
/// with failover: one `UDPUpstreamResolver` per host, created lazily, and a `FailoverPolicy` that
/// picks the active one (fix 3, second part, in `docs/tunnel-performance.md`).
///
/// **Privacy rule.** Only the hosts given to the initializer are ever contacted. There is no
/// default fallback: with one host the set behaves like that host's resolver, never switches and
/// never probes. A fallback that is never needed opens no socket (its resolver is not even
/// created).
///
/// **Routing.** New queries go to the active upstream (`FailoverPolicy.activeIndex`, the primary
/// at first). Queries already pending finish where they were sent. After `failureThreshold`
/// consecutive failures of the active upstream (see `FailoverPolicy` for what counts) the next
/// one becomes active.
///
/// **Retry on the fallback.** With `FailoverOptions.retriesOnFallback` (default on) a query that
/// fails on an upstream which is no longer active (the failure that triggered the switch
/// included) is sent once to the active one, with the time left before its original deadline,
/// if at least `RetransmissionOptions.minRTO` is left. A query that times out has no time left,
/// so this helps when the failure is fast (ICMP unreachable, network errors: typical of networks
/// that reject a resolver), not when the resolver is silent. The client's deadline is never
/// extended.
///
/// **Probing.** While a fallback is active, the next query arriving at least `probeInterval`
/// after the switch (or after the last failed probe) also triggers one probe to the primary: the
/// query `. NS` (root name servers). It carries nothing about the user's browsing, every resolver
/// answers it from cache, and it goes only to the configured primary; the user's query itself
/// still goes to the fallback, so a dead primary never delays it. Any valid answer to the probe
/// makes the primary active again. No timer: an idle tunnel sends nothing.
///
/// Threading: same discipline as `UDPUpstreamResolver`: every method on `queue` (serial), every
/// completion on it. No locks.
public final class UpstreamSet: @unchecked Sendable {
    /// Called once on the queue with the host that answered (or that the query was last sent to,
    /// for failures; nil when the set has no host) and the outcome.
    public typealias Completion = (_ host: String?, _ result: Result<UDPUpstreamResolver.Response, Error>) -> Void

    /// The configured upstreams, primary first, as given to the initializer.
    public let hosts: [String]
    /// Maximum number of client queries pending at the same time; further ones fail with
    /// `UDPUpstreamResolver.ResolverError.overloaded`.
    public let maxInFlight: Int
    public let failoverOptions: FailoverOptions
    private let port: UInt16
    private let timeout: TimeInterval
    private let retriesTruncatedOverTCP: Bool
    private let queue: DispatchQueue
    private let transportFactory: DatagramTransportFactory
    private let transportOptions: UpstreamTransportOptions

    // Accessed only on `queue`.
    private var resolvers: [UDPUpstreamResolver?]
    private(set) var policy: FailoverPolicy
    private var pending: [UInt64: Query] = [:]
    private var nextToken: UInt64 = 0
    /// Probes sent to the primary (for tests and diagnostics).
    public private(set) var probesSent = 0
    /// Queries sent again to the newly active upstream after failing on the previous one.
    public private(set) var retriedOnFallback = 0

    /// - Parameters:
    ///   - hosts: Upstreams in order, primary first. Only these are ever contacted.
    ///   - port, timeout, retriesTruncatedOverTCP, transportFactory, transportOptions: passed to
    ///     each host's `UDPUpstreamResolver`. `timeout` is also the overall deadline of a query,
    ///     a retry on the fallback included.
    ///   - maxInFlight: Cap on pending client queries (probes excluded).
    ///   - queue: Serial queue shared with the resolvers.
    ///   - failoverOptions: Threshold, probe interval, retry on the fallback.
    public init(hosts: [String], port: UInt16 = 53, timeout: TimeInterval = 4, maxInFlight: Int = 128,
                retriesTruncatedOverTCP: Bool = true, queue: DispatchQueue,
                transportFactory: DatagramTransportFactory = NWDatagramTransportFactory(),
                transportOptions: UpstreamTransportOptions = UpstreamTransportOptions(),
                failoverOptions: FailoverOptions = FailoverOptions()) {
        self.hosts = hosts
        self.port = port
        self.timeout = timeout
        self.maxInFlight = min(max(1, maxInFlight), UDPUpstreamResolver.maxInFlightLimit - 1)
        self.retriesTruncatedOverTCP = retriesTruncatedOverTCP
        self.queue = queue
        self.transportFactory = transportFactory
        self.transportOptions = transportOptions
        self.failoverOptions = failoverOptions
        self.resolvers = Array(repeating: nil, count: hosts.count)
        self.policy = FailoverPolicy(upstreamCount: hosts.count, options: failoverOptions)
    }

    /// The upstream new queries go to; nil without hosts. Read it on `queue`.
    public var activeHost: String? { hosts.isEmpty ? nil : hosts[policy.activeIndex] }
    /// Switches away from an upstream because of failures. Read it on `queue`.
    public var failovers: Int { policy.failovers }
    /// Client queries waiting for an answer (probes excluded). Read it on `queue`.
    public var inFlightCount: Int { pending.count }

    // Counters summed over the resolvers created so far (see `UDPUpstreamResolver`).
    public var droppedAnswers: Int { created.reduce(0) { $0 + $1.droppedAnswers } }
    public var retransmittedQueries: Int { created.reduce(0) { $0 + $1.retransmittedQueries } }
    public var retransmissionsSent: Int { created.reduce(0) { $0 + $1.retransmissionsSent } }
    public var rotatedTransports: Int { created.reduce(0) { $0 + $1.rotatedTransports } }
    public var replacedTransports: Int { created.reduce(0) { $0 + $1.replacedTransports } }

    /// For tests: the resolver of `host`, if it was created.
    func resolverIfCreated(for host: String) -> UDPUpstreamResolver? {
        hosts.firstIndex(of: host).flatMap { resolvers[$0] }
    }

    /// For tests: number of per-host resolvers created so far.
    var createdResolverCount: Int { created.count }

    private var created: [UDPUpstreamResolver] { resolvers.compactMap { $0 } }

    /// Sends one DNS message to the active upstream. Must be called on `queue`; `completion` runs
    /// exactly once on it, always asynchronously.
    public func resolve(_ query: [UInt8], completion: @escaping Completion) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !hosts.isEmpty else {
            queue.async { completion(nil, .failure(UDPUpstreamResolver.ResolverError.invalidHost)) }
            return
        }
        let now = Self.now()
        if policy.shouldProbe(at: now) { sendProbe() }
        let index = policy.activeIndex
        guard pending.count < maxInFlight else {
            let host = hosts[index]
            queue.async { completion(host, .failure(UDPUpstreamResolver.ResolverError.overloaded)) }
            return
        }
        let token = nextToken
        nextToken &+= 1
        let request = Query(bytes: query, deadline: now + max(0, timeout), completion: completion)
        pending[token] = request
        send(token, request, to: index, timeout: nil, at: now)
    }

    /// Completes every pending query with `.cancelled` (synchronously) and cancels every
    /// resolver's transports and the probe. The set stays usable.
    public func cancelAll() {
        dispatchPrecondition(condition: .onQueue(queue))
        for resolver in created { resolver.cancelAll() }
        // Every query was inside a resolver; this only guards against a future path that is not.
        for token in pending.keys.sorted() {
            finish(token, host: nil, .failure(UDPUpstreamResolver.ResolverError.cancelled))
        }
    }

    // MARK: - Private

    private func resolver(at index: Int) -> UDPUpstreamResolver {
        if let resolver = resolvers[index] { return resolver }
        // One more than the set's cap, so a probe never finds the primary overloaded.
        let resolver = UDPUpstreamResolver(host: hosts[index], port: port, timeout: timeout,
                                           maxInFlight: maxInFlight + 1,
                                           retriesTruncatedOverTCP: retriesTruncatedOverTCP, queue: queue,
                                           transportFactory: transportFactory, transportOptions: transportOptions)
        resolvers[index] = resolver
        return resolver
    }

    private func send(_ token: UInt64, _ request: Query, to index: Int, timeout: TimeInterval?, at now: Double) {
        request.upstream = index
        request.sentAt = now
        resolver(at: index).resolve(request.bytes, timeout: timeout) { [self] result in
            completed(token, upstream: index, result)
        }
    }

    private func completed(_ token: UInt64, upstream index: Int,
                           _ result: Result<UDPUpstreamResolver.Response, Error>) {
        guard let request = pending[token] else { return }
        let now = Self.now()
        switch result {
        case .success:
            policy.recordSuccess(of: index, at: now)
        case .failure(UDPUpstreamResolver.ResolverError.cancelled),
             .failure(UDPUpstreamResolver.ResolverError.overloaded):
            break
        case .failure:
            policy.recordFailure(of: index, sentAt: request.sentAt, at: now)
            let active = policy.activeIndex
            let left = request.deadline - now
            if failoverOptions.retriesOnFallback, !request.hasRetried, active != index,
               left >= transportOptions.retransmission.minRTO {
                request.hasRetried = true
                retriedOnFallback += 1
                send(token, request, to: active, timeout: left, at: now)
                return
            }
        }
        finish(token, host: hosts[index], result)
    }

    private func finish(_ token: UInt64, host: String?, _ result: Result<UDPUpstreamResolver.Response, Error>) {
        guard let request = pending.removeValue(forKey: token) else { return }
        request.completion(host, result)
    }

    /// Sends `. NS` to the primary; its outcome decides whether the primary becomes active again.
    private func sendProbe() {
        probesSent += 1
        resolver(at: 0).resolve(Self.probeQuery) { [self] result in
            switch result {
            case .success:
                policy.recordProbe(succeeded: true, at: Self.now())
            case .failure(UDPUpstreamResolver.ResolverError.cancelled):
                policy.probeCancelled()
            case .failure:
                policy.recordProbe(succeeded: false, at: Self.now())
            }
        }
    }

    /// `. IN NS` with RD set: id 0 (the resolver rewrites it), one question, no EDNS.
    static let probeQuery: [UInt8] = [0x00, 0x00, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
                                      0x00, 0x00, 0x02, 0x00, 0x01]

    /// Uptime in seconds (monotonic, the clock of the policy).
    private static func now() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    }

    /// A client query; used only on the queue.
    private final class Query {
        let bytes: [UInt8]
        /// Uptime (s) after which the query must not be retried: `timeout` after `resolve`.
        let deadline: Double
        let completion: Completion
        var upstream = 0
        /// Uptime (s) of the last send, for the policy.
        var sentAt = 0.0
        var hasRetried = false

        init(bytes: [UInt8], deadline: Double, completion: @escaping Completion) {
            self.bytes = bytes
            self.deadline = deadline
            self.completion = completion
        }
    }
}
