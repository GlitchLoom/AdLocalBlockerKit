import Foundation
import Testing
import BlockerCore
@testable import BlockerPlatform
import BlockerStorage

extension Benchmarks {
    /// An event with details as the tunnel writes it for a forwarded query behind a CNAME.
    private func detailedEvent(_ i: Int) -> QueryEvent {
        let name = "img\(i).static-cdn.news-example.com"
        return QueryEvent(date: Date(), domain: name, action: .allowed, queryType: DNSRecordType.a,
                          ipVersion: 4, querySize: 48, responseSize: 132, responseCode: 0,
                          answers: [DNSRecord(name: name, type: 5, ttl: 300, value: "news-example.edgekey.net"),
                                    DNSRecord(name: "news-example.edgekey.net", type: 1, ttl: 20, value: "23.\(i % 256).10.1"),
                                    DNSRecord(name: "news-example.edgekey.net", type: 1, ttl: 20, value: "23.\(i % 256).10.2")],
                          upstream: "1.1.1.1", latency: 0.031)
    }

    private func fileInfo(_ url: URL) -> (size: Int, inode: UInt64) {
        let attributes = (try? FileManager.default.attributesOfItem(atPath: url.path)) ?? [:]
        return ((attributes[.size] as? NSNumber)?.intValue ?? 0,
                (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0)
    }

    /// `appendEvents` below the limit, the append that crosses 1 MB and trims to ~512 KB, and the
    /// average over a long run (trims included).
    @Test func eventLogAppendCost() throws {
        let eventSize = try JSONEncoder().encode(detailedEvent(123_456)).count + 1
        let batch = 30 // one 3 s flush at 10 queries/s

        // Below the threshold: append only.
        let small = temporaryContainer()
        defer { try? FileManager.default.removeItem(at: small.baseURL) }
        small.appendEvents((0..<1000).map(detailedEvent))
        var appendOnly: [Double] = []
        for round in 0..<10 {
            let events = (0..<batch).map { detailedEvent(10_000 + round * batch + $0) }
            let start = now()
            small.appendEvents(events)
            appendOnly.append(elapsedMs(since: start))
        }

        // The append that crosses the threshold (one trim), 10 times.
        var trimming: [Double] = []
        var sizeAfterTrim = 0
        for round in 0..<10 {
            let container = temporaryContainer()
            defer { try? FileManager.default.removeItem(at: container.baseURL) }
            let url = container.eventsURL
            var next = 0
            while fileInfo(url).size + batch * eventSize <= SharedContainer.maxEventFileSize {
                container.appendEvents((next..<next + batch).map(detailedEvent))
                next += batch
            }
            let inode = fileInfo(url).inode
            let events = (0..<batch).map { detailedEvent(50_000 + round * batch + $0) }
            let start = now()
            container.appendEvents(events)
            trimming.append(elapsedMs(since: start))
            let after = fileInfo(url)
            #expect(after.inode != inode) // it did trim
            sizeAfterTrim = after.size
        }

        // Long run: 3000 flushes of 30 events (2.5 hours at one flush every 3 s).
        let long = temporaryContainer()
        defer { try? FileManager.default.removeItem(at: long.baseURL) }
        var costs: [Double] = []
        var trims = 0
        var inode = UInt64(0)
        for flush in 0..<3000 {
            let events = (0..<batch).map { detailedEvent(flush * batch + $0) }
            let start = now()
            long.appendEvents(events)
            costs.append(elapsedMs(since: start))
            let info = fileInfo(long.eventsURL)
            if inode != 0, info.inode != inode { trims += 1 }
            inode = info.inode
        }
        let mean = costs.reduce(0, +) / Double(costs.count)

        let a = Distribution(appendOnly), t = Distribution(trimming), l = Distribution(costs)
        report("events/append", [("eventSize", "\(eventSize)B"), ("batch", "\(batch)"),
                                 ("belowLimit.median", ms(a.median)), ("belowLimit.max", ms(a.max)),
                                 ("trimming.median", ms(t.median)), ("trimming.max", ms(t.max)),
                                 ("fileAfterTrim", "\(sizeAfterTrim / 1024)KB")])
        report("events/append long-run flushes=3000", [("batch", "\(batch)"), ("mean", String(format: "%.2fms", mean)),
                                                       ("median", ms(l.median)), ("p90", ms(l.p90)), ("max", ms(l.max)),
                                                       ("trims", "\(trims)"),
                                                       ("finalFile", "\(fileInfo(long.eventsURL).size / 1024)KB")])
        #expect(sizeAfterTrim <= SharedContainer.eventFileSizeAfterTrim)
        // ~42 MB written, one trim per ~512 KB.
        #expect(trims > 0 && trims < 3000 * batch * eventSize / (400 * 1024))
    }

    /// The app's reads on a log near the limit: full `recentEvents(limit: 1000)`, a first read
    /// with a nil cursor, and the incremental read of one flush (30 new events).
    @Test func eventLogReadCost() throws {
        let batch = 30
        let container = temporaryContainer()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let url = container.eventsURL
        var next = 0
        // Near the limit, leaving room for the 10 rounds below so none of them trims.
        while fileInfo(url).size + 11 * batch * 600 <= SharedContainer.maxEventFileSize {
            container.appendEvents((next..<next + batch).map(detailedEvent))
            next += batch
        }
        let fileSize = fileInfo(url).size

        var full: [Double] = [], first: [Double] = [], incremental: [Double] = []
        var decoded = 0, firstDecoded = 0, newDecoded = 0
        for _ in 0..<10 {
            var start = now()
            decoded = container.recentEvents(limit: 1000).count
            full.append(elapsedMs(since: start))

            start = now()
            let read = container.readEvents(after: nil, limit: 1000)
            first.append(elapsedMs(since: start))
            firstDecoded = read.events.count

            container.appendEvents((next..<next + batch).map(detailedEvent))
            next += batch
            start = now()
            let delta = container.readEvents(after: read.cursor, limit: 1000)
            incremental.append(elapsedMs(since: start))
            newDecoded = delta.events.count
            #expect(!delta.reset)
        }

        let f = Distribution(full), n = Distribution(first), i = Distribution(incremental)
        report("events/recentEvents limit=1000", [("median", ms(f.median)), ("max", ms(f.max)),
                                                  ("decoded", "\(decoded)"), ("file", "\(fileSize / 1024)KB")])
        report("events/readEvents nil-cursor limit=1000", [("median", ms(n.median)), ("max", ms(n.max)),
                                                           ("decoded", "\(firstDecoded)")])
        report("events/readEvents incremental new=\(batch)", [("median", ms(i.median)), ("max", ms(i.max)),
                                                              ("decoded", "\(newDecoded)")])
        #expect(decoded == 1000 && firstDecoded == 1000 && newDecoded == batch)
    }
}
