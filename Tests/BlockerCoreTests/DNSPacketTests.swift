import Foundation
import Testing
@testable import BlockerCore

/// Builds a DNS query for `name` of type `type`, with RD=1 and an EDNS OPT record in the
/// additional section, as real clients send. The OPT record is the last 11 bytes.
func makeQuery(id: UInt16 = 0xBEEF, name: String, type: UInt16) -> [UInt8] {
    var p: [UInt8] = []
    appendBE16(&p, id)
    appendBE16(&p, 0x0100)  // RD
    appendBE16(&p, 1)
    appendBE16(&p, 0)
    appendBE16(&p, 0)
    appendBE16(&p, 1)       // ARCOUNT (OPT)
    for label in name.split(separator: ".") {
        p.append(UInt8(label.utf8.count))
        p.append(contentsOf: label.utf8)
    }
    p.append(0)
    appendBE16(&p, type)
    appendBE16(&p, 1)
    p.append(contentsOf: [0, 0, 41, 0x10, 0, 0, 0, 0, 0, 0, 0]) // OPT
    return p
}

let clientV4: [UInt8] = [198, 18, 0, 1]
let serverV4: [UInt8] = [198, 18, 0, 2]

/// Checks both the IPv4 header checksum and the UDP checksum (over the pseudo-header) of a
/// serialized packet: a correct checksum makes the one's-complement sum come out as 0.
func verifyIPv4Checksums(_ packet: [UInt8]) -> Bool {
    let header = Array(packet[0..<20])
    guard InternetChecksum.checksum(header) == 0 else { return false }
    let udp = Array(packet[20...])
    var pseudo = Array(packet[12..<20])
    pseudo.append(contentsOf: [0, 17])
    appendBE16(&pseudo, UInt16(udp.count))
    return InternetChecksum.finish(InternetChecksum.accumulate(udp, into: InternetChecksum.accumulate(pseudo))) == 0
}

@Suite struct UDPPacketTests {
    @Test func ipv4RoundTrip() throws {
        let original = UDPPacket(version: .v4, source: clientV4, destination: serverV4,
                                 sourcePort: 53000, destinationPort: 53, payload: makeQuery(name: "ads.example.com", type: 1))
        let bytes = original.serialized()
        #expect(bytes.count == 20 + 8 + original.payload.count)
        #expect(verifyIPv4Checksums(bytes))
        let parsed = try #require(UDPPacket(parsing: bytes))
        #expect(parsed == original)
    }

    @Test func ipv6RoundTrip() throws {
        let src = [UInt8](repeating: 0, count: 15) + [1]
        let dst = [0xFD] + [UInt8](repeating: 0, count: 14) + [2]
        let original = UDPPacket(version: .v6, source: src, destination: dst,
                                 sourcePort: 1234, destinationPort: 53, payload: [1, 2, 3])
        let bytes = original.serialized()
        #expect(bytes.count == 40 + 8 + 3)
        #expect(UDPPacket(parsing: bytes) == original)
    }

    @Test func rejectsTCPAndFragments() {
        var bytes = UDPPacket(version: .v4, source: clientV4, destination: serverV4,
                              sourcePort: 1, destinationPort: 53, payload: [0, 0]).serialized()
        var tcp = bytes
        tcp[9] = 6
        #expect(UDPPacket(parsing: tcp) == nil)
        bytes[6] |= 0x20 // More Fragments
        #expect(UDPPacket(parsing: bytes) == nil)
        #expect(UDPPacket(parsing: []) == nil)
        #expect(UDPPacket(parsing: [0x45, 0, 0]) == nil)
    }

    @Test func replySwapsEndpoints() {
        let request = UDPPacket(version: .v4, source: clientV4, destination: serverV4,
                                sourcePort: 50000, destinationPort: 53, payload: [])
        let reply = request.reply(with: [9])
        #expect(reply.source == serverV4)
        #expect(reply.destination == clientV4)
        #expect(reply.sourcePort == 53)
        #expect(reply.destinationPort == 50000)
    }
}

@Suite struct DNSQueryTests {
    @Test func parsesQuestion() throws {
        let q = try #require(DNSQuery(payload: makeQuery(name: "Ads.Example.com", type: 28)))
        #expect(q.id == 0xBEEF)
        #expect(q.name == "Ads.Example.com")
        #expect(q.type == 28)
        #expect(q.qclass == 1)
    }

    @Test func rejectsResponsesAndGarbage() {
        var response = makeQuery(name: "a.com", type: 1)
        response[2] |= 0x80
        #expect(DNSQuery(payload: response) == nil)
        #expect(DNSQuery(payload: [1, 2, 3]) == nil)
        var truncated = makeQuery(name: "a.com", type: 1)
        truncated.removeLast(14)
        #expect(DNSQuery(payload: truncated) == nil)
    }

    @Test func nullIPAnswerForA() throws {
        let query = makeQuery(name: "ads.example.com", type: 1)
        let q = try #require(DNSQuery(payload: query))
        let r = q.blockedResponse(mode: .nullIP)
        #expect(readBE16(r, 0) == 0xBEEF)
        #expect(readBE16(r, 2) == 0x8180)  // QR, RD, RA, NOERROR
        #expect(readBE16(r, 4) == 1)
        #expect(readBE16(r, 6) == 1)       // one answer
        #expect(readBE16(r, 10) == 0)      // OPT not echoed
        // Question = query minus the 12-byte header and the 11-byte OPT record.
        let questionLength = query.count - 12 - 11
        let answer = 12 + questionLength
        #expect(Array(r[answer..<(answer + 2)]) == [0xC0, 0x0C])
        #expect(readBE16(r, answer + 2) == 1)
        #expect(readBE16(r, answer + 10) == 4)
        #expect(Array(r[(answer + 12)...]) == [0, 0, 0, 0])
    }

    @Test func nullIPAnswerForAAAA() throws {
        let q = try #require(DNSQuery(payload: makeQuery(name: "ads.example.com", type: 28)))
        let r = q.blockedResponse(mode: .nullIP)
        #expect(readBE16(r, 6) == 1)
        #expect(Array(r.suffix(16)) == [UInt8](repeating: 0, count: 16))
    }

    @Test func noDataForOtherTypes() throws {
        let q = try #require(DNSQuery(payload: makeQuery(name: "ads.example.com", type: DNSRecordType.https)))
        let r = q.blockedResponse(mode: .nullIP)
        #expect(readBE16(r, 2) & 0x000F == 0)
        #expect(readBE16(r, 6) == 0)
    }

    @Test func nxdomainMode() throws {
        let q = try #require(DNSQuery(payload: makeQuery(name: "ads.example.com", type: 1)))
        let r = q.blockedResponse(mode: .nxdomain)
        #expect(readBE16(r, 2) & 0x000F == 3)
        #expect(readBE16(r, 6) == 0)
    }
}
