import Foundation
import Testing
@testable import BlockerCore

@Suite struct DomainNameTests {
    @Test func normalizes() {
        #expect(DomainName.normalize("  Ads.Example.COM. ") == "ads.example.com")
        #expect(DomainName.normalize("xn--bcher-kva.example") == "xn--bcher-kva.example")
    }

    @Test func rejectsNonFilterableNames() {
        #expect(DomainName.normalize("localhost") == nil)
        #expect(DomainName.normalize("0.0.0.0") == nil)
        #expect(DomainName.normalize("a..b.com") == nil)
        #expect(DomainName.normalize("bad domain.com") == nil)
        #expect(DomainName.normalize("") == nil)
    }
}

@Suite struct BlocklistParserTests {
    @Test func parsesMixedFormats() {
        let text = """
        # commento
        ! commento adblock
        0.0.0.0 ads.example.com
        127.0.0.1 tracker.example.net  # inline
        0.0.0.0 0.0.0.0
        :: ipv6.example.org
        plain.example.io
        ||adblock.example.com^
        @@||good.example.com^
        ||withoptions.example.com^$third-party
        example.com##.banner
        localhost
        """
        let parsed = BlocklistParser.parse(text)
        #expect(parsed.blocked == ["ads.example.com", "tracker.example.net", "ipv6.example.org", "plain.example.io", "adblock.example.com"])
        #expect(parsed.allowed == ["good.example.com"])
        #expect(parsed.skippedLines == 3) // options, cosmetic rule, localhost
    }

    @Test func parsesAdGuardDNSSyntax() {
        let text = """
        ||doubleclick.net^
        ||important.example.com^$important
        ||thirdparty.example.com^$third-party
        ||bad.example.com^$badfilter
        |exact.example.com^|
        @@||analytics.bank.example^|
        @@|api.taboola.com^|
        @@||plain-exception.example^
        .leadingdot.example.com^
        ://scheme.example.com^
        ||no-caret.example.com
        ||wild*.example.com^
        ||partial-tld.
        /regex\\.example/
        """
        let parsed = BlocklistParser.parse(text)
        #expect(parsed.blocked == ["doubleclick.net", "important.example.com", "exact.example.com",
                                   "leadingdot.example.com", "scheme.example.com", "no-caret.example.com"])
        #expect(parsed.allowed == ["analytics.bank.example", "api.taboola.com", "plain-exception.example"])
        #expect(parsed.skippedLines == 5) // $third-party, $badfilter, wildcard, partial TLD, regex
    }

    /// Runs the parser and the filter against the real AdGuard list, when available, and
    /// prints counts and timings:
    /// `ADGUARD_FILE=/path/to/filter.txt swift test -c release --filter realAdGuardList`
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ADGUARD_FILE"] != nil))
    func realAdGuardList() throws {
        let url = URL(fileURLWithPath: ProcessInfo.processInfo.environment["ADGUARD_FILE"]!)
        let text = try String(contentsOf: url, encoding: .utf8)
        let start = Date()
        let parsed = BlocklistParser.parse(text)
        let set = CompactDomainSet(domains: parsed.blocked)
        let exceptions = CompactDomainSet(domains: parsed.allowed)
        let elapsed = Date().timeIntervalSince(start)
        print("AdGuard: \(parsed.blocked.count) regole → \(set.count) domini unici, \(exceptions.count) eccezioni, "
              + "\(parsed.skippedLines) righe scartate, \(set.serializedData.count / 1024) KB, \(Int(elapsed * 1000)) ms")
        #expect(set.count > 100_000)
        #expect(exceptions.count > 100)
        let filter = DomainFilter(allowed: .empty, customBlocked: .empty,
                                  sources: [FilterSource(id: "adguard", domains: set, exceptions: exceptions)])
        #expect(filter.decide("doubleclick.net") == .block(.list(id: "adguard")))
        #expect(filter.decide("pagead2.googlesyndication.com") == .block(.list(id: "adguard")))
        #expect(filter.decide("www.apple.com") == .allow)

        let lookupStart = Date()
        for i in 0..<100_000 { _ = filter.decide("host\(i).cdn.example.com") }
        print("100k decisioni: \(Int(Date().timeIntervalSince(lookupStart) * 1000)) ms")
    }

    @Test func handlesCRLF() {
        let parsed = BlocklistParser.parse("a.example.com\r\nb.example.com\r\n")
        #expect(parsed.blocked == ["a.example.com", "b.example.com"])
    }
}

@Suite struct CompactDomainSetTests {
    @Test func matchesDomainAndSubdomains() {
        let set = CompactDomainSet(domains: ["doubleclick.net", "Ads.Example.com", "ads.example.com"])
        #expect(set.count == 2)
        #expect(set.matchesDomainOrParent("doubleclick.net"))
        #expect(set.matchesDomainOrParent("stats.g.doubleclick.net"))
        #expect(set.matchesDomainOrParent("x.ads.example.com"))
        #expect(!set.matchesDomainOrParent("example.com"))
        #expect(!set.matchesDomainOrParent("notdoubleclick.net"))
        #expect(!set.matchesDomainOrParent("net"))
        #expect(set.containsExactly("ads.example.com"))
        #expect(!set.containsExactly("x.ads.example.com"))
    }

    @Test func emptySetMatchesNothing() {
        #expect(!CompactDomainSet.empty.matchesDomainOrParent("example.com"))
    }

    @Test func roundTripsThroughFile() throws {
        let set = CompactDomainSet(domains: (0..<5000).map { "host\($0).example\($0 % 7).com" })
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).dset")
        defer { try? FileManager.default.removeItem(at: url) }
        try set.write(to: url)
        let loaded = try CompactDomainSet(contentsOf: url)
        #expect(loaded.count == 5000)
        #expect(loaded.matchesDomainOrParent("a.host4999.example1.com"))
        #expect(!loaded.matchesDomainOrParent("host5000.example2.com"))
    }

    @Test func rejectsCorruptedData() {
        #expect(throws: CompactDomainSet.FormatError.badMagic) {
            try CompactDomainSet(data: Data(repeating: 0, count: 64))
        }
        var data = CompactDomainSet(domains: ["a.example.com"]).serializedData
        data.removeLast(3)
        #expect(throws: CompactDomainSet.FormatError.corrupted) { try CompactDomainSet(data: data) }
    }
}

@Suite struct ScheduleTests {
    var calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Rome")!
        return c
    }()

    func date(_ weekdayDay: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        // November 2026: the 23rd is a Monday (weekday 2).
        calendar.date(from: DateComponents(year: 2026, month: 11, day: weekdayDay, hour: hour, minute: minute))!
    }

    @Test func sameDayWindow() {
        let s = Schedule(startMinute: 9 * 60, endMinute: 17 * 60)
        #expect(s.isActive(at: date(23, 9), calendar: calendar))
        #expect(s.isActive(at: date(23, 16, 59), calendar: calendar))
        #expect(!s.isActive(at: date(23, 17), calendar: calendar))
        #expect(!s.isActive(at: date(23, 8, 59), calendar: calendar))
    }

    @Test func windowCrossingMidnight() {
        // Monday evening to Tuesday morning only.
        let s = Schedule(weekdays: [2], startMinute: 22 * 60, endMinute: 8 * 60)
        #expect(s.isActive(at: date(23, 23), calendar: calendar))      // Monday 23:00
        #expect(s.isActive(at: date(24, 7, 59), calendar: calendar))   // Tuesday 07:59
        #expect(!s.isActive(at: date(24, 8), calendar: calendar))      // Tuesday 08:00
        #expect(!s.isActive(at: date(24, 23), calendar: calendar))     // Tuesday evening
        #expect(!s.isActive(at: date(23, 7), calendar: calendar))      // Monday morning (would need a Sunday start)
    }

    @Test func sundayToMondayWrap() {
        let s = Schedule(weekdays: [1], startMinute: 22 * 60, endMinute: 8 * 60)
        #expect(s.isActive(at: date(23, 6), calendar: calendar))       // Monday 06:00, window started on Sunday
    }

    @Test func allDay() {
        let s = Schedule(weekdays: [7], startMinute: 0, endMinute: 0)
        #expect(s.isActive(at: date(28, 12), calendar: calendar))      // Saturday
        #expect(!s.isActive(at: date(27, 12), calendar: calendar))     // Friday
    }
}

@Suite struct DomainFilterTests {
    @Test func priorities() {
        let night = Schedule(startMinute: 22 * 60, endMinute: 8 * 60)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Rome")!
        let filter = DomainFilter(
            allowed: CompactDomainSet(domains: ["good.ads.com"]),
            customBlocked: CompactDomainSet(domains: ["mine.example"]),
            sources: [
                FilterSource(id: "ads", domains: CompactDomainSet(domains: ["ads.com"])),
                FilterSource(id: "social", domains: CompactDomainSet(domains: ["social.example"]), schedule: night),
            ],
            calendar: calendar
        )
        let noon = calendar.date(from: DateComponents(year: 2026, month: 11, day: 23, hour: 12))!
        let midnight = calendar.date(from: DateComponents(year: 2026, month: 11, day: 23, hour: 23, minute: 30))!

        #expect(filter.decide("x.ads.com", at: noon) == .block(.list(id: "ads")))
        #expect(filter.decide("good.ads.com", at: noon) == .allowlisted)
        #expect(filter.decide("MINE.example.", at: noon) == .block(.customRule))
        #expect(filter.decide("app.social.example", at: noon) == .allow)
        #expect(filter.decide("app.social.example", at: midnight) == .block(.list(id: "social")))
        #expect(filter.decide("localhost", at: noon) == .allow)
        #expect(filter.totalDomains == 3)
    }

    @Test func listExceptionsOnlyAffectTheirList() {
        let filter = DomainFilter(
            allowed: .empty,
            customBlocked: CompactDomainSet(domains: ["api.taboola.com"]),
            sources: [
                FilterSource(id: "adguard", domains: CompactDomainSet(domains: ["taboola.com"]),
                             exceptions: CompactDomainSet(domains: ["api.taboola.com"])),
                FilterSource(id: "other", domains: CompactDomainSet(domains: ["cdn.taboola.com"])),
            ]
        )
        #expect(filter.decide("x.taboola.com") == .block(.list(id: "adguard")))
        // A list exception does not override a custom rule...
        #expect(filter.decide("api.taboola.com") == .block(.customRule))
        // ...and does not cancel blocks from other lists.
        let onlyLists = DomainFilter(allowed: .empty, customBlocked: .empty, sources: [
            FilterSource(id: "adguard", domains: CompactDomainSet(domains: ["taboola.com"]),
                         exceptions: CompactDomainSet(domains: ["cdn.taboola.com"])),
            FilterSource(id: "other", domains: CompactDomainSet(domains: ["cdn.taboola.com"])),
        ])
        #expect(onlyLists.decide("cdn.taboola.com") == .block(.list(id: "other")))
        let single = DomainFilter(allowed: .empty, customBlocked: .empty, sources: [
            FilterSource(id: "adguard", domains: CompactDomainSet(domains: ["taboola.com"]),
                         exceptions: CompactDomainSet(domains: ["cdn.taboola.com"])),
        ])
        #expect(single.decide("cdn.taboola.com") == .allow)
    }
}
