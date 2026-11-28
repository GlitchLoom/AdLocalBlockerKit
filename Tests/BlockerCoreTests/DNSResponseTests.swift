import Foundation
import Testing
@testable import BlockerCore

/// Builds a response to `makeQuery(name:type:)` with the given answers. Owner names use a
/// compression pointer to the question; `rdata` is raw.
private func makeResponse(name: String, type: UInt16, rcode: UInt16 = 0, truncated: Bool = false,
                          answers: [(type: UInt16, ttl: UInt32, rdata: [UInt8])]) -> [UInt8] {
    var p = makeQuery(name: name, type: type)
    p.removeLast(11)                                   // drop OPT
    let flags: UInt16 = 0x8180 | (truncated ? 0x0200 : 0) | rcode
    p[2] = UInt8(flags >> 8); p[3] = UInt8(flags & 0xFF)
    p[6] = 0; p[7] = UInt8(answers.count)              // ANCOUNT
    p[10] = 0; p[11] = 0                               // ARCOUNT
    for answer in answers {
        p += [0xC0, 0x0C]
        appendBE16(&p, answer.type)
        appendBE16(&p, 1)
        appendBE32(&p, answer.ttl)
        appendBE16(&p, UInt16(answer.rdata.count))
        p += answer.rdata
    }
    return p
}

private func encodedName(_ name: String) -> [UInt8] {
    var out: [UInt8] = []
    for label in name.split(separator: ".") { out.append(UInt8(label.utf8.count)); out += label.utf8 }
    return out + [0]
}

@Suite struct DNSResponseTests {
    @Test func parsesCNAMEChainAndAddresses() throws {
        let v6: [UInt8] = [0x2a, 0x00, 0x14, 0x50, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x20, 0x0e]
        let payload = makeResponse(name: "www.example.com", type: 1, answers: [
            (5, 300, encodedName("edge.cdn.net")),
            (1, 60, [93, 184, 216, 34]),
            (28, 60, v6),
            (16, 10, [5] + Array("hello".utf8)),
        ])
        let response = try #require(DNSResponse(payload: payload))
        #expect(response.id == 0xBEEF)
        #expect(response.responseCode == 0)
        #expect(!response.isTruncated)
        #expect(response.answers.map(\.value) == ["edge.cdn.net", "93.184.216.34", "2a00:1450::200e", "hello"])
        #expect(response.answers.map { DNSRecordType.name($0.type) } == ["CNAME", "A", "AAAA", "TXT"])
        #expect(response.answers.allSatisfy { $0.name == "www.example.com" })
        #expect(response.answers.first?.ttl == 300)
    }

    @Test func flagsAndLimits() throws {
        let nx = try #require(DNSResponse(payload: makeResponse(name: "nope.example", type: 1, rcode: 3, truncated: true, answers: [])))
        #expect(nx.responseCode == 3 && nx.isTruncated && nx.answers.isEmpty)
        #expect(DNSResponseCode.name(3) == "NXDOMAIN")

        let many = makeResponse(name: "a.com", type: 1, answers: Array(repeating: (1, 1, [1, 2, 3, 4]), count: 30))
        #expect(DNSResponse(payload: many, maximumAnswers: 5)?.answers.count == 5)
    }

    @Test func blockedResponsesAreReadable() throws {
        let query = try #require(DNSQuery(payload: makeQuery(name: "ads.example.com", type: 28)))
        let response = try #require(DNSResponse(payload: query.blockedResponse(mode: .nullIP)))
        #expect(response.answers == [DNSRecord(name: "ads.example.com", type: 28, ttl: 60, value: "::")])
    }

    @Test func rejectsQueriesAndGarbage() {
        #expect(DNSResponse(payload: makeQuery(name: "a.com", type: 1)) == nil)
        #expect(DNSResponse(payload: [0x80, 0x00]) == nil)
        // Pointer loop must not hang.
        var loop = makeResponse(name: "a.com", type: 1, answers: [(1, 1, [1, 2, 3, 4])])
        loop[12] = 0xC0; loop[13] = 0x0C
        _ = DNSResponse(payload: loop)
        // Truncated record: answers parsed so far are kept, no crash.
        let full = makeResponse(name: "a.com", type: 1, answers: [(1, 1, [1, 2, 3, 4]), (1, 1, [5, 6, 7, 8])])
        #expect(DNSResponse(payload: Array(full.dropLast(3)))?.answers.count == 1)
    }

    @Test func ipv6Formatting() {
        #expect(DNSResponse.ipv6String([UInt8](repeating: 0, count: 15) + [1]) == "::1")
        #expect(DNSResponse.ipv6String([0xfe, 0x80] + [UInt8](repeating: 0, count: 14)) == "fe80::")
        #expect(DNSResponse.ipv6String([0x20, 0x01, 0x0d, 0xb8, 0, 1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1]) == "2001:db8:1:0:1::1")
    }
}
