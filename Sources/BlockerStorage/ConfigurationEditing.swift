import Foundation
import BlockerCore

/// Errors thrown when editing a `FilterConfiguration`. The associated value is the input that
/// was rejected, so it can be shown back to the user.
public enum ConfigurationError: Error, Equatable, Sendable {
    /// The text is not a valid domain name.
    case invalidDomain(String)
    /// No installed list has this id.
    case unknownList(String)
    /// An upstream resolver is empty or contains spaces (or the list of upstreams is empty: `""`).
    case invalidUpstream(String)
}

/// Thrown when an app tries to install a list whose id uses the prefix reserved for the SDK's
/// built-in coverage sets (`BuiltInDomainSet.idPrefix`, `"builtin."`).
///
/// A separate type rather than a new `ConfigurationError` case: adding a case to a public enum
/// would break apps that switch over `ConfigurationError` exhaustively.
public struct ReservedListIDError: Error, Equatable, Sendable {
    /// The rejected list id.
    public let id: String

    public init(id: String) {
        self.id = id
    }
}

/// Editing rules for `FilterConfiguration`. Pure value logic, so it can be tested without the
/// App Group or the network extension.
///
/// These methods only change the value: they do not save it or bump `revision`. `BlockerClient`
/// wraps every edit in a commit that does both and notifies the extension.
extension FilterConfiguration {
    /// The installed list with this id, if any.
    public func list(id: String) -> ListConfiguration? {
        lists.first { $0.id == id }
    }

    /// Blocks a domain and its subdomains. Removes it from the allowlist if present.
    ///
    /// The input is normalized (lowercased, trailing dot removed), and adding an existing rule is
    /// a no-op.
    ///
    /// - Throws: `ConfigurationError.invalidDomain` if the text is not a domain name.
    public mutating func block(_ rawDomain: String) throws {
        let domain = try Self.normalized(rawDomain)
        // Keep block and allow mutually exclusive: the latest user decision wins.
        allowed.removeAll { $0 == domain }
        if !customBlocked.contains(domain) { customBlocked.append(domain) }
    }

    /// Always allows a domain and its subdomains (wins over every list). Removes it from the custom blocks.
    ///
    /// - Throws: `ConfigurationError.invalidDomain` if the text is not a domain name.
    public mutating func allow(_ rawDomain: String) throws {
        let domain = try Self.normalized(rawDomain)
        customBlocked.removeAll { $0 == domain }
        if !allowed.contains(domain) { allowed.append(domain) }
    }

    /// Removes a custom block. `domain` must match the stored (normalized) value exactly.
    public mutating func removeBlocked(_ domain: String) {
        customBlocked.removeAll { $0 == domain }
    }

    /// Removes an "always allow" rule. `domain` must match the stored (normalized) value exactly.
    public mutating func removeAllowed(_ domain: String) {
        allowed.removeAll { $0 == domain }
    }

    /// Adds a list entry or updates the counts of an existing one (keeping name, state and schedule).
    ///
    /// Updating a list must not undo the user's choices, so only the data that comes from the
    /// list content (counts and, when provided, the source) is replaced.
    ///
    /// - Throws: `ReservedListIDError` if the id starts with `"builtin."` (reserved for
    ///   `BuiltInDomainSet`); nothing is changed then.
    public mutating func upsertList(_ entry: ListConfiguration) throws {
        try Self.validateListID(entry.id)
        if let index = lists.firstIndex(where: { $0.id == entry.id }) {
            lists[index].domainCount = entry.domainCount
            lists[index].exceptionCount = entry.exceptionCount
            lists[index].source = entry.source ?? lists[index].source
        } else {
            lists.append(entry)
        }
    }

    /// Removes the list entry. The compiled files must be deleted separately
    /// (`SharedContainer.removeList(id:)`). Unknown ids are ignored.
    public mutating func removeList(_ id: String) {
        lists.removeAll { $0.id == id }
    }

    /// Enables or disables a list without uninstalling it.
    ///
    /// - Throws: `ConfigurationError.unknownList` if no list has this id.
    public mutating func setList(_ id: String, enabled: Bool) throws {
        guard let index = lists.firstIndex(where: { $0.id == id }) else { throw ConfigurationError.unknownList(id) }
        lists[index].isEnabled = enabled
    }

    /// Sets the time window in which a list is active; `nil` makes it always active.
    ///
    /// - Throws: `ConfigurationError.unknownList` if no list has this id.
    public mutating func setSchedule(_ schedule: Schedule?, forList id: String) throws {
        guard let index = lists.firstIndex(where: { $0.id == id }) else { throw ConfigurationError.unknownList(id) }
        lists[index].schedule = schedule
    }

    /// Sets a single resolver allowed queries are forwarded to: `upstreams` becomes `[host]`, so
    /// any fallback configured before is removed. Surrounding whitespace is trimmed.
    ///
    /// Only a basic sanity check is done here; an unreachable resolver shows up as forwarding
    /// failures in the event log and in `TunnelStatus.upstreamFailures`.
    ///
    /// - Throws: `ConfigurationError.invalidUpstream` if the value is empty or contains spaces.
    public mutating func setUpstreamDNS(_ host: String) throws {
        try setUpstreams([host])
    }

    /// Sets the resolvers allowed queries are forwarded to, in order: the primary first, then the
    /// fallbacks the tunnel switches to when the active one stops answering. Only these are ever
    /// contacted. Each entry is trimmed and checked like `setUpstreamDNS(_:)`; duplicates are
    /// removed (host names compared case-insensitively, the first occurrence kept).
    ///
    /// - Throws: `ConfigurationError.invalidUpstream` with the offending entry if one is empty or
    ///   contains spaces, or with `""` if the list is empty. Nothing is changed then.
    public mutating func setUpstreams(_ hosts: [String]) throws {
        guard !hosts.isEmpty else { throw ConfigurationError.invalidUpstream("") }
        for host in hosts {
            let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else {
                throw ConfigurationError.invalidUpstream(host)
            }
        }
        upstreams = Self.cleanedUpstreams(hosts)
    }

    /// Chooses what the client gets when the upstream does not answer in time: nothing
    /// (`.silence`) or a SERVFAIL (`.servfail`).
    public mutating func setDeadlineResponse(_ response: DeadlineResponse) {
        deadlineResponse = response
    }

    /// Enables or disables CNAME uncloaking (M1): a forwarded answer whose CNAME chain reaches a
    /// blocked name is replaced by the block answer.
    public mutating func setCNAMEUncloaking(_ enabled: Bool) {
        cnameUncloaking = enabled
    }

    /// Whether a built-in coverage set is enabled.
    public func isEnabled(_ set: BuiltInDomainSet) -> Bool {
        switch set {
        case .firefoxCanary: return blockFirefoxCanary
        case .dohResolvers: return blockKnownDoHResolvers
        case .privateRelay: return blockPrivateRelay
        }
    }

    /// Enables or disables a built-in coverage set (`blockFirefoxCanary`, `blockKnownDoHResolvers`,
    /// `blockPrivateRelay`).
    public mutating func setBuiltInSet(_ set: BuiltInDomainSet, enabled: Bool) {
        switch set {
        case .firefoxCanary: blockFirefoxCanary = enabled
        case .dohResolvers: blockKnownDoHResolvers = enabled
        case .privateRelay: blockPrivateRelay = enabled
        }
    }

    /// The enabled built-in coverage sets, in `BuiltInDomainSet.allCases` order.
    public var enabledBuiltInSets: [BuiltInDomainSet] {
        BuiltInDomainSet.allCases.filter { isEnabled($0) }
    }

    /// Rejects list ids that use the prefix reserved for the built-in sets (`"builtin."`).
    ///
    /// - Throws: `ReservedListIDError`.
    public static func validateListID(_ id: String) throws {
        if BuiltInDomainSet.isBuiltIn(id: id) { throw ReservedListIDError(id: id) }
    }

    private static func normalized(_ raw: String) throws -> String {
        guard let domain = DomainName.normalize(raw) else { throw ConfigurationError.invalidDomain(raw) }
        return domain
    }
}
