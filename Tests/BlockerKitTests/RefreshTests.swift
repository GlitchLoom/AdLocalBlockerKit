import Foundation
import Testing
@testable import BlockerKit
import BlockerStorage

private func event(_ i: Int) -> QueryEvent {
    QueryEvent(date: Date(timeIntervalSince1970: Double(i)), domain: "d\(i).example.com", action: .blocked,
               reason: "ads", queryType: 1)
}

private func events(_ range: Range<Int>) -> [QueryEvent] { range.map(event) }
private func newestFirst(_ range: Range<Int>) -> [QueryEvent] { range.reversed().map(event) }
/// Blocks the current thread (never the main actor): for tests that hold a background read.
private func waitBlocking(_ semaphore: DispatchSemaphore) { semaphore.wait() }

private let someCursor = EventLogCursor(offset: 100, fileNumber: 7)

@Suite struct RecentEventsFeedTests {
    @Test func resetReplacesAndCaps() {
        var feed = RecentEventsFeed()
        var changed = false
        #expect(feed.cursor(forLimit: 5) == nil)
        changed = feed.apply(newestFirst(0..<8), cursor: someCursor, reset: true, limit: 5)
        #expect(changed)
        #expect(feed.events == newestFirst(3..<8))
        #expect(feed.cursor(forLimit: 5) == someCursor)
        // Same content again: nothing to publish.
        changed = feed.apply(newestFirst(3..<8), cursor: someCursor, reset: true, limit: 5)
        #expect(!changed)
        changed = feed.apply([], cursor: someCursor, reset: true, limit: 5)
        #expect(changed)
        #expect(feed.events.isEmpty)
    }

    @Test func newEventsArePrependedAndTheOldestDropped() {
        var feed = RecentEventsFeed()
        var changed = false
        feed.apply(newestFirst(0..<4), cursor: someCursor, reset: true, limit: 5)
        changed = feed.apply([], cursor: someCursor, reset: false, limit: 5)
        #expect(!changed)
        changed = feed.apply(newestFirst(4..<6), cursor: someCursor, reset: false, limit: 5)
        #expect(changed)
        #expect(feed.events == newestFirst(1..<6))
        changed = feed.apply(newestFirst(6..<20), cursor: someCursor, reset: false, limit: 5)
        #expect(changed)
        #expect(feed.events == newestFirst(15..<20))
    }

    @Test func aDifferentLimitNeedsAFullRead() {
        var feed = RecentEventsFeed()
        var changed = false
        feed.apply(newestFirst(0..<4), cursor: someCursor, reset: true, limit: 5)
        #expect(feed.cursor(forLimit: 10) == nil)
        // A smaller limit with nothing new still caps what is held.
        changed = feed.apply([], cursor: someCursor, reset: false, limit: 2)
        #expect(changed)
        #expect(feed.events == newestFirst(2..<4))
    }
}

@Suite @MainActor struct BlockerClientRefreshTests {
    private func makeClient() -> (BlockerClient, SharedContainer) {
        let container = SharedContainer(baseURL: FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString))
        let options = BlockerOptions(appGroupIdentifier: "group.test", tunnelBundleIdentifier: "x",
                                     vpnDisplayName: "Test", userAgent: "Test")
        return (BlockerClient(options: options, container: container), container)
    }

    @Test func refreshReadsIncrementallyAndPublishes() async {
        let (client, container) = makeClient()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        client.recentEventsLimit = 5
        await client.refreshNow()
        #expect(client.recentEvents.isEmpty && client.extensionStatus == nil)

        container.appendEvents(events(0..<8))
        var status = TunnelStatus(startedAt: Date(timeIntervalSince1970: 1))
        status.blocked = 8
        container.saveStatus(status)
        await client.refreshNow()
        #expect(client.recentEvents == newestFirst(3..<8))
        #expect(client.extensionStatus?.blocked == 8)

        container.appendEvents(events(8..<10))
        await client.refreshNow()
        #expect(client.recentEvents == newestFirst(5..<10))
    }

    @Test func clearEventsEmptiesAndResetsTheCursor() async {
        let (client, container) = makeClient()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        container.appendEvents(events(0..<3))
        await client.refreshNow()
        #expect(client.recentEvents.count == 3)

        client.clearEvents()
        #expect(client.recentEvents.isEmpty)
        await client.refreshNow()
        #expect(client.recentEvents.isEmpty)

        container.appendEvents(events(3..<5))
        await client.refreshNow()
        #expect(client.recentEvents == newestFirst(3..<5))
    }

    @Test func aReadInFlightDuringClearIsDiscarded() async {
        let (client, container) = makeClient()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        container.appendEvents(events(0..<5))
        await client.refreshNow()
        container.appendEvents(events(5..<10))

        // Hold the next refresh between its read and its publish.
        let readDone = DispatchSemaphore(value: 0), proceed = DispatchSemaphore(value: 0)
        client.afterRefreshRead = { readDone.signal(); proceed.wait() }
        client.refresh()
        await Task.detached { waitBlocking(readDone) }.value // the 5 new events have been read
        client.afterRefreshRead = nil
        client.clearEvents()
        proceed.signal()
        await client.refreshNow()
        #expect(client.recentEvents.isEmpty)

        container.appendEvents(events(10..<11))
        await client.refreshNow()
        #expect(client.recentEvents == [event(10)])
    }

    @Test func overlappingRefreshesAreCoalesced() async {
        let (client, container) = makeClient()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        container.appendEvents(events(0..<3))
        for _ in 0..<20 { client.refresh() }
        container.appendEvents(events(3..<4))
        client.refresh()
        await client.refreshNow()
        #expect(client.recentEvents == newestFirst(0..<4))
    }
}

@Suite @MainActor struct BlockerClientSettingsTests {
    @Test func setDeadlineResponsePersistsAndBumpsTheRevision() throws {
        let container = SharedContainer(baseURL: FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let options = BlockerOptions(appGroupIdentifier: "group.test", tunnelBundleIdentifier: "x",
                                     vpnDisplayName: "Test", userAgent: "Test")
        let client = BlockerClient(options: options, container: container)
        #expect(client.configuration.deadlineResponse == .silence)
        let revision = client.configuration.revision

        try client.setDeadlineResponse(.servfail)
        #expect(client.configuration.deadlineResponse == .servfail)
        #expect(client.configuration.revision == revision + 1)
        #expect(container.loadConfiguration().deadlineResponse == .servfail)
        #expect(container.loadConfiguration().revision == revision + 1)

        try client.setDeadlineResponse(.silence)
        #expect(container.loadConfiguration().deadlineResponse == .silence)
        #expect(container.loadConfiguration().revision == revision + 2)
    }

    @Test func setUpstreamsPersistsAndBumpsTheRevision() throws {
        let container = SharedContainer(baseURL: FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let options = BlockerOptions(appGroupIdentifier: "group.test", tunnelBundleIdentifier: "x",
                                     vpnDisplayName: "Test", userAgent: "Test")
        let client = BlockerClient(options: options, container: container)
        let revision = client.configuration.revision

        try client.setUpstreams(["9.9.9.9", " 149.112.112.112 ", "9.9.9.9"])
        #expect(client.configuration.upstreams == ["9.9.9.9", "149.112.112.112"])
        #expect(client.configuration.upstreamDNS == "9.9.9.9")
        #expect(client.configuration.revision == revision + 1)
        #expect(container.loadConfiguration().upstreams == ["9.9.9.9", "149.112.112.112"])
        #expect(container.loadConfiguration().revision == revision + 1)

        // A rejected edit changes nothing and saves nothing.
        #expect(throws: ConfigurationError.invalidUpstream("")) { try client.setUpstreams([]) }
        #expect(throws: ConfigurationError.invalidUpstream("bad host")) { try client.setUpstreams(["1.1.1.1", "bad host"]) }
        #expect(client.configuration.revision == revision + 1)
        #expect(container.loadConfiguration().upstreams == ["9.9.9.9", "149.112.112.112"])

        // The single-resolver setter replaces the list.
        try client.setUpstreamDNS("1.1.1.1")
        #expect(container.loadConfiguration().upstreams == ["1.1.1.1"])
        #expect(container.loadConfiguration().revision == revision + 2)
    }
}
