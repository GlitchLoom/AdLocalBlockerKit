import Foundation
import BlockerCore

/// A blocklist ready to be installed in the App Group.
public struct CompiledList: Sendable {
    /// Domains blocked by the list (each also blocks its subdomains).
    public let domains: CompactDomainSet
    /// The list's own `@@` exceptions.
    public let exceptions: CompactDomainSet
    /// Lines that were neither comments nor understood as DNS rules (e.g. cosmetic `##` rules).
    /// Useful to tell the user that part of a list does not apply to DNS filtering.
    public let skippedLines: Int

    public init(domains: CompactDomainSet, exceptions: CompactDomainSet = .empty, skippedLines: Int = 0) {
        self.domains = domains
        self.exceptions = exceptions
        self.skippedLines = skippedLines
    }
}

/// Turns list text into compact, memory-mappable sets. Runs in the app, never in the extension:
/// compiling needs far more memory than loading the result.
public enum ListCompiler {
    /// Parses and compiles a list in any supported format (hosts, plain domains, AdBlock/AdGuard DNS syntax).
    /// CPU-heavy for large lists: call it off the main thread.
    public static func compile(_ text: String) -> CompiledList {
        let parsed = BlocklistParser.parse(text)
        return CompiledList(domains: CompactDomainSet(domains: parsed.blocked),
                            exceptions: CompactDomainSet(domains: parsed.allowed),
                            skippedLines: parsed.skippedLines)
    }

    /// Artificial list used to measure the extension's memory and load times.
    ///
    /// - Parameter count: Number of domains; negative values produce an empty list.
    public static func synthetic(count: Int) -> CompiledList {
        // Mixing in a multiplicative hash and a spread of parent domains makes the names look less
        // sequential, so the measurement is closer to a real list than "1.test, 2.test, …".
        CompiledList(domains: CompactDomainSet(domains: (0..<max(0, count)).lazy.map { i in
            "h\(String(i, radix: 36))-\(String(i &* 2_654_435_761 % 1_000_003, radix: 36)).synthetic\(i % 997).test"
        }))
    }
}

/// Errors thrown by `ListDownloader.download(_:)`.
public enum ListDownloadError: Error, Equatable, Sendable {
    /// The URL is not HTTPS. Plain HTTP is refused so a list cannot be tampered with in transit.
    case insecureURL
    /// The server answered with a non-2xx status code.
    case httpStatus(Int)
    /// The body was empty or larger than `ListDownloader.maximumSize`.
    case emptyResponse
}

/// Downloads a list from its original source. Runs in the app, never in the network extension.
/// Conditional requests (ETag / If-Modified-Since) are planned: see docs/list-updates.md.
///
/// The only network traffic is the request to the URL the app asks for; the `User-Agent` comes
/// from `BlockerOptions` so list maintainers can identify the app.
public struct ListDownloader: Sendable {
    public let userAgent: String
    /// Largest accepted body, in bytes (50 MB by default). Protects the app from a runaway
    /// or wrong URL.
    public let maximumSize: Int

    public init(userAgent: String, maximumSize: Int = 50 * 1024 * 1024) {
        self.userAgent = userAgent
        self.maximumSize = maximumSize
    }

    /// Fetches the list text.
    ///
    /// The local HTTP cache is bypassed so every call gets the current version of the list.
    /// Bodies are decoded as UTF-8, replacing invalid bytes.
    ///
    /// - Parameter url: An `https` URL.
    /// - Returns: The list text, ready for `ListCompiler.compile(_:)`.
    /// - Throws: `ListDownloadError`, or a `URLError` for transport failures.
    public func download(_ url: URL) async throws -> String {
        guard url.scheme?.lowercased() == "https" else { throw ListDownloadError.insecureURL }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw ListDownloadError.httpStatus(http.statusCode)
        }
        guard !data.isEmpty, data.count <= maximumSize else { throw ListDownloadError.emptyResponse }
        return String(decoding: data, as: UTF8.self)
    }
}

extension SharedContainer {
    /// Writes a compiled list to `lists/<id>.dset` (and its exceptions, if any). The configuration
    /// is not updated: see `installList(id:domains:exceptions:)`.
    ///
    /// - Throws: File-system errors while writing.
    public func install(_ list: CompiledList, id: String) throws {
        try installList(id: id, domains: list.domains, exceptions: list.exceptions)
    }
}

/// Messages from the app to the network extension, sent as UTF-8 data through
/// `NETunnelProviderSession.sendProviderMessage`.
public enum TunnelMessage {
    /// Reload `config.json` and the list files. Sent after every configuration change.
    public static let reload = "reload"
}
