import Foundation
import Testing
import BlockerCore
import BlockerTestSupport
@testable import BlockerPlatform
import BlockerStorage

// The event log written by `DNSTunnelCore` from its I/O queue (fix 5). The log itself is tested
// in BlockerStorageTests (EventLogTests.swift).

private func makeContainer() -> SharedContainer {
    SharedContainer(baseURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
}

@Suite struct DNSTunnelCoreIOTests {
    private func makeCore(_ container: SharedContainer) throws -> DNSTunnelCore {
        try container.saveConfiguration(FilterConfiguration(revision: 1, customBlocked: ["ads.example.com"],
                                                            upstreamDNS: ""))
        return DNSTunnelCore(container: container, statusInterval: 60) { _, _ in }
    }

    @Test func ioQueueIsUtility() throws {
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        #expect(try makeCore(container).ioQueueQoS == .utility)
    }

    @Test func flushWritesOnTheIOQueueNotTheDNSQueue() throws {
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let core = try makeCore(container)
        let labels = Locked<[String]>([])
        core.willWriteToContainer = {
            labels.update { $0.append(String(cString: __dispatch_queue_get_label(nil))) }
        }
        core.start()
        core.handle(packets: [Data(ipPacket("ads.example.com"))])
        _ = core.sync { $0 }
        core.stop()
        // One write for the reload at start, one for the stop.
        #expect(labels.value == [DNSTunnelCore.ioQueueLabel, DNSTunnelCore.ioQueueLabel])
        #expect(container.recentEvents(limit: 10).map(\.domain) == ["ads.example.com"])
        #expect(container.loadStatus()?.blocked == 1)
    }

    @Test func slowDiskDoesNotDelayTheDNSQueue() throws {
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let core = try makeCore(container)
        core.willWriteToContainer = { usleep(400_000) }
        core.start()
        _ = core.sync { $0 } // reload done; its write is now sleeping on the I/O queue
        let started = Date()
        core.handle(packets: [Data(ipPacket("ads.example.com"))])
        #expect(core.sync { $0.blocked } == 1)
        #expect(Date().timeIntervalSince(started) < 0.3)
        core.stop()
    }

    @Test func stopReturnsAfterTheFinalStatusAndEventsAreOnDisk() throws {
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let core = try makeCore(container)
        core.willWriteToContainer = { usleep(200_000) } // a slow disk
        core.start()
        core.handle(packets: [Data(ipPacket("ads.example.com"))])
        core.stop()
        let status = try #require(container.loadStatus())
        #expect(status.stoppedAt != nil)
        #expect(status.blocked == 1)
        #expect(container.recentEvents(limit: 10).map(\.domain) == ["ads.example.com"])
    }

    @Test func writesStayInOrder() throws {
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        try container.saveConfiguration(FilterConfiguration(revision: 1, customBlocked: ["ads.example.com"],
                                                            upstreamDNS: ""))
        let core = DNSTunnelCore(container: container, statusInterval: 0.05) { _, _ in }
        core.start()
        for i in 0..<20 {
            core.handle(packets: [Data(ipPacket("ads.example.com", id: UInt16(i + 1)))])
            usleep(10_000)
        }
        core.stop()
        // Every event once, oldest first in the file; the last status is the final one.
        let events = container.recentEvents(limit: 100)
        #expect(events.count == 20)
        #expect(events == events.sorted { $0.date > $1.date })
        #expect(container.loadStatus()?.blocked == 20)
        #expect(container.loadStatus()?.stoppedAt != nil)
    }
}

/// A value shared between the test and the core's I/O queue.
private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.lock(); defer { lock.unlock() }; return stored }
    func update(_ body: (inout Value) -> Void) { lock.lock(); body(&stored); lock.unlock() }
}
