import Foundation
import BlockerCore

/// Files shared by the app and the extension in the App Group container.
///
/// ```
/// config.json            FilterConfiguration (written by the app, read by the extension)
/// lists/<id>.dset        compiled lists (written by the app, memory-mapped by the extension)
/// lists/<id>.allow.dset  the list's `@@` exceptions, only if it has any
/// status.json            TunnelStatus telemetry (written by the extension)
/// events.jsonl           QueryEvent log, one JSON object per line (written by the extension,
///                        trimmed above 1 MB to the newest ~512 KB)
/// ```
///
/// This layout is a contract between two processes that may run different SDK versions for a
/// while after an update, and the files outlive app updates. Keep file names stable and keep the
/// JSON models backward compatible (`decodeIfPresent` with defaults, see `Models.swift`).
///
/// Ownership avoids write conflicts: the app is the only writer of `config.json` and `lists/`,
/// the extension is the only writer of `status.json` and of new lines in `events.jsonl` (the app
/// may only delete the event log). Whole-file writes are atomic, so a reader never sees a
/// half-written configuration or status.
///
/// All methods are synchronous file I/O. The class holds no mutable state, hence
/// `@unchecked Sendable`; writers of a given file serialize themselves: the extension writes
/// `status.json` and `events.jsonl` only from `DNSTunnelCore`'s I/O queue (and reads
/// configuration and lists on its DNS queue); the app writes from the main actor and reads
/// status and events off the main actor. Readers in the other process are safe because
/// whole-file writes are atomic and event lines are only appended.
public final class SharedContainer: @unchecked Sendable {
    /// Root of the container. Exposed so tests can point the container at a temporary directory.
    public let baseURL: URL

    /// Creates a container rooted at an arbitrary directory (used by tests) and makes sure the
    /// `lists/` directory exists.
    public init(baseURL: URL) {
        self.baseURL = baseURL
        try? FileManager.default.createDirectory(at: listsDirectory, withIntermediateDirectories: true)
    }

    /// Creates a container for an App Group.
    ///
    /// Returns `nil` when the identifier is empty or the process lacks the App Group entitlement,
    /// which is the most common integration mistake.
    public convenience init?(appGroupIdentifier: String) {
        guard !appGroupIdentifier.isEmpty,
              let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier)
        else { return nil }
        self.init(baseURL: url)
    }

    public var configurationURL: URL { baseURL.appendingPathComponent("config.json") }
    public var listsDirectory: URL { baseURL.appendingPathComponent("lists", isDirectory: true) }
    public var statusURL: URL { baseURL.appendingPathComponent("status.json") }
    public var eventsURL: URL { baseURL.appendingPathComponent("events.jsonl") }

    /// File holding the compiled domains of a list.
    public func listURL(id: String) -> URL {
        listsDirectory.appendingPathComponent("\(id).dset")
    }

    /// File holding the compiled `@@` exceptions of a list. It exists only if the list has any.
    public func listExceptionsURL(id: String) -> URL {
        listsDirectory.appendingPathComponent("\(id).allow.dset")
    }

    // MARK: Configuration

    /// Reads `config.json`.
    ///
    /// - Returns: The saved configuration, or a default `FilterConfiguration()` when the file is
    ///   missing (first launch) or cannot be decoded. Never throws, so the extension always starts
    ///   with a usable configuration.
    public func loadConfiguration() -> FilterConfiguration {
        guard let data = try? Data(contentsOf: configurationURL),
              let config = try? JSONDecoder().decode(FilterConfiguration.self, from: data)
        else { return FilterConfiguration() }
        return config
    }

    /// Writes `config.json` atomically. Does not notify the extension: send
    /// `TunnelMessage.reload` afterwards.
    ///
    /// - Throws: Encoding or file-system errors.
    public func saveConfiguration(_ configuration: FilterConfiguration) throws {
        let encoder = JSONEncoder()
        // Sorted, pretty-printed keys keep the file stable and readable when inspecting a device container.
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(configuration).write(to: configurationURL, options: .atomic)
    }

    // MARK: Lists

    /// Writes the compiled files of a list, replacing any previous version.
    ///
    /// The configuration is not touched: add or update the matching `ListConfiguration` and save
    /// the configuration afterwards, otherwise the extension will not load the list.
    ///
    /// - Throws: File-system errors while writing.
    public func installList(id: String, domains: CompactDomainSet, exceptions: CompactDomainSet = .empty) throws {
        // Ids starting with "builtin." belong to the SDK's coverage sets (`ReservedListIDError`).
        try FilterConfiguration.validateListID(id)
        // An exceptions file is written only when needed; a stale one is deleted so a reinstalled
        // list never keeps the exceptions of its previous version.
        if exceptions.count > 0 {
            try exceptions.write(to: listExceptionsURL(id: id))
        } else {
            try? FileManager.default.removeItem(at: listExceptionsURL(id: id))
        }
        try domains.write(to: listURL(id: id))
    }

    /// Deletes the compiled files of a list. Missing files are ignored.
    public func removeList(id: String) {
        try? FileManager.default.removeItem(at: listURL(id: id))
        try? FileManager.default.removeItem(at: listExceptionsURL(id: id))
    }

    /// Builds the filter for a configuration: custom rules plus the enabled built-in coverage sets
    /// (`BuiltInDomainSet`, see `FilterConfiguration.enabledBuiltInSets`) plus every enabled list.
    ///
    /// The built-in sets come before the app's lists, so a name in both is reported with the
    /// built-in id; allowlist and custom rules still win over them (`DomainFilter` checks those
    /// first). The sets are tiny and built in memory once per process.
    ///
    /// List files are memory-mapped through `CompactDomainSet(contentsOf:)`, so loading even large
    /// lists costs little resident memory in the extension.
    ///
    /// - Returns: The filter and one human-readable message per list that could not be loaded.
    ///   Missing or corrupt lists are skipped rather than failing the whole reload, so the rest of
    ///   the protection keeps working.
    public func makeFilter(for configuration: FilterConfiguration) -> (filter: DomainFilter, errors: [String]) {
        var errors: [String] = []
        var sources: [FilterSource] = configuration.enabledBuiltInSets.map(\.filterSource)
        for list in configuration.lists where list.isEnabled {
            do {
                let set = try CompactDomainSet(contentsOf: listURL(id: list.id))
                let exceptionsURL = listExceptionsURL(id: list.id)
                let exceptions = FileManager.default.fileExists(atPath: exceptionsURL.path)
                    ? try CompactDomainSet(contentsOf: exceptionsURL) : .empty
                sources.append(FilterSource(id: list.id, domains: set, exceptions: exceptions, schedule: list.schedule))
            } catch {
                errors.append("Lista \(list.name): \(error)")
            }
        }
        // Custom rules are small, so they are built in memory instead of being stored as files.
        let filter = DomainFilter(
            allowed: CompactDomainSet(domains: configuration.allowed),
            customBlocked: CompactDomainSet(domains: configuration.customBlocked),
            sources: sources
        )
        return (filter, errors)
    }

    // MARK: Status

    /// Reads `status.json`.
    ///
    /// - Returns: The last status written by the extension, or `nil` if the tunnel has never run
    ///   or the file cannot be decoded.
    public func loadStatus() -> TunnelStatus? {
        guard let data = try? Data(contentsOf: statusURL) else { return nil }
        return try? JSONDecoder().decode(TunnelStatus.self, from: data)
    }

    /// Writes `status.json` atomically. Failures are ignored: telemetry must never disrupt filtering.
    public func saveStatus(_ status: TunnelStatus) {
        guard let data = try? JSONEncoder().encode(status) else { return }
        try? data.write(to: statusURL, options: .atomic)
    }

    // MARK: Events

    /// Size above which an append trims `events.jsonl` (1 MB): small enough for the extension's
    /// memory budget during a trim, large enough for a few thousand detailed events.
    package static let maxEventFileSize = 1024 * 1024
    /// Bytes kept by a trim (512 KB, newest whole lines). Half of `maxEventFileSize`, so a trim
    /// runs about once every 512 KB of new events instead of on every flush.
    package static let eventFileSizeAfterTrim = 512 * 1024

    /// The event log; see `EventLog` for the format and the trimming rule.
    var eventLog: EventLog {
        EventLog(url: eventsURL, maxSize: Self.maxEventFileSize, keepSize: Self.eventFileSizeAfterTrim)
    }

    /// Appends events to `events.jsonl`, one JSON object per line. When the file grows beyond
    /// 1 MB it is rewritten atomically with only its newest ~512 KB (whole lines).
    ///
    /// The extension calls this with batches (on every status flush, from its I/O queue) rather
    /// than per query, to limit disk writes. Failures are ignored: logging must never disrupt
    /// filtering.
    public func appendEvents(_ events: [QueryEvent]) {
        eventLog.append(events)
    }

    /// Reads the most recent events, newest first. Reads only the tail of the file.
    ///
    /// Lines that cannot be decoded (for example a line cut short by a crash) are skipped, so the
    /// result may hold fewer than `limit` events.
    ///
    /// - Parameter limit: Maximum number of lines to read from the end of the log.
    public func recentEvents(limit: Int) -> [QueryEvent] {
        eventLog.recent(limit: limit)
    }

    /// Incremental read: the events written after `cursor`, newest first.
    ///
    /// Pass `nil` the first time, then the cursor returned by the previous call. When the cursor
    /// is `nil` or no longer matches the file (trimmed, cleared, recreated), the newest `limit`
    /// events are returned with `reset == true`: replace what you hold. Otherwise only the new
    /// complete lines are read (`reset == false`): prepend them. A line still being written is
    /// returned by a later call. Safe to call from any thread.
    public func readEvents(after cursor: EventLogCursor?, limit: Int)
        -> (events: [QueryEvent], cursor: EventLogCursor, reset: Bool) {
        eventLog.read(after: cursor, limit: limit)
    }

    /// Deletes the event log. The extension recreates it with its next batch.
    public func clearEvents() {
        eventLog.clear()
    }
}
