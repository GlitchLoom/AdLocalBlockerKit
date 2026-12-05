import Foundation
import Network
import BlockerCore

/// Forwards DNS queries to a resolver over UDP/53 through a small pool of shared, long-lived
/// sockets, and retries over TCP when the UDP answer is truncated.
///
/// **Shared sockets.** Opening one connection per query made Network.framework evaluate a path
/// and set up a flow for every query; in a burst those setups queue up inside the framework and
/// answers arrive hundreds of milliseconds late (fix 1 in `docs/tunnel-performance.md`). The
/// resolver instead keeps `UpstreamTransportOptions.poolSize` transports (default 4), created
/// lazily and used round-robin; each keeps its receive loop running.
///
/// **Id rewriting and validation.** Different clients may use the same DNS id, so every query is
/// sent with a fresh random 16-bit id, unique among this resolver's pending queries. A datagram
/// is accepted only if it is a response, its id belongs to a pending query that was sent on the
/// transport it arrived on, and its first question (name compared case-insensitively, type,
/// class) equals the query's. Anything else (wrong id or question, duplicates, answers to queries
/// that timed out or were cancelled, empty datagrams) is dropped and counted in
/// `droppedAnswers`. The client's id is restored in the answer handed to the completion.
///
/// **Rotation.** A transport is replaced after `rotationQueryCount` queries or
/// `rotationInterval` seconds, so the source port changes. The old one stops taking queries,
/// keeps receiving until its pending queries finish, then is cancelled. A random id plus a
/// rotating source port keeps forged answers about as hard to guess as with one socket per query.
///
/// **Network changes.** A transport that fails after having been ready, reports that its path is
/// no longer viable, or that a better path exists, is replaced, and its pending queries are sent
/// again (same ids) on the replacement. A transport that fails before ever becoming ready (for
/// example an unresolvable host) fails its queries with the error instead, as does a receive
/// error. `.waiting` only pauses sending on that transport until it is ready again: the
/// connection recovers by itself when a path appears, and interface switches are covered by the
/// viability and better-path events.
///
/// Sockets opened by the Packet Tunnel extension itself do not go through the tunnel, so
/// forwarded queries reach the real network and cannot loop back into the filter.
///
/// **Retransmission** (fix 3). A query with no valid answer after the retransmission timeout
/// (`RTTEstimator.rto`: `max(2·SRTT, SRTT + 4·RTTVAR)` clamped to `minRTO ... maxRTO`, doubled
/// for the second retransmission) is sent again on the **same transport with the same wire
/// id**, at most `maxRetransmits` times and never after its deadline (`timeout`, unchanged). Any
/// valid answer to the id completes it once; later copies are dropped as duplicates. RTT samples
/// come only from queries answered without retransmission (Karn's rule). A **budget**
/// (`maxRetransmittingQueries`) caps the queries in retransmission at once, so a burst of losses
/// (resolver rate limiting) is retransmitted at the pace the resolver answers instead of all at
/// once. See `RetransmissionOptions`.
///
/// Truncation: when the UDP response has the TC bit, the query (with its rewritten id) is sent
/// again to the same resolver over TCP (RFC 7766, 2-byte length prefix) within the same timeout
/// and in-flight slot. The client cannot retry over TCP itself: its DNS server is the fake
/// address routed into the tunnel, and the tunnel does not implement TCP (it resets it). If the
/// TCP retry fails, the truncated UDP response is returned, since it is still a valid answer.
///
/// Threading: every method must be called on `queue`, and every completion runs on it. No locks.
public final class UDPUpstreamResolver: @unchecked Sendable {
    public enum ResolverError: Error, Equatable, Sendable {
        /// No response within the timeout.
        case timeout
        /// The resolver answered with an empty datagram. No longer produced for UDP: on a shared
        /// socket an empty datagram cannot be matched to a query, so it is dropped (and counted
        /// in `droppedAnswers`) and the query times out.
        case emptyResponse
        /// The host is empty or the port is invalid; no connection is attempted.
        case invalidHost
        /// `maxInFlight` queries are already pending; no connection is attempted.
        case overloaded
        /// The request was cancelled by `cancelAll()` (the tunnel is stopping). Not a failure of
        /// the resolver: callers should neither count nor log it.
        case cancelled
    }

    /// A successful answer.
    public struct Response: Equatable, Sendable {
        /// Outcome of the TCP retry triggered by a truncated UDP answer.
        public enum TCPRetry: Equatable, Sendable {
            /// The full answer was received over TCP and is in `message`.
            case succeeded
            /// The TCP retry failed: `message` is the truncated UDP answer.
            case failed
        }

        /// The raw DNS response (no length prefix), carrying the client's original id.
        public let message: [UInt8]
        /// `nil` when no TCP retry was attempted.
        public let tcpRetry: TCPRetry?

        public init(message: [UInt8], tcpRetry: TCPRetry? = nil) {
            self.message = message
            self.tcpRetry = tcpRetry
        }
    }

    /// Upper bound of `maxInFlight`: keeps at least half of the 16-bit id space free, so picking
    /// a random id not used by a pending query takes about one draw.
    public static let maxInFlightLimit = 32_768
    /// How many times a query may be moved to a new transport because its transport failed;
    /// beyond that it fails with the transport's error (a failing resolver cannot loop forever).
    static let maxMovesAfterFailure = 2

    /// Resolver address or host name: one entry of `FilterConfiguration.upstreams`.
    public let host: String
    /// Maximum number of queries pending at the same time; further ones fail with `.overloaded`.
    public let maxInFlight: Int
    /// Whether truncated UDP answers are retried over TCP.
    public let retriesTruncatedOverTCP: Bool
    /// Pool size and rotation of the shared UDP transports.
    public let transportOptions: UpstreamTransportOptions
    private let port: UInt16
    private let timeout: TimeInterval
    private let queue: DispatchQueue
    private let transportFactory: DatagramTransportFactory

    // Accessed only on `queue`.
    private var pending: [UInt64: Request] = [:]
    private var tokensByWireID: [UInt16: UInt64] = [:]
    private var nextToken: UInt64 = 0
    /// The pool: one entry per position, nil until first used or after a transport went away.
    private var slots: [Slot?]
    /// Transports out of the pool (rotated, or replacements for one) still waiting for answers.
    private var draining: [Slot] = []
    private var nextSlotIndex = 0
    private var random = SystemRandomNumberGenerator()
    /// RTT of this resolver, fed by answers to queries that were not retransmitted.
    private(set) var rttEstimator: RTTEstimator
    /// Queries currently holding a place of the retransmission budget.
    private var retransmittingCount = 0
    /// Queries due for retransmission while the budget was full, first come first served. Each
    /// pending query appears at most once (`Request.isWaitingForBudget`), so ≤ `maxInFlight`.
    private var waitingForBudget: [UInt64] = []

    /// Datagrams received and rejected: not a response, unknown id, id of a query sent on another
    /// transport, different question, duplicate, late (query already timed out or cancelled), or
    /// empty. Read it on `queue`.
    public private(set) var droppedAnswers = 0
    /// Transports replaced because they reached `rotationQueryCount` or `rotationInterval`.
    public private(set) var rotatedTransports = 0
    /// Transports replaced after a failure, a non-viable path or a better path.
    public private(set) var replacedTransports = 0
    /// Queries sent again at least once because they had no answer within the retransmission
    /// timeout (`DNSTunnelCore` reports them as `TunnelStatus.upstreamRetransmissions`).
    public private(set) var retransmittedQueries = 0
    /// Retransmitted datagrams (a query retransmitted twice counts 2).
    public private(set) var retransmissionsSent = 0

    /// - Parameters:
    ///   - host: IP address or host name of the resolver.
    ///   - port: UDP (and TCP retry) port, 53 by default.
    ///   - timeout: Seconds to wait for a response, including a TCP retry, before failing with
    ///     `ResolverError.timeout` (or returning the truncated answer during a TCP retry).
    ///   - maxInFlight: Maximum number of pending queries (1 ... `maxInFlightLimit`).
    ///   - retriesTruncatedOverTCP: Retry truncated UDP answers over TCP. On by default.
    ///   - queue: Must be serial: calls, transport events and completions all run on it, which
    ///     is what makes the shared state safe without locks.
    ///   - transportFactory: Creates the pooled UDP transports. `NWDatagramTransportFactory` by
    ///     default; tests pass a fake.
    ///   - transportOptions: Pool size, rotation and retransmission; see `UpstreamTransportOptions`
    ///     and `RetransmissionOptions` for the defaults.
    public init(host: String, port: UInt16 = 53, timeout: TimeInterval = 4, maxInFlight: Int = 128,
                retriesTruncatedOverTCP: Bool = true, queue: DispatchQueue,
                transportFactory: DatagramTransportFactory = NWDatagramTransportFactory(),
                transportOptions: UpstreamTransportOptions = UpstreamTransportOptions()) {
        self.host = host
        self.port = port
        self.timeout = timeout
        self.maxInFlight = min(max(1, maxInFlight), Self.maxInFlightLimit)
        self.retriesTruncatedOverTCP = retriesTruncatedOverTCP
        self.queue = queue
        self.transportFactory = transportFactory
        self.transportOptions = transportOptions
        self.slots = Array(repeating: nil, count: transportOptions.poolSize)
        self.rttEstimator = RTTEstimator(options: transportOptions.retransmission)
    }

    deinit {
        // Only reached with nothing pending (every pending query's timeout holds the resolver).
        for slot in slots.compactMap({ $0 }) + draining { Self.tearDown(slot.transport) }
    }

    /// Number of queries waiting for an answer. Read it on `queue`.
    public var inFlightCount: Int { pending.count }

    /// For tests: transports currently open (pool and draining). Read it on `queue`.
    var openTransportCount: Int { slots.compactMap { $0 }.count + draining.count }

    /// For tests: queries holding a place of the retransmission budget / waiting for one.
    var retransmittingQueryCount: Int { retransmittingCount }
    var queriesWaitingForRetransmissionBudget: Int { waitingForBudget.count }

    /// Sends one DNS message and delivers the response. Must be called on `queue`.
    ///
    /// - Parameters:
    ///   - query: The DNS message (UDP payload, no IP/UDP headers).
    ///   - timeout: Deadline of this query, retransmissions included; `nil` (the default) uses the
    ///     resolver's `timeout`. `UpstreamSet` passes the time left when it retries a query on a
    ///     fallback, so the client's overall deadline is never extended.
    ///   - completion: Called exactly once on `queue`, with the response (client id restored) or
    ///     an error (`ResolverError` or a `Network` framework error). Always asynchronous, even
    ///     for an invalid host or when overloaded.
    public func resolve(_ query: [UInt8], timeout: TimeInterval? = nil,
                        completion: @escaping (Result<Response, Error>) -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !host.isEmpty, NWEndpoint.Port(rawValue: port) != nil else {
            queue.async { completion(.failure(ResolverError.invalidHost)) }
            return
        }
        guard pending.count < maxInFlight else {
            queue.async { completion(.failure(ResolverError.overloaded)) }
            return
        }

        let queryTimeout = timeout ?? self.timeout
        let token = nextToken
        nextToken &+= 1
        let wireID = freshWireID()
        // A message shorter than a header keeps its bytes (and can never be matched): the
        // resolver would not answer it anyway, so it simply times out.
        let request = Request(query: query, wireQuery: DNSMessage.withTransactionID(query, wireID),
                              wireID: wireID, clientID: DNSMessage.transactionID(query),
                              question: DNSMessage.firstQuestion(query),
                              deadline: DispatchTime.now().uptimeNanoseconds &+ Self.nanoseconds(queryTimeout),
                              completion: completion)
        pending[token] = request
        tokensByWireID[wireID] = token
        assign(token, request, to: slotForNewQuery())

        // The timeout races the response; `finish` ignores whichever comes second. The strong
        // capture keeps the resolver alive until then, so requests still pending when a reload
        // replaces it complete normally.
        queue.asyncAfter(deadline: .now() + max(0, queryTimeout)) { [self] in
            if let truncated = pending[token]?.truncatedAnswer {
                finish(token, .success(Response(message: truncated, tcpRetry: .failed)))
            } else {
                finish(token, .failure(ResolverError.timeout))
            }
        }
    }

    /// Completes every pending request with `ResolverError.cancelled` and cancels every
    /// transport of the pool. Must be called on `queue`; completions run synchronously, before it
    /// returns. The resolver stays usable: new queries open new transports.
    public func cancelAll() {
        dispatchPrecondition(condition: .onQueue(queue))
        // Emptied first: places freed by the cancellations below must not trigger retransmissions.
        for token in waitingForBudget { pending[token]?.isWaitingForBudget = false }
        waitingForBudget.removeAll()
        for token in pending.keys.sorted() { finish(token, .failure(ResolverError.cancelled)) }
        for slot in slots.compactMap({ $0 }) + draining { close(slot) }
    }

    // MARK: - Pool

    /// A random id not used by any pending query of this resolver. With at most half of the id
    /// space in use (`maxInFlightLimit`) this takes about one draw.
    private func freshWireID() -> UInt16 {
        while true {
            let id = UInt16.random(in: .min ... .max, using: &random)
            if tokensByWireID[id] == nil { return id }
        }
    }

    /// The next pool position, round-robin; creates its transport lazily and rotates it when it
    /// has carried enough queries or is too old.
    private func slotForNewQuery() -> Slot {
        let index = nextSlotIndex
        nextSlotIndex = (nextSlotIndex + 1) % slots.count
        if let slot = slots[index] {
            if slot.assignedQueries < transportOptions.rotationQueryCount, !isTooOld(slot) {
                slot.assignedQueries += 1
                return slot
            }
            rotatedTransports += 1
            retire(slot)
        }
        let slot = makeSlot()
        slot.index = index
        slot.assignedQueries = 1
        slots[index] = slot
        return slot
    }

    private func isTooOld(_ slot: Slot) -> Bool {
        let interval = transportOptions.rotationInterval
        guard interval > 0 else { return true }
        let age = DispatchTime.now().uptimeNanoseconds &- slot.createdAt
        return Double(age) >= interval * 1_000_000_000
    }

    /// Takes `slot` out of the pool; it is cancelled once its pending queries are done.
    private func retire(_ slot: Slot) {
        if let index = slot.index, slots[index] === slot { slots[index] = nil }
        slot.index = nil
        if slot.tokens.isEmpty {
            close(slot)
        } else {
            draining.append(slot)
        }
    }

    private func makeSlot() -> Slot {
        let transport = transportFactory.makeTransport(host: host, port: port)
        let slot = Slot(transport: transport, createdAt: DispatchTime.now().uptimeNanoseconds)
        // Weak captures: the pool owns the transports, and a resolver dropped with nothing
        // pending must deinit (which cancels them).
        transport.stateUpdateHandler = { [weak self, weak slot] state in
            guard let self, let slot, !slot.isClosed else { return }
            self.handleState(state, of: slot)
        }
        transport.receiveHandler = { [weak self, weak slot] result in
            guard let self, let slot, !slot.isClosed else { return }
            switch result {
            case .success(let message): self.receive(message, on: slot)
            case .failure(let error): self.fail(slot, error)
            }
        }
        transport.viabilityUpdateHandler = { [weak self, weak slot] viable in
            guard let self, let slot, !slot.isClosed, !viable else { return }
            self.replace(slot, failure: nil)
        }
        transport.betterPathUpdateHandler = { [weak self, weak slot] available in
            guard let self, let slot, !slot.isClosed, available else { return }
            self.replace(slot, failure: nil)
        }
        transport.start(queue: queue)
        return slot
    }

    private func handleState(_ state: DatagramTransportState, of slot: Slot) {
        switch state {
        case .ready:
            slot.isReady = true
            slot.hasBeenReady = true
            for token in slot.tokens.sorted() {
                if let request = pending[token], !request.isSent { send(token, request, on: slot) }
            }
        case .waiting:
            // Sending pauses until `.ready`; queries already sent may still be answered.
            slot.isReady = false
        case .failed(let error):
            if slot.hasBeenReady {
                replace(slot, failure: error)
            } else {
                fail(slot, error)
            }
        case .preparing:
            break
        }
    }

    /// Puts `request` on `slot`; it is sent now if the transport is ready, else on `.ready`.
    private func assign(_ token: UInt64, _ request: Request, to slot: Slot) {
        request.slot = slot
        request.isSent = false
        slot.tokens.insert(token)
        if slot.isReady { send(token, request, on: slot) }
    }

    /// Sends (or sends again) `request` on `slot` and arms its retransmission timer.
    private func send(_ token: UInt64, _ request: Request, on slot: Slot) {
        request.isSent = true
        request.lastSentAt = DispatchTime.now().uptimeNanoseconds
        slot.transport.send(request.wireQuery) { [weak self, weak slot] error in
            guard let self, let error, let slot, self.pending[token]?.slot === slot else { return }
            self.finish(token, .failure(error))
        }
        scheduleRetransmission(token, request)
    }

    // MARK: - Retransmission

    /// Arms the timer of the next retransmission of `request`, unless retransmission is off, the
    /// query has used all its retransmissions, or the timer would fire too close to its deadline
    /// (`isWorthRetransmitting`). A new
    /// timer replaces the previous one (generation number), so a query re-sent after a transport
    /// replacement starts a fresh wait.
    private func scheduleRetransmission(_ token: UInt64, _ request: Request) {
        let delay = Self.nanoseconds(rttEstimator.rto(backoff: request.retransmits))
        armRetransmission(token, request, at: DispatchTime.now().uptimeNanoseconds &+ delay)
    }

    /// Arms the retransmission timer of `request` to fire at uptime `time` (ns), replacing any
    /// earlier timer, subject to the same conditions as `scheduleRetransmission`.
    private func armRetransmission(_ token: UInt64, _ request: Request, at time: UInt64) {
        let options = transportOptions.retransmission
        guard options.isEnabled, request.retransmits < options.maxRetransmits,
              isWorthRetransmitting(request, at: time) else { return }
        request.timerGeneration &+= 1
        let generation = request.timerGeneration
        queue.asyncAfter(deadline: DispatchTime(uptimeNanoseconds: time)) { [weak self, weak request] in
            guard let self, let request, self.pending[token] === request,
                  request.timerGeneration == generation else { return }
            self.retransmissionDue(token, request)
        }
    }

    /// The query has had no answer within the timeout: retransmit it if the budget allows, else
    /// queue it until a place frees.
    private func retransmissionDue(_ token: UInt64, _ request: Request) {
        // Not on a transport any more (TCP retry running), not sent yet, or too late.
        guard let slot = request.slot, request.isSent, request.truncatedAnswer == nil,
              isWorthRetransmitting(request, at: DispatchTime.now().uptimeNanoseconds) else { return }
        guard slot.isReady else {
            // Sending is paused (`.waiting`): look again one timeout later.
            scheduleRetransmission(token, request)
            return
        }
        if !request.holdsBudget {
            guard retransmittingCount < transportOptions.retransmission.maxRetransmittingQueries else {
                if !request.isWaitingForBudget {
                    request.isWaitingForBudget = true
                    waitingForBudget.append(token)
                }
                return
            }
            request.holdsBudget = true
            retransmittingCount += 1
            retransmittedQueries += 1
        }
        request.retransmits += 1
        retransmissionsSent += 1
        send(token, request, on: slot)
    }

    /// The first RTT sample usually lowers the timeout well below `initialRTO`. The queries of
    /// the burst that warmed the resolver up were all armed with `initialRTO`: re-arm those not
    /// retransmitted yet with the measured timeout (counted from their send), so a cold start
    /// does not delay their retransmission. Runs once per resolver.
    private func rearmAfterFirstSample() {
        let rto = Self.nanoseconds(rttEstimator.rto)
        let now = DispatchTime.now().uptimeNanoseconds
        for (token, request) in pending where request.isSent && request.slot != nil && request.retransmits == 0 {
            armRetransmission(token, request, at: max(now, request.lastSentAt &+ rto))
        }
    }

    /// A retransmission sent at `time` must leave at least `minRTO` before the deadline: an answer
    /// could hardly arrive in less, and the packet would only add load.
    private func isWorthRetransmitting(_ request: Request, at time: UInt64) -> Bool {
        time &+ Self.nanoseconds(transportOptions.retransmission.minRTO) <= request.deadline
    }

    /// Hands the places freed in the budget to the queries waiting for one, in order.
    private func grantRetransmissionBudget() {
        let budget = transportOptions.retransmission.maxRetransmittingQueries
        while retransmittingCount < budget, !waitingForBudget.isEmpty {
            let token = waitingForBudget.removeFirst()
            guard let request = pending[token] else { continue }
            request.isWaitingForBudget = false
            retransmissionDue(token, request)
        }
    }

    /// Validates a datagram and completes the query it answers, or drops it.
    private func receive(_ message: [UInt8], on slot: Slot) {
        guard DNSMessage.isResponse(message), let id = DNSMessage.transactionID(message),
              let token = tokensByWireID[id], let request = pending[token],
              request.slot === slot, request.isSent,
              DNSMessage.firstQuestion(message) == request.question else {
            droppedAnswers += 1
            return
        }
        let rtt = Double(DispatchTime.now().uptimeNanoseconds &- request.lastSentAt) / 1_000_000_000
        let wasCold = rttEstimator.sampleCount == 0
        rttEstimator.addSample(rtt, retransmitted: request.retransmits > 0)
        detach(token, request)
        if wasCold, rttEstimator.sampleCount > 0 { rearmAfterFirstSample() }
        if retriesTruncatedOverTCP, Self.isTruncated(message) {
            retryOverTCP(token, truncated: message)
        } else {
            finish(token, .success(Response(message: request.restoringClientID(message))))
        }
    }

    /// The transport is unusable and the failure is not worth a retry (it never became ready, or
    /// receiving failed): its queries fail with `error`, and the next query opens a new one.
    private func fail(_ slot: Slot, _ error: Error) {
        let tokens = slot.tokens.sorted()
        close(slot)
        for token in tokens { finish(token, .failure(error)) }
    }

    /// Replaces a transport (failure after ready, non-viable path, better path) and sends its
    /// pending queries again on the replacement, with the same ids. A pool transport is replaced
    /// in place; a draining one by a new draining transport. With nothing pending the pool
    /// position is simply emptied and refilled by the next query.
    private func replace(_ slot: Slot, failure: Error?) {
        let tokens = slot.tokens.sorted()
        let index = slot.index
        close(slot)
        replacedTransports += 1

        // After a failure each query may move only `maxMovesAfterFailure` times.
        var moving: [(UInt64, Request)] = []
        for token in tokens {
            guard let request = pending[token] else { continue }
            request.slot = nil
            if let failure {
                request.movesAfterFailure += 1
                if request.movesAfterFailure > Self.maxMovesAfterFailure {
                    finish(token, .failure(failure))
                    continue
                }
            }
            moving.append((token, request))
        }
        guard !moving.isEmpty else { return }

        let target = makeSlot()
        if let index {
            target.index = index
            slots[index] = target
        } else {
            draining.append(target)
        }
        for (token, request) in moving { assign(token, request, to: target) }
    }

    /// Takes a request off its transport; a draining transport left empty is cancelled.
    private func detach(_ token: UInt64, _ request: Request) {
        guard let slot = request.slot else { return }
        request.slot = nil
        slot.tokens.remove(token)
        if slot.index == nil, slot.tokens.isEmpty, !slot.isClosed { close(slot) }
    }

    /// Cancels a transport and forgets it. Its requests are not touched.
    private func close(_ slot: Slot) {
        slot.isClosed = true
        Self.tearDown(slot.transport)
        if let index = slot.index, slots[index] === slot { slots[index] = nil }
        slot.index = nil
        draining.removeAll { $0 === slot }
    }

    // MARK: - TCP retry

    /// TC is bit 9 of the flags (byte 2, mask 0x02); only responses (QR set) count.
    private static func isTruncated(_ message: [UInt8]) -> Bool {
        message.count >= 12 && message[2] & 0x80 != 0 && message[2] & 0x02 != 0
    }

    /// Sends the query again over TCP with its rewritten id. Any failure, or an answer that does
    /// not match the query, falls back to the truncated UDP answer. The client id is restored in
    /// both cases. The request keeps its id reserved, so late UDP copies are still dropped.
    private func retryOverTCP(_ token: UInt64, truncated: [UInt8]) {
        guard let request = pending[token], let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let restoredTruncated = request.restoringClientID(truncated)
        request.truncatedAnswer = restoredTruncated

        let fallback = Response(message: restoredTruncated, tcpRetry: .failed)
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        request.tcp = connection
        connection.stateUpdateHandler = { [self] state in
            switch state {
            case .ready:
                let query = request.wireQuery
                var framed = [UInt8(truncatingIfNeeded: query.count >> 8), UInt8(truncatingIfNeeded: query.count)]
                framed.append(contentsOf: query)
                connection.send(content: Data(framed), completion: .contentProcessed { [self] error in
                    if error != nil { finish(token, .success(fallback)) }
                })
                Self.receive(exactly: 2, on: connection) { [self] prefix in
                    guard let prefix else { finish(token, .success(fallback)); return }
                    let length = Int(prefix[0]) << 8 | Int(prefix[1])
                    guard length > 0 else { finish(token, .success(fallback)); return }
                    Self.receive(exactly: length, on: connection) { [self] body in
                        if let body, request.matches(body) {
                            finish(token, .success(Response(message: request.restoringClientID(body),
                                                            tcpRetry: .succeeded)))
                        } else {
                            finish(token, .success(fallback))
                        }
                    }
                }
            case .failed, .waiting:
                // `.waiting` is what a refused TCP connection reports; waiting for a better path
                // makes no sense within a DNS timeout, so it counts as a failure.
                finish(token, .success(fallback))
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    /// Reads exactly `count` bytes, or delivers `nil` if the stream ends or fails first.
    private static func receive(exactly count: Int, on connection: NWConnection,
                                accumulated: [UInt8] = [], completion: @escaping ([UInt8]?) -> Void) {
        let missing = count - accumulated.count
        connection.receive(minimumIncompleteLength: missing, maximumLength: missing) { data, _, isComplete, error in
            var bytes = accumulated
            if let data { bytes.append(contentsOf: data) }
            if bytes.count >= count {
                completion(Array(bytes.prefix(count)))
            } else if error != nil || isComplete || data == nil || data?.isEmpty == true {
                completion(nil)
            } else {
                receive(exactly: count, on: connection, accumulated: bytes, completion: completion)
            }
        }
    }

    // MARK: - Completion

    /// Delivers the result once and forgets the request: its id becomes free, its transport no
    /// longer waits for it, its TCP retry (if any) is cancelled.
    private func finish(_ token: UInt64, _ result: Result<Response, Error>) {
        guard let request = pending.removeValue(forKey: token) else { return }
        if tokensByWireID[request.wireID] == token { tokensByWireID.removeValue(forKey: request.wireID) }
        detach(token, request)
        if let tcp = request.tcp {
            tcp.stateUpdateHandler = nil
            tcp.cancel()
        }
        if request.isWaitingForBudget {
            request.isWaitingForBudget = false
            waitingForBudget.removeAll { $0 == token }
        }
        if request.holdsBudget {
            request.holdsBudget = false
            retransmittingCount -= 1
            grantRetransmissionBudget()
        }
        request.completion(result)
    }

    private static func nanoseconds(_ seconds: TimeInterval) -> UInt64 {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return UInt64(min(seconds, 86_400) * 1_000_000_000)
    }

    /// Clears the handlers (they capture the resolver) and cancels the flow. Idempotent.
    private static func tearDown(_ transport: DatagramTransport) {
        transport.stateUpdateHandler = nil
        transport.receiveHandler = nil
        transport.viabilityUpdateHandler = nil
        transport.betterPathUpdateHandler = nil
        transport.cancel()
    }

    /// One pooled (or draining) transport; used only on the serial queue.
    private final class Slot {
        let transport: DatagramTransport
        /// `DispatchTime` uptime in nanoseconds at creation, for time-based rotation.
        let createdAt: UInt64
        /// Position in the pool; nil once out of it (draining or closed).
        var index: Int?
        var assignedQueries = 0
        var isReady = false
        var hasBeenReady = false
        var isClosed = false
        /// Pending queries assigned to this transport (sent or waiting for `.ready`).
        var tokens: Set<UInt64> = []

        init(transport: DatagramTransport, createdAt: UInt64) {
            self.transport = transport
            self.createdAt = createdAt
        }
    }

    /// State of a single request; used only on the serial queue.
    private final class Request {
        let query: [UInt8]
        /// `query` with the id rewritten to `wireID`: what goes on the wire, over UDP and TCP.
        let wireQuery: [UInt8]
        let wireID: UInt16
        /// The client's id, restored in the answer; nil for a message shorter than a header.
        let clientID: UInt16?
        /// First question of the query; an answer must carry the same one.
        let question: DNSQuestion?
        weak var slot: Slot?
        /// Whether `wireQuery` went out on `slot` (false while waiting for `.ready`).
        var isSent = false
        var movesAfterFailure = 0
        /// Uptime (ns) after which the query fails (`timeout` after `resolve`); no retransmission
        /// is sent at or after it.
        let deadline: UInt64
        /// Uptime (ns) of the last send, for the RTT sample.
        var lastSentAt: UInt64 = 0
        var retransmits = 0
        /// Holds a place of the retransmission budget (from its first retransmission until it
        /// completes).
        var holdsBudget = false
        var isWaitingForBudget = false
        /// Identifies the armed retransmission timer; older timers are ignored.
        var timerGeneration = 0
        var tcp: NWConnection?
        /// Set (with the client id restored) when the UDP answer was truncated and a TCP retry is
        /// running.
        var truncatedAnswer: [UInt8]?
        let completion: (Result<Response, Error>) -> Void

        init(query: [UInt8], wireQuery: [UInt8], wireID: UInt16, clientID: UInt16?, question: DNSQuestion?,
             deadline: UInt64, completion: @escaping (Result<Response, Error>) -> Void) {
            self.deadline = deadline
            self.query = query
            self.wireQuery = wireQuery
            self.wireID = wireID
            self.clientID = clientID
            self.question = question
            self.completion = completion
        }

        /// Same checks as for UDP, for an answer that arrived on this request's own TCP stream.
        func matches(_ answer: [UInt8]) -> Bool {
            DNSMessage.isResponse(answer) && DNSMessage.transactionID(answer) == DNSMessage.transactionID(wireQuery)
                && DNSMessage.firstQuestion(answer) == question
        }

        func restoringClientID(_ message: [UInt8]) -> [UInt8] {
            guard let clientID else { return message }
            return DNSMessage.withTransactionID(message, clientID)
        }
    }
}
