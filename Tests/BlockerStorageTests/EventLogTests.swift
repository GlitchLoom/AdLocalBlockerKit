import Foundation
import Testing
import BlockerCore
@testable import BlockerStorage

// Event log by size and incremental reads (docs/tunnel-performance.md, fix 5). The tunnel's I/O
// queue writing it is tested in BlockerPlatformTests (EventLogTests.swift).

private func makeContainer() -> SharedContainer {
    SharedContainer(baseURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
}

/// An event with details, ~475 bytes once encoded, like the tunnel writes for a forwarded query.
private func event(_ i: Int) -> QueryEvent {
    let name = "img\(i).static-cdn.news-example.com"
    return QueryEvent(date: Date(timeIntervalSince1970: 1_700_000_000 + Double(i)), domain: name, action: .allowed,
                      queryType: DNSRecordType.a, ipVersion: 4, querySize: 48, responseSize: 132, responseCode: 0,
                      answers: [DNSRecord(name: name, type: 5, ttl: 300, value: "news-example.edgekey.net"),
                                DNSRecord(name: "news-example.edgekey.net", type: 1, ttl: 20, value: "23.\(i % 256).10.1"),
                                DNSRecord(name: "news-example.edgekey.net", type: 1, ttl: 20, value: "23.\(i % 256).10.2")],
                      upstream: "1.1.1.1", latency: 0.031)
}

private func events(_ range: Range<Int>) -> [QueryEvent] { range.map(event) }

private func fileInfo(_ url: URL) -> (size: Int, inode: UInt64) {
    let attributes = (try? FileManager.default.attributesOfItem(atPath: url.path)) ?? [:]
    return ((attributes[.size] as? NSNumber)?.intValue ?? 0,
            (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0)
}

private func appendRaw(_ text: String, to url: URL) throws {
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(text.utf8))
}

/// The previous implementation of `recentEvents(limit:)`: the whole file, split and decoded.
private func referenceRecent(_ url: URL, limit: Int) -> [QueryEvent] {
    guard let data = try? Data(contentsOf: url) else { return [] }
    return data.split(separator: 0x0A).suffix(limit).reversed()
        .compactMap { try? JSONDecoder().decode(QueryEvent.self, from: Data($0)) }
}

@Suite struct EventLogTrimTests {
    @Test func trimsOnceBySizeThenAppendsWithoutTrimming() throws {
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let url = container.eventsURL
        let maxSize = SharedContainer.maxEventFileSize, keepSize = SharedContainer.eventFileSizeAfterTrim

        // Batches of 30 (one flush) until the first trim, recognized by a new inode.
        var next = 0
        var trims = 0
        var previous = (size: 0, inode: UInt64(0))
        while trims == 0, next < 10_000 {
            container.appendEvents(events(next..<next + 30))
            next += 30
            let info = fileInfo(url)
            if previous.inode != 0, info.inode != previous.inode { trims += 1 }
            #expect(info.size <= maxSize + 30 * 600)
            previous = info
        }
        #expect(trims == 1)
        #expect(previous.size <= keepSize)
        #expect(previous.size > keepSize - 2_000) // only the cut line is lost

        // Every line whole and decodable, the newest event last.
        let data = try Data(contentsOf: url)
        #expect(data.last == 0x0A)
        let lines = data.split(separator: 0x0A)
        let decoded = lines.compactMap { try? JSONDecoder().decode(QueryEvent.self, from: Data($0)) }
        #expect(decoded.count == lines.count)
        #expect(decoded.last == event(next - 1))
        #expect(decoded.first.map { $0.domain.hasPrefix("img") } == true)

        // ~400 KB more: appended in place, no further trim.
        let trimmedInode = previous.inode
        let target = previous.size + 400 * 1024
        while fileInfo(url).size < target {
            container.appendEvents(events(next..<next + 30))
            next += 30
            #expect(fileInfo(url).inode == trimmedInode)
        }
        #expect(fileInfo(url).size < maxSize)
        #expect(container.recentEvents(limit: 1).first == event(next - 1))
    }

    @Test func eventLogConstantsAreSizesNotLineCounts() {
        #expect(SharedContainer.maxEventFileSize == 1024 * 1024)
        #expect(SharedContainer.eventFileSizeAfterTrim == 512 * 1024)
        let log = EventLog(url: URL(fileURLWithPath: "/dev/null"), maxSize: 100, keepSize: 500)
        #expect(log.keepSize == 100) // never more than the maximum
    }

    @Test func trimDropsALineLongerThanKeepSize() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = EventLog(url: directory.appendingPathComponent("events.jsonl"), maxSize: 2_000, keepSize: 200)
        log.append(events(0..<5)) // > 2000 bytes, every line ~475 > keepSize
        #expect(log.recent(limit: 10).isEmpty)
        log.append(events(5..<6))
        #expect(log.recent(limit: 10) == [event(5)])
    }
}

@Suite struct EventLogReadTests {
    @Test func recentEventsReadsTheTailLikeTheFullRead() throws {
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        #expect(container.recentEvents(limit: 10).isEmpty) // no file
        container.appendEvents(events(0..<900)) // ~420 KB: several 64 KB chunks
        for limit in [0, 1, 7, 135, 136, 137, 500, 899, 900, 901, 5_000] {
            #expect(container.recentEvents(limit: limit) == referenceRecent(container.eventsURL, limit: limit))
        }
        #expect(container.recentEvents(limit: 3) == [event(899), event(898), event(897)])
    }

    @Test func nilCursorReturnsTheTailWithLimit() throws {
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        container.appendEvents(events(0..<50))
        let read = container.readEvents(after: nil, limit: 10)
        #expect(read.reset)
        #expect(read.events == events(40..<50).reversed())
        #expect(read.cursor.offset == UInt64(fileInfo(container.eventsURL).size))
        #expect(read.cursor.fileNumber == fileInfo(container.eventsURL).inode)

        let missing = makeContainer()
        defer { try? FileManager.default.removeItem(at: missing.baseURL) }
        let none = missing.readEvents(after: nil, limit: 10)
        #expect(none.events.isEmpty && none.reset)
        // Still no file: nothing changed since.
        let again = missing.readEvents(after: none.cursor, limit: 10)
        #expect(again.events.isEmpty && !again.reset)
    }

    @Test func incrementalReadReturnsOnlyNewEventsNewestFirst() throws {
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        container.appendEvents(events(0..<20))
        var read = container.readEvents(after: nil, limit: 100)
        #expect(read.events.count == 20)

        read = container.readEvents(after: read.cursor, limit: 100)
        #expect(read.events.isEmpty && !read.reset)

        container.appendEvents(events(20..<23))
        let cursorBefore = read.cursor
        read = container.readEvents(after: read.cursor, limit: 100)
        #expect(!read.reset)
        #expect(read.events == [event(22), event(21), event(20)])
        #expect(read.cursor.fileNumber == cursorBefore.fileNumber)
        #expect(read.cursor.offset > cursorBefore.offset)

        // More new lines than the limit: only the newest.
        container.appendEvents(events(23..<40))
        read = container.readEvents(after: read.cursor, limit: 5)
        #expect(!read.reset)
        #expect(read.events == events(35..<40).reversed())
        read = container.readEvents(after: read.cursor, limit: 5)
        #expect(read.events.isEmpty) // the skipped ones are not returned later
    }

    @Test func partialLastLineWaitsUntilComplete() throws {
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        container.appendEvents(events(0..<3))
        var read = container.readEvents(after: nil, limit: 100)
        #expect(read.events.count == 3)

        let line = String(decoding: try JSONEncoder().encode(event(3)), as: UTF8.self)
        let cut = line.index(line.startIndex, offsetBy: line.count / 2)
        try appendRaw(String(line[..<cut]), to: container.eventsURL)
        read = container.readEvents(after: read.cursor, limit: 100)
        #expect(read.events.isEmpty && !read.reset)

        // A fresh tail read also stops before the partial line.
        let fresh = container.readEvents(after: nil, limit: 100)
        #expect(fresh.events == events(0..<3).reversed())
        #expect(fresh.cursor == read.cursor)

        try appendRaw(String(line[cut...]) + "\n", to: container.eventsURL)
        read = container.readEvents(after: read.cursor, limit: 100)
        #expect(read.events == [event(3)] && !read.reset)
    }

    @Test func trimResetsTheCursor() throws {
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        container.appendEvents(events(0..<1_000)) // < 1 MB
        let before = container.readEvents(after: nil, limit: 100)
        let inode = fileInfo(container.eventsURL).inode
        var next = 1_000
        while fileInfo(container.eventsURL).inode == inode {
            container.appendEvents(events(next..<next + 30))
            next += 30
        }
        let read = container.readEvents(after: before.cursor, limit: 100)
        #expect(read.reset)
        #expect(read.events == events(next - 100..<next).reversed())
        #expect(container.readEvents(after: read.cursor, limit: 100).events.isEmpty)
    }

    @Test func clearResetsTheCursor() throws {
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        container.appendEvents(events(0..<10))
        var read = container.readEvents(after: nil, limit: 100)
        container.clearEvents()
        read = container.readEvents(after: read.cursor, limit: 100)
        #expect(read.reset && read.events.isEmpty)

        // The extension recreates the file with its next batch: a new file, read from scratch.
        container.appendEvents(events(10..<12))
        read = container.readEvents(after: read.cursor, limit: 100)
        #expect(read.reset)
        #expect(read.events == [event(11), event(10)])
    }

    @Test func shorterFileThanTheCursorIsReadFromScratch() throws {
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        container.appendEvents(events(0..<10))
        let read = container.readEvents(after: nil, limit: 100)
        // Same inode, fewer bytes (truncated in place by some other writer).
        let handle = try FileHandle(forWritingTo: container.eventsURL)
        try handle.truncate(atOffset: 0)
        try handle.close()
        container.appendEvents(events(10..<11))
        let after = container.readEvents(after: read.cursor, limit: 100)
        #expect(after.reset)
        #expect(after.events == [event(10)])
    }

    @Test func readsALogWrittenByThePreviousVersion() throws {
        let container = makeContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        // The old writer: whole lines from `JSONEncoder`, an event from the first version (no
        // action, no details), a line cut by a crash, then more lines appended after restart.
        let encoder = JSONEncoder()
        var text = #"{"date":0,"domain":"old.example.com","reason":"sample","queryType":1}"# + "\n"
        text += String(decoding: try encoder.encode(event(1)), as: UTF8.self) + "\n"
        text += #"{"date":5,"domain":"cut.exa"# + "\n"
        text += String(decoding: try encoder.encode(event(2)), as: UTF8.self) + "\n"
        try Data(text.utf8).write(to: container.eventsURL)

        let recent = container.recentEvents(limit: 10)
        #expect(recent.map(\.domain) == [event(2).domain, event(1).domain, "old.example.com"])
        #expect(recent.last?.action == .blocked)
        #expect(recent.last?.hasDetails == false)

        var read = container.readEvents(after: nil, limit: 10)
        #expect(read.events == recent && read.reset)
        // The new writer appends to the old file in place.
        container.appendEvents([event(3)])
        read = container.readEvents(after: read.cursor, limit: 10)
        #expect(read.events == [event(3)] && !read.reset)
    }
}
