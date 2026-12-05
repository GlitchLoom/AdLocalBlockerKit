import Foundation
import os
import BlockerCore
import BlockerResolver
import BlockerStorage

/// All of the tunnel's behavior, kept separate from `NEPacketTunnelProvider` so it can be tested
/// on macOS: the provider only hands over incoming packets and writes outgoing ones.
///
/// Responsibilities:
/// - loads the configuration and lists from the App Group (`start()`, `reloadConfiguration()`);
/// - classifies each packet with `DNSRequestProcessor`, answers blocked queries locally and
///   forwards the others through an `UpstreamSet` (the configured upstreams, with failover);
/// - keeps counters in `TunnelStatus` and buffers `QueryEvent`s, flushing both to the App Group
///   every `statusInterval` seconds.
///
/// Threading: every piece of mutable state is touched only on one private serial queue (the DNS
/// queue), and the resolver's completions run on that same queue, so no locks are needed (hence
/// `@unchecked Sendable`; the only lock guards the reload counters). Public methods may be called
/// from any thread. Two more serial queues keep slow work away from the DNS queue:
/// - `adblocker.dns-tunnel-io` (`.utility`) writes to the App Group (`status.json`,
///   `events.jsonl`): a flush builds a snapshot on the DNS queue and hands it over, so disk
///   latency and log trims never delay answers. Snapshots are written in the order they were taken.
/// - `adblocker.dns-tunnel-reload` (`.utility`) reads `config.json` and maps the lists for
///   `reloadConfiguration()`; the result is then applied on the DNS queue in one step, so queries
///   keep being answered with the old filter while the new one is built, and each query sees
///   either the old filter or the new one, never a mix. The first load at `start()` runs on the
///   DNS queue itself, before any packet, so nothing is ever filtered with the empty filter.
///
/// Replies produced synchronously while handling a batch (blocked answers, TCP resets) are
/// written with one writer call per `handle(packets:)` batch; replies that arrive later
/// (upstream answers, overload SERVFAILs) are written one at a time.
///
/// Memory: the extension runs under an undocumented jetsam limit, so state stays bounded. Lists
/// are memory-mapped, events are buffered only between flushes, upstream queries in flight are
/// capped (`maxInFlight`, default 512; beyond it clients get SERVFAIL at once), and the process
/// footprint is reported in every status update so the app can watch it.
///
/// Client retransmissions of a pending query are coalesced: forwarded once, answered once,
/// logged once (one event per upstream query), counted in `clientRetransmissions`.
///
/// Forwarded queries go to `FilterConfiguration.upstreams` through an `UpstreamSet`: the primary,
/// and the next configured upstream only after the active one stopped answering (failover, back
/// to the primary after a successful probe). Only configured upstreams are ever contacted.
///
/// CNAME uncloaking (`FilterConfiguration.cnameUncloaking`): an upstream answer whose CNAME chain
/// reaches a blocked name is replaced by the block answer (`cnameBlock`), decided with the filter
/// in effect when the answer arrives; counted in `blocked` and `blockedViaCNAME`.
///
/// Upstream failures (no valid answer by the deadline, transport errors, invalid resolver) are
/// answered according to `FilterConfiguration.deadlineResponse`: nothing (`.silence`, the client
/// retries) or one SERVFAIL per upstream query (`.servfail`). The resolver itself retransmits
/// unanswered queries before the deadline (`upstreamRetransmissions`).
///
/// Lifecycle: created → running (`start()`) → stopping → stopped (`stop()`). Once stopping, no
/// packet is processed and no upstream completion writes to the tunnel or touches the counters.
/// `start()` copies the boundaries of the previous session from the `status.json` it finds, and
/// `stop()` records `stoppedAt`, so the app can show when filtering was off.
///
/// Instrumentation: `os_signpost` intervals (subsystem "ADLocalBlockerKit", category
/// "DNSTunnelCore") around each packet batch, flush and reload, and an event for each overloaded
/// query. They cost almost nothing unless Instruments is recording.
public final class DNSTunnelCore: @unchecked Sendable {
    /// Writes packets back into the tunnel (`NEPacketTunnelFlow.writePackets`). Called on the
    /// core's private queue; `protocols` holds `AF_INET` / `AF_INET6` for each packet.
    public typealias PacketWriter = (_ packets: [Data], _ protocols: [NSNumber]) -> Void

    /// MTU of the tunnel interface (`NEPacketTunnelNetworkSettings.mtu`). Responses written back
    /// must fit in it, together with the IP and UDP headers.
    public static let tunnelMTU = 1500

    /// Default for `maxInFlight`. A pending query holds no socket (the resolver shares a small
    /// pool), only about 1 KB of memory, so 512 costs at most ~0.5 MB.
    public static let defaultMaxInFlight = 512

    private enum State { case created, running, stopping, stopped }

    /// Fixed SDK name, not the app's: the same subsystem in every app that embeds the SDK.
    static let signposter = OSSignposter(subsystem: "ADLocalBlockerKit", category: "DNSTunnelCore")

    private let container: SharedContainer
    private let writer: PacketWriter
    /// Serial, `.userInitiated`: DNS sits in front of every connection the user waits for, so it
    /// must not be scheduled like background work.
    private let queue = DispatchQueue(label: "adblocker.dns-tunnel-core", qos: .userInitiated)
    /// Serial, `.utility`: App Group writes (status and events). Only snapshots taken on `queue`
    /// are sent here; it never touches the core's state.
    private let ioQueue = DispatchQueue(label: DNSTunnelCore.ioQueueLabel, qos: .utility)
    static let ioQueueLabel = "adblocker.dns-tunnel-io"
    /// Serial, `.utility`: builds configurations and filters for `reloadConfiguration()`. Separate
    /// from `ioQueue` so that a big reload never delays status writes. It never touches the
    /// core's state: results are applied on `queue`.
    private let reloadQueue = DispatchQueue(label: DNSTunnelCore.reloadQueueLabel, qos: .utility)
    static let reloadQueueLabel = "adblocker.dns-tunnel-reload"
    /// Guards `latestReloadRequest` and `lastLoadSequence`, the only state shared across queues.
    private let reloadLock = NSLock()
    /// Number of the newest `reloadConfiguration()` call; older requests still queued are skipped.
    private var latestReloadRequest: UInt64 = 0
    /// Taken right before each read of the configuration (at start or on the reload queue), so a
    /// higher number always reflects a later read.
    private var lastLoadSequence: UInt64 = 0
    private let statusInterval: TimeInterval
    private let maxInFlight: Int
    private let upstreamPort: UInt16
    private let upstreamTimeout: TimeInterval
    private let upstreamTransportOptions: UpstreamTransportOptions
    private let upstreamTransportFactory: DatagramTransportFactory
    private let failoverOptions: FailoverOptions

    // Accessed only from `queue`.
    private var state = State.created
    private var processor = DNSRequestProcessor(filter: .empty, mode: .nullIP)
    /// The configured upstreams (`FilterConfiguration.upstreams`) with failover.
    private var resolver: UpstreamSet
    /// Sets replaced by a reload that still had queries in flight; kept so that `stop()` can
    /// cancel them. Pruned once drained (they drain within the upstream timeout).
    private var retiredResolvers: [UpstreamSet] = []
    /// `droppedAnswers` of the resolvers already released, so `upstreamMismatchedAnswers` keeps
    /// counting across reloads.
    private var droppedAnswersOfReleasedResolvers = 0
    /// Same for `retransmittedQueries` and `upstreamRetransmissions`.
    private var retransmittedQueriesOfReleasedResolvers = 0
    /// Same for `failovers` and `upstreamFailovers`.
    private var failoversOfReleasedResolvers = 0
    /// Answer written when a forwarded query fails; read when the failure arrives, so a reload
    /// also applies to queries already in flight.
    private var deadlineResponse = DeadlineResponse.silence
    /// `FilterConfiguration.cnameUncloaking`; read when an answer arrives, like the filter.
    private var cnameUncloaking = true
    private var status: TunnelStatus
    private var pendingEvents: [QueryEvent] = []
    /// Forwarded queries waiting for the upstream, to coalesce client retransmissions.
    private var pendingQueries: PendingClientQueries
    private var logAllQueries = true
    private var timer: DispatchSourceTimer?
    /// Sequence of the load currently in effect; an older load is never applied over it.
    private var appliedLoadSequence: UInt64 = 0
    /// Time the last `apply` held the DNS queue (swap + flush snapshot), for benchmarks.
    private var lastApplyNanoseconds: UInt64 = 0
    /// Replies collected while a `handle(packets:)` batch runs, written once at its end.
    /// `nil` outside a batch: replies are then written right away.
    private var replyBatch: (packets: [Data], protocols: [NSNumber])?

    /// For tests: called on the I/O queue right before each flush writes to the container.
    /// Set it before `start()`; it is not synchronized.
    var willWriteToContainer: (() -> Void)?

    /// For tests: called on the reload queue right before `reloadConfiguration()` reads the
    /// configuration (not for the first load at `start()`). Set it before reloading.
    var willLoadConfiguration: (() -> Void)?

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

    /// Full initializer; the upstream port, timeout, transport options (pool, rotation,
    /// retransmission), transport factory and failover options are overridable only for tests
    /// (and, later, for the app through `BlockerOptions`).
    init(container: SharedContainer, statusInterval: TimeInterval, maxInFlight: Int,
         upstreamPort: UInt16, upstreamTimeout: TimeInterval,
         upstreamTransportOptions: UpstreamTransportOptions = UpstreamTransportOptions(),
         upstreamTransportFactory: DatagramTransportFactory = NWDatagramTransportFactory(),
         failoverOptions: FailoverOptions = FailoverOptions(),
         writer: @escaping PacketWriter) {
        self.container = container
        self.writer = writer
        self.statusInterval = statusInterval
        self.maxInFlight = max(1, maxInFlight)
        self.upstreamPort = upstreamPort
        self.upstreamTimeout = upstreamTimeout
        self.upstreamTransportOptions = upstreamTransportOptions
        self.upstreamTransportFactory = upstreamTransportFactory
        self.failoverOptions = failoverOptions
        self.status = TunnelStatus(startedAt: Date())
        self.pendingQueries = PendingClientQueries(capacity: self.maxInFlight)
        // Placeholder until the first load replaces it with the configured upstreams: no host, so
        // it can contact nothing (packets are processed only after that load anyway).
        self.resolver = UpstreamSet(hosts: [], port: upstreamPort, timeout: upstreamTimeout,
                                    maxInFlight: self.maxInFlight, queue: queue,
                                    transportFactory: upstreamTransportFactory,
                                    transportOptions: upstreamTransportOptions, failoverOptions: failoverOptions)
    }

    /// Loads configuration and lists and starts the periodic status flush. Asynchronous: the
    /// first load runs on the DNS queue itself and packets handed over afterwards are queued
    /// behind it, so none is filtered with an empty filter. (Later reloads are built off the DNS
    /// queue, see `reloadConfiguration()`.)
    /// Has no effect after `stop()`.
    public func start() {
        queue.async { [weak self] in
            guard let self, self.state == .created else { return }
            self.state = .running
            // Read before the first flush overwrites it.
            self.status.recordPreviousSession(self.container.loadStatus())
            // The tunnel has no filter yet: waiting here is what keeps the first packets from
            // passing unfiltered, and it happens once per session.
            self.apply(self.loadConfiguration())
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + self.statusInterval, repeating: self.statusInterval,
                           leeway: Self.flushLeeway(for: self.statusInterval))
            timer.setEventHandler { [weak self] in self?.flushOnQueue() }
            timer.resume()
            self.timer = timer
        }
    }

    /// Stops the tunnel logic: cancels every upstream query in flight (their completions write
    /// nothing and are neither counted nor logged), stops the periodic flush and writes the final
    /// status and pending events. Synchronous: it returns only once the final status (with
    /// `stoppedAt`) and events are on disk (it waits for the I/O queue), so nothing is lost when
    /// the provider is about to call its stop completion handler. Afterwards `handle(packets:)`
    /// does nothing and the writer is never called again. Calling it more than once is harmless.
    public func stop() {
        queue.sync {
            guard self.state != .stopping, self.state != .stopped else { return }
            self.state = .stopping
            self.timer?.cancel()
            self.timer = nil
            for resolver in self.retiredResolvers + [self.resolver] { resolver.cancelAll() }
            self.pruneRetiredResolvers(all: true)
            self.pendingQueries.removeAll()
            self.status.stoppedAt = Date()
            self.flushOnQueue()
            self.state = .stopped
        }
        // The final flush only enqueued its writes: wait for them (and any earlier ones).
        ioQueue.sync {}
    }

    /// Reloads configuration and lists from the App Group. Call it when the app reports a change
    /// (the `TunnelMessage.reload` message). Asynchronous: the configuration is read and the
    /// lists are mapped on the reload queue while queries keep being answered with the current
    /// filter; the result then replaces filter, resolver and settings in one step on the DNS
    /// queue, followed by a flush whose status carries the new `configRevision`.
    ///
    /// Reloads are applied in order and an older result never replaces a newer one. A request
    /// still queued when a newer one arrives is skipped (the newer one reads the files later
    /// anyway). Results arriving when the core is not running (before `start()`, after `stop()`)
    /// are discarded.
    public func reloadConfiguration() {
        reloadLock.lock()
        latestReloadRequest += 1
        let request = latestReloadRequest
        reloadLock.unlock()
        reloadQueue.async { [weak self] in
            guard let self else { return }
            self.reloadLock.lock()
            let superseded = request < self.latestReloadRequest
            self.reloadLock.unlock()
            guard !superseded else { return }
            self.willLoadConfiguration?()
            let loaded = Self.signposted("reload") { self.loadConfiguration() }
            self.queue.async { [weak self] in
                guard let self, self.state == .running else { return }
                Self.signposted("reload-apply") { self.apply(loaded) }
            }
        }
    }

    /// Processes packets read from the tunnel, in order. Returns immediately; replies are written
    /// through the `writer` as they become available. Packets are processed only while running
    /// (after `start()`, before `stop()`); `start()` is queued first, so packets handed over
    /// right after it are processed with the loaded lists.
    public func handle(packets: [Data]) {
        queue.async {
            guard self.state == .running else { return }
            let signposter = Self.signposter
            let interval = signposter.isEnabled
                ? signposter.beginInterval("handle", id: signposter.makeSignpostID(), "\(packets.count) packets")
                : nil
            // Replies produced synchronously are collected and written with one writer call.
            self.replyBatch = ([], [])
            for packet in packets { self.processOnQueue([UInt8](packet)) }
            if let batch = self.replyBatch, !batch.packets.isEmpty { self.writer(batch.packets, batch.protocols) }
            self.replyBatch = nil
            if let interval { signposter.endInterval("handle", interval) }
        }
    }

    /// For tests: waits for the work already queued (including reloads, which are loaded on
    /// their own queue and then applied on the DNS queue), then runs `body` with the current
    /// status. Upstream completions enqueued meanwhile need another call to be observed.
    public func sync<T>(_ body: (TunnelStatus) -> T) -> T {
        reloadQueue.sync {}
        return queue.sync { body(status) }
    }

    /// For benchmarks: how long the last applied reload held the DNS queue, in nanoseconds.
    var lastReloadApplyNanoseconds: UInt64 {
        reloadQueue.sync {}
        return queue.sync { lastApplyNanoseconds }
    }

    /// For tests: QoS of the reload queue.
    var reloadQueueQoS: DispatchQoS { reloadQueue.qos }

    /// For tests: QoS of the core's serial queue.
    var queueQoS: DispatchQoS { queue.qos }

    /// For tests: QoS of the I/O queue.
    var ioQueueQoS: DispatchQoS { ioQueue.qos }

    /// For tests: waits until the writes of every flush already taken are on disk. Call `sync`
    /// first to make sure the flush itself has run on the DNS queue.
    func waitForPendingWrites() {
        ioQueue.sync {}
    }

    /// Leeway of the periodic flush timer: `min(1 s, statusInterval / 2)`. One second lets the
    /// system coalesce wake-ups with the default 3 s interval; the cap at half the interval keeps
    /// short intervals (tests) regular, so each flush fires within `statusInterval + leeway`.
    static func flushLeeway(for statusInterval: TimeInterval) -> DispatchTimeInterval {
        let seconds = min(1, max(0, statusInterval) / 2)
        return .nanoseconds(Int(seconds * 1_000_000_000))
    }

    /// For tests: forwarded queries tracked for coalescing (pending keys; copies not counted).
    var pendingClientQueryCount: Int {
        queue.sync { pendingQueries.count }
    }

    /// For tests: queries currently waiting for any upstream resolver.
    var inFlightCount: Int {
        queue.sync { ([resolver] + retiredResolvers).reduce(0) { $0 + $1.inFlightCount } }
    }

    /// For benchmarks: the upstream new queries go to (`TunnelStatus.activeUpstream`, live).
    var currentUpstreamsActive: String? {
        queue.sync { resolver.activeHost }
    }

    /// For tests: the hosts of the current upstream set and its identity (changes when a reload
    /// rebuilds it).
    var currentUpstreams: (hosts: [String], identity: ObjectIdentifier) {
        queue.sync { (resolver.hosts, ObjectIdentifier(resolver)) }
    }

    /// Largest DNS response that can be written back for `query`: the client's UDP limit (EDNS
    /// or 512), capped by what fits in one tunnel packet after the IP and UDP headers.
    static func responseLimit(for query: DNSQuery, version: UDPPacket.Version) -> Int {
        let ipHeader = version == .v4 ? 20 : 40
        return min(query.maxUDPResponseSize, tunnelMTU - ipHeader - 8)
    }

    // MARK: - Internal queue

    /// Runs `body` inside a signpost interval when Instruments is recording.
    @inline(__always)
    private static func signposted<T>(_ name: StaticString, _ body: () -> T) -> T {
        guard signposter.isEnabled else { return body() }
        let interval = signposter.beginInterval(name, id: signposter.makeSignpostID())
        defer { signposter.endInterval(name, interval) }
        return body()
    }

    /// Configuration and filter read from the App Group, ready to be applied on the DNS queue.
    private struct LoadedConfiguration {
        let sequence: UInt64
        let configuration: FilterConfiguration
        let filter: DomainFilter
        let errors: [String]
        let duration: TimeInterval
    }

    /// Reads `config.json` and maps the lists. Touches no core state: it runs on the reload queue
    /// (or on the DNS queue for the first load at start).
    private func loadConfiguration() -> LoadedConfiguration {
        reloadLock.lock()
        lastLoadSequence += 1
        let sequence = lastLoadSequence
        reloadLock.unlock()
        let started = Date()
        let configuration = container.loadConfiguration()
        let (filter, errors) = container.makeFilter(for: configuration)
        return LoadedConfiguration(sequence: sequence, configuration: configuration, filter: filter,
                                   errors: errors, duration: Date().timeIntervalSince(started))
    }

    /// Applies a load on the DNS queue, all at once: between two packets the core switches from
    /// the old filter, resolver and settings to the new ones.
    private func apply(_ loaded: LoadedConfiguration) {
        // A load that read the files earlier than the one in effect is stale.
        guard loaded.sequence > appliedLoadSequence else { return }
        appliedLoadSequence = loaded.sequence
        let applyStarted = DispatchTime.now().uptimeNanoseconds
        defer { lastApplyNanoseconds = DispatchTime.now().uptimeNanoseconds &- applyStarted }
        let configuration = loaded.configuration
        let filter = loaded.filter
        processor = DNSRequestProcessor(filter: filter, mode: configuration.responseMode)
        // Keep the upstream set (and its failover state) when the list did not change. A replaced
        // set finishes its queries in flight; it is remembered until drained so that `stop()` can
        // cancel them.
        pruneRetiredResolvers()
        if resolver.hosts != configuration.upstreams {
            if resolver.inFlightCount > 0 {
                retiredResolvers.append(resolver)
            } else {
                release(resolver)
            }
            resolver = makeResolver(hosts: configuration.upstreams)
        }
        status.activeUpstream = resolver.activeHost
        logAllQueries = configuration.logAllQueries
        deadlineResponse = configuration.deadlineResponse
        cnameUncloaking = configuration.cnameUncloaking
        status.loadedDomains = Self.userDomainCount(filter)
        status.configRevision = configuration.revision
        status.lastReloadDuration = loaded.duration
        status.lastError = loaded.errors.first
        // Flush right away so the app sees the new revision without waiting for the timer.
        flushOnQueue()
    }

    private func makeResolver(hosts: [String]) -> UpstreamSet {
        UpstreamSet(hosts: hosts, port: upstreamPort, timeout: upstreamTimeout, maxInFlight: maxInFlight,
                    queue: queue, transportFactory: upstreamTransportFactory,
                    transportOptions: upstreamTransportOptions, failoverOptions: failoverOptions)
    }

    /// Lets go of an upstream set that has nothing in flight: its counters are kept, and its
    /// pooled sockets (and a probe in flight) are cancelled right away.
    private func release(_ resolver: UpstreamSet) {
        droppedAnswersOfReleasedResolvers += resolver.droppedAnswers
        retransmittedQueriesOfReleasedResolvers += resolver.retransmittedQueries
        failoversOfReleasedResolvers += resolver.failovers
        resolver.cancelAll()
    }

    /// Releases the retired resolvers that have drained (or all of them, at `stop()`).
    private func pruneRetiredResolvers(all: Bool = false) {
        let (released, kept) = (retiredResolvers.filter { all || $0.inFlightCount == 0 },
                                retiredResolvers.filter { !all && $0.inFlightCount > 0 })
        released.forEach(release)
        retiredResolvers = kept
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
            let shouldLog = logAllQueries
            // Client retransmissions are coalesced: a copy of a pending query (same client
            // address and port, id and question) joins it and is not forwarded again; the one
            // reply written when it completes serves every copy. Unparsed queries are not
            // tracked. Only queries the resolver will accept are registered, so overloaded ones
            // (answered SERVFAIL at once) are never joined and the table stays within the cap.
            var trackedKey: PendingClientQueries.Key?
            if let query {
                let key = PendingClientQueries.Key(request: request, question: query.question)
                if pendingQueries.coalesce(key) {
                    status.clientRetransmissions += 1
                    return
                }
                if resolver.inFlightCount < resolver.maxInFlight, pendingQueries.insert(key) { trackedKey = key }
            } else {
                status.unparsedQueries += 1
            }
            resolver.resolve(payload) { [weak self] upstream, result in
                // After `stop()` nothing is written, counted or logged (the table was cleared).
                guard let self, self.state == .running else { return }
                if let trackedKey { self.pendingQueries.remove(trackedKey) }
                var event = QueryEvent(date: started, domain: domain ?? "", action: allowlisted ? .allowlisted : .allowed,
                                       queryType: queryType, upstream: upstream,
                                       unparsed: query == nil ? true : nil)
                event.ipVersion = request.version == .v4 ? 4 : 6
                event.querySize = payload.count
                switch result {
                case .success(let response):
                    if response.tcpRetry != nil { self.status.tcpUpstreamRetries += 1 }
                    var message = response.message
                    // CNAME uncloaking with the filter and setting in effect now (a reload while
                    // the query was in flight applies to its answer). Blocked answers are always
                    // logged, like blocks by name.
                    if self.cnameUncloaking, let query,
                       let hit = Self.cnameBlock(in: message, queriedName: query.name,
                                                 filter: self.processor.filter, at: Date()) {
                        self.status.blocked += 1
                        self.status.blockedViaCNAME += 1
                        message = query.blockedResponse(mode: DNSRequestProcessor.mode(for: hit.reason,
                                                                                       configured: self.processor.mode))
                        event.action = .blocked
                        event.reason = hit.reason.identifier
                        event.cnameTarget = hit.target
                    } else {
                        self.status.forwarded += 1
                    }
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
                    Self.signposter.emitEvent("overload")
                    if let query { self.write(request.reply(with: query.errorResponse(rcode: 2))) }
                    return
                case .failure(let error):
                    // `.silence`: no reply, the client's resolver times out and retries.
                    // `.servfail`: one SERVFAIL (this completion runs once per upstream query,
                    // so coalesced copies share it). Unparsed queries get nothing either way.
                    self.status.upstreamFailures += 1
                    event.failure = Self.describe(error)
                    if self.deadlineResponse == .servfail, let query {
                        self.write(request.reply(with: query.errorResponse(rcode: 2)))
                    }
                }
                // Failures and unparsed queries are logged even when `logAllQueries` is off:
                // failures explain connectivity problems, unparsed queries (logged with an empty
                // domain) make the fail-open path visible. Both go through the bounded buffer.
                if shouldLog || event.failure != nil || event.unparsed == true || event.action == .blocked {
                    self.pendingEvents.append(event)
                }
            }
        }
    }

    /// CNAME uncloaking (M1): the first name of `answer`'s CNAME chain that `filter` blocks, with
    /// its reason. `nil` when the answer has no CNAME, when the queried name is allowlisted (the
    /// user's "always allow" wins over its aliases), when a target is allowlisted before any
    /// blocked one (the chain is followed in order and the first allowlisted or blocked target
    /// decides), or when no target is blocked. Malformed answers yield no targets.
    static func cnameBlock(in answer: [UInt8], queriedName: String, filter: DomainFilter,
                           at date: Date) -> (target: String, reason: BlockReason)? {
        let targets = DNSMessage.cnameTargets(answer)
        guard !targets.isEmpty, filter.decide(queriedName, at: date) != .allowlisted else { return nil }
        for target in targets {
            switch filter.decide(target, at: date) {
            case .allow: continue
            case .allowlisted: return nil
            case .block(let reason): return (target, reason)
            }
        }
        return nil
    }

    /// `TunnelStatus.loadedDomains`: custom rules plus the app's lists, without the built-in
    /// coverage sets (they are not lists the user installed).
    static func userDomainCount(_ filter: DomainFilter) -> Int {
        filter.sources.reduce(filter.customBlocked.count) { total, source in
            BuiltInDomainSet(listID: source.id) == nil ? total + source.domains.count : total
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
        emit(Data(packet.serialized()), family: family)
    }

    /// Writes a complete IP packet; the address family comes from the version nibble.
    private func writeRaw(_ packet: [UInt8]) {
        guard let first = packet.first else { return }
        let family = first >> 4 == 6 ? AF_INET6 : AF_INET
        emit(Data(packet), family: family)
    }

    /// Adds the reply to the current batch, or writes it at once outside a batch.
    private func emit(_ packet: Data, family: Int32) {
        let proto = NSNumber(value: family)
        if replyBatch != nil {
            replyBatch!.packets.append(packet)
            replyBatch!.protocols.append(proto)
        } else {
            writer([packet], [proto])
        }
    }

    /// Hands the status and the buffered events to the I/O queue, which writes them to the App
    /// Group. Batching events here, instead of writing on every query, keeps disk I/O and energy
    /// use low on a busy device. Only the snapshot is built on the DNS queue (and the memory
    /// footprint read); encoding and file I/O happen on `ioQueue`.
    private func flushOnQueue() {
        Self.signposted("flush") { flushStatusAndEventsOnQueue() }
    }

    private func flushStatusAndEventsOnQueue() {
        pruneRetiredResolvers()
        status.upstreamMismatchedAnswers = droppedAnswersOfReleasedResolvers
            + ([resolver] + retiredResolvers).reduce(0) { $0 + $1.droppedAnswers }
        status.upstreamRetransmissions = retransmittedQueriesOfReleasedResolvers
            + ([resolver] + retiredResolvers).reduce(0) { $0 + $1.retransmittedQueries }
        status.upstreamFailovers = failoversOfReleasedResolvers
            + ([resolver] + retiredResolvers).reduce(0) { $0 + $1.failovers }
        status.activeUpstream = resolver.activeHost
        let footprint = MemoryFootprint.current()
        status.memoryFootprintBytes = footprint
        status.peakMemoryFootprintBytes = max(status.peakMemoryFootprintBytes, footprint)
        status.updatedAt = Date()
        let statusSnapshot = status
        let events = pendingEvents
        pendingEvents.removeAll(keepingCapacity: true)
        let container = container
        let willWrite = willWriteToContainer
        ioQueue.async {
            willWrite?()
            container.saveStatus(statusSnapshot)
            container.appendEvents(events)
        }
    }
}
