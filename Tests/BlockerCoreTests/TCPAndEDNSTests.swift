import Foundation
import Testing
@testable import BlockerCore

// MARK: - Helpers

/// A query without OPT record: `makeQuery` minus its trailing 11-byte OPT, ARCOUNT 0.
private func queryWithoutOPT(name: String, type: UInt16) -> [UInt8] {
    var p = makeQuery(name: name, type: type)
    p.removeLast(11)
    p[10] = 0; p[11] = 0
    return p
}

/// A query whose OPT record advertises `size`.
private func queryWithEDNS(size: UInt16, name: String = "example.com") -> [UInt8] {
    var p = makeQuery(name: name, type: 1)
    let classOffset = p.count - 11 + 3     // root name (1) + type (2)
    p[classOffset] = UInt8(size >> 8)
    p[classOffset + 1] = UInt8(size & 0xFF)
    return p
}

// MARK: - EDNS

@Suite struct EDNSTests {
    @Test func payloadSizeFromOPT() throws {
        let q = try #require(DNSQuery(payload: makeQuery(name: "a.example.com", type: 1)))
        #expect(q.ednsUDPPayloadSize == 4096)
        #expect(q.maxUDPResponseSize == 4096)

        let q1232 = try #require(DNSQuery(payload: queryWithEDNS(size: 1232)))
        #expect(q1232.ednsUDPPayloadSize == 1232)
        #expect(q1232.maxUDPResponseSize == 1232)
    }

    @Test func absentOPT() throws {
        let q = try #require(DNSQuery(payload: queryWithoutOPT(name: "a.example.com", type: 1)))
        #expect(q.ednsUDPPayloadSize == nil)
        #expect(q.maxUDPResponseSize == 512)
    }

    @Test func sizeBelow512CountsAs512() throws {
        let q = try #require(DNSQuery(payload: queryWithEDNS(size: 100)))
        #expect(q.ednsUDPPayloadSize == 100)
        #expect(q.maxUDPResponseSize == 512)
    }

    @Test func malformedTailStillParsesQuestion() throws {
        // ARCOUNT says 1 but the OPT record is cut short.
        var cut = makeQuery(name: "a.example.com", type: 28)
        cut.removeLast(5)
        let q1 = try #require(DNSQuery(payload: cut))
        #expect(q1.name == "a.example.com" && q1.type == 28)
        #expect(q1.ednsUDPPayloadSize == nil)

        // ARCOUNT claims records that are not there at all.
        var missing = queryWithoutOPT(name: "a.example.com", type: 1)
        missing[10] = 0xFF; missing[11] = 0xFF
        #expect(try #require(DNSQuery(payload: missing)).ednsUDPPayloadSize == nil)

        // RDLENGTH points beyond the end of the message.
        var longRData = queryWithoutOPT(name: "a.example.com", type: 1)
        longRData[11] = 2
        longRData += [0, 0, 10, 0, 1, 0, 0, 0, 0, 0xFF, 0xFF]   // root, type 10, huge RDLENGTH
        longRData += [0, 0, 41, 0x10, 0, 0, 0, 0, 0, 0, 0]
        #expect(try #require(DNSQuery(payload: longRData)).ednsUDPPayloadSize == nil)

        // Reserved label type in an owner name.
        var reserved = queryWithoutOPT(name: "a.example.com", type: 1)
        reserved[11] = 1
        reserved += [0x40, 0, 41, 0x10, 0, 0, 0, 0, 0, 0, 0]
        #expect(try #require(DNSQuery(payload: reserved)).ednsUDPPayloadSize == nil)
    }

    @Test func walksRecordsWithCompressedNames() throws {
        // An answer (pointer owner name) and a non-OPT additional record precede the OPT.
        var p = queryWithoutOPT(name: "a.example.com", type: 1)
        p[7] = 1     // ANCOUNT
        p[11] = 2    // ARCOUNT
        p += [0xC0, 0x0C, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 1, 2, 3, 4]     // A record, compressed
        p += [3] + Array("foo".utf8) + [0xC0, 0x0C, 0, 16, 0, 1, 0, 0, 0, 0, 0, 2, 1, 0x41] // TXT
        p += [0, 0, 41, 0x04, 0xD0, 0, 0, 0, 0, 0, 0]                     // OPT 1232
        #expect(try #require(DNSQuery(payload: p)).ednsUDPPayloadSize == 1232)
    }

    @Test func optOutsideAdditionalSectionOrNonRootIsIgnored() throws {
        // OPT-typed record in the answer section.
        var p = queryWithoutOPT(name: "a.example.com", type: 1)
        p[7] = 1
        p += [0, 0, 41, 0x10, 0, 0, 0, 0, 0, 0, 0]
        #expect(try #require(DNSQuery(payload: p)).ednsUDPPayloadSize == nil)

        // OPT type with a non-root owner name in the additional section.
        var q = queryWithoutOPT(name: "a.example.com", type: 1)
        q[11] = 1
        q += [0xC0, 0x0C, 0, 41, 0x10, 0, 0, 0, 0, 0, 0, 0]
        #expect(try #require(DNSQuery(payload: q)).ednsUDPPayloadSize == nil)
    }

    @Test func skipsExtraQuestions() throws {
        var p = queryWithoutOPT(name: "a.com", type: 1)
        p[5] = 2      // QDCOUNT
        p[11] = 1     // ARCOUNT
        p += [1, 0x62, 3] + Array("com".utf8) + [0, 0, 1, 0, 1]   // b.com A IN
        p += [0, 0, 41, 0x02, 0x00, 0, 0, 0, 0, 0, 0]               // OPT 512
        let q = try #require(DNSQuery(payload: p))
        #expect(q.name == "a.com")
        #expect(q.ednsUDPPayloadSize == 512)
    }
}

// MARK: - Synthetic error / truncated responses

@Suite struct SyntheticResponseTests {
    @Test func servfail() throws {
        let query = makeQuery(name: "Ads.Example.com", type: 28)
        let q = try #require(DNSQuery(payload: query))
        let r = q.errorResponse(rcode: 2)
        #expect(readBE16(r, 0) == 0xBEEF)
        #expect(readBE16(r, 2) == 0x8182)               // QR, RD, RA, SERVFAIL
        #expect(readBE16(r, 4) == 1)
        #expect(readBE16(r, 6) == 0 && readBE16(r, 8) == 0 && readBE16(r, 10) == 0)
        #expect(Array(r[12...]) == Array(query[12..<(query.count - 11)]))  // echoed question, no OPT

        let parsed = try #require(DNSResponse(payload: r))
        #expect(parsed.id == 0xBEEF)
        #expect(parsed.responseCode == 2)
        #expect(!parsed.isTruncated)
        #expect(parsed.answers.isEmpty)
    }

    @Test func errorResponseCopiesOpcodeAndRD() throws {
        var query = makeQuery(name: "a.com", type: 1)
        query[2] = 0x10       // opcode 2 (STATUS), RD = 0
        query[3] = 0x00
        let r = try #require(DNSQuery(payload: query)).errorResponse(rcode: 5)
        #expect(readBE16(r, 2) == 0x9085)               // QR, opcode 2, RA, REFUSED
    }

    @Test func truncated() throws {
        let query = makeQuery(name: "big.example.com", type: 16)
        let q = try #require(DNSQuery(payload: query))
        let r = q.truncatedResponse()
        #expect(readBE16(r, 2) == 0x8380)               // QR, TC, RD, RA, NOERROR
        #expect(readBE16(r, 4) == 1)
        #expect(readBE16(r, 6) == 0 && readBE16(r, 8) == 0 && readBE16(r, 10) == 0)
        #expect(Array(r[12...]) == Array(query[12..<(query.count - 11)]))

        let parsed = try #require(DNSResponse(payload: r))
        #expect(parsed.responseCode == 0)
        #expect(parsed.isTruncated)
        #expect(parsed.answers.isEmpty)
    }
}
