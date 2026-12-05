import Foundation
import Testing
@testable import BlockerCore

/// Header for a response with one question and the given counts.
private func responseHeader(id: UInt16 = 0x1234, answers: UInt16 = 0) -> [UInt8] {
    var p: [UInt8] = []
    appendBE16(&p, id)
    appendBE16(&p, 0x8180)
    appendBE16(&p, 1)
    appendBE16(&p, answers)
    appendBE16(&p, 0)
    appendBE16(&p, 0)
    return p
}

private func wireName(_ name: String) -> [UInt8] {
    var out: [UInt8] = []
    for label in name.split(separator: ".") { out.append(UInt8(label.utf8.count)); out += label.utf8 }
    return out + [0]
}

@Suite struct DNSMessageTests {
    @Test func transactionIDRoundTrip() {
        let query = makeQuery(id: 0xBEEF, name: "example.com", type: 1)
        #expect(DNSMessage.transactionID(query) == 0xBEEF)
        let rewritten = DNSMessage.withTransactionID(query, 0x0102)
        #expect(DNSMessage.transactionID(rewritten) == 0x0102)
        #expect(Array(rewritten[2...]) == Array(query[2...]))
        #expect(DNSMessage.transactionID(query) == 0xBEEF) // original untouched
        #expect(DNSMessage.transactionID(DNSMessage.withTransactionID(rewritten, 0xBEEF)) == 0xBEEF)
    }

    @Test func shortMessages() {
        let short: [UInt8] = [0xAB, 0xCD, 0x81, 0x80, 0, 1]
        #expect(DNSMessage.transactionID(short) == nil)
        #expect(DNSMessage.withTransactionID(short, 7) == short)
        #expect(DNSMessage.withTransactionID([], 7) == [])
        #expect(!DNSMessage.isResponse(short))
        #expect(DNSMessage.firstQuestion(short) == nil)
        #expect(DNSMessage.firstQuestion([]) == nil)
    }

    @Test func isResponse() {
        let query = makeQuery(name: "example.com", type: 1)
        #expect(!DNSMessage.isResponse(query))
        #expect(DNSMessage.isResponse(responseHeader() + wireName("a.com") + [0, 1, 0, 1]))
    }

    @Test func firstQuestionOfQuery() throws {
        let payload = makeQuery(name: "ads.example.com", type: 28)
        let question = try #require(DNSMessage.firstQuestion(payload))
        #expect(question == DNSQuestion(name: "ads.example.com", type: 28, qclass: 1))
    }

    @Test func firstQuestionOfUncompressedResponse() throws {
        var p = responseHeader(answers: 1) + wireName("www.Example.com") + [0, 1, 0, 1]
        p += [0xC0, 0x0C, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 1, 2, 3, 4]
        #expect(DNSMessage.firstQuestion(p) == DNSQuestion(name: "www.example.com", type: 1, qclass: 1))
    }

    @Test func firstQuestionWithCompressionPointer() throws {
        // Question name "www" + pointer to "example.com" stored right after the question.
        var p = responseHeader()
        p += [3] + Array("WWW".utf8) + [0xC0, 0x18]   // labels at 12..15, pointer at 16..17
        p += [0, 65, 0, 1]                              // QTYPE HTTPS, QCLASS IN at 18..21
        p += [0, 0]                                     // padding at 22..23
        #expect(p.count == 24)
        p += wireName("Example.COM")                    // target at 24
        p[17] = 24
        #expect(DNSMessage.firstQuestion(p) == DNSQuestion(name: "www.example.com", type: 65, qclass: 1))

        // Whole question name as a single pointer.
        var q = responseHeader()
        q += [0xC0, 16, 0, 1, 0, 1]                     // pointer at 12, fields at 14..17
        q += wireName("ads.net")                        // target at 18
        q[13] = 18
        #expect(DNSMessage.firstQuestion(q) == DNSQuestion(name: "ads.net", type: 1, qclass: 1))
    }

    @Test func caseInsensitive() {
        let lower = DNSMessage.firstQuestion(makeQuery(name: "tracker.example.com", type: 1))
        let mixed = DNSMessage.firstQuestion(makeQuery(name: "TrAcKeR.ExAmPlE.CoM", type: 1))
        #expect(lower != nil)
        #expect(lower == mixed)
        #expect(lower?.hashValue == mixed?.hashValue)
    }

    @Test func malformedReturnsNil() {
        let valid = makeQuery(name: "example.com", type: 1)
        // Every truncation inside the question must fail.
        let questionEnd = 12 + wireName("example.com").count + 4
        for length in 0..<questionEnd {
            #expect(DNSMessage.firstQuestion(Array(valid[0..<length])) == nil, "length \(length)")
        }
        // QDCOUNT = 0.
        var noQuestion = valid
        noQuestion[4] = 0; noQuestion[5] = 0
        #expect(DNSMessage.firstQuestion(noQuestion) == nil)
        // Reserved label type.
        var reserved = valid
        reserved[12] = 0x47
        #expect(DNSMessage.firstQuestion(reserved) == nil)
        // Label length past the end.
        #expect(DNSMessage.firstQuestion(responseHeader() + [40, 0x61, 0x62]) == nil)
        // Pointer outside the message.
        #expect(DNSMessage.firstQuestion(responseHeader() + [0xC0, 0xFF, 0, 1, 0, 1]) == nil)
        // Name over 255 bytes.
        let label = String(repeating: "a", count: 63)
        let longName = [label, label, label, label, "b"].joined(separator: ".")
        #expect(DNSMessage.firstQuestion(makeQuery(name: longName, type: 1)) == nil)
    }

    @Test func pointerLoopReturnsNil() {
        // Pointer to itself.
        #expect(DNSMessage.firstQuestion(responseHeader() + [0xC0, 0x0C, 0, 1, 0, 1]) == nil)
        // Two pointers pointing at each other (12 -> 14 -> 12).
        #expect(DNSMessage.firstQuestion(responseHeader() + [0xC0, 14, 0xC0, 12, 0, 1, 0, 1]) == nil)
        // Label followed by a pointer back to the start of the name.
        #expect(DNSMessage.firstQuestion(responseHeader() + [1, 0x61, 0xC0, 12, 0, 1, 0, 1]) == nil)
    }

    @Test func queryQuestionMatchesFirstQuestion() throws {
        for name in ["example.com", "Mixed.CASE.Example.Org", "a"] {
            let payload = makeQuery(name: name, type: 28)
            let query = try #require(DNSQuery(payload: payload))
            #expect(query.question == DNSMessage.firstQuestion(payload))
            #expect(query.question.name == name.lowercased())
            #expect(query.name == name) // case preserved on the query itself
        }
    }
}
