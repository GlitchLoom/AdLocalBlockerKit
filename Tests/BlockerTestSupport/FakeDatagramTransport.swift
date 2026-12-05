import Foundation
import BlockerResolver

/// An error raised by a fake transport; tests compare it by `reason`.
public struct FakeTransportError: Error, Equatable, Sendable {
    public let reason: String
    public init(_ reason: String) { self.reason = reason }
}

/// In-memory `DatagramTransport`: records what the resolver sends and lets a test deliver
/// answers, receive errors, state changes and path events, with no socket involved.
///
/// The resolver side (handlers, `start`, `send`, `cancel`) runs on the queue given to
/// `start(queue:)`, like the real transport. The test side (`deliver`, `failReceive`,
/// `setState`, `setViability`, `setBetterPath`) may be called from any thread: it hops to that
/// queue. After `cancel()` nothing is delivered any more, as with `NWDatagramTransport`.
public final class FakeDatagramTransport: DatagramTransport, @unchecked Sendable {
    public var stateUpdateHandler: ((DatagramTransportState) -> Void)?
    public var receiveHandler: ((Result<[UInt8], Error>) -> Void)?
    public var viabilityUpdateHandler: ((Bool) -> Void)?
    public var betterPathUpdateHandler: ((Bool) -> Void)?

    public let host: String
    public let port: UInt16
    private let startsReady: Bool
    private let sendError: Error?
    private let responder: (([UInt8]) -> [[UInt8]])?

    private let lock = NSLock()
    private var queue: DispatchQueue?
    private var sentStorage: [[UInt8]] = []
    private var started = false
    private var cancelled = false

    /// - Parameters:
    ///   - startsReady: Report `.ready` right after `start(queue:)` (asynchronously).
    ///   - sendError: Error passed to every send completion (`nil`: sends succeed).
    ///   - responder: Datagrams to deliver in reply to each sent one (after its send completion).
    public init(host: String, port: UInt16, startsReady: Bool = true, sendError: Error? = nil,
                responder: (([UInt8]) -> [[UInt8]])? = nil) {
        self.host = host
        self.port = port
        self.startsReady = startsReady
        self.sendError = sendError
        self.responder = responder
    }

    /// Datagrams sent so far, in order.
    public var sent: [[UInt8]] { locked { sentStorage } }
    public var isStarted: Bool { locked { started } }
    public var isCancelled: Bool { locked { cancelled } }

    // MARK: DatagramTransport (resolver side, on the queue)

    public func start(queue: DispatchQueue) {
        locked {
            self.queue = queue
            started = true
        }
        if startsReady { setState(.ready) }
    }

    public func send(_ datagram: [UInt8], completion: @escaping (Error?) -> Void) {
        let queue = locked { () -> DispatchQueue? in
            sentStorage.append(datagram)
            return self.queue
        }
        let replies = responder?(datagram) ?? []
        queue?.async { [self] in
            completion(sendError)
            for reply in replies { deliverOnQueue(.success(reply)) }
        }
    }

    public func cancel() {
        locked { cancelled = true }
    }

    // MARK: Test side (any thread)

    /// Delivers one received datagram to the resolver.
    public func deliver(_ datagram: [UInt8]) { onQueue { $0.deliverOnQueue(.success(datagram)) } }

    /// Delivers a receive error to the resolver.
    public func failReceive(_ error: Error) { onQueue { $0.deliverOnQueue(.failure(error)) } }

    /// Reports a state change to the resolver.
    public func setState(_ state: DatagramTransportState) {
        onQueue { $0.stateUpdateHandler?(state) }
    }

    /// Reports a viability change of the current path.
    public func setViability(_ viable: Bool) { onQueue { $0.viabilityUpdateHandler?(viable) } }

    /// Reports whether a better path is available.
    public func setBetterPath(_ available: Bool) { onQueue { $0.betterPathUpdateHandler?(available) } }

    // MARK: Private

    private func deliverOnQueue(_ result: Result<[UInt8], Error>) {
        guard !isCancelled else { return }
        receiveHandler?(result)
    }

    /// Runs `body` on the transport's queue unless it is cancelled by then; ignored before
    /// `start(queue:)`.
    private func onQueue(_ body: @escaping (FakeDatagramTransport) -> Void) {
        guard let queue = locked({ self.queue }) else { return }
        queue.async { [self] in
            guard !isCancelled else { return }
            body(self)
        }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }
}

/// Creates `FakeDatagramTransport`s with the same settings and keeps them, in creation order, so
/// a test can drive the transport behind each query.
public final class FakeDatagramTransportFactory: DatagramTransportFactory, @unchecked Sendable {
    private let startsReady: Bool
    private let sendError: Error?
    private let responder: (([UInt8]) -> [[UInt8]])?
    private let hostResponder: ((String, [UInt8]) -> [[UInt8]])?
    private let lock = NSLock()
    private var created: [FakeDatagramTransport] = []

    /// See `FakeDatagramTransport.init` for the parameters.
    public init(startsReady: Bool = true, sendError: Error? = nil,
                responder: (([UInt8]) -> [[UInt8]])? = nil) {
        self.startsReady = startsReady
        self.sendError = sendError
        self.responder = responder
        self.hostResponder = nil
    }

    /// A factory whose transports answer per resolver host: `hostResponder(host, datagram)`
    /// returns the datagrams to deliver (none: that host is silent). Called on the resolver's
    /// queue at every send, so a test can change a host's behavior over time (failover tests).
    public init(startsReady: Bool = true, hostResponder: @escaping (String, [UInt8]) -> [[UInt8]]) {
        self.startsReady = startsReady
        self.sendError = nil
        self.responder = nil
        self.hostResponder = hostResponder
    }

    /// Every transport created so far.
    public var transports: [FakeDatagramTransport] {
        lock.lock(); defer { lock.unlock() }
        return created
    }

    /// The transports created for `host`, in creation order.
    public func transports(for host: String) -> [FakeDatagramTransport] {
        transports.filter { $0.host == host }
    }

    /// Hosts of every transport created so far, without repetitions, in creation order.
    public var hosts: [String] {
        var seen: [String] = []
        for transport in transports where !seen.contains(transport.host) { seen.append(transport.host) }
        return seen
    }

    public func makeTransport(host: String, port: UInt16) -> DatagramTransport {
        let perHost = hostResponder.map { respond in { (datagram: [UInt8]) in respond(host, datagram) } }
        let transport = FakeDatagramTransport(host: host, port: port, startsReady: startsReady,
                                              sendError: sendError, responder: perHost ?? responder)
        lock.lock(); defer { lock.unlock() }
        created.append(transport)
        return transport
    }
}
