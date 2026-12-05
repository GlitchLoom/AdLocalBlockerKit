import BlockerCore

/// Forwarded queries still waiting for the upstream, keyed by what identifies a client's
/// retransmission: client address and port, DNS id and question (name compared
/// case-insensitively, type, class).
///
/// `DNSTunnelCore` uses it to **coalesce** retransmissions (fix 2 of
/// `docs/tunnel-performance.md`): the first copy of a key is registered (`insert`) and forwarded;
/// copies arriving while it is pending join it (`coalesce`) and are not forwarded. When the
/// upstream query completes, `remove` frees the key and the single reply is written to the
/// client (the copies share its address and port, so one answer serves them all).
///
/// Bounded: at most `capacity` keys (the core passes its in-flight cap); beyond it `insert`
/// refuses and the query is forwarded untracked (its copies are then forwarded too). Coalesced
/// copies take no registration, only a counter in the entry. Not thread-safe: the core touches it
/// only on its serial queue.
struct PendingClientQueries {
    struct Key: Hashable {
        /// Client source address (4 or 16 bytes) and port.
        let source: [UInt8]
        let sourcePort: UInt16
        let id: UInt16
        /// First question, name ASCII-lowercased (`DNSQuery.question`).
        let question: DNSQuestion

        /// Builds the key from a parsed query, without reading the payload again.
        init(request: UDPPacket, question: DNSQuestion) {
            self.source = request.source
            self.sourcePort = request.sourcePort
            self.id = DNSMessage.transactionID(request.payload) ?? 0
            self.question = question
        }

        /// Builds the key of a UDP DNS query. Returns `nil` when the payload cannot be parsed as
        /// a query with a complete first question (unparsed queries are not tracked).
        init?(request: UDPPacket) {
            guard let query = DNSQuery(payload: request.payload) else { return nil }
            self.init(request: request, question: query.question)
        }
    }

    /// Maximum number of keys held at once.
    let capacity: Int
    /// Pending keys and the number of copies coalesced into each.
    private var entries: [Key: Int] = [:]
    /// Keys currently pending (coalesced copies are not counted).
    var count: Int { entries.count }

    init(capacity: Int) {
        self.capacity = max(0, capacity)
    }

    /// Whether a query with `key` is pending: a new packet with that key is a retransmission.
    func contains(_ key: Key) -> Bool {
        entries[key] != nil
    }

    /// Registers the forwarded query of `key`. Returns false (nothing stored) when the table is
    /// full or the key is already pending; call `remove(_:)` later only when it returned true.
    @discardableResult
    mutating func insert(_ key: Key) -> Bool {
        guard entries.count < capacity, entries[key] == nil else { return false }
        entries[key] = 0
        return true
    }

    /// Joins a copy to the pending query of `key`. Returns false when `key` is not pending (the
    /// copy must then be handled as a new query).
    mutating func coalesce(_ key: Key) -> Bool {
        guard let copies = entries[key] else { return false }
        entries[key] = copies + 1
        return true
    }

    /// Frees `key` (its query completed, failed or was cancelled). Returns the number of copies
    /// coalesced into it, or `nil` when it was not pending.
    @discardableResult
    mutating func remove(_ key: Key) -> Int? {
        entries.removeValue(forKey: key)
    }

    /// Forgets everything (the tunnel is stopping).
    mutating func removeAll() {
        entries.removeAll()
    }
}
