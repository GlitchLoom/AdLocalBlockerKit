import Foundation

/// Small, fixed domain sets shipped with the SDK to close coverage gaps that no downloaded list
/// handles (see `docs/tunnel-performance.md`, mitigations M3–M5).
///
/// Each set is meant to be added to the filter as a `FilterSource` whose `id` is `rawValue`, so a
/// block is reported as `BlockReason.list(id: rawValue)`. All ids start with `idPrefix`
/// (`"builtin."`), a prefix reserved for these sets: lists supplied by apps must not use it.
///
/// Matching follows `CompactDomainSet` semantics: an entry also covers all its subdomains
/// (`cloudflare-dns.com` matches `x.cloudflare-dns.com`).
///
/// Whether a set is enabled, and its defaults, are decided by the upper layers; this type only
/// describes the content.
public enum BuiltInDomainSet: String, CaseIterable, Sendable {
    /// Firefox's DoH canary domain (M3). Answering it with NXDOMAIN tells Firefox to keep using
    /// the system resolver instead of its own DNS over HTTPS. Harmless; on iOS it has almost no
    /// effect because browsers use WebKit and the system resolver.
    case firefoxCanary = "builtin.firefox-canary"

    /// Hostnames of well-known public DNS-over-HTTPS resolvers (M4). Blocking them forces apps
    /// and SDKs that resolve names on their own back to the system resolver, and therefore through
    /// the filter. Hostnames only, no IP literals: apps that connect to resolver IPs directly are
    /// not covered. Because subdomains match too and some of these names also serve plain web
    /// content, enabling it **can break apps** that require their own DNS: opt-in only.
    case dohResolvers = "builtin.doh-resolvers"

    /// iCloud Private Relay entry points (M5). Answering them with NXDOMAIN is the method Apple
    /// documents for networks that need to disable Private Relay; devices then resolve through
    /// the system resolver. It removes a privacy protection from the user: never on by default.
    case privateRelay = "builtin.private-relay"

    /// Prefix reserved for the ids of built-in sets.
    public static let idPrefix = "builtin."

    /// The set whose id is `listID`, or `nil` when `listID` is not a built-in set id.
    public init?(listID: String) {
        self.init(rawValue: listID)
    }

    /// `true` when `id` uses the reserved built-in prefix (including ids of sets added by newer
    /// SDK versions that this version does not know).
    public static func isBuiltIn(id: String) -> Bool {
        id.hasPrefix(idPrefix)
    }

    /// The stable identifier, used as `FilterSource.id` and reported in `BlockReason.list(id:)`.
    public var id: String { rawValue }

    /// The domain names of the set, normalized (lowercase, no trailing dot).
    public var domainNames: [String] {
        switch self {
        case .firefoxCanary:
            return ["use-application-dns.net"]
        case .dohResolvers:
            return [
                // Google Public DNS
                "dns.google", "dns.google.com",
                // Cloudflare (1.1.1.1)
                "cloudflare-dns.com", "mozilla.cloudflare-dns.com", "chrome.cloudflare-dns.com",
                "one.one.one.one", "1dot1dot1dot1.cloudflare-dns.com",
                // Quad9
                "dns.quad9.net", "dns9.quad9.net", "dns10.quad9.net", "dns11.quad9.net",
                // Cisco OpenDNS
                "doh.opendns.com", "doh.familyshield.opendns.com",
                // AdGuard DNS
                "dns.adguard-dns.com", "dns.adguard.com",
                // NextDNS
                "dns.nextdns.io",
                // CleanBrowsing
                "doh.cleanbrowsing.org",
                // Mullvad
                "dns.mullvad.net", "doh.mullvad.net",
            ]
        case .privateRelay:
            return ["mask.icloud.com", "mask-h2.icloud.com"]
        }
    }

    /// The set as a `CompactDomainSet`, built once per case on first use and then shared.
    public var domains: CompactDomainSet {
        switch self {
        case .firefoxCanary: return Self.firefoxCanarySet
        case .dohResolvers: return Self.dohResolversSet
        case .privateRelay: return Self.privateRelaySet
        }
    }

    /// A short English description, suitable for settings screens and logs.
    public var summary: String {
        switch self {
        case .firefoxCanary:
            return "Firefox DoH canary: tells Firefox to use the system DNS instead of its own DNS over HTTPS."
        case .dohResolvers:
            return "Known public DNS-over-HTTPS resolvers: forces apps back to the system DNS. May break apps that require their own DNS."
        case .privateRelay:
            return "iCloud Private Relay: disables Apple's relay so its DNS passes through the filter. Removes a privacy protection."
        }
    }

    /// A `FilterSource` for this set, with `id` equal to `rawValue`.
    public var filterSource: FilterSource {
        FilterSource(id: rawValue, domains: domains)
    }

    // Static stored properties are initialized lazily and thread-safely.
    private static let firefoxCanarySet = CompactDomainSet(domains: BuiltInDomainSet.firefoxCanary.domainNames)
    private static let dohResolversSet = CompactDomainSet(domains: BuiltInDomainSet.dohResolvers.domainNames)
    private static let privateRelaySet = CompactDomainSet(domains: BuiltInDomainSet.privateRelay.domainNames)
}
