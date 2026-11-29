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
    /// Resolver that allowed queries are forwarded to over UDP/53 (an IP address or host name).
    public var upstreamDNS: String
    /// Also logs allowed queries, not only blocked ones: useful to discover which domains an app
    /// contacts. Blocked queries and forwarding failures are always logged.
    public var logAllQueries: Bool

    public init(revision: Int = 0, lists: [ListConfiguration] = [], customBlocked: [String] = [],
                allowed: [String] = [], responseMode: BlockResponseMode = .nullIP, upstreamDNS: String = "1.1.1.1",
                logAllQueries: Bool = true) {
        self.revision = revision
        self.lists = lists
        self.customBlocked = customBlocked
        self.allowed = allowed
        self.responseMode = responseMode
        self.upstreamDNS = upstreamDNS
        self.logAllQueries = logAllQueries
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
        upstreamDNS = try c.decodeIfPresent(String.self, forKey: .upstreamDNS) ?? "1.1.1.1"
        logAllQueries = try c.decodeIfPresent(Bool.self, forKey: .logAllQueries) ?? true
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
    /// Queried name, normalized. Empty only for malformed queries, which are not logged.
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

    public init(date: Date, domain: String, action: QueryAction, reason: String? = nil, queryType: UInt16,
                ipVersion: Int? = nil, querySize: Int? = nil, responseSize: Int? = nil,
                responseCode: UInt16? = nil, truncated: Bool? = nil, answers: [DNSRecord]? = nil,
                upstream: String? = nil, latency: TimeInterval? = nil, failure: String? = nil) {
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
    /// Current `phys_footprint` of the extension process, in bytes.
    public var memoryFootprintBytes: UInt64 = 0
    /// Highest footprint observed in this session, in bytes.
    public var peakMemoryFootprintBytes: UInt64 = 0
    /// DNS queries received (blocked + forwarded, including failed forwards).
    public var totalQueries: Int = 0
    public var blocked: Int = 0
    /// Queries forwarded and answered by the upstream resolver.
    public var forwarded: Int = 0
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
    /// Total domains loaded across custom rules and enabled lists.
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

    // The synthesized decoder would ignore the property defaults and fail on any missing key, so
    // a status written by an older extension would become unreadable after an update.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        startedAt = try c.decode(Date.self, forKey: .startedAt)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
        memoryFootprintBytes = try c.decodeIfPresent(UInt64.self, forKey: .memoryFootprintBytes) ?? 0
        peakMemoryFootprintBytes = try c.decodeIfPresent(UInt64.self, forKey: .peakMemoryFootprintBytes) ?? 0
        totalQueries = try c.decodeIfPresent(Int.self, forKey: .totalQueries) ?? 0
        blocked = try c.decodeIfPresent(Int.self, forKey: .blocked) ?? 0
        forwarded = try c.decodeIfPresent(Int.self, forKey: .forwarded) ?? 0
        upstreamFailures = try c.decodeIfPresent(Int.self, forKey: .upstreamFailures) ?? 0
        ignoredPackets = try c.decodeIfPresent(Int.self, forKey: .ignoredPackets) ?? 0
        overloadedQueries = try c.decodeIfPresent(Int.self, forKey: .overloadedQueries) ?? 0
        tcpUpstreamRetries = try c.decodeIfPresent(Int.self, forKey: .tcpUpstreamRetries) ?? 0
        truncatedToClient = try c.decodeIfPresent(Int.self, forKey: .truncatedToClient) ?? 0
        rejectedTCP = try c.decodeIfPresent(Int.self, forKey: .rejectedTCP) ?? 0
        loadedDomains = try c.decodeIfPresent(Int.self, forKey: .loadedDomains) ?? 0
        configRevision = try c.decodeIfPresent(Int.self, forKey: .configRevision) ?? 0
        lastReloadDuration = try c.decodeIfPresent(TimeInterval.self, forKey: .lastReloadDuration) ?? 0
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
    }
}
