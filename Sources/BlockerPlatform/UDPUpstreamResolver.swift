import Foundation
import Network

/// Forwards a DNS query to a resolver over UDP/53, opening one connection per query, and retries
/// over TCP when the UDP answer is truncated.
///
/// Why one connection per query: it is the simplest correct design. Each response arrives on its
/// own socket, so there is no need to match transaction ids across concurrent queries, and a lost
/// packet affects only its own query. A phone sends only a few DNS queries per second, so the
/// cost of creating connections is negligible. The number of queries in flight is still capped
/// (`maxInFlight`), so a burst or an unreachable resolver cannot exhaust sockets or memory.
///
/// Sockets opened by the Packet Tunnel extension itself do not go through the tunnel, so
/// forwarded queries reach the real network and cannot loop back into the filter.
///
/// Truncation: when the UDP response has the TC bit, the same query is sent again to the same
/// resolver over TCP (RFC 7766, 2-byte length prefix) within the same timeout and in-flight slot.
/// This matters because the client cannot retry over TCP itself: its DNS server is the fake
/// address routed into the tunnel, and the tunnel does not implement TCP (it resets it). If the
/// TCP retry fails, the truncated UDP response is returned, since it is still a valid answer.
///
/// Threading: every method must be called on `queue`, and every completion runs on it.
public final class UDPUpstreamResolver: @unchecked Sendable {
    public enum ResolverError: Error, Equatable, Sendable {
        /// No response within the timeout.
        case timeout
        /// The resolver answered with an empty datagram.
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

        /// The raw DNS response (no length prefix).
        public let message: [UInt8]
        /// `nil` when no TCP retry was attempted.
        public let tcpRetry: TCPRetry?

        public init(message: [UInt8], tcpRetry: TCPRetry? = nil) {
            self.message = message
            self.tcpRetry = tcpRetry
        }
    }

    /// Resolver address or host name, as configured in `FilterConfiguration.upstreamDNS`.
    public let host: String
    /// Maximum number of queries pending at the same time; further ones fail with `.overloaded`.
    public let maxInFlight: Int
    /// Whether truncated UDP answers are retried over TCP.
    public let retriesTruncatedOverTCP: Bool
    private let port: UInt16
    private let timeout: TimeInterval
    private let queue: DispatchQueue

    // Accessed only on `queue`.
    private var pending: [UInt64: Request] = [:]
    private var nextToken: UInt64 = 0

    /// - Parameters:
    ///   - host: IP address or host name of the resolver.
    ///   - port: UDP (and TCP retry) port, 53 by default.
    ///   - timeout: Seconds to wait for a response, including a TCP retry, before failing with
    ///     `ResolverError.timeout` (or returning the truncated answer during a TCP retry).
    ///   - maxInFlight: Maximum number of pending queries (at least 1).
    ///   - retriesTruncatedOverTCP: Retry truncated UDP answers over TCP. On by default.
    ///   - queue: Must be serial: calls, connection events and completions all run on it, which
    ///     is what makes the per-request state safe without locks.
    public init(host: String, port: UInt16 = 53, timeout: TimeInterval = 4, maxInFlight: Int = 128,
                retriesTruncatedOverTCP: Bool = true, queue: DispatchQueue) {
        self.host = host
        self.port = port
        self.timeout = timeout
        self.maxInFlight = max(1, maxInFlight)
        self.retriesTruncatedOverTCP = retriesTruncatedOverTCP
        self.queue = queue
    }

    /// Number of queries waiting for an answer. Read it on `queue`.
    public var inFlightCount: Int { pending.count }

    /// Sends one DNS message and delivers the response. Must be called on `queue`.
    ///
    /// - Parameters:
    ///   - query: The DNS message (UDP payload, no IP/UDP headers).
    ///   - completion: Called exactly once on `queue`, with the response or an error
    ///     (`ResolverError` or a `Network` framework error). Always asynchronous, even for an
    ///     invalid host or when overloaded.
    public func resolve(_ query: [UInt8], completion: @escaping (Result<Response, Error>) -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !host.isEmpty, let nwPort = NWEndpoint.Port(rawValue: port) else {
            queue.async { completion(.failure(ResolverError.invalidHost)) }
            return
        }
        guard pending.count < maxInFlight else {
            queue.async { completion(.failure(ResolverError.overloaded)) }
            return
        }

        let token = nextToken
        nextToken &+= 1
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .udp)
        let request = Request(query: query, udp: connection, completion: completion)
        pending[token] = request

        connection.stateUpdateHandler = { [self] state in
            switch state {
            case .ready:
                connection.send(content: Data(query), completion: .contentProcessed { [self] error in
                    if let error { finish(token, .failure(error)) }
                })
                // One datagram is one DNS message, so a single receive is enough.
                connection.receiveMessage { [self] data, _, _, error in
                    guard let data, !data.isEmpty else {
                        finish(token, .failure(error ?? ResolverError.emptyResponse))
                        return
                    }
                    let message = [UInt8](data)
                    if retriesTruncatedOverTCP, Self.isTruncated(message) {
                        retryOverTCP(token, truncated: message, port: nwPort)
                    } else {
                        finish(token, .success(Response(message: message)))
                    }
                }
            case .failed(let error):
                finish(token, .failure(error))
            default:
                break
            }
        }
        connection.start(queue: queue)
        // The timeout races the response; `finish` ignores whichever comes second. The strong
        // capture keeps the resolver alive until then, so requests still pending when a reload
        // replaces it complete normally.
        queue.asyncAfter(deadline: .now() + timeout) { [self] in
            if let truncated = pending[token]?.truncatedAnswer {
                finish(token, .success(Response(message: truncated, tcpRetry: .failed)))
            } else {
                finish(token, .failure(ResolverError.timeout))
            }
        }
    }

    /// Completes every pending request with `ResolverError.cancelled` and cancels its
    /// connections. Must be called on `queue`; completions run synchronously, before it returns.
    public func cancelAll() {
        dispatchPrecondition(condition: .onQueue(queue))
        let tokens = pending.keys.sorted()
        for token in tokens { finish(token, .failure(ResolverError.cancelled)) }
    }

    // MARK: - Private

    /// TC is bit 9 of the flags (byte 2, mask 0x02); only responses (QR set) count.
    private static func isTruncated(_ message: [UInt8]) -> Bool {
        message.count >= 12 && message[2] & 0x80 != 0 && message[2] & 0x02 != 0
    }

    /// Sends the query again over TCP. Any failure falls back to the truncated UDP answer.
    private func retryOverTCP(_ token: UInt64, truncated: [UInt8], port: NWEndpoint.Port) {
        guard let request = pending[token] else { return }
        request.truncatedAnswer = truncated
        request.udp.stateUpdateHandler = nil
        request.udp.cancel()

        let fallback = Response(message: truncated, tcpRetry: .failed)
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        request.tcp = connection
        connection.stateUpdateHandler = { [self] state in
            switch state {
            case .ready:
                var framed = [UInt8(truncatingIfNeeded: request.query.count >> 8),
                              UInt8(truncatingIfNeeded: request.query.count)]
                framed.append(contentsOf: request.query)
                connection.send(content: Data(framed), completion: .contentProcessed { [self] error in
                    if error != nil { finish(token, .success(fallback)) }
                })
                Self.receive(exactly: 2, on: connection) { [self] prefix in
                    guard let prefix else { finish(token, .success(fallback)); return }
                    let length = Int(prefix[0]) << 8 | Int(prefix[1])
                    guard length > 0 else { finish(token, .success(fallback)); return }
                    Self.receive(exactly: length, on: connection) { [self] body in
                        if let body {
                            finish(token, .success(Response(message: body, tcpRetry: .succeeded)))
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

    /// Delivers the result once, removes the request and tears its connections down. Clearing
    /// the state handlers breaks the connection → handler → resolver reference cycle.
    private func finish(_ token: UInt64, _ result: Result<Response, Error>) {
        guard let request = pending.removeValue(forKey: token) else { return }
        for connection in [request.udp, request.tcp].compactMap({ $0 }) {
            connection.stateUpdateHandler = nil
            connection.cancel()
        }
        request.completion(result)
    }

    /// State of a single request; used only on the serial queue.
    private final class Request {
        let query: [UInt8]
        let udp: NWConnection
        var tcp: NWConnection?
        /// Set when the UDP answer was truncated and a TCP retry is running.
        var truncatedAnswer: [UInt8]?
        let completion: (Result<Response, Error>) -> Void

        init(query: [UInt8], udp: NWConnection, completion: @escaping (Result<Response, Error>) -> Void) {
            self.query = query
            self.udp = udp
            self.completion = completion
        }
    }
}
