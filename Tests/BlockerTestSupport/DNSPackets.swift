import Foundation
import BlockerCore

// Builders for DNS messages and IP packets used by the test targets. Checksums are not computed
// where the parsers do not verify them.

/// A DNS query with one question (class IN), recursion desired, no EDNS.
public func dnsQuery(_ name: String, id: UInt16 = 0x1234, type: UInt16 = DNSRecordType.a) -> [UInt8] {
    var p: [UInt8] = [UInt8(id >> 8), UInt8(id & 0xFF), 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0]
    for label in name.split(separator: ".") {
        p.append(UInt8(label.utf8.count))
        p.append(contentsOf: label.utf8)
    }
    p.append(0) // root
    p.append(contentsOf: [UInt8(type >> 8), UInt8(type & 0xFF), 0, 1]) // type, class IN
    return p
}

/// An IPv4 or IPv6 UDP packet from the tunnel client (198.18.0.1 / fd00:ad10:ca1::1) to the fake
/// DNS address (198.18.0.2 / fd00:ad10:ca1::2) carrying `payload`.
public func ipPacket(payload: [UInt8], version: UDPPacket.Version = .v4,
                     sourcePort: UInt16 = 50123, destinationPort: UInt16 = 53) -> [UInt8] {
    let prefix: [UInt8] = [0xfd, 0, 0xad, 0x10, 0x0c, 0xa1, 0, 0, 0, 0, 0, 0, 0, 0, 0]
    var source: [UInt8] = [198, 18, 0, 1]
    var destination: [UInt8] = [198, 18, 0, 2]
    if version == .v6 {
        source = prefix + [1]
        destination = prefix + [2]
    }
    return UDPPacket(version: version, source: source, destination: destination,
                     sourcePort: sourcePort, destinationPort: destinationPort, payload: payload).serialized()
}

/// `ipPacket` carrying `dnsQuery(name, id:, type:)`.
public func ipPacket(_ name: String, id: UInt16 = 0x1234, type: UInt16 = DNSRecordType.a,
                     version: UDPPacket.Version = .v4, sourcePort: UInt16 = 50123,
                     destinationPort: UInt16 = 53) -> [UInt8] {
    ipPacket(payload: dnsQuery(name, id: id, type: type), version: version,
             sourcePort: sourcePort, destinationPort: destinationPort)
}

/// `ipPacket` as `Data`, the form `DNSTunnelCore.handle(packets:)` takes.
public func udpPacket(_ name: String, id: UInt16 = 0x1234, type: UInt16 = DNSRecordType.a,
                      version: UDPPacket.Version = .v4, sourcePort: UInt16 = 50123) -> Data {
    Data(ipPacket(name, id: id, type: type, version: version, sourcePort: sourcePort))
}

/// IPv4 + TCP segment without options or payload (checksums are not verified by the parser).
public func tcpPacket(destinationPort: UInt16 = 53, flags: UInt8 = 0x02, sequence: UInt32 = 1000) -> [UInt8] {
    var p: [UInt8] = [0x45, 0, 0, 40, 0, 0, 0x40, 0, 64, 6, 0, 0, 198, 18, 0, 1, 198, 18, 0, 2]
    p += [0xC3, 0x50, UInt8(destinationPort >> 8), UInt8(destinationPort & 0xFF)]
    p += [UInt8(sequence >> 24), UInt8((sequence >> 16) & 0xFF), UInt8((sequence >> 8) & 0xFF), UInt8(sequence & 0xFF)]
    p += [0, 0, 0, 0, 0x50, flags, 0xFF, 0xFF, 0, 0, 0, 0]
    return p
}

/// A response to `query` (same id and question) with `count` A records; `truncated` sets the TC bit.
public func answer(to query: [UInt8], count: Int, truncated: Bool = false) -> [UInt8] {
    var p: [UInt8] = [query[0], query[1], 0x81 | (truncated ? 0x02 : 0), 0x80, 0, 1,
                      UInt8(count >> 8), UInt8(count & 0xFF), 0, 0, 0, 0]
    p += query[12...]
    for i in 0..<count {
        p += [0xC0, 0x0C, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 10, 0, UInt8(i >> 8), UInt8(i & 0xFF)]
    }
    return p
}

/// Transaction id of a DNS message (0 if it is shorter than a header).
public func dnsID(_ message: [UInt8]) -> UInt16 {
    message.count >= 2 ? UInt16(message[0]) << 8 | UInt16(message[1]) : 0
}

/// Polls `condition` every 10 ms until it holds or `timeout` expires.
public func waitUntil(_ timeout: TimeInterval = 3, _ condition: () -> Bool) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition(), Date() < deadline {
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
}

/// Collects what a `DNSTunnelCore` writes; the writer runs on the core's queue, readers anywhere.
/// `times` holds the monotonic arrival time (`DispatchTime.now().uptimeNanoseconds`) of each packet.
public final class PacketSink: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [(packet: Data, family: NSNumber, time: UInt64)] = []

    public init() {}

    public func append(_ packets: [Data], _ protocols: [NSNumber]) {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock(); defer { lock.unlock() }
        storage += zip(packets, protocols).map { ($0, $1, now) }
    }

    public var packets: [Data] { lock.lock(); defer { lock.unlock() }; return storage.map(\.packet) }
    public var protocols: [NSNumber] { lock.lock(); defer { lock.unlock() }; return storage.map(\.family) }
    public var times: [UInt64] { lock.lock(); defer { lock.unlock() }; return storage.map(\.time) }
    public var count: Int { lock.lock(); defer { lock.unlock() }; return storage.count }
}

/// A response to `query` (same id and question) whose answer section is a CNAME chain: the
/// queried name → `chain[0]` → … → `chain.last`, followed by one A record (10.0.0.1) for the last
/// name. Owner names after the first are written uncompressed.
public func cnameAnswer(to query: [UInt8], chain: [String]) -> [UInt8] {
    func encoded(_ name: String) -> [UInt8] {
        var bytes: [UInt8] = []
        for label in name.split(separator: ".") {
            bytes.append(UInt8(label.utf8.count))
            bytes.append(contentsOf: label.utf8)
        }
        return bytes + [0]
    }
    let count = chain.count + 1
    var p: [UInt8] = [query[0], query[1], 0x81, 0x80, 0, 1, UInt8(count >> 8), UInt8(count & 0xFF), 0, 0, 0, 0]
    p += query[12...]
    var owner: [UInt8] = [0xC0, 0x0C]
    for target in chain {
        let rdata = encoded(target)
        p += owner + [0, 5, 0, 1, 0, 0, 0, 60, UInt8(rdata.count >> 8), UInt8(rdata.count & 0xFF)] + rdata
        owner = rdata
    }
    p += owner + [0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 10, 0, 0, 1]
    return p
}
