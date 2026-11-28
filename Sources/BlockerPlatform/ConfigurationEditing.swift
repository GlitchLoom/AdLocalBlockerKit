import Foundation
import BlockerCore

/// Errors thrown when editing a `FilterConfiguration`. The associated value is the input that
/// was rejected, so it can be shown back to the user.
public enum ConfigurationError: Error, Equatable, Sendable {
    /// The text is not a valid domain name.
    case invalidDomain(String)
    /// No installed list has this id.
    case unknownList(String)
    /// The upstream resolver is empty or contains spaces.
    case invalidUpstream(String)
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
    public mutating func upsertList(_ entry: ListConfiguration) {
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

    /// Sets the resolver allowed queries are forwarded to. Surrounding whitespace is trimmed.
    ///
    /// Only a basic sanity check is done here; an unreachable resolver shows up as forwarding
    /// failures in the event log and in `TunnelStatus.upstreamFailures`.
    ///
    /// - Throws: `ConfigurationError.invalidUpstream` if the value is empty or contains spaces.
    public mutating func setUpstreamDNS(_ host: String) throws {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(" ") else { throw ConfigurationError.invalidUpstream(host) }
        upstreamDNS = trimmed
    }

    private static func normalized(_ raw: String) throws -> String {
        guard let domain = DomainName.normalize(raw) else { throw ConfigurationError.invalidDomain(raw) }
        return domain
    }
}
