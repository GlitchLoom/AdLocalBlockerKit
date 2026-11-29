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

let clientV6: [UInt8] = [0xFD, 0x00, 0xAD, 0x10, 0x0C, 0xA1] + [UInt8](repeating: 0, count: 9) + [1]
let serverV6: [UInt8] = [0xFD, 0x00, 0xAD, 0x10, 0x0C, 0xA1] + [UInt8](repeating: 0, count: 9) + [2]

/// Builds a raw IP packet carrying a TCP segment. `options` are appended to the 20-byte TCP
/// header (must be a multiple of 4 bytes). Checksums are left at 0: the parser ignores them.
private func makeTCPPacket(v6: Bool = false, sourcePort: UInt16 = 50000, destinationPort: UInt16 = 53,
                           seq: UInt32, ack: UInt32 = 0, flags: UInt8,
                           options: [UInt8] = [], payload: [UInt8] = [],
                           ipOptions: [UInt8] = []) -> [UInt8] {
    var tcp: [UInt8] = []
    appendBE16(&tcp, sourcePort)
    appendBE16(&tcp, destinationPort)
    appendBE32(&tcp, seq)
    appendBE32(&tcp, ack)
    tcp.append(UInt8((20 + options.count) / 4) << 4)
    tcp.append(flags)
    appendBE16(&tcp, 65535)
    appendBE16(&tcp, 0)
    appendBE16(&tcp, 0)
    tcp += options + payload

    var ip: [UInt8] = []
    if v6 {
        ip += [0x60, 0, 0, 0]
        appendBE16(&ip, UInt16(tcp.count))
        ip += [6, 64]
        ip += clientV6 + serverV6
    } else {
        let headerLength = 20 + ipOptions.count
        ip.append(0x40 | UInt8(headerLength / 4))
        ip.append(0)
        appendBE16(&ip, UInt16(headerLength + tcp.count))
        appendBE16(&ip, 0)
        appendBE16(&ip, 0x4000)
        ip += [64, 6, 0, 0]
        ip += clientV4 + serverV4
        ip += ipOptions
    }
    return ip + tcp
}

/// One's-complement sum check of the TCP checksum over pseudo-header + segment: a correct
/// segment sums (with its checksum included) to 0xFFFF, i.e. `finish` returns 0.
private func tcpChecksumIsValid(_ packet: [UInt8]) -> Bool {
    let v6 = packet[0] >> 4 == 6
    let headerLength = v6 ? 40 : Int(packet[0] & 0x0F) * 4
    let segment = Array(packet[headerLength...])
    var pseudo: [UInt8]
    if v6 {
        pseudo = Array(packet[8..<40])
        appendBE32(&pseudo, UInt32(segment.count))
        pseudo += [0, 0, 0, 6]
    } else {
        pseudo = Array(packet[12..<20])
        pseudo += [0, 6]
        appendBE16(&pseudo, UInt16(segment.count))
    }
    return InternetChecksum.finish(InternetChecksum.accumulate(segment, into: InternetChecksum.accumulate(pseudo))) == 0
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

// MARK: - TCP

@Suite struct TCPSegmentTests {
    @Test func ipProtocol() {
        let udp = UDPPacket(version: .v4, source: clientV4, destination: serverV4,
                            sourcePort: 1, destinationPort: 53, payload: []).serialized()
        let udp6 = UDPPacket(version: .v6, source: clientV6, destination: serverV6,
                             sourcePort: 1, destinationPort: 53, payload: []).serialized()
        #expect(IPPacket.ipProtocol(of: udp) == IPPacket.udp)
        #expect(IPPacket.ipProtocol(of: udp6) == 17)
        #expect(IPPacket.ipProtocol(of: makeTCPPacket(seq: 1, flags: 0x02)) == IPPacket.tcp)
        #expect(IPPacket.ipProtocol(of: makeTCPPacket(v6: true, seq: 1, flags: 0x02)) == 6)
        #expect(IPPacket.ipProtocol(of: []) == nil)
        #expect(IPPacket.ipProtocol(of: [0x45, 0, 0]) == nil)
        #expect(IPPacket.ipProtocol(of: Array(udp6.prefix(39))) == nil)
        #expect(IPPacket.ipProtocol(of: [0x55] + [UInt8](repeating: 0, count: 40)) == nil)
    }

    @Test func parsesIPv4() throws {
        let packet = makeTCPPacket(sourcePort: 50123, seq: 0xDEADBEEF, ack: 0x01020304, flags: 0x18,
                                   options: [1, 1, 1, 1, 2, 4, 5, 0xB4], payload: [0, 2, 0xAB, 0xCD],
                                   ipOptions: [1, 1, 1, 0])
        let s = try #require(TCPSegment(parsing: packet))
        #expect(s.version == .v4)
        #expect(s.source == clientV4 && s.destination == serverV4)
        #expect(s.sourcePort == 50123 && s.destinationPort == 53)
        #expect(s.sequenceNumber == 0xDEADBEEF)
        #expect(s.acknowledgmentNumber == 0x01020304)
        #expect(s.flags == [.psh, .ack])
        #expect(s.payloadLength == 4)
    }

    @Test func parsesIPv6() throws {
        let packet = makeTCPPacket(v6: true, seq: 7, flags: 0x02, options: [2, 4, 5, 0xA0])
        let s = try #require(TCPSegment(parsing: packet))
        #expect(s.version == .v6)
        #expect(s.source == clientV6 && s.destination == serverV6)
        #expect(s.flags == .syn)
        #expect(s.sequenceNumber == 7)
        #expect(s.payloadLength == 0)
    }

    @Test func ignoresPaddingBeyondIPLength() throws {
        let packet = makeTCPPacket(seq: 1, flags: 0x02, payload: [9, 9]) + [0, 0, 0, 0]
        #expect(try #require(TCPSegment(parsing: packet)).payloadLength == 2)
    }

    @Test func rejectsNonTCPFragmentsAndTruncated() {
        let udp = UDPPacket(version: .v4, source: clientV4, destination: serverV4, sourcePort: 1,
                            destinationPort: 53, payload: [UInt8](repeating: 0, count: 20)).serialized()
        #expect(TCPSegment(parsing: udp) == nil)
        let udp6 = UDPPacket(version: .v6, source: clientV6, destination: serverV6, sourcePort: 1,
                             destinationPort: 53, payload: [UInt8](repeating: 0, count: 20)).serialized()
        #expect(TCPSegment(parsing: udp6) == nil)

        var moreFragments = makeTCPPacket(seq: 1, flags: 0x02)
        moreFragments[6] |= 0x20
        #expect(TCPSegment(parsing: moreFragments) == nil)
        var offset = makeTCPPacket(seq: 1, flags: 0x02)
        offset[7] = 1
        #expect(TCPSegment(parsing: offset) == nil)

        let full = makeTCPPacket(seq: 1, flags: 0x02, payload: [1, 2, 3])
        #expect(TCPSegment(parsing: Array(full.dropLast())) == nil)          // shorter than total length
        #expect(TCPSegment(parsing: Array(full.prefix(39))) == nil)
        let full6 = makeTCPPacket(v6: true, seq: 1, flags: 0x02)
        #expect(TCPSegment(parsing: Array(full6.dropLast())) == nil)

        var badOffset = makeTCPPacket(seq: 1, flags: 0x02)
        badOffset[32] = 0x40                                                 // data offset 4 words
        #expect(TCPSegment(parsing: badOffset) == nil)
        var bigOffset = makeTCPPacket(seq: 1, flags: 0x02)
        bigOffset[32] = 0xF0                                                 // 60 bytes, beyond packet
        #expect(TCPSegment(parsing: bigOffset) == nil)

        var extensionHeader = makeTCPPacket(v6: true, seq: 1, flags: 0x02)
        extensionHeader[6] = 0                                               // hop-by-hop
        #expect(TCPSegment(parsing: extensionHeader) == nil)

        #expect(TCPSegment(parsing: []) == nil)
        #expect(TCPSegment(parsing: [UInt8](repeating: 0xFF, count: 80)) == nil)
    }

    @Test func resetForSYN() throws {
        let syn = try #require(TCPSegment(parsing: makeTCPPacket(sourcePort: 50001, seq: 1000, flags: 0x02)))
        let reply = try #require(syn.resetReply())
        #expect(reply.count == 40)
        #expect(InternetChecksum.checksum(Array(reply[0..<20])) == 0)
        #expect(tcpChecksumIsValid(reply))

        let r = try #require(TCPSegment(parsing: reply))
        #expect(r.source == serverV4 && r.destination == clientV4)
        #expect(r.sourcePort == 53 && r.destinationPort == 50001)
        #expect(r.flags == [.rst, .ack])
        #expect(r.sequenceNumber == 0)
        #expect(r.acknowledgmentNumber == 1001)
        #expect(r.payloadLength == 0)
        #expect(readBE16(reply, 34) == 0)                // window
    }

    @Test func resetForSegmentWithACK() throws {
        let packet = makeTCPPacket(v6: true, seq: 5, ack: 0xCAFEBABE, flags: 0x18, payload: [0, 1, 2])
        let segment = try #require(TCPSegment(parsing: packet))
        let reply = try #require(segment.resetReply())
        #expect(reply.count == 60)
        #expect(tcpChecksumIsValid(reply))

        let r = try #require(TCPSegment(parsing: reply))
        #expect(r.version == .v6)
        #expect(r.source == serverV6 && r.destination == clientV6)
        #expect(r.flags == .rst)
        #expect(r.sequenceNumber == 0xCAFEBABE)
        #expect(r.acknowledgmentNumber == 0)
    }

    @Test func resetAckCountsPayloadAndFINAndWraps() throws {
        // FIN without ACK, payload 3, sequence near the wrap-around point.
        let packet = makeTCPPacket(seq: 0xFFFF_FFFE, flags: 0x01, payload: [1, 2, 3])
        let segment = try #require(TCPSegment(parsing: packet))
        let reply = try #require(segment.resetReply())
        #expect(InternetChecksum.checksum(Array(reply[0..<20])) == 0)
        #expect(tcpChecksumIsValid(reply))
        let r = try #require(TCPSegment(parsing: reply))
        #expect(r.flags == [.rst, .ack])
        #expect(r.acknowledgmentNumber == 2)             // 0xFFFFFFFE + 3 + 1 mod 2^32
    }

    @Test func noResetForReset() throws {
        let rst = try #require(TCPSegment(parsing: makeTCPPacket(seq: 1, flags: 0x04)))
        #expect(rst.resetReply() == nil)
        let rstAck = try #require(TCPSegment(parsing: makeTCPPacket(seq: 1, ack: 2, flags: 0x14)))
        #expect(rstAck.resetReply() == nil)
    }
}
