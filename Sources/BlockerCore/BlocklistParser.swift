import Foundation

/// Result of parsing one blocklist file.
///
/// Domains are already normalized (see `DomainName.normalize`) but **not** deduplicated or
/// sorted: `CompactDomainSet(domains:)` takes care of that when the list is compiled.
public struct ParsedBlocklist: Equatable {
    /// Domains the list wants blocked (each one also blocks its subdomains).
    public var blocked: [String] = []
    /// The list's own exceptions (`@@...` rules): domains this list must not block.
    ///
    /// They are list-specific by design: they only cancel blocks coming from the same list
    /// (see `FilterSource.exceptions`), never blocks from other lists or custom rules.
    public var allowed: [String] = []
    /// Lines that were not recognized or cannot be enforced at the DNS level
    /// (cosmetic rules, wildcards, regexes, options such as `$third-party`).
    /// Comments and blank lines are not counted.
    public var skippedLines: Int = 0
}

/// Parses the most common blocklist formats into plain domain names.
///
/// Supported syntaxes:
/// - hosts files (`0.0.0.0 domain`, `127.0.0.1 domain`, `:: domain`), possibly with several
///   domains per line;
/// - one domain per line;
/// - the DNS-relevant subset of AdBlock/AdGuard syntax: `||domain^`, `|domain^|`,
///   `||domain^$important`, `.domain^`, `://domain^` and `@@...` exceptions
///   (as used by the "AdGuard DNS filter" list).
///
/// Lines starting with `#`, `!` or `[` (comments and AdBlock headers such as `[Adblock Plus 2.0]`)
/// are ignored. Everything else that cannot be reduced to "block this whole domain" is counted
/// in `skippedLines`.
///
/// The parser is total: it never throws or crashes on malformed input, it only skips lines.
public enum BlocklistParser {
    /// Parses the full text of a list.
    ///
    /// - Parameter text: The list contents. Both `\n` and `\r\n` line endings are accepted.
    /// - Returns: Blocked domains and exceptions in file order (duplicates included), plus the
    ///   number of skipped lines.
    public static func parse(_ text: String) -> ParsedBlocklist {
        var result = ParsedBlocklist()

        for rawLine in text.split(whereSeparator: \.isNewline) {
            var line = Substring(rawLine)
            if line.first == "#" || line.first == "!" || line.first == "[" { continue }

            if let hash = line.firstIndex(of: "#") {
                // An inline comment only when preceded by whitespace; otherwise it is a
                // cosmetic rule (`example.com##.ad`) that cannot be enforced via DNS.
                let before = line[..<hash]
                guard let last = before.last, last == " " || last == "\t" else {
                    result.skippedLines += 1
                    continue
                }
                line = before
            }

            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }

            if isAdblockRule(trimmed) {
                switch adblockRule(Substring(trimmed)) {
                case .block(let domain): result.blocked.append(domain)
                case .exception(let domain): result.allowed.append(domain)
                case nil: result.skippedLines += 1
                }
                continue
            }

            // Hosts format: a sink address followed by one or more names. Names that do not
            // normalize (e.g. `0.0.0.0 0.0.0.0`, `localhost`) are dropped silently, without
            // counting the line as skipped.
            let tokens = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" })
            if tokens.count >= 2, isSinkAddress(tokens[0]) {
                for token in tokens.dropFirst() {
                    if let domain = DomainName.normalize(token) { result.blocked.append(domain) }
                }
                continue
            }
            if tokens.count == 1, let domain = DomainName.normalize(tokens[0]) {
                result.blocked.append(domain)
            } else {
                result.skippedLines += 1
            }
        }
        return result
    }

    private enum AdblockRule { case block(String), exception(String) }

    /// Cheap heuristic: does the line use AdBlock syntax (anchors, separators, options or
    /// exception markers) rather than the hosts / plain-domain formats?
    private static func isAdblockRule(_ line: String) -> Bool {
        line.hasPrefix("@@") || line.hasPrefix("|") || line.hasPrefix("://") || line.contains("^") || line.contains("$")
    }

    /// Reduces an AdBlock rule to a single domain, or returns `nil` when the rule cannot be
    /// expressed as a DNS block of a whole domain (wildcards, paths, regexes, unsupported options).
    ///
    /// The rule is stripped in this order: `@@` exception marker, `$options`, one leading anchor
    /// (`||`, `|`, `://` or `.`), then any trailing `^` / `|`. What remains must be a valid
    /// domain name.
    private static func adblockRule(_ line: Substring) -> AdblockRule? {
        var rule = line
        var isException = false
        if rule.hasPrefix("@@") {
            isException = true
            rule = rule.dropFirst(2)
        }
        if let dollar = rule.firstIndex(of: "$") {
            // `$important` only changes the priority between rules: for us it is a plain block.
            // Other options (`$third-party`, `$badfilter`, `$client`, ...) cannot be applied.
            guard rule[rule.index(after: dollar)...] == "important" else { return nil }
            rule = rule[..<dollar]
        }
        // Only the first matching anchor is removed; "||" is checked before "|" on purpose.
        for prefix in ["||", "|", "://", "."] where rule.hasPrefix(prefix) {
            rule = rule.dropFirst(prefix.count)
            break
        }
        while let last = rule.last, last == "^" || last == "|" {
            rule = rule.dropLast()
        }
        guard let domain = DomainName.normalize(rule) else { return nil }
        return isException ? .exception(domain) : .block(domain)
    }

    /// `true` when `token` looks like the address column of a hosts file: a dotted-quad IPv4
    /// address (`0.0.0.0`, `127.0.0.1`) or an IPv6 address made of hex digits and colons (`::`).
    /// The value itself is not checked: any address is treated as a sink.
    private static func isSinkAddress(_ token: Substring) -> Bool {
        if token.contains(":") { return token.allSatisfy { $0.isHexDigit || $0 == ":" } }
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
    }
}
