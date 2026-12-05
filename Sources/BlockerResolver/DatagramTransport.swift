import Foundation

/// Lifecycle of a `DatagramTransport`, mirroring the states of a UDP `NWConnection` that the
/// resolver cares about.
public enum DatagramTransportState: Sendable {
    /// Created or starting; nothing can be sent yet.
    case preparing
    /// Datagrams can be sent and received.
    case ready
    /// No usable path right now (for example no network); the transport may still recover.
    case waiting(Error)
    /// The transport is unusable; it will not recover and should be replaced.
    case failed(Error)
}

/// A UDP flow to one resolver: the seam between the resolver logic and the network.
///
/// The resolver talks to the network only through this protocol, so its logic (matching answers,
/// timeouts, socket replacement) can be tested with an in-memory fake and no sockets. The
/// production implementation is `NWDatagramTransport` (one UDP `NWConnection`).
///
/// Threading: set the handlers before `start(queue:)`; afterwards every method must be called on
/// that queue, and every handler and completion runs on it.
public protocol DatagramTransport: AnyObject {
    /// State changes, starting with `.ready` once datagrams can be sent.
    var stateUpdateHandler: ((DatagramTransportState) -> Void)? { get set }
    /// Each received datagram (`.success`, possibly empty) or a receive error (`.failure`).
    /// Datagrams are delivered from `.ready` until the first receive error or `cancel()`.
    var receiveHandler: ((Result<[UInt8], Error>) -> Void)? { get set }
    /// `false` when the current path can no longer carry traffic, `true` when it can again.
    var viabilityUpdateHandler: ((Bool) -> Void)? { get set }
    /// `true` when a better path is available (for example Wi-Fi after cellular): the flow
    /// should be replaced to move onto it.
    var betterPathUpdateHandler: ((Bool) -> Void)? { get set }

    /// Starts the flow; handlers and completions run on `queue`, which must be serial.
    func start(queue: DispatchQueue)
    /// Sends one datagram (one DNS message). `completion` runs on the queue with the send error,
    /// if any; a successful send says nothing about delivery.
    func send(_ datagram: [UInt8], completion: @escaping (Error?) -> Void)
    /// Tears the flow down. No handler runs afterwards (not even for the state change). Calling
    /// it more than once is harmless.
    func cancel()
}

/// Creates the datagram flows a resolver uses; injected so that tests can supply a fake.
public protocol DatagramTransportFactory {
    /// A new, not yet started flow to `host` (IP address or host name) on UDP `port`.
    func makeTransport(host: String, port: UInt16) -> DatagramTransport
}
