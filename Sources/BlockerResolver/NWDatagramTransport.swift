import Foundation
import Network

/// `DatagramTransport` over one UDP `NWConnection`.
///
/// Receiving starts when the connection becomes ready, right after `stateUpdateHandler(.ready)`
/// has run (so a send issued from that handler goes out before the first receive is posted), and
/// continues one datagram at a time until a receive error, the end of the flow or `cancel()`.
///
/// Sockets opened by the Packet Tunnel extension itself do not go through the tunnel, so the
/// datagrams reach the real network and cannot loop back into the filter.
public final class NWDatagramTransport: DatagramTransport, @unchecked Sendable {
    public var stateUpdateHandler: ((DatagramTransportState) -> Void)?
    public var receiveHandler: ((Result<[UInt8], Error>) -> Void)?
    public var viabilityUpdateHandler: ((Bool) -> Void)?
    public var betterPathUpdateHandler: ((Bool) -> Void)?

    private let connection: NWConnection
    // Accessed only on the queue passed to `start(queue:)`.
    private var isCancelled = false
    private var isReceiving = false

    /// - Parameters:
    ///   - host: IP address or host name of the resolver.
    ///   - port: UDP port.
    public init(host: String, port: NWEndpoint.Port) {
        connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .udp)
    }

    public func start(queue: DispatchQueue) {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !self.isCancelled else { return }
            switch state {
            case .setup, .preparing:
                self.stateUpdateHandler?(.preparing)
            case .ready:
                self.stateUpdateHandler?(.ready)
                self.startReceiving()
            case .waiting(let error):
                self.stateUpdateHandler?(.waiting(error))
            case .failed(let error):
                self.stateUpdateHandler?(.failed(error))
            case .cancelled:
                break
            @unknown default:
                break
            }
        }
        connection.viabilityUpdateHandler = { [weak self] viable in
            guard let self, !self.isCancelled else { return }
            self.viabilityUpdateHandler?(viable)
        }
        connection.betterPathUpdateHandler = { [weak self] available in
            guard let self, !self.isCancelled else { return }
            self.betterPathUpdateHandler?(available)
        }
        connection.start(queue: queue)
    }

    public func send(_ datagram: [UInt8], completion: @escaping (Error?) -> Void) {
        connection.send(content: Data(datagram), completion: .contentProcessed { error in
            completion(error)
        })
    }

    public func cancel() {
        guard !isCancelled else { return }
        isCancelled = true
        connection.stateUpdateHandler = nil
        connection.viabilityUpdateHandler = nil
        connection.betterPathUpdateHandler = nil
        connection.cancel()
    }

    // MARK: - Private

    private func startReceiving() {
        guard !isReceiving, !isCancelled else { return }
        isReceiving = true
        receiveNext()
    }

    /// One datagram is one DNS message, so each `receiveMessage` yields one delivery.
    private func receiveNext() {
        guard !isCancelled else { return }
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self, !self.isCancelled else { return }
            if let data, !data.isEmpty {
                self.receiveHandler?(.success([UInt8](data)))
                self.receiveNext()
            } else if let error {
                self.receiveHandler?(.failure(error))
            } else {
                // An empty datagram, or the end of the flow when `data` is nil (then stop).
                self.receiveHandler?(.success([]))
                if data != nil { self.receiveNext() }
            }
        }
    }
}

/// Creates `NWDatagramTransport`s: the default factory of `UDPUpstreamResolver`.
public struct NWDatagramTransportFactory: DatagramTransportFactory {
    public init() {}

    /// `port` must be a valid `NWEndpoint.Port` (the resolver checks it before calling); an
    /// invalid one falls back to 53.
    public func makeTransport(host: String, port: UInt16) -> DatagramTransport {
        NWDatagramTransport(host: host, port: NWEndpoint.Port(rawValue: port) ?? 53)
    }
}
