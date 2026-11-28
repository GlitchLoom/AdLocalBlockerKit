import Foundation

/// Why a name was blocked; recorded in events and statistics.
public enum BlockReason: Equatable, Sendable {
    /// Matched one of the user's custom block rules.
    case customRule
    /// Matched the list with the given identifier (`FilterSource.id`).
    case list(id: String)

    /// Stable string form: `"custom"` for custom rules, otherwise the list id.
    public var identifier: String {
        switch self {
        case .customRule: return "custom"
        case .list(let id): return id
        }
    }
}

/// Outcome of `DomainFilter.decide(_:at:)`.
public enum FilterDecision: Equatable, Sendable {
    /// No rule matches (also returned for names that cannot be normalized).
    case allow
    /// Explicitly allowed by the allowlist (wins over everything else).
    case allowlisted
    case block(BlockReason)
}

/// One blocklist as seen by the filter: its domains, its own exceptions and an optional schedule.
public struct FilterSource: Sendable {
    /// Identifier reported in `BlockReason.list(id:)`.
    public let id: String
    public let domains: CompactDomainSet
    /// The list's own exceptions (`@@` rules in AdGuard lists). They apply to this list only:
    /// they never cancel blocks from other lists or from custom rules.
    public let exceptions: CompactDomainSet
    /// When the list is enforced; `nil` means always active.
    public let schedule: Schedule?

    public init(id: String, domains: CompactDomainSet, exceptions: CompactDomainSet = .empty, schedule: Schedule? = nil) {
        self.id = id
        self.domains = domains
        self.exceptions = exceptions
        self.schedule = schedule
    }
}

/// Decides whether a DNS name must be blocked.
///
/// Priority: allowlist > custom rules > lists (in the given order, if active at that moment).
/// All matches include parent domains: an entry `ads.com` covers `x.ads.com` too.
/// A list's exception only cancels that list's blocks, so a later list can still block the
/// same name.
///
/// Immutable after construction (all stored properties are `let`), which is what makes the
/// `@unchecked Sendable` conformance safe. Rules change by building a new filter, not by
/// mutating this one.
public final class DomainFilter: @unchecked Sendable {
    public let allowed: CompactDomainSet
    public let customBlocked: CompactDomainSet
    public let sources: [FilterSource]
    /// Calendar (and time zone) used to evaluate schedules.
    private let calendar: Calendar

    /// A filter that allows everything.
    public static let empty = DomainFilter(allowed: .empty, customBlocked: .empty, sources: [])

    public init(allowed: CompactDomainSet, customBlocked: CompactDomainSet, sources: [FilterSource], calendar: Calendar = .current) {
        self.allowed = allowed
        self.customBlocked = customBlocked
        self.sources = sources
        self.calendar = calendar
    }

    /// Number of blocking entries (custom rules plus all lists, schedules ignored). Domains
    /// present in several lists are counted once per list; allowlist and exceptions are excluded.
    public var totalDomains: Int {
        sources.reduce(customBlocked.count) { $0 + $1.domains.count }
    }

    /// Returns the decision for `rawName` at `date`.
    ///
    /// Runs on the extension's hot path for every DNS query: it normalizes once, then performs
    /// allocation-free lookups, and stops at the first match.
    ///
    /// - Parameters:
    ///   - rawName: The name as received (any case, optional trailing dot).
    ///   - date: The moment used to evaluate list schedules.
    /// - Returns: `.allow` for names that `DomainName.normalize` rejects (IPs, dot-less names).
    public func decide(_ rawName: String, at date: Date = Date()) -> FilterDecision {
        guard let name = DomainName.normalize(rawName) else { return .allow }
        if allowed.matchesDomainOrParent(name) { return .allowlisted }
        if customBlocked.matchesDomainOrParent(name) { return .block(.customRule) }
        for source in sources {
            if let schedule = source.schedule, !schedule.isActive(at: date, calendar: calendar) { continue }
            if source.domains.matchesDomainOrParent(name), !source.exceptions.matchesDomainOrParent(name) {
                return .block(.list(id: source.id))
            }
        }
        return .allow
    }
}
