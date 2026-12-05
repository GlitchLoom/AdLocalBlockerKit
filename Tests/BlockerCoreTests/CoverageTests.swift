import Foundation
import Testing
@testable import BlockerCore

// MARK: - Packet builders

private func be16(_ value: Int) -> [UInt8] { [UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)] }

private func wire(_ name: String) -> [UInt8] {
    var out: [UInt8] = []
    for label in name.split(separator: ".") { out.append(UInt8(label.utf8.count)); out += label.utf8 }
    return out + [0]
}

/// Header + one question for `qname`; the question name starts at offset 12.
private func header(answers: Int, qname: String = "www.site.example", flags: Int = 0x8180) -> [UInt8] {
    be16(0x1234) + be16(flags) + be16(1) + be16(answers) + be16(0) + be16(0) + wire(qname) + be16(1) + be16(1)
}

/// One resource record whose owner is a pointer to `ownerOffset` (12 = question name).
private func record(type: Int, rdata: [UInt8], ownerOffset: Int = 12) -> [UInt8] {
    [UInt8(0xC0 | (ownerOffset >> 8)), UInt8(ownerOffset & 0xFF)] + be16(type) + be16(1) + [0, 0, 0, 60]
        + be16(rdata.count) + rdata
}

private func cname(_ target: String) -> [UInt8] { record(type: 5, rdata: wire(target)) }
private func a(_ last: UInt8 = 1) -> [UInt8] { record(type: 1, rdata: [10, 0, 0, last]) }

@Suite struct CNAMETargetsTests {
    @Test func singleCNAME() {
        let p = header(answers: 2) + cname("site.eulerian.net") + a()
        #expect(DNSMessage.cnameTargets(p) == ["site.eulerian.net"])
    }

    @Test func chainOfThree() {
        let p = header(answers: 4) + cname("a.cdn.example") + cname("b.tracker.example") + cname("c.edge.example") + a()
        #expect(DNSMessage.cnameTargets(p) == ["a.cdn.example", "b.tracker.example", "c.edge.example"])
        #expect(DNSMessage.cnameTargets(p, limit: 2) == ["a.cdn.example", "b.tracker.example"])
        #expect(DNSMessage.cnameTargets(p, limit: 0) == [])
    }

    @Test func compressedTargets() {
        // Question "www.site.example" at 12; "site.example" starts at 16, "example" at 21.
        var p = header(answers: 2)
        // Target "metrics" + pointer to "site.example".
        p += record(type: 5, rdata: Array(wire("metrics").dropLast()) + [0xC0, 16])
        // Target "eulerian" + pointer to "example".
        p += record(type: 5, rdata: Array(wire("eulerian").dropLast()) + [0xC0, 21])
        #expect(DNSMessage.cnameTargets(p) == ["metrics.site.example", "eulerian.example"])
    }

    @Test func mixedCaseIsLowercased() {
        let p = header(answers: 1, qname: "WWW.Site.Example") + cname("Site.EULERIAN.net")
        #expect(DNSMessage.cnameTargets(p) == ["site.eulerian.net"])
    }

    @Test func cnameAfterOtherRecords() {
        let p = header(answers: 3) + a(1) + a(2) + cname("late.tracker.example")
        #expect(DNSMessage.cnameTargets(p) == ["late.tracker.example"])
    }

    @Test func walksBeyondDiagnosticCap() {
        var p = header(answers: 41)
        for i in 0..<40 { p += a(UInt8(i)) }
        p += cname("hidden.tracker.example")
        #expect(DNSResponse(payload: p)?.answers.count == 16)
        #expect(DNSMessage.cnameTargets(p) == ["hidden.tracker.example"])
    }

    @Test func ignoresOtherNameRecords() {
        // NS, PTR, DNAME (39) and HTTPS records carry names but are not CNAMEs.
        let p = header(answers: 4)
            + record(type: 2, rdata: wire("ns.example"))
            + record(type: 12, rdata: wire("ptr.example"))
            + record(type: 39, rdata: wire("dname.example"))
            + record(type: 65, rdata: be16(1) + wire("svc.example"))
        #expect(DNSMessage.cnameTargets(p) == [])
    }

    @Test func truncatedReturnsPrefix() {
        let full = header(answers: 3) + cname("one.example") + cname("two.example") + cname("three.example")
        // Cutting at every length never traps and always yields a prefix of the full result.
        let expected = ["one.example", "two.example", "three.example"]
        for cut in 0...full.count {
            let result = DNSMessage.cnameTargets(Array(full[0..<cut]))
            #expect(Array(expected.prefix(result.count)) == result)
        }
        // Inflated ANCOUNT: stops at the end of the data.
        var inflated = full
        inflated[6] = 0xFF
        #expect(DNSMessage.cnameTargets(inflated) == expected)
    }

    @Test func malformedRecordsStopTheWalk() {
        // RDLENGTH past the end.
        var p = header(answers: 2) + cname("ok.example")
        p += [0xC0, 12] + be16(5) + be16(1) + [0, 0, 0, 60] + be16(200) + wire("bad.example")
        #expect(DNSMessage.cnameTargets(p) == ["ok.example"])

        // CNAME target running past its RDLENGTH.
        let target = wire("long.example")
        let q = header(answers: 2) + cname("first.example") + record(type: 5, rdata: Array(target.prefix(3)))
            + Array(target.dropFirst(3))
        #expect(DNSMessage.cnameTargets(q) == ["first.example"])

        // Reserved label type in the target.
        let r = header(answers: 1) + record(type: 5, rdata: [0x40, 1, 0x61, 0])
        #expect(DNSMessage.cnameTargets(r) == [])

        // Garbage of every length never traps.
        var seed: UInt64 = 42
        for length in 0..<200 {
            var bytes = [UInt8](repeating: 0, count: length)
            for i in bytes.indices {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                bytes[i] = UInt8(truncatingIfNeeded: seed >> 33)
            }
            if length > 2 { bytes[2] |= 0x80 }
            _ = DNSMessage.cnameTargets(bytes)
        }
    }

    @Test func pointerLoop() {
        // CNAME target is a pointer to itself.
        var p = header(answers: 2) + cname("before.example")
        let rdataOffset = p.count + 12
        p += record(type: 5, rdata: [0xC0 | UInt8(rdataOffset >> 8), UInt8(rdataOffset & 0xFF)])
        p += cname("after.example")
        #expect(DNSMessage.cnameTargets(p) == ["before.example"])

        // Pointer out of range.
        let q = header(answers: 1) + record(type: 5, rdata: [0xFF, 0xFF])
        #expect(DNSMessage.cnameTargets(q) == [])
    }

    @Test func nonResponsesAndEmpty() {
        let query = header(answers: 1, flags: 0x0100) + cname("x.example")
        #expect(DNSMessage.cnameTargets(query) == [])
        #expect(DNSMessage.cnameTargets([]) == [])
        #expect(DNSMessage.cnameTargets(header(answers: 0)) == [])
        // Root target is skipped.
        #expect(DNSMessage.cnameTargets(header(answers: 1) + record(type: 5, rdata: [0])) == [])
        // Blocked responses built by the SDK have no CNAMEs.
        if let q = DNSQuery(payload: makeQuery(name: "ads.example", type: 1)) {
            #expect(DNSMessage.cnameTargets(q.blockedResponse(mode: .nullIP)) == [])
        }
    }

    @Test func multipleQuestionsAreSkipped() {
        var p = be16(1) + be16(0x8180) + be16(2) + be16(1) + be16(0) + be16(0)
        p += wire("a.example") + be16(1) + be16(1)
        p += [0xC0, 12] + be16(28) + be16(1)
        p += cname("t.example")
        #expect(DNSMessage.cnameTargets(p) == ["t.example"])
    }

    @Test func firstQuestionStillMatchesQuery() {
        // Regression for the shared name reader.
        let payload = makeQuery(name: "Ads.Example.COM", type: 28)
        #expect(DNSMessage.firstQuestion(payload) == DNSQuery(payload: payload)?.question)
    }
}

@Suite struct BuiltInDomainSetTests {
    @Test func idsAreStableAndPrefixed() {
        #expect(BuiltInDomainSet.idPrefix == "builtin.")
        #expect(BuiltInDomainSet.firefoxCanary.rawValue == "builtin.firefox-canary")
        #expect(BuiltInDomainSet.dohResolvers.rawValue == "builtin.doh-resolvers")
        #expect(BuiltInDomainSet.privateRelay.rawValue == "builtin.private-relay")
        #expect(BuiltInDomainSet.allCases.count == 3)
        for set in BuiltInDomainSet.allCases {
            #expect(set.id.hasPrefix(BuiltInDomainSet.idPrefix))
            #expect(BuiltInDomainSet.isBuiltIn(id: set.id))
            #expect(BuiltInDomainSet(listID: set.id) == set)
            #expect(!set.summary.isEmpty)
            #expect(set.domains.count == set.domainNames.count) // all names normalize, no duplicates
            #expect(set.filterSource.id == set.id)
        }
        #expect(BuiltInDomainSet(listID: "adguard") == nil)
        #expect(BuiltInDomainSet(listID: "builtin.unknown") == nil)
        #expect(BuiltInDomainSet.isBuiltIn(id: "builtin.unknown"))
        #expect(!BuiltInDomainSet.isBuiltIn(id: "custom"))
        #expect(!BuiltInDomainSet.isBuiltIn(id: "adguard"))
    }

    @Test func firefoxCanary() {
        let set = BuiltInDomainSet.firefoxCanary.domains
        #expect(set.matchesDomainOrParent("use-application-dns.net"))
        #expect(set.matchesDomainOrParent("x.use-application-dns.net"))
        #expect(!set.matchesDomainOrParent("application-dns.net"))
        #expect(!set.matchesDomainOrParent("mozilla.org"))
    }

    @Test func dohResolvers() {
        let set = BuiltInDomainSet.dohResolvers.domains
        for name in ["dns.google", "dns.google.com", "cloudflare-dns.com", "x.cloudflare-dns.com",
                     "mozilla.cloudflare-dns.com", "one.one.one.one", "dns.quad9.net", "dns11.quad9.net",
                     "doh.opendns.com", "dns.adguard-dns.com", "dns.adguard.com", "abc123.dns.nextdns.io",
                     "doh.cleanbrowsing.org", "dns.mullvad.net", "doh.mullvad.net"] {
            #expect(set.matchesDomainOrParent(name), "\(name)")
        }
        for name in ["google.com", "www.google.com", "quad9.net", "opendns.com", "nextdns.io",
                     "adguard.com", "mullvad.net", "cloudflare.com", "example.com"] {
            #expect(!set.matchesDomainOrParent(name), "\(name)")
        }
        // No IP literals.
        #expect(BuiltInDomainSet.dohResolvers.domainNames.allSatisfy { DomainName.normalize($0) == $0 })
    }

    @Test func privateRelay() {
        let set = BuiltInDomainSet.privateRelay.domains
        #expect(set.matchesDomainOrParent("mask.icloud.com"))
        #expect(set.matchesDomainOrParent("mask-h2.icloud.com"))
        #expect(set.matchesDomainOrParent("x.mask.icloud.com"))
        #expect(!set.matchesDomainOrParent("icloud.com"))
        #expect(!set.matchesDomainOrParent("mask-api.icloud.com"))
    }

    @Test func worksAsFilterSource() {
        let filter = DomainFilter(allowed: CompactDomainSet(domains: ["dns.google"]), customBlocked: .empty,
                                  sources: BuiltInDomainSet.allCases.map(\.filterSource))
        #expect(filter.decide("Use-Application-DNS.net.") == .block(.list(id: "builtin.firefox-canary")))
        #expect(filter.decide("mask.icloud.com") == .block(.list(id: "builtin.private-relay")))
        #expect(filter.decide("cloudflare-dns.com") == .block(.list(id: "builtin.doh-resolvers")))
        #expect(filter.decide("dns.google") == .allowlisted)
        #expect(filter.decide("example.com") == .allow)
    }
}
