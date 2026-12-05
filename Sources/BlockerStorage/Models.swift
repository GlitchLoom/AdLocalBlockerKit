import Foundation
import BlockerCore

// Value types stored as JSON in the App Group and shared by the app and the extension.
//
// Backward-compatibility rule: a phone may hold files written by any earlier version of the SDK,
// and the app and the extension may briefly run different versions after an update. Every model
// therefore decodes with `decodeIfPresent` and a default for each field that was not present in
// the first release, and every new field must come with a test that decodes the old format.
// Never rename or remove a coding key; add a new one instead.

/// The filtering configuration, written by the app to `config.json` and read by the extension
/// every time it (re)loads.
///
/// The app never edits this file directly: `BlockerClient` applies a change, increments
/// `revision`, saves the file and then asks the extension to reload. Editing helpers live in
/// `ConfigurationEditing.swift`.
public struct FilterConfiguration: Codable, Equatable, Sendable {
    /// Monotonic counter incremented on every saved change. The extension reports the revision it
    /// has loaded in `TunnelStatus.configRevision`, so the app can tell whether a change has been
    /// applied.
    public var revision: Int
    /// Installed lists, in installation order. Only enabled lists are loaded by the extension.
    public var lists: [ListConfiguration]
    /// Domains blocked by the user, normalized (lowercase, no trailing dot). Each entry also blocks
    /// its subdomains.
    public var customBlocked: [String]
    /// Domains the user always allows, normalized. Each entry also covers its subdomains and wins
    /// over every list and every custom block.
    public var allowed: [String]
    /// How blocked queries are answered (null IP or NXDOMAIN).
    public var responseMode: BlockResponseMode
    /// Resolvers allowed queries are forwarded to over UDP/53 (IP addresses or host names), in
    /// order: the primary first, then the fallbacks the tunnel may switch to when the active one
    /// stops answering (fix 3). Only these are ever contacted; the SDK adds no fallback of its own,
    /// so with one entry nothing is sent anywhere else. Never empty when decoded or edited through
    /// `setUpstreams(_:)`. Absent in older files: `[upstreamDNS]`.
    public var upstreams: [String]
    /// The primary resolver, `upstreams.first` (empty string if the list is empty). Kept for
    /// source compatibility and still written to `config.json`, so an older extension that only
    /// knows this key keeps forwarding to the primary. Setting it replaces the whole list with
    /// this single resolver, like `setUpstreamDNS(_:)`.
    public var upstreamDNS: String {
        get { upstreams.first ?? "" }
        set { upstreams = [newValue] }
    }
    /// Also logs allowed queries, not only blocked ones: useful to discover which domains an app
    /// contacts. Blocked queries and forwarding failures are always logged.
    public var logAllQueries: Bool
    /// What the client gets when the upstream resolver does not answer in time (or the forward
    /// fails): nothing (`.silence`, the default) or a SERVFAIL. Absent in older files: `.silence`.
    public var deadlineResponse: DeadlineResponse
    /// CNAME uncloaking (`docs/tunnel-performance.md`, M1): when the upstream answer of a
    /// forwarded query has a CNAME chain, every target is checked with the filter; if one is
    /// blocked, the client gets the block answer instead (the queried name's allowlist rule still
    /// wins). Uses data already received and sends nothing new. Absent in older files: `true`.
    public var cnameUncloaking: Bool
    /// Answers Firefox's DoH canary domain with NXDOMAIN (`BuiltInDomainSet.firefoxCanary`, M3), so
    /// Firefox keeps using the system resolver. Absent in older files: `true`.
    public var blockFirefoxCanary: Bool
    /// Blocks the host names of well-known public DNS-over-HTTPS resolvers
    /// (`BuiltInDomainSet.dohResolvers`, M4), forcing apps back to the system resolver. **Can break
    /// apps that require their own DNS**: an explicit choice. Absent in older files: `false`.
    public var blockKnownDoHResolvers: Bool
    /// Blocks iCloud Private Relay (`BuiltInDomainSet.privateRelay`, M5), so Safari's DNS goes
    /// through the filter. **Removes a privacy protection from the user**: only on the user's
    /// explicit choice, never by default. Absent in older files: `false`.
    public var blockPrivateRelay: Bool

    /// - Parameters:
    ///   - upstreamDNS: The primary resolver, used when `upstreams` is nil or empty.
    ///   - upstreams: The resolvers in order (primary first); wins over `upstreamDNS`.
    public init(revision: Int = 0, lists: [ListConfiguration] = [], customBlocked: [String] = [],
                allowed: [String] = [], responseMode: BlockResponseMode = .nullIP, upstreamDNS: String = "1.1.1.1",
                upstreams: [String]? = nil, logAllQueries: Bool = true, deadlineResponse: DeadlineResponse = .silence,
                cnameUncloaking: Bool = true, blockFirefoxCanary: Bool = true, blockKnownDoHResolvers: Bool = false,
                blockPrivateRelay: Bool = false) {
        self.revision = revision
        self.lists = lists
        self.customBlocked = customBlocked
        self.allowed = allowed
        self.responseMode = responseMode
        if let upstreams, !upstreams.isEmpty {
            self.upstreams = upstreams
        } else {
            self.upstreams = [upstreamDNS]
        }
        self.logAllQueries = logAllQueries
        self.deadlineResponse = deadlineResponse
        self.cnameUncloaking = cnameUncloaking
        self.blockFirefoxCanary = blockFirefoxCanary
        self.blockKnownDoHResolvers = blockKnownDoHResolvers
        self.blockPrivateRelay = blockPrivateRelay
    }

    // Never rename these keys: they are the file format. `upstreamDNS` is written as the primary
    // so older extensions keep working; `upstreams` was added with fix 3.
    private enum CodingKeys: String, CodingKey {
        case revision, lists, customBlocked, allowed, responseMode, upstreamDNS, upstreams, logAllQueries,
             deadlineResponse, cnameUncloaking, blockFirefoxCanary, blockKnownDoHResolvers, blockPrivateRelay
    }

    // Lenient decoding: configurations saved by earlier versions stay readable. The defaults match
    // the memberwise initializer, so a missing key behaves exactly like a fresh configuration.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        revision = try c.decodeIfPresent(Int.self, forKey: .revision) ?? 0
        lists = try c.decodeIfPresent([ListConfiguration].self, forKey: .lists) ?? []
        customBlocked = try c.decodeIfPresent([String].self, forKey: .customBlocked) ?? []
        allowed = try c.decodeIfPresent([String].self, forKey: .allowed) ?? []
        responseMode = try c.decodeIfPresent(BlockResponseMode.self, forKey: .responseMode) ?? .nullIP
        let primary = try c.decodeIfPresent(String.self, forKey: .upstreamDNS) ?? "1.1.1.1"
        // `upstreams` wins when present; blank entries and duplicates are dropped, and an empty
        // result falls back to the single `upstreamDNS` of older files.
        let list = Self.cleanedUpstreams((try? c.decodeIfPresent([String].self, forKey: .upstreams)) ?? [])
        upstreams = list.isEmpty ? [primary] : list
        logAllQueries = try c.decodeIfPresent(Bool.self, forKey: .logAllQueries) ?? true
        deadlineResponse = try c.decodeIfPresent(DeadlineResponse.self, forKey: .deadlineResponse) ?? .silence
        // Coverage options (M1, M3–M5). A wrong type reads as the default instead of making the
        // whole configuration unreadable.
        cnameUncloaking = (try? c.decodeIfPresent(Bool.self, forKey: .cnameUncloaking)) ?? true
        blockFirefoxCanary = (try? c.decodeIfPresent(Bool.self, forKey: .blockFirefoxCanary)) ?? true
        blockKnownDoHResolvers = (try? c.decodeIfPresent(Bool.self, forKey: .blockKnownDoHResolvers)) ?? false
        blockPrivateRelay = (try? c.decodeIfPresent(Bool.self, forKey: .blockPrivateRelay)) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(revision, forKey: .revision)
        try c.encode(lists, forKey: .lists)
        try c.encode(customBlocked, forKey: .customBlocked)
        try c.encode(allowed, forKey: .allowed)
        try c.encode(responseMode, forKey: .responseMode)
        try c.encode(upstreamDNS, forKey: .upstreamDNS)
        try c.encode(upstreams, forKey: .upstreams)
        try c.encode(logAllQueries, forKey: .logAllQueries)
        try c.encode(deadlineResponse, forKey: .deadlineResponse)
        try c.encode(cnameUncloaking, forKey: .cnameUncloaking)
        try c.encode(blockFirefoxCanary, forKey: .blockFirefoxCanary)
        try c.encode(blockKnownDoHResolvers, forKey: .blockKnownDoHResolvers)
        try c.encode(blockPrivateRelay, forKey: .blockPrivateRelay)
    }

    /// Trims every entry, drops blank ones and duplicates (host names compared
    /// case-insensitively), keeping the first occurrence and the order.
    static func cleanedUpstreams(_ hosts: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for host in hosts {
            let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }
}

/// What the tunnel writes to the client when a forwarded query fails: the upstream gave no valid
/// answer before the deadline (4 s, retransmissions included) or the forward failed (network
/// error, invalid resolver). Queries cancelled because the tunnel stops never get an answer.
///
/// An app or user choice, stored in `FilterConfiguration.deadlineResponse`. Default `.silence`
/// until measured on a device: a SERVFAIL can be cached by the system resolver as a negative
/// answer and turn a transient loss into a failed resource (`docs/tunnel-performance.md`, fix 3).
public enum DeadlineResponse: String, Codable, CaseIterable, Sendable {
    /// Write nothing: the client's resolver times out and retries (behavior before fix 3).
    case silence
    /// Write a SERVFAIL, once per query (copies coalesced into it included): apps fail fast.
    case servfail

    /// Lenient: a value written by a newer version that this one does not know reads as
    /// `.silence`, so the whole configuration stays readable.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = DeadlineResponse(rawValue: raw) ?? .silence
    }
}

/// Metadata of an installed list. The compiled domains themselves live in
/// `lists/<id>.dset` (and `lists/<id>.allow.dset` for exceptions), not in the configuration.
public struct ListConfiguration: Codable, Equatable, Identifiable, Sendable {
    /// Stable identifier chosen by the app; also the file name of the compiled list and the
    /// `reason` recorded in events for queries this list blocks.
    public var id: String
    /// Display name chosen by the app.
    public var name: String
    /// Disabled lists stay installed on disk but are not loaded by the extension.
    public var isEnabled: Bool
    /// Number of blocked domains in the compiled list.
    public var domainCount: Int
    /// Number of `@@` exception domains in the compiled list.
    public var exceptionCount: Int
    /// Time window in which the list is active; `nil` means always active.
    public var schedule: Schedule?
    /// Where the list came from: an HTTPS URL, `"bundle"` for lists shipped with the app, or `nil`.
    public var source: String?

    public init(id: String, name: String, isEnabled: Bool = true, domainCount: Int, exceptionCount: Int = 0,
                schedule: Schedule? = nil, source: String? = nil) {
        self.id = id
        self.name = name
        self.isEnabled = isEnabled
        self.domainCount = domainCount
        self.exceptionCount = exceptionCount
        self.schedule = schedule
        self.source = source
    }

    // `id` and `name` have been present since the first version, so they stay required.
    // `exceptionCount` was added later and defaults to 0 for older files.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        domainCount = try c.decodeIfPresent(Int.self, forKey: .domainCount) ?? 0
        exceptionCount = try c.decodeIfPresent(Int.self, forKey: .exceptionCount) ?? 0
        schedule = try c.decodeIfPresent(Schedule.self, forKey: .schedule)
        source = try c.decodeIfPresent(String.self, forKey: .source)
    }
}

/// What the extension did with a query.
public enum QueryAction: String, Codable, Sendable {
    /// Answered locally with a synthetic response (null IP or NXDOMAIN).
    case blocked
    /// Forwarded to the upstream resolver because no rule matched.
    case allowed
    /// Forwarded because an "always allow" rule matched, overriding a list or custom block.
    case allowlisted
}

/// A DNS query seen by the extension, stored as one JSON line in `events.jsonl`.
///
/// Blocked queries are recorded immediately; forwarded queries are recorded when the upstream
/// response (or the failure) arrives, so their details describe the complete round trip.
public struct QueryEvent: Codable, Equatable, Sendable {
    /// When the query arrived in the tunnel.
    public var date: Date
    /// Queried name, normalized. Empty only for queries the tunnel could not parse
    /// (`unparsed == true`), which are forwarded unchanged and logged without a name.
    public var domain: String
    public var action: QueryAction
    /// For blocks: `custom` or the id of the list responsible. `nil` for forwarded queries.
    public var reason: String?
    /// DNS record type requested (1 = A, 28 = AAAA, …). Use `DNSRecordType.name(_:)` for a label.
    public var queryType: UInt16

    // Request/response details. All optional: events written by older versions lack them.

    /// IP version the query arrived on (4 or 6).
    public var ipVersion: Int?
    /// Size of the DNS query and of the response, in bytes.
    public var querySize: Int?
    public var responseSize: Int?
    /// DNS response code (0 NOERROR, 3 NXDOMAIN, …). For blocks: the synthetic response.
    public var responseCode: UInt16?
    /// The response written to the client had the TC bit set: the answer did not fit even after
    /// the extension's own TCP retry upstream, or exceeded the client's UDP size limit.
    public var truncated: Bool?
    /// Answer records (capped), for blocks the synthetic ones.
    public var answers: [DNSRecord]?
    /// Upstream resolver used and round-trip time; nil for blocks.
    public var upstream: String?
    public var latency: TimeInterval?
    /// Why forwarding failed (timeout, network error); nil on success.
    public var failure: String?
    /// The query could not be parsed and was forwarded unchanged: `domain` is empty and
    /// `queryType` is 0. Stored as nil rather than false, like `truncated`.
    public var unparsed: Bool?
    /// CNAME uncloaking: the target of the upstream answer's CNAME chain that was blocked. The
    /// event then has `action == .blocked`, `reason` = that target's reason (`custom` or a list or
    /// built-in set id) and `domain` = the queried name; the details describe the block answer the
    /// client received, `upstream` and `latency` the round trip. nil otherwise and in older events.
    public var cnameTarget: String?

    public init(date: Date, domain: String, action: QueryAction, reason: String? = nil, queryType: UInt16,
                ipVersion: Int? = nil, querySize: Int? = nil, responseSize: Int? = nil,
                responseCode: UInt16? = nil, truncated: Bool? = nil, answers: [DNSRecord]? = nil,
                upstream: String? = nil, latency: TimeInterval? = nil, failure: String? = nil,
                unparsed: Bool? = nil, cnameTarget: String? = nil) {
        self.date = date
        self.domain = domain
        self.action = action
        self.reason = reason
        self.queryType = queryType
        self.ipVersion = ipVersion
        self.querySize = querySize
        self.responseSize = responseSize
        self.responseCode = responseCode
        self.truncated = truncated
        self.answers = answers
        self.upstream = upstream
        self.latency = latency
        self.failure = failure
        self.unparsed = unparsed
        self.cnameTarget = cnameTarget
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        date = try c.decode(Date.self, forKey: .date)
        domain = try c.decode(String.self, forKey: .domain)
        // The first version only logged blocked queries and had no `action` field.
        action = try c.decodeIfPresent(QueryAction.self, forKey: .action) ?? .blocked
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
        queryType = try c.decodeIfPresent(UInt16.self, forKey: .queryType) ?? 0
        ipVersion = try c.decodeIfPresent(Int.self, forKey: .ipVersion)
        querySize = try c.decodeIfPresent(Int.self, forKey: .querySize)
        responseSize = try c.decodeIfPresent(Int.self, forKey: .responseSize)
        responseCode = try c.decodeIfPresent(UInt16.self, forKey: .responseCode)
        truncated = try c.decodeIfPresent(Bool.self, forKey: .truncated)
        answers = try c.decodeIfPresent([DNSRecord].self, forKey: .answers)
        upstream = try c.decodeIfPresent(String.self, forKey: .upstream)
        latency = try c.decodeIfPresent(TimeInterval.self, forKey: .latency)
        failure = try c.decodeIfPresent(String.self, forKey: .failure)
        unparsed = try c.decodeIfPresent(Bool.self, forKey: .unparsed)
        cnameTarget = try c.decodeIfPresent(String.self, forKey: .cnameTarget)
    }

    /// True when the event carries request/response details (written by this version or later).
    public var hasDetails: Bool { ipVersion != nil }
}

/// Local telemetry of the extension, written to `status.json` every few seconds while the tunnel
/// runs (and on every reload and stop). Used by the app to show counters and to watch memory use
/// against the extension's jetsam limit. Nothing leaves the device.
///
/// Decoding is lenient like the other models: only `startedAt` and `updatedAt` (present since the
/// first version) are required, every counter defaults to 0 when its key is missing.
public struct TunnelStatus: Codable, Equatable, Sendable {
    /// When the current tunnel session started.
    public var startedAt: Date
    /// When this status was last written. A stale value means the extension is not running.
    public var updatedAt: Date
    /// When the session was stopped cleanly (`DNSTunnelCore.stop()`); nil while it runs, and
    /// forever when the extension was killed (crash, jetsam) before stopping.
    public var stoppedAt: Date?
    /// Start of the previous tunnel session, read from the status it left behind. nil when there
    /// was none. Together with `previousSessionEndedAt` and `startedAt` it shows when filtering
    /// was off.
    public var previousSessionStartedAt: Date?
    /// End of the previous session: its `stoppedAt`, or its last `updatedAt` when it never
    /// stopped cleanly (so the real end lies between that time and the next status interval).
    public var previousSessionEndedAt: Date?
    /// Whether the previous session ended through `stop()`. False means it was killed (crash,
    /// jetsam, forced termination). nil when there was no previous session.
    public var previousSessionEndedCleanly: Bool?
    /// Current `phys_footprint` of the extension process, in bytes.
    public var memoryFootprintBytes: UInt64 = 0
    /// Highest footprint observed in this session, in bytes.
    public var peakMemoryFootprintBytes: UInt64 = 0
    /// DNS queries received (blocked + forwarded, including failed forwards and coalesced
    /// client retransmissions).
    public var totalQueries: Int = 0
    /// Queries answered with a block answer: blocked by name, plus those blocked through their
    /// CNAME chain (`blockedViaCNAME`).
    public var blocked: Int = 0
    /// Queries forwarded and answered by the upstream resolver, with the upstream answer passed on
    /// to the client. Queries blocked through their CNAME chain are not counted here (they are in
    /// `blocked`), so each query has one outcome.
    public var forwarded: Int = 0
    /// Forwarded queries whose upstream answer had a blocked CNAME target (CNAME uncloaking, M1):
    /// the client got the block answer. Also counted in `blocked`, not in `forwarded`. Absent in
    /// older statuses: 0.
    public var blockedViaCNAME: Int = 0
    /// Queries whose DNS payload could not be parsed, forwarded unchanged (fail-open). Also
    /// counted in `totalQueries` and, once answered, in `forwarded`.
    public var unparsedQueries: Int = 0
    /// Queries received again from the same client (same address and port, DNS id and question)
    /// while the first copy was still waiting for the upstream. Such copies are coalesced: not
    /// forwarded again, answered once with the pending query's reply. Counted in `totalQueries`,
    /// not in `forwarded`.
    public var clientRetransmissions: Int = 0
    /// Forwarded queries that got no answer (timeout, network error, invalid resolver).
    public var upstreamFailures: Int = 0
    /// Packets routed into the tunnel that were not DNS queries (other ports or protocols,
    /// malformed packets).
    public var ignoredPackets: Int = 0
    /// Queries answered with SERVFAIL at once because too many were already waiting for the
    /// upstream resolver. Counted in `totalQueries`, not in `upstreamFailures`.
    public var overloadedQueries: Int = 0
    /// Truncated UDP answers from the upstream that were retried over TCP (successfully or not).
    public var tcpUpstreamRetries: Int = 0
    /// Forwarded answers replaced by an empty truncated (TC) answer because they exceeded the
    /// client's UDP size limit or the tunnel MTU.
    public var truncatedToClient: Int = 0
    /// TCP segments to the DNS port answered with a reset (the tunnel does not implement TCP).
    public var rejectedTCP: Int = 0
    /// Datagrams from the upstream resolver that were dropped because they matched no pending
    /// query: unknown or stale id, other question, duplicate, late (after a timeout), or not a
    /// response. A steady growth points at a misbehaving resolver or forged answers.
    public var upstreamMismatchedAnswers: Int = 0
    /// Forwarded queries sent again to the upstream at least once because no answer came within
    /// the retransmission timeout (fix 3). A query retransmitted twice counts once. Absent in
    /// statuses written before fix 3: 0.
    public var upstreamRetransmissions: Int = 0
    /// The upstream new queries are forwarded to: the primary of `FilterConfiguration.upstreams`,
    /// or the fallback the tunnel switched to after the active one stopped answering (fix 3).
    /// nil before the first configuration load, and in statuses written before fix 3.
    public var activeUpstream: String?
    /// Times the tunnel left an upstream for the next configured one because it stopped answering
    /// (returning to the primary after a successful probe is not counted). Always 0 with a single
    /// configured upstream. Absent in statuses written before fix 3: 0.
    public var upstreamFailovers: Int = 0
    /// Total domains loaded across custom rules and enabled lists. The built-in coverage sets
    /// (`BuiltInDomainSet`) are not counted: they are not lists the user installed.
    public var loadedDomains: Int = 0
    /// `FilterConfiguration.revision` currently loaded by the extension.
    public var configRevision: Int = 0
    /// Time spent by the last reload of configuration and lists, in seconds.
    public var lastReloadDuration: TimeInterval = 0
    /// First error of the last reload (for example a missing or corrupt list file), if any.
    public var lastError: String?

    public init(startedAt: Date) {
        self.startedAt = startedAt
        self.updatedAt = startedAt
    }

    /// Copies the boundaries of the session that wrote `previous` (the `status.json` found at
    /// start) into the previous-session fields. Leaves them nil when there was no previous status.
    package mutating func recordPreviousSession(_ previous: TunnelStatus?) {
        guard let previous else { return }
        previousSessionStartedAt = previous.startedAt
        previousSessionEndedAt = previous.stoppedAt ?? previous.updatedAt
        previousSessionEndedCleanly = previous.stoppedAt != nil
    }

    // The synthesized decoder would ignore the property defaults and fail on any missing key, so
    // a status written by an older extension would become unreadable after an update.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        startedAt = try c.decode(Date.self, forKey: .startedAt)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
        stoppedAt = try c.decodeIfPresent(Date.self, forKey: .stoppedAt)
        previousSessionStartedAt = try c.decodeIfPresent(Date.self, forKey: .previousSessionStartedAt)
        previousSessionEndedAt = try c.decodeIfPresent(Date.self, forKey: .previousSessionEndedAt)
        previousSessionEndedCleanly = try c.decodeIfPresent(Bool.self, forKey: .previousSessionEndedCleanly)
        memoryFootprintBytes = try c.decodeIfPresent(UInt64.self, forKey: .memoryFootprintBytes) ?? 0
        peakMemoryFootprintBytes = try c.decodeIfPresent(UInt64.self, forKey: .peakMemoryFootprintBytes) ?? 0
        totalQueries = try c.decodeIfPresent(Int.self, forKey: .totalQueries) ?? 0
        blocked = try c.decodeIfPresent(Int.self, forKey: .blocked) ?? 0
        forwarded = try c.decodeIfPresent(Int.self, forKey: .forwarded) ?? 0
        blockedViaCNAME = try c.decodeIfPresent(Int.self, forKey: .blockedViaCNAME) ?? 0
        unparsedQueries = try c.decodeIfPresent(Int.self, forKey: .unparsedQueries) ?? 0
        clientRetransmissions = try c.decodeIfPresent(Int.self, forKey: .clientRetransmissions) ?? 0
        upstreamFailures = try c.decodeIfPresent(Int.self, forKey: .upstreamFailures) ?? 0
        ignoredPackets = try c.decodeIfPresent(Int.self, forKey: .ignoredPackets) ?? 0
        overloadedQueries = try c.decodeIfPresent(Int.self, forKey: .overloadedQueries) ?? 0
        tcpUpstreamRetries = try c.decodeIfPresent(Int.self, forKey: .tcpUpstreamRetries) ?? 0
        truncatedToClient = try c.decodeIfPresent(Int.self, forKey: .truncatedToClient) ?? 0
        rejectedTCP = try c.decodeIfPresent(Int.self, forKey: .rejectedTCP) ?? 0
        upstreamMismatchedAnswers = try c.decodeIfPresent(Int.self, forKey: .upstreamMismatchedAnswers) ?? 0
        upstreamRetransmissions = try c.decodeIfPresent(Int.self, forKey: .upstreamRetransmissions) ?? 0
        activeUpstream = try c.decodeIfPresent(String.self, forKey: .activeUpstream)
        upstreamFailovers = try c.decodeIfPresent(Int.self, forKey: .upstreamFailovers) ?? 0
        loadedDomains = try c.decodeIfPresent(Int.self, forKey: .loadedDomains) ?? 0
        configRevision = try c.decodeIfPresent(Int.self, forKey: .configRevision) ?? 0
        lastReloadDuration = try c.decodeIfPresent(TimeInterval.self, forKey: .lastReloadDuration) ?? 0
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
    }
}
