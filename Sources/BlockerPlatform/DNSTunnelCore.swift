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
/// are memory-mapped, events are buffered only between flushes, and the process footprint is
/// reported in every status update so the app can watch it.
public final class DNSTunnelCore: @unchecked Sendable {
    /// Writes packets back into the tunnel (`NEPacketTunnelFlow.writePackets`). Called on the
    /// core's private queue; `protocols` holds `AF_INET` / `AF_INET6` for each packet.
    public typealias PacketWriter = (_ packets: [Data], _ protocols: [NSNumber]) -> Void

    private let container: SharedContainer
    private let writer: PacketWriter
    private let queue = DispatchQueue(label: "adblocker.dns-tunnel-core")
    private let statusInterval: TimeInterval

    // Accessed only from `queue`.
    private var processor = DNSRequestProcessor(filter: .empty, mode: .nullIP)
    private var resolver: UDPUpstreamResolver
    private var status: TunnelStatus
    private var pendingEvents: [QueryEvent] = []
    private var logAllQueries = true
    private var timer: DispatchSourceTimer?

    /// - Parameters:
    ///   - container: App Group storage to read configuration and lists from and to write
    ///     status and events to.
    ///   - statusInterval: Seconds between flushes of `status.json` and pending events.
    ///   - writer: Sink for reply packets, usually `packetFlow.writePackets(_:withProtocols:)`.
    public init(container: SharedContainer, statusInterval: TimeInterval = 3, writer: @escaping PacketWriter) {
        self.container = container
        self.writer = writer
        self.statusInterval = statusInterval
        // Placeholder until the first reload replaces it with the configured upstream.
        self.resolver = UDPUpstreamResolver(host: "1.1.1.1", queue: queue)
        self.status = TunnelStatus(startedAt: Date())
    }

    /// Loads configuration and lists and starts the periodic status flush. Asynchronous: packets
    /// handed over before the load completes are queued behind it, so none is filtered with an
    /// empty filter.
    public func start() {
        queue.async { [weak self] in
            guard let self else { return }
            self.reloadOnQueue()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + self.statusInterval, repeating: self.statusInterval)
            timer.setEventHandler { [weak self] in self?.flushOnQueue() }
            timer.resume()
            self.timer = timer
        }
    }

    /// Stops the periodic flush and writes the final status and pending events. Synchronous, so
    /// nothing is lost when the provider is about to call its stop completion handler.
    public func stop() {
        queue.sync {
            self.timer?.cancel()
            self.timer = nil
            self.flushOnQueue()
        }
    }

    /// Reloads configuration and lists from the App Group. Call it when the app reports a change
    /// (the `TunnelMessage.reload` message). Asynchronous; the status written at the end of the
    /// reload carries the new `configRevision`.
    public func reloadConfiguration() {
        queue.async { self.reloadOnQueue() }
    }

    /// Processes packets read from the tunnel, in order. Returns immediately; replies are written
    /// through the `writer` as they become available.
    public func handle(packets: [Data]) {
        queue.async {
            for packet in packets { self.processOnQueue([UInt8](packet)) }
        }
    }

    /// For tests: waits for the work already queued, then runs `body` with the current status.
    /// Upstream completions enqueued meanwhile need another call to be observed.
    public func sync<T>(_ body: (TunnelStatus) -> T) -> T {
        queue.sync { body(status) }
    }

    // MARK: - Internal queue

    private func reloadOnQueue() {
        let started = Date()
        let configuration = container.loadConfiguration()
        let (filter, errors) = container.makeFilter(for: configuration)
        processor = DNSRequestProcessor(filter: filter, mode: configuration.responseMode)
        // Keep the resolver when the upstream did not change; requests in flight hold their own
        // connections, so replacing it would not cancel them anyway.
        if resolver.host != configuration.upstreamDNS {
            resolver = UDPUpstreamResolver(host: configuration.upstreamDNS, queue: queue)
        }
        logAllQueries = configuration.logAllQueries
        status.loadedDomains = filter.totalDomains
        status.configRevision = configuration.revision
        status.lastReloadDuration = Date().timeIntervalSince(started)
        status.lastError = errors.first
        // Flush right away so the app sees the new revision without waiting for the timer.
        flushOnQueue()
    }

    private func processOnQueue(_ bytes: [UInt8]) {
        switch processor.process(bytes) {
        case .ignored:
            status.ignoredPackets += 1

        case let .blocked(reply, domain, reason, queryType):
            status.totalQueries += 1
            status.blocked += 1
            write(reply)
            var event = QueryEvent(date: Date(), domain: domain, action: .blocked,
                                   reason: reason.identifier, queryType: queryType)
            Self.fill(&event, request: reply, querySize: Self.querySize(bytes), response: reply.payload)
            pendingEvents.append(event)

        case let .forward(payload, request, domain, queryType, allowlisted):
            status.totalQueries += 1
            let started = Date()
            // Captured now: a reload may switch the resolver before the response arrives.
            let upstream = resolver.host
            let shouldLog = logAllQueries && domain != nil
            resolver.resolve(payload) { [weak self] result in
                guard let self else { return }
                var event = QueryEvent(date: started, domain: domain ?? "", action: allowlisted ? .allowlisted : .allowed,
                                       queryType: queryType, upstream: upstream)
                event.ipVersion = request.version == .v4 ? 4 : 6
                event.querySize = payload.count
                switch result {
                case .success(let response):
                    self.status.forwarded += 1
                    self.write(request.reply(with: response))
                    event.latency = Date().timeIntervalSince(started)
                    Self.fill(&event, request: request, querySize: payload.count, response: response)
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
            }
        }
        return String(describing: error)
    }

    private func write(_ packet: UDPPacket) {
        let family = packet.version == .v4 ? AF_INET : AF_INET6
        writer([Data(packet.serialized())], [NSNumber(value: family)])
    }

    /// Writes the status and the buffered events to the App Group. Batching events here, instead
    /// of writing on every query, keeps disk I/O and energy use low on a busy device.
    private func flushOnQueue() {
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
