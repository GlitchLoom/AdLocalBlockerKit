import Foundation
import BlockerCore

/// All of the tunnel's behavior, kept separate from `NEPacketTunnelProvider` so it can be tested
/// on macOS: the provider only hands over incoming packets and writes outgoing ones.
///
/// Responsibilities:
/// - loads the configuration and lists from the App Group (`start()`, `reloadConfiguration()`);
/// - classifies each packet with `DNSRequestProcessor`, answers blocked queries locally and
///   forwards the others through `UDPUpstreamResolver`;
/// - keeps counters in `TunnelStatus` and buffers `QueryEvent`s, flushing both to the App Group
///   every `statusInterval` seconds.
///
/// Threading: every piece of mutable state is touched only on one private serial queue, and the
/// resolver's completions run on that same queue, so no locks are needed (hence
/// `@unchecked Sendable`). Public methods may be called from any thread.
///
/// Memory: the extension runs under an undocumented jetsam limit, so state stays bounded. Lists
/// are memory-mapped, events are buffered only between flushes, upstream queries in flight are
/// capped (`maxInFlight`; beyond it clients get SERVFAIL at once), and the process footprint is
/// reported in every status update so the app can watch it.
///
/// Lifecycle: created → running (`start()`) → stopping → stopped (`stop()`). Once stopping, no
/// packet is processed and no upstream completion writes to the tunnel or touches the counters.
public final class DNSTunnelCore: @unchecked Sendable {
    /// Writes packets back into the tunnel (`NEPacketTunnelFlow.writePackets`). Called on the
    /// core's private queue; `protocols` holds `AF_INET` / `AF_INET6` for each packet.
    public typealias PacketWriter = (_ packets: [Data], _ protocols: [NSNumber]) -> Void

    /// MTU of the tunnel interface (`NEPacketTunnelNetworkSettings.mtu`). Responses written back
    /// must fit in it, together with the IP and UDP headers.
    public static let tunnelMTU = 1500

    /// Default for `maxInFlight`.
    public static let defaultMaxInFlight = 128

    private enum State { case created, running, stopping, stopped }

    private let container: SharedContainer
    private let writer: PacketWriter
    private let queue = DispatchQueue(label: "adblocker.dns-tunnel-core")
    private let statusInterval: TimeInterval
    private let maxInFlight: Int
    private let upstreamPort: UInt16
    private let upstreamTimeout: TimeInterval

    // Accessed only from `queue`.
    private var state = State.created
    private var processor = DNSRequestProcessor(filter: .empty, mode: .nullIP)
    private var resolver: UDPUpstreamResolver
    /// Resolvers replaced by a reload that still had queries in flight; kept so that `stop()`
    /// can cancel them. Pruned once drained (they drain within the upstream timeout).
    private var retiredResolvers: [UDPUpstreamResolver] = []
    private var status: TunnelStatus
    private var pendingEvents: [QueryEvent] = []
    private var logAllQueries = true
    private var timer: DispatchSourceTimer?

    /// - Parameters:
    ///   - container: App Group storage to read configuration and lists from and to write
    ///     status and events to.
    ///   - statusInterval: Seconds between flushes of `status.json` and pending events.
    ///   - maxInFlight: Maximum number of queries waiting for the upstream resolver at the same
    ///     time; further queries are answered with SERVFAIL right away.
    ///   - writer: Sink for reply packets, usually `packetFlow.writePackets(_:withProtocols:)`.
    public convenience init(container: SharedContainer, statusInterval: TimeInterval = 3,
                            maxInFlight: Int = DNSTunnelCore.defaultMaxInFlight,
                            writer: @escaping PacketWriter) {
        self.init(container: container, statusInterval: statusInterval, maxInFlight: maxInFlight,
                  upstreamPort: 53, upstreamTimeout: 4, writer: writer)
    }

    /// Full initializer; the upstream port and timeout are overridable only for tests.
    init(container: SharedContainer, statusInterval: TimeInterval, maxInFlight: Int,
         upstreamPort: UInt16, upstreamTimeout: TimeInterval, writer: @escaping PacketWriter) {
        self.container = container
        self.writer = writer
        self.statusInterval = statusInterval
        self.maxInFlight = max(1, maxInFlight)
        self.upstreamPort = upstreamPort
        self.upstreamTimeout = upstreamTimeout
        self.status = TunnelStatus(startedAt: Date())
        // Placeholder until the first reload replaces it with the configured upstream.
        self.resolver = UDPUpstreamResolver(host: "1.1.1.1", port: upstreamPort, timeout: upstreamTimeout,
                                            maxInFlight: self.maxInFlight, queue: queue)
    }

    /// Loads configuration and lists and starts the periodic status flush. Asynchronous: packets
    /// handed over before the load completes are queued behind it, so none is filtered with an
    /// empty filter.
    /// Has no effect after `stop()`.
    public func start() {
        queue.async { [weak self] in
            guard let self, self.state == .created else { return }
            self.state = .running
            self.reloadOnQueue()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + self.statusInterval, repeating: self.statusInterval)
            timer.setEventHandler { [weak self] in self?.flushOnQueue() }
            timer.resume()
            self.timer = timer
        }
    }

    /// Stops the tunnel logic: cancels every upstream query in flight (their completions write
    /// nothing and are neither counted nor logged), stops the periodic flush and writes the final
    /// status and pending events. Synchronous, so nothing is lost when the provider is about to
    /// call its stop completion handler. Afterwards `handle(packets:)` does nothing and the
    /// writer is never called again. Calling it more than once is harmless.
    public func stop() {
        queue.sync {
            guard self.state != .stopping, self.state != .stopped else { return }
            self.state = .stopping
            self.timer?.cancel()
            self.timer = nil
            for resolver in self.retiredResolvers + [self.resolver] { resolver.cancelAll() }
            self.retiredResolvers.removeAll()
            self.flushOnQueue()
            self.state = .stopped
        }
    }

    /// Reloads configuration and lists from the App Group. Call it when the app reports a change
    /// (the `TunnelMessage.reload` message). Asynchronous; the status written at the end of the
    /// reload carries the new `configRevision`.
    public func reloadConfiguration() {
        queue.async {
            guard self.state == .running else { return }
            self.reloadOnQueue()
        }
    }

    /// Processes packets read from the tunnel, in order. Returns immediately; replies are written
    /// through the `writer` as they become available. Packets are processed only while running
    /// (after `start()`, before `stop()`); `start()` is queued first, so packets handed over
    /// right after it are processed with the loaded lists.
    public func handle(packets: [Data]) {
        queue.async {
            guard self.state == .running else { return }
            for packet in packets { self.processOnQueue([UInt8](packet)) }
        }
    }

    /// For tests: waits for the work already queued, then runs `body` with the current status.
    /// Upstream completions enqueued meanwhile need another call to be observed.
    public func sync<T>(_ body: (TunnelStatus) -> T) -> T {
        queue.sync { body(status) }
    }

    /// For tests: queries currently waiting for any upstream resolver.
    var inFlightCount: Int {
        queue.sync { ([resolver] + retiredResolvers).reduce(0) { $0 + $1.inFlightCount } }
    }

    /// Largest DNS response that can be written back for `query`: the client's UDP limit (EDNS
    /// or 512), capped by what fits in one tunnel packet after the IP and UDP headers.
    static func responseLimit(for query: DNSQuery, version: UDPPacket.Version) -> Int {
        let ipHeader = version == .v4 ? 20 : 40
        return min(query.maxUDPResponseSize, tunnelMTU - ipHeader - 8)
    }

    // MARK: - Internal queue

    private func reloadOnQueue() {
        let started = Date()
        let configuration = container.loadConfiguration()
        let (filter, errors) = container.makeFilter(for: configuration)
        processor = DNSRequestProcessor(filter: filter, mode: configuration.responseMode)
        // Keep the resolver when the upstream did not change. A replaced resolver finishes its
        // queries in flight; it is remembered until drained so that `stop()` can cancel them.
        retiredResolvers.removeAll { $0.inFlightCount == 0 }
        if resolver.host != configuration.upstreamDNS {
            if resolver.inFlightCount > 0 { retiredResolvers.append(resolver) }
            resolver = makeResolver(host: configuration.upstreamDNS)
        }
        logAllQueries = configuration.logAllQueries
        status.loadedDomains = filter.totalDomains
        status.configRevision = configuration.revision
        status.lastReloadDuration = Date().timeIntervalSince(started)
        status.lastError = errors.first
        // Flush right away so the app sees the new revision without waiting for the timer.
        flushOnQueue()
    }

    private func makeResolver(host: String) -> UDPUpstreamResolver {
        UDPUpstreamResolver(host: host, port: upstreamPort, timeout: upstreamTimeout,
                            maxInFlight: maxInFlight, queue: queue)
    }

    private func processOnQueue(_ bytes: [UInt8]) {
        switch processor.process(bytes) {
        case .ignored:
            status.ignoredPackets += 1

        case .resetTCP(let reply):
            // TODO: answer DNS over TCP instead of resetting it (later step).
            status.rejectedTCP += 1
            writeRaw(reply)

        case let .blocked(reply, domain, reason, queryType):
            status.totalQueries += 1
            status.blocked += 1
            write(reply)
            var event = QueryEvent(date: Date(), domain: domain, action: .blocked,
                                   reason: reason.identifier, queryType: queryType)
            Self.fill(&event, request: reply, querySize: Self.querySize(bytes), response: reply.payload)
            pendingEvents.append(event)

        case let .forward(payload, request, query, allowlisted):
            status.totalQueries += 1
            let started = Date()
            let domain = query?.name
            let queryType = query?.type ?? 0
            // Captured now: a reload may switch the resolver before the response arrives.
            let upstream = resolver.host
            let shouldLog = logAllQueries && domain != nil
            resolver.resolve(payload) { [weak self] result in
                // After `stop()` nothing is written, counted or logged.
                guard let self, self.state == .running else { return }
                var event = QueryEvent(date: started, domain: domain ?? "", action: allowlisted ? .allowlisted : .allowed,
                                       queryType: queryType, upstream: upstream)
                event.ipVersion = request.version == .v4 ? 4 : 6
                event.querySize = payload.count
                switch result {
                case .success(let response):
                    self.status.forwarded += 1
                    if response.tcpRetry != nil { self.status.tcpUpstreamRetries += 1 }
                    var message = response.message
                    // A response larger than the client accepts (or than the tunnel MTU) would be
                    // dropped: send an empty TC answer instead. Unparsed queries pass as they are.
                    if let query, message.count > Self.responseLimit(for: query, version: request.version) {
                        message = query.truncatedResponse()
                        self.status.truncatedToClient += 1
                    }
                    self.write(request.reply(with: message))
                    event.latency = Date().timeIntervalSince(started)
                    // Details describe what the client received.
                    Self.fill(&event, request: request, querySize: payload.count, response: message)
                case .failure(UDPUpstreamResolver.ResolverError.cancelled):
                    return
                case .failure(UDPUpstreamResolver.ResolverError.overloaded):
                    // Too many queries in flight: fail fast so the client does not wait for its
                    // own timeout. Not logged, so that a burst cannot flood the event buffer.
                    self.status.overloadedQueries += 1
                    if let query { self.write(request.reply(with: query.errorResponse(rcode: 2))) }
                    return
                case .failure(let error):
                    // No reply is written: the client's resolver times out and retries.
                    self.status.upstreamFailures += 1
                    event.failure = Self.describe(error)
                }
                // Failures are logged even when `logAllQueries` is off, because they explain
                // connectivity problems; queries without a parsed domain are never logged.
                if shouldLog || event.failure != nil, domain != nil {
                    self.pendingEvents.append(event)
                }
            }
        }
    }

    private static func querySize(_ ipPacket: [UInt8]) -> Int? {
        UDPPacket(parsing: ipPacket)?.payload.count
    }

    /// Adds request/response details read from the DNS response.
    private static func fill(_ event: inout QueryEvent, request: UDPPacket, querySize: Int?, response: [UInt8]) {
        event.ipVersion = request.version == .v4 ? 4 : 6
        event.querySize = querySize
        event.responseSize = response.count
        if let parsed = DNSResponse(payload: response) {
            event.responseCode = parsed.responseCode
            // Stored as nil rather than false to keep the common case out of the JSON line.
            event.truncated = parsed.isTruncated ? true : nil
            event.answers = parsed.answers
        }
    }

    /// Short, stable description stored in `QueryEvent.failure`.
    private static func describe(_ error: Error) -> String {
        if let error = error as? UDPUpstreamResolver.ResolverError {
            switch error {
            case .timeout: return "timeout"
            case .emptyResponse: return "empty response"
            case .invalidHost: return "invalid resolver"
            case .overloaded: return "overloaded"
            case .cancelled: return "cancelled"
            }
        }
        return String(describing: error)
    }

    private func write(_ packet: UDPPacket) {
        let family = packet.version == .v4 ? AF_INET : AF_INET6
        writer([Data(packet.serialized())], [NSNumber(value: family)])
    }

    /// Writes a complete IP packet; the address family comes from the version nibble.
    private func writeRaw(_ packet: [UInt8]) {
        guard let first = packet.first else { return }
        let family = first >> 4 == 6 ? AF_INET6 : AF_INET
        writer([Data(packet)], [NSNumber(value: family)])
    }

    /// Writes the status and the buffered events to the App Group. Batching events here, instead
    /// of writing on every query, keeps disk I/O and energy use low on a busy device.
    private func flushOnQueue() {
        retiredResolvers.removeAll { $0.inFlightCount == 0 }
        let footprint = MemoryFootprint.current()
        status.memoryFootprintBytes = footprint
        status.peakMemoryFootprintBytes = max(status.peakMemoryFootprintBytes, footprint)
        status.updatedAt = Date()
        container.saveStatus(status)
        if !pendingEvents.isEmpty {
            container.appendEvents(pendingEvents)
            pendingEvents.removeAll(keepingCapacity: true)
        }
    }
}
