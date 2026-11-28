import Foundation
import Network

/// Forwards a DNS query to a resolver over UDP/53, opening one connection per query.
///
/// Why one connection per query: it is the simplest correct design. Each response arrives on its
/// own socket, so there is no need to match transaction ids across concurrent queries, and a lost
/// packet affects only its own query. A phone sends only a few DNS queries per second, so the
/// cost of creating connections is negligible.
///
/// Sockets opened by the Packet Tunnel extension itself do not go through the tunnel, so
/// forwarded queries reach the real network and cannot loop back into the filter.
///
/// Only plain UDP is supported: truncated responses (TC bit) are passed to the client unchanged,
/// and the client retries over TCP outside the tunnel.
public final class UDPUpstreamResolver: @unchecked Sendable {
    public enum ResolverError: Error {
        /// No response within the timeout.
        case timeout
        /// The resolver answered with an empty datagram.
        case emptyResponse
        /// The host is empty or the port is invalid; no connection is attempted.
        case invalidHost
    }

    /// Resolver address or host name, as configured in `FilterConfiguration.upstreamDNS`.
    public let host: String
    private let port: UInt16
    private let timeout: TimeInterval
    private let queue: DispatchQueue

    /// - Parameters:
    ///   - host: IP address or host name of the resolver.
    ///   - port: UDP port, 53 by default.
    ///   - timeout: Seconds to wait for a response before failing with `ResolverError.timeout`.
    ///   - queue: Must be serial: connection events and completions all run on it, which is what
    ///     makes the per-request state safe without locks.
    public init(host: String, port: UInt16 = 53, timeout: TimeInterval = 4, queue: DispatchQueue) {
        self.host = host
        self.port = port
        self.timeout = timeout
        self.queue = queue
    }

    /// Sends one DNS message and delivers the first response datagram.
    ///
    /// - Parameters:
    ///   - query: The DNS message (UDP payload, no IP/UDP headers).
    ///   - completion: Called exactly once on `queue`, with the raw DNS response or an error
    ///     (`ResolverError` or a `Network` framework error). Always asynchronous, even for an
    ///     invalid host.
    public func resolve(_ query: [UInt8], completion: @escaping (Result<[UInt8], Error>) -> Void) {
        guard !host.isEmpty, let nwPort = NWEndpoint.Port(rawValue: port) else {
            queue.async { completion(.failure(ResolverError.invalidHost)) }
            return
        }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .udp)
        let request = Request(connection: connection, completion: completion)

        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                connection.send(content: Data(query), completion: .contentProcessed { error in
                    if let error { request.finish(.failure(error)) }
                })
                // One datagram is one DNS message, so a single receive is enough.
                connection.receiveMessage { data, _, _, error in
                    if let data, !data.isEmpty {
                        request.finish(.success([UInt8](data)))
                    } else {
                        request.finish(.failure(error ?? ResolverError.emptyResponse))
                    }
                }
            case .failed(let error):
                request.finish(.failure(error))
            default:
                break
            }
        }
        connection.start(queue: queue)
        // The timeout races the response; `finish` ignores whichever comes second. The closure
        // also keeps `request` (and so the connection) alive until the timeout fires.
        queue.asyncAfter(deadline: .now() + timeout) {
            request.finish(.failure(ResolverError.timeout))
        }
    }

    /// State of a single request; used only on the serial queue.
    private final class Request {
        private let connection: NWConnection
        private var completion: ((Result<[UInt8], Error>) -> Void)?

        init(connection: NWConnection, completion: @escaping (Result<[UInt8], Error>) -> Void) {
            self.connection = connection
            self.completion = completion
        }

        /// Delivers the result once and tears the connection down. Clearing the state handler
        /// breaks the connection → handler → request reference cycle.
        func finish(_ result: Result<[UInt8], Error>) {
            guard let completion else { return }
            self.completion = nil
            connection.stateUpdateHandler = nil
            connection.cancel()
            completion(result)
        }
    }
}
