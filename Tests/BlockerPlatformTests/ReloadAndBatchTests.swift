import Foundation
import Testing
import BlockerCore
import BlockerTestSupport
@testable import BlockerPlatform
import BlockerStorage

// Reload off the DNS queue (T2) and batched replies (T4).

/// Records every writer call separately, to check how replies are grouped.
private final class WriterCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [(packets: [Data], protocols: [NSNumber])] = []

    func append(_ packets: [Data], _ protocols: [NSNumber]) {
        lock.lock(); defer { lock.unlock() }
        storage.append((packets, protocols))
    }

    var calls: [(packets: [Data], protocols: [NSNumber])] { lock.lock(); defer { lock.unlock() }; return storage }
    var packetCount: Int { calls.reduce(0) { $0 + $1.packets.count } }
}

private func makeContainer() -> SharedContainer {
    SharedContainer(baseURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
}

/// Destination port of a reply = source port of the query it answers.
private func replyPort(_ packet: Data) -> UInt16? {
    UDPPacket(parsing: [UInt8](packet))?.destinationPort
}

@Suite struct ReloadOffDNSQueueTests {
    private func makeCore(_ container: SharedContainer, calls: WriterCalls, port: UInt16 = 53,
                          upstream: String = "") -> DNSTunnelCore {
        DNSTunnelCore(container: container, statusInterval: 60, maxInFlight: 128,
                      upstreamPort: port, upstreamTimeout: 3) { calls.append($0, $1) }
    }

    @Test func reloadQueueIsUtilityAndSeparate() {
        let container = makeContainer()
        let core = makeCore(container, calls: WriterCalls())
        #expect(core.reloadQueueQoS == .utility)
        #expect(DNSTunnelCore.reloadQueueLabel != DNSTunnelCore.ioQueueLabel)
    }

    @Test func slowReloadDoesNotDelayPacketsAndThenApplies() throws {
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        // upstreamDNS "" → forwarded queries fail at once and write nothing.
        try container.saveConfiguration(FilterConfiguration(revision: 1, customBlocked: ["old.example"], upstreamDNS: ""))
        let calls = WriterCalls()
        let core = makeCore(container, calls: calls)
        let release = DispatchSemaphore(value: 0)
        let loading = DispatchSemaphore(value: 0)
        core.willLoadConfiguration = { loading.signal(); release.wait() }
        core.start()
        _ = core.sync { $0 } // first load done: it must not see revision 2

        try container.saveConfiguration(FilterConfiguration(revision: 2, customBlocked: ["new.example"], upstreamDNS: ""))
        core.reloadConfiguration()
        #expect(loading.wait(timeout: .now() + 3) == .success) // the reload is stuck in its load

        // While the reload is loading, packets are answered at once with the old filter.
        let started = Date()
        core.handle(packets: [udpPacket("old.example", sourcePort: 1001), udpPacket("new.example", sourcePort: 1002)])
        while calls.packetCount < 1, Date().timeIntervalSince(started) < 3 { usleep(1_000) }
        #expect(Date().timeIntervalSince(started) < 1)
        usleep(50_000)
        #expect(calls.packetCount == 1)
        #expect(calls.calls.first.flatMap { $0.packets.first }.flatMap(replyPort) == 1001)

        release.signal()
        let status = core.sync { $0 } // drains the reload queue, then the DNS queue
        #expect(status.configRevision == 2)
        #expect(status.loadedDomains == 1)
        #expect(status.lastReloadDuration > 0) // time spent loading on the reload queue

        core.handle(packets: [udpPacket("old.example", sourcePort: 1003), udpPacket("new.example", sourcePort: 1004)])
        _ = core.sync { $0 }
        core.stop()
        let ports = calls.calls.flatMap(\.packets).compactMap(replyPort)
        #expect(ports == [1001, 1004])
        #expect(container.loadStatus()?.configRevision == 2)
    }

    @Test func reloadOfLargeListAppliesNewFilter() throws {
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        try container.saveConfiguration(FilterConfiguration(revision: 1, upstreamDNS: ""))
        let calls = WriterCalls()
        let core = makeCore(container, calls: calls)
        core.start()

        // About the size of a large real list (AdGuard DNS ~194k); compiling more is slow in debug.
        let count = 200_000
        let list = ListCompiler.synthetic(count: count)
        try container.install(list, id: "big")
        try container.saveConfiguration(FilterConfiguration(
            revision: 2, lists: [ListConfiguration(id: "big", name: "Big", domainCount: count)], upstreamDNS: ""))
        core.reloadConfiguration()
        let status = core.sync { $0 }
        #expect(status.configRevision == 2)
        #expect(status.loadedDomains == count)

        let listed = "h\(String(42, radix: 36))-\(String(42 &* 2_654_435_761 % 1_000_003, radix: 36)).synthetic\(42 % 997).test"
        core.handle(packets: [udpPacket(listed, sourcePort: 2001)])
        _ = core.sync { $0 }
        core.stop()
        #expect(calls.calls.flatMap(\.packets).compactMap(replyPort) == [2001])
    }

    @Test func reloadsInQuickSuccessionEndWithNewestRevision() throws {
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        try container.saveConfiguration(FilterConfiguration(revision: 1, upstreamDNS: ""))
        let core = makeCore(container, calls: WriterCalls())
        core.start()
        for revision in 2...6 {
            try container.saveConfiguration(FilterConfiguration(revision: revision, upstreamDNS: ""))
            core.reloadConfiguration()
        }
        #expect(core.sync { $0.configRevision } == 6)
        core.stop()
        #expect(container.loadStatus()?.configRevision == 6)
    }

    @Test func reloadRequestedDuringASlowReloadWins() throws {
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        try container.saveConfiguration(FilterConfiguration(revision: 1, upstreamDNS: ""))
        let core = makeCore(container, calls: WriterCalls())
        let release = DispatchSemaphore(value: 0)
        let loading = DispatchSemaphore(value: 0)
        let first = Locked(true)
        core.willLoadConfiguration = {
            guard first.take() else { return }
            loading.signal(); release.wait()
        }
        core.start()
        _ = core.sync { $0 }
        try container.saveConfiguration(FilterConfiguration(revision: 2, upstreamDNS: ""))
        core.reloadConfiguration()
        #expect(loading.wait(timeout: .now() + 3) == .success)
        try container.saveConfiguration(FilterConfiguration(revision: 3, upstreamDNS: ""))
        core.reloadConfiguration()
        release.signal()
        #expect(core.sync { $0.configRevision } == 3)
        core.stop()
        #expect(container.loadStatus()?.configRevision == 3)
    }

    @Test func reloadResultAfterStopIsDiscarded() throws {
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        try container.saveConfiguration(FilterConfiguration(revision: 1, customBlocked: ["ads.example"], upstreamDNS: ""))
        let calls = WriterCalls()
        let core = makeCore(container, calls: calls)
        let release = DispatchSemaphore(value: 0)
        let loading = DispatchSemaphore(value: 0)
        core.willLoadConfiguration = { loading.signal(); release.wait() }
        let writes = Locked(0)
        core.willWriteToContainer = { writes.update { $0 += 1 } }
        core.start()
        _ = core.sync { $0 }

        try container.saveConfiguration(FilterConfiguration(revision: 2, customBlocked: ["ads.example"], upstreamDNS: ""))
        core.reloadConfiguration()
        #expect(loading.wait(timeout: .now() + 3) == .success)
        core.stop()
        let writesAtStop = writes.value
        #expect(container.loadStatus()?.configRevision == 1)

        release.signal()
        let status = core.sync { $0 } // the stale result has reached the DNS queue
        core.waitForPendingWrites()
        #expect(status.configRevision == 1)
        #expect(writes.value == writesAtStop)
        #expect(container.loadStatus()?.configRevision == 1)
        #expect(container.loadStatus()?.stoppedAt != nil)
        #expect(calls.calls.isEmpty)
    }

    @Test func firstPacketsAfterStartUseTheLoadedLists() throws {
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        try container.saveConfiguration(FilterConfiguration(revision: 1, customBlocked: ["ads.example"], upstreamDNS: ""))
        let calls = WriterCalls()
        let core = makeCore(container, calls: calls)
        core.start()
        core.handle(packets: [udpPacket("ads.example", sourcePort: 3001)]) // no wait in between
        let status = core.sync { $0 }
        core.stop()
        #expect(status.blocked == 1)
        #expect(calls.calls.flatMap(\.packets).compactMap(replyPort) == [3001])
    }
}

@Suite struct BatchedRepliesTests {
    @Test func blockedBatchIsWrittenWithOneCallInOrder() throws {
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let names = (0..<20).map { "ads\($0).example" }
        try container.saveConfiguration(FilterConfiguration(revision: 1, customBlocked: names, upstreamDNS: ""))
        let calls = WriterCalls()
        let core = DNSTunnelCore(container: container, statusInterval: 60) { calls.append($0, $1) }
        core.start()
        let ports = names.indices.map { UInt16(10_000 + $0) }
        var packets = zip(names, ports).map { udpPacket($0, version: $1 % 2 == 0 ? .v4 : .v6, sourcePort: $1) }
        packets.insert(Data(tcpPacket()), at: 5) // a TCP reset joins the same batch, in place
        core.handle(packets: packets)
        _ = core.sync { $0 }
        core.stop()

        let only = try #require(calls.calls.count == 1 ? calls.calls.first : nil)
        #expect(only.packets.count == names.count + 1)
        var expectedPorts: [UInt16?] = ports.map { $0 }
        expectedPorts.insert(nil, at: 5) // the RST is not UDP
        #expect(only.packets.map(replyPort) == expectedPorts)
        var expectedFamilies = ports.map { NSNumber(value: $0 % 2 == 0 ? AF_INET : AF_INET6) }
        expectedFamilies.insert(NSNumber(value: AF_INET), at: 5)
        #expect(only.protocols == expectedFamilies)
    }

    @Test func mixedBatchWritesBlockedOnceAndForwardedSeparately() async throws {
        let server = try await FakeDNSServer.start(udp: .answer { answer(to: $0, count: 1) })
        defer { server.stop() }
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        try container.saveConfiguration(FilterConfiguration(revision: 1, customBlocked: ["ads.example", "track.example"],
                                                            upstreamDNS: "127.0.0.1"))
        let calls = WriterCalls()
        let core = DNSTunnelCore(container: container, statusInterval: 60, maxInFlight: 128,
                                 upstreamPort: server.port, upstreamTimeout: 3) { calls.append($0, $1) }
        core.start()
        core.handle(packets: [udpPacket("ads.example", sourcePort: 1), udpPacket("a.example", sourcePort: 2),
                              udpPacket("track.example", sourcePort: 3), udpPacket("b.example", sourcePort: 4)])
        await waitUntil { calls.packetCount >= 4 }
        core.stop()

        let groups = calls.calls.map { $0.packets.compactMap(replyPort) }
        #expect(groups.count == 3)
        #expect(groups.first == [1, 3])
        #expect(Set(groups.dropFirst()) == [[2], [4]])
    }

    @Test func emptyOrIgnoredBatchWritesNothing() throws {
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        try container.saveConfiguration(FilterConfiguration(revision: 1, upstreamDNS: ""))
        let calls = WriterCalls()
        let core = DNSTunnelCore(container: container, statusInterval: 60) { calls.append($0, $1) }
        core.start()
        core.handle(packets: [])
        core.handle(packets: [Data(ipPacket("a.com", destinationPort: 80))])
        _ = core.sync { $0 }
        core.stop()
        #expect(calls.calls.isEmpty)
    }
}

/// Small lock-protected box for values set from other queues.
private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.lock(); defer { lock.unlock() }; return stored }
    func update(_ body: (inout Value) -> Void) { lock.lock(); defer { lock.unlock() }; body(&stored) }
}

private extension Locked where Value == Bool {
    /// Returns the value and sets it to false.
    func take() -> Bool {
        var result = false
        update { result = $0; $0 = false }
        return result
    }
}
