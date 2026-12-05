import Foundation
import Network

/// Minimal DNS server on 127.0.0.1 (ephemeral port), UDP and TCP on the same port, with
/// configurable misbehavior. No network access: everything stays on the loopback interface.
///
/// UDP uses one plain BSD datagram socket with a large receive buffer, not an `NWListener`: a UDP
/// `NWListener` creates a flow per client port and, when started right after another one was
/// stopped, sometimes delivered only the first datagram of a burst (seen on macOS 27 with 60
/// concurrent one-shot clients), which made losses look like the code under test. TCP is rare
/// (truncation retries only) and keeps using `NWListener`.
///
/// Behaviors compose: `.dropping(.everyKth(5), .delayed(0.05, .answer { … }))` drops every
/// fifth query and answers the others after 50 ms.
///
/// Every UDP query received gets a sequence number (0, 1, 2, … in arrival order, across all
/// client flows); drop policies are evaluated on it, so a run is deterministic for a given
/// arrival order. Over TCP, a query that produces no message closes the connection.
public final class FakeDNSServer: @unchecked Sendable {
    /// Which received queries are dropped (never answered).
    public enum DropPolicy: Sendable {
        /// Drops queries 0-based index k-1, 2k-1, … (the k-th, 2k-th, … received).
        case everyKth(Int)
        /// Drops each query with probability `fraction`, decided by a hash of `seed` and the
        /// query's sequence number: the same seed always drops the same indexes.
        case fraction(Double, seed: UInt64)
        /// Drops the queries whose sequence numbers are listed.
        case indexes(Set<Int>)

        /// Whether the query with sequence number `index` is dropped.
        public func drops(_ index: Int) -> Bool {
            switch self {
            case .everyKth(let k):
                return k > 0 && (index + 1) % k == 0
            case .fraction(let fraction, let seed):
                return Double(Self.splitMix64(seed &+ UInt64(index)) >> 11) / Double(1 << 53) < fraction
            case .indexes(let set):
                return set.contains(index)
            }
        }

        /// SplitMix64 finalizer: a stateless, well-mixed 64-bit hash.
        private static func splitMix64(_ value: UInt64) -> UInt64 {
            var z = value &+ 0x9E37_79B9_7F4A_7C15
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    public indirect enum Behavior: Sendable {
        /// Answers with the bytes returned for the query.
        case answer(@Sendable ([UInt8]) -> [UInt8])
        /// Receives but never answers (UDP) / closes the connection at once (TCP).
        case silent
        /// No listener at all (TCP only: connections are refused).
        case absent
        /// Drops the queries selected by the policy, handles the others with the inner behavior.
        case dropping(DropPolicy, Behavior)
        /// Waits before sending what the inner behavior produces.
        case delayed(TimeInterval, Behavior)
        /// Inner answer with a different transaction id (the original id with all bits flipped).
        case wrongID(Behavior)
        /// Inner answer with the same id but a different question name (first character of the
        /// first label replaced by another letter, so lengths and compression pointers still hold).
        case wrongQuestion(Behavior)
        /// Sends every inner answer twice.
        case duplicate(Behavior)
    }

    private let queue = DispatchQueue(label: "fake-dns-server")
    private var listeners: [NWListener] = []
    private var connections: [NWConnection] = []
    private var udpSource: DispatchSourceRead?
    /// The UDP socket; valid while `udpSource` is not cancelled. Accessed on `queue` only.
    private var udpSocket: Int32 = -1
    public private(set) var port: UInt16 = 0

    private let lock = NSLock()
    private var udpReceived = 0
    private var tcpReceived = 0
    private var sent = 0
    private var dropped = 0

    /// UDP queries received so far (dropped ones included).
    public var queriesReceived: Int { lock.lock(); defer { lock.unlock() }; return udpReceived }
    /// TCP queries received so far.
    public var tcpQueriesReceived: Int { lock.lock(); defer { lock.unlock() }; return tcpReceived }
    /// UDP and TCP messages sent back (a duplicated answer counts twice).
    public var answersSent: Int { lock.lock(); defer { lock.unlock() }; return sent }
    /// UDP queries discarded by a `dropping` behavior.
    public var queriesDropped: Int { lock.lock(); defer { lock.unlock() }; return dropped }

    public static func start(udp: Behavior, tcp: Behavior = .absent) async throws -> FakeDNSServer {
        // TCP and UDP port spaces are separate, so the UDP port is almost always free for TCP;
        // retry with a new port otherwise.
        var lastError: Error?
        for _ in 0..<5 {
            let server = FakeDNSServer()
            do {
                server.port = try server.queue.sync { try server.listenUDP(behavior: udp) }
                if case .absent = tcp {} else {
                    _ = try await server.listen(tcp: true, port: NWEndpoint.Port(rawValue: server.port)!, behavior: tcp)
                }
                return server
            } catch {
                server.stop()
                lastError = error
            }
        }
        throw lastError!
    }

    public func stop() {
        queue.sync {
            udpSource?.cancel() // the cancel handler closes the socket
            udpSource = nil
            udpSocket = -1
            listeners.forEach { $0.cancel() }
            connections.forEach { $0.cancel() }
            listeners.removeAll()
            connections.removeAll()
        }
    }

    // MARK: - Private

    private func listen(tcp isTCP: Bool, port: NWEndpoint.Port, behavior: Behavior) async throws -> NWListener {
        precondition(isTCP, "UDP is served by listenUDP")
        let parameters: NWParameters = .tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [self] connection in
            connections.append(connection)
            connection.start(queue: queue)
            serveTCP(connection, behavior)
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            final class Once: @unchecked Sendable { var done = false } // touched on `queue` only
            let once = Once()
            listener.stateUpdateHandler = { state in
                guard !once.done else { return }
                switch state {
                case .ready: once.done = true; continuation.resume()
                case .failed(let error): once.done = true; continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
        queue.sync { listeners.append(listener) }
        return listener
    }

    /// What to send for one query: the delay and the messages, or no message at all.
    private func plan(_ behavior: Behavior, query: [UInt8], index: Int) -> (delay: TimeInterval, messages: [[UInt8]]) {
        switch behavior {
        case .answer(let respond):
            return (0, [respond(query)])
        case .silent, .absent:
            return (0, [])
        case let .dropping(policy, inner):
            if policy.drops(index) {
                lock.lock(); dropped += 1; lock.unlock()
                return (0, [])
            }
            return plan(inner, query: query, index: index)
        case let .delayed(delay, inner):
            let result = plan(inner, query: query, index: index)
            return (result.delay + delay, result.messages)
        case .wrongID(let inner):
            let result = plan(inner, query: query, index: index)
            return (result.delay, result.messages.map { message in
                var m = message
                if m.count >= 2 { m[0] ^= 0xFF; m[1] ^= 0xFF }
                return m
            })
        case .wrongQuestion(let inner):
            let result = plan(inner, query: query, index: index)
            return (result.delay, result.messages.map { message in
                var m = message
                // Byte 12 is the first label length, byte 13 its first character.
                if m.count > 13, m[12] > 0 { m[13] = m[13] == UInt8(ascii: "x") ? UInt8(ascii: "y") : UInt8(ascii: "x") }
                return m
            })
        case .duplicate(let inner):
            let result = plan(inner, query: query, index: index)
            return (result.delay, result.messages.flatMap { [$0, $0] })
        }
    }

    /// Binds a non-blocking UDP socket to 127.0.0.1 on an ephemeral port and serves it on `queue`.
    /// Returns the port. Must run on `queue`.
    private func listenUDP(behavior: Behavior) throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var bufferSize: Int32 = 2 << 20 // room for bursts of hundreds of queries
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufferSize, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufferSize, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard bound, fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            close(fd)
            throw error
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [self] in drainUDP(fd, behavior) }
        source.setCancelHandler { close(fd) }
        udpSocket = fd
        udpSource = source
        source.resume()
        return UInt16(bigEndian: address.sin_port)
    }

    /// Reads every pending datagram and answers each according to `behavior`. Runs on `queue`.
    private func drainUDP(_ fd: Int32, _ behavior: Behavior) {
        var buffer = [UInt8](repeating: 0, count: 65_535)
        while true {
            var from = sockaddr_storage()
            var fromLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let count = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, &buffer, buffer.count, 0, $0, &fromLength)
                }
            }
            guard count > 0 else { return } // EAGAIN: drained
            lock.lock()
            let index = udpReceived
            udpReceived += 1
            lock.unlock()
            let (delay, messages) = plan(behavior, query: Array(buffer[0..<count]), index: index)
            let send = { [self] in
                // After `stop()` the descriptor is closed (and may be reused): send nothing.
                guard udpSocket == fd else { return }
                for message in messages {
                    lock.lock(); sent += 1; lock.unlock()
                    var destination = from
                    _ = withUnsafeMutablePointer(to: &destination) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            sendto(fd, message, message.count, 0, $0, fromLength)
                        }
                    }
                }
            }
            if delay > 0 { queue.asyncAfter(deadline: .now() + delay, execute: send) } else { send() }
        }
    }

    private func serveTCP(_ connection: NWConnection, _ behavior: Behavior) {
        if case .silent = behavior {
            connection.cancel()
            return
        }
        connection.receive(minimumIncompleteLength: 2, maximumLength: 2) { [self] prefix, _, _, _ in
            guard let prefix, prefix.count == 2 else { return }
            let length = Int(prefix[prefix.startIndex]) << 8 | Int(prefix[prefix.startIndex + 1])
            connection.receive(minimumIncompleteLength: length, maximumLength: length) { [self] body, _, _, _ in
                guard let body else { return }
                lock.lock()
                let index = tcpReceived
                tcpReceived += 1
                lock.unlock()
                let (delay, messages) = plan(behavior, query: [UInt8](body), index: index)
                guard !messages.isEmpty else { connection.cancel(); return }
                let send = { [self] in
                    for response in messages {
                        lock.lock(); sent += 1; lock.unlock()
                        connection.send(content: Data([UInt8(response.count >> 8), UInt8(response.count & 0xFF)] + response),
                                        completion: .idempotent)
                    }
                }
                if delay > 0 { queue.asyncAfter(deadline: .now() + delay, execute: send) } else { send() }
            }
        }
    }
}
