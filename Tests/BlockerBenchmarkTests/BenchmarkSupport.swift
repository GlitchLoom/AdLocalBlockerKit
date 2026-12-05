import Darwin
import Foundation
import Network
import Testing
import BlockerCore
import BlockerResolver
import BlockerTestSupport
@testable import BlockerPlatform
import BlockerStorage

// Reproducible measurements for docs/tunnel-performance.md ("Measurements").
//
//   BENCHMARKS=1 swift test --filter BlockerBenchmarkTests
//   BENCHMARKS=1 NETWORK_TESTS=1 swift test --filter BlockerBenchmarkTests   # + real upstream
//   BENCHMARK_UPSTREAM=9.9.9.9 …                                            # default 1.1.1.1
//   add `-c release` for release-build numbers
//
// Every scenario prints one line starting with "BENCH", ready to be pasted into the document.
// All benchmarks run one at a time (the suite is serialized) so they do not disturb each other.

enum Gate {
    static let environment = ProcessInfo.processInfo.environment
    static let benchmarks = environment["BENCHMARKS"] == "1"
    static let network = benchmarks && environment["NETWORK_TESTS"] == "1"
    static let upstream = environment["BENCHMARK_UPSTREAM"].flatMap { $0.isEmpty ? nil : $0 } ?? "1.1.1.1"
    #if DEBUG
    static let build = "debug"
    #else
    static let build = "release"
    #endif
}

@Suite(.serialized, .enabled(if: Gate.benchmarks, "set BENCHMARKS=1 to run the benchmarks"))
struct Benchmarks {}

// MARK: - Output

/// Prints one result line, e.g. `BENCH burst/core/fake n=150 | median=… | build=debug`.
func report(_ scenario: String, _ fields: [(String, String)]) {
    let body = fields.map { "\($0.0)=\($0.1)" }.joined(separator: " ")
    print("BENCH \(scenario) | \(body) | build=\(Gate.build)")
}

func ms(_ value: Double) -> String { String(format: "%.1fms", value) }
func us(_ value: Double) -> String { String(format: "%.2fµs", value) }
func percent(_ part: Int, of total: Int) -> String {
    String(format: "%.1f%%", total == 0 ? 0 : Double(part) * 100 / Double(total))
}

/// Monotonic clock in nanoseconds (same clock as `PacketSink.times`).
func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
func elapsedMs(since start: UInt64, to end: UInt64 = now()) -> Double { Double(end &- start) / 1e6 }

/// Median, p90 and max of a sample, in its own unit; zeros for an empty sample.
struct Distribution {
    let median: Double, p90: Double, max: Double, count: Int

    init(_ values: [Double]) {
        let sorted = values.sorted()
        count = sorted.count
        func at(_ q: Double) -> Double {
            sorted.isEmpty ? 0 : sorted[Swift.min(sorted.count - 1, Int((Double(sorted.count - 1) * q).rounded()))]
        }
        median = at(0.5)
        p90 = at(0.9)
        max = sorted.last ?? 0
    }

    var msFields: [(String, String)] { [("median", ms(median)), ("p90", ms(p90)), ("max", ms(max))] }
}

// MARK: - Workload

/// Hosts used by the bursts. Real, popular names so that a real upstream answers from its cache
/// and the measurement reflects the forwarding path rather than authoritative servers. Some
/// prefixed names do not exist: they get NXDOMAIN, which is cached the same way.
let burstHosts: [String] = {
    let bases = ["apple.com", "icloud.com", "google.com", "gstatic.com", "googleapis.com", "youtube.com",
                 "ytimg.com", "facebook.com", "fbcdn.net", "instagram.com", "wikipedia.org", "wikimedia.org",
                 "amazon.com", "cloudfront.net", "microsoft.com", "bing.com", "github.com",
                 "githubusercontent.com", "cloudflare.com", "twitter.com", "x.com", "reddit.com",
                 "redditmedia.com", "nytimes.com", "bbc.co.uk"]
    return ["www.", "", "static.", "cdn."].flatMap { prefix in bases.map { prefix + $0 } }
}()

/// The queries Safari sends for one host: A, AAAA and HTTPS.
let typesPerHost: [UInt16] = [DNSRecordType.a, DNSRecordType.aaaa, DNSRecordType.https]

/// Burst sizes in hosts: 1, 20, 50, 100 hosts → 3, 60, 150, 300 queries.
let burstHostCounts = [1, 20, 50, 100]

/// How long a burst waits for answers; a query still unanswered then is counted as unanswered.
let answerWindow: TimeInterval = 4

/// Where forwarded queries go: the local fake server or a real resolver on port 53.
struct Upstream {
    let label: String
    let host: String
    let port: UInt16
    let server: FakeDNSServer?

    static func fake(_ behavior: FakeDNSServer.Behavior = .answer { answer(to: $0, count: 1) }) async throws -> Upstream {
        let server = try await FakeDNSServer.start(udp: behavior)
        return Upstream(label: "fake", host: "127.0.0.1", port: server.port, server: server)
    }

    static var real: Upstream { Upstream(label: "real(\(Gate.upstream))", host: Gate.upstream, port: 53, server: nil) }

    func stop() { server?.stop() }
}

func temporaryContainer() -> SharedContainer {
    SharedContainer(baseURL: FileManager.default.temporaryDirectory.appendingPathComponent("bench-" + UUID().uuidString))
}

// MARK: - Bursts through DNSTunnelCore

struct BurstResult {
    var total = 0
    /// Latencies (ms) of replies that are not SERVFAIL.
    var latencies: [Double] = []
    var servfail = 0
    var unanswered = 0
    /// Time until the core's queue was idle again after `handle(packets:)`.
    var dispatchMs = 0.0
    var status = TunnelStatus(startedAt: Date())
    var upstreamReceived: Int?
    var upstreamAnswered: Int?
    /// Growth of the process `phys_footprint` from right before the burst to the highest value
    /// sampled while waiting for the answers (KB; noisy, includes the test harness).
    var footprintDeltaKB: Int64?

    var fields: [(String, String)] {
        var f = Distribution(latencies).msFields
        f += [("unanswered", "\(unanswered) (\(percent(unanswered, of: total)))"),
              ("servfail", "\(servfail)"), ("overloaded", "\(status.overloadedQueries)"),
              ("upstreamFailures", "\(status.upstreamFailures)"),
              ("retransmitted", "\(status.upstreamRetransmissions)"), ("dispatch", ms(dispatchMs))]
        if let upstreamReceived { f.append(("upstreamQueries", "\(upstreamReceived)")) }
        if let upstreamAnswered { f.append(("upstreamAnswers", "\(upstreamAnswered)")) }
        if let footprintDeltaKB { f.append(("footprintDelta", "\(footprintDeltaKB)KB")) }
        return f
    }
}

/// Sends A + AAAA + HTTPS for `hostCount` hosts in one `handle(packets:)` call (one packet-flow
/// read), each from its own source port, and measures until each reply reaches the writer.
/// With `waitForAnswers` false only the dispatch time is meaningful.
func runCoreBurst(hostCount: Int, upstream: Upstream, maxInFlight: Int = DNSTunnelCore.defaultMaxInFlight,
                  transportOptions: UpstreamTransportOptions = UpstreamTransportOptions(),
                  waitForAnswers: Bool = true) throws -> BurstResult {
    let container = temporaryContainer()
    defer { try? FileManager.default.removeItem(at: container.baseURL) }
    try container.saveConfiguration(FilterConfiguration(revision: 1, upstreamDNS: upstream.host))
    let sink = PacketSink()
    let core = DNSTunnelCore(container: container, statusInterval: 60, maxInFlight: maxInFlight,
                             upstreamPort: upstream.port, upstreamTimeout: answerWindow,
                             upstreamTransportOptions: transportOptions) { sink.append($0, $1) }
    core.start()
    _ = core.sync { $0 } // configuration loaded

    var packets: [Data] = []
    for host in burstHosts.prefix(hostCount) {
        for type in typesPerHost {
            let index = packets.count
            packets.append(udpPacket(host, id: UInt16(index + 1), type: type, sourcePort: UInt16(40_000 + index)))
        }
    }
    let receivedBefore = upstream.server?.queriesReceived ?? 0
    let answeredBefore = upstream.server?.answersSent ?? 0

    let footprintBefore = MemoryFootprint.current()
    var footprintPeak = footprintBefore
    let start = now()
    core.handle(packets: packets)
    _ = core.sync { $0 }
    var result = BurstResult(total: packets.count)
    result.dispatchMs = elapsedMs(since: start)
    footprintPeak = max(footprintPeak, MemoryFootprint.current())

    let deadline = Date().addingTimeInterval(answerWindow)
    while waitForAnswers, sink.count < packets.count, Date() < deadline {
        usleep(2_000)
        footprintPeak = max(footprintPeak, MemoryFootprint.current())
    }
    result.footprintDeltaKB = Int64(footprintPeak) / 1024 - Int64(footprintBefore) / 1024
    // The upstream timeout equals the window: give the timeouts a moment to be counted.
    if waitForAnswers, sink.count < packets.count { usleep(300_000) }
    result.status = core.sync { $0 }
    core.stop()
    // The final flush computes the resolver counters (retransmissions, mismatched answers).
    result.status = container.loadStatus() ?? result.status

    var answered = Set<UInt16>()
    for (packet, time) in zip(sink.packets, sink.times) {
        guard time &- start <= UInt64(answerWindow * 1e9),
              let reply = UDPPacket(parsing: [UInt8](packet)),
              answered.insert(reply.destinationPort).inserted else { continue }
        if DNSResponse(payload: reply.payload)?.responseCode == 2 {
            result.servfail += 1
        } else {
            result.latencies.append(elapsedMs(since: start, to: time))
        }
    }
    result.unanswered = packets.count - answered.count
    if let server = upstream.server {
        result.upstreamReceived = server.queriesReceived - receivedBefore
        result.upstreamAnswered = server.answersSent - answeredBefore
    }
    return result
}

// MARK: - Shared-socket baseline (test-only code)

/// One long-lived UDP `NWConnection` to the upstream; answers are matched by transaction id.
/// No filtering, no id rewriting, no validation: only what is needed to time the socket model.
final class SharedSocketProbe: @unchecked Sendable {
    private let queue = DispatchQueue(label: "bench-shared-socket")
    private let connection: NWConnection
    private let lock = NSLock()
    private var arrivals: [UInt16: UInt64] = [:]

    init(upstream: Upstream) {
        connection = NWConnection(host: NWEndpoint.Host(upstream.host),
                                  port: NWEndpoint.Port(rawValue: upstream.port)!, using: .udp)
    }

    /// Starts the connection and waits until it is ready (setup is excluded from the timings).
    func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            final class Once: @unchecked Sendable { var done = false } // touched on `queue` only
            let once = Once()
            connection.stateUpdateHandler = { state in
                guard !once.done else { return }
                switch state {
                case .ready: once.done = true; continuation.resume()
                case .failed(let error), .waiting(let error): once.done = true; continuation.resume(throwing: error)
                default: break
                }
            }
            connection.start(queue: queue)
        }
        receiveLoop()
    }

    private func receiveLoop() {
        connection.receiveMessage { [self] data, _, _, error in
            if let data, data.count >= 2 {
                let time = now()
                let id = dnsID([UInt8](data))
                lock.lock()
                if arrivals[id] == nil { arrivals[id] = time }
                lock.unlock()
            }
            if error == nil { receiveLoop() }
        }
    }

    var answeredCount: Int { lock.lock(); defer { lock.unlock() }; return arrivals.count }

    /// Sends the burst and returns the latencies (ms) of the answers received within the window.
    func burst(hostCount: Int) -> (latencies: [Double], total: Int) {
        var queries: [[UInt8]] = []
        for host in burstHosts.prefix(hostCount) {
            for type in typesPerHost { queries.append(dnsQuery(host, id: UInt16(queries.count + 1), type: type)) }
        }
        let start = now()
        queue.sync {
            for query in queries { connection.send(content: Data(query), completion: .idempotent) }
        }
        let deadline = Date().addingTimeInterval(answerWindow)
        while answeredCount < queries.count, Date() < deadline { usleep(2_000) }
        lock.lock(); defer { lock.unlock() }
        let window = UInt64(answerWindow * 1e9)
        let latencies = arrivals.values.filter { $0 &- start <= window }.map { elapsedMs(since: start, to: $0) }
        return (latencies, queries.count)
    }

    func stop() { connection.cancel() }
}

// MARK: - Process threads

/// Number of threads in this process (Mach `task_threads`).
func threadCount() -> Int {
    var list: thread_act_array_t?
    var count: mach_msg_type_number_t = 0
    guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return -1 }
    for i in 0..<Int(count) { mach_port_deallocate(mach_task_self_, list[i]) }
    vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)),
                  vm_size_t(Int(count) * MemoryLayout<thread_act_t>.stride))
    return Int(count)
}

/// Samples `threadCount()` every 2 ms on its own thread and keeps the maximum. The sampler's own
/// thread is included in every value it reports, before and after alike.
final class ThreadSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var peakValue = 0
    private var running = true
    private var thread: Thread?

    func start() {
        let thread = Thread { [self] in
            while true {
                let count = threadCount()
                lock.lock()
                peakValue = max(peakValue, count)
                let keepGoing = running
                lock.unlock()
                if !keepGoing { break }
                usleep(2_000)
            }
        }
        self.thread = thread
        thread.start()
        while peak == 0 { usleep(1_000) }
    }

    var peak: Int { lock.lock(); defer { lock.unlock() }; return peakValue }

    func resetPeak() { lock.lock(); peakValue = 0; lock.unlock() }

    func stop() { lock.lock(); running = false; lock.unlock() }
}
