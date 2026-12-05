import Foundation
import Combine
import BlockerStorage

/// The single entry point of the SDK for the app.
///
/// The app injects options and lists; the SDK handles the VPN profile, rules, list compilation,
/// storage shared with the extension and telemetry. Observable from SwiftUI.
///
/// ```swift
/// let blocker = try BlockerClient(options: .fromMainBundle(vpnDisplayName: "Example Blocker"))
/// try await blocker.loadTunnel()          // at launch; never prompts
/// blocker.startAutoRefresh()              // while the UI is visible
///
/// // On user actions:
/// try await blocker.startProtection()     // asks to add the VPN configuration the first time
/// try blocker.blockDomain("ads.example.com")
/// ```
///
/// Threading: the class is `@MainActor`; call it from the main actor and observe its
/// `@Published` properties from SwiftUI. Heavy work (list compilation, reading and decoding the
/// telemetry files in `refresh()`) runs off the main actor; only the results are published on it.
///
/// Every configuration change follows the same path: the edit is applied to a copy of
/// `configuration`, `revision` is incremented, `config.json` is written atomically to the App
/// Group, `configuration` is published and, if the tunnel is connected, the extension is asked to
/// reload. If the edit or the save throws, nothing is published and the extension is not
/// notified. When the tunnel is not running, the change is picked up at its next start.
@MainActor
public final class BlockerClient: ObservableObject {
    /// The current filtering configuration (rules, lists, settings), as last saved to the App
    /// Group. Read-only: change it through the methods of this class.
    @Published public private(set) var configuration: FilterConfiguration
    /// State of the VPN, updated live from system notifications once `loadTunnel()` or
    /// `startProtection()` has found or created the profile.
    @Published public private(set) var tunnelState: TunnelState = .notConfigured
    /// Whether iOS restarts the tunnel automatically (VPN On Demand).
    @Published public private(set) var isOnDemandEnabled = false
    /// Telemetry written by the extension (memory, counters). `nil` until the tunnel has run once.
    /// Updated by `refresh()`.
    @Published public private(set) var extensionStatus: TunnelStatus?
    /// Most recent queries first, at most `recentEventsLimit`. Updated by `refresh()`.
    @Published public private(set) var recentEvents: [QueryEvent] = []

    /// The options the client was created with.
    public let options: BlockerOptions
    /// Maximum number of events kept in `recentEvents`. Larger values cost more memory and a
    /// longer first read (decoding runs off the main actor). A new value applies from the next
    /// refresh, which then rereads the tail of the log.
    public var recentEventsLimit = 1000

    private let container: SharedContainer
    private let tunnel: TunnelController
    private let downloader: ListDownloader
    private var refreshTimer: Timer?
    /// Events shown and the event-log cursor, so a refresh reads only new lines.
    private var eventFeed = RecentEventsFeed()
    /// The refresh in progress, if any. At most one runs at a time.
    private var refreshTask: Task<Void, Never>?
    /// Set when `refresh()` is called while a refresh is running: it runs once more afterwards.
    private var refreshRequested = false
    /// Incremented by `clearEvents()`: a read started before it is discarded.
    private var eventsGeneration = 0
    /// For tests: runs off the main actor after each refresh has read the files, before the
    /// result is published.
    var afterRefreshRead: (@Sendable () -> Void)?

    /// Opens the App Group, loads the saved configuration and the latest telemetry.
    ///
    /// Does not touch the VPN: call `loadTunnel()` afterwards to read the profile state.
    ///
    /// - Parameter options: The app's identifiers and names.
    /// - Throws: `BlockerError.appGroupUnavailable` if the App Group cannot be opened (empty
    ///   identifier or missing entitlement).
    /// The status is available right after `init`; `recentEvents` is filled by a refresh started
    /// here, off the main actor (await `refreshNow()` to wait for it).
    public convenience init(options: BlockerOptions) throws {
        guard let container = SharedContainer(appGroupIdentifier: options.appGroupIdentifier) else {
            throw BlockerError.appGroupUnavailable(options.appGroupIdentifier)
        }
        self.init(options: options, container: container)
    }

    /// Internal so tests can point the client at a temporary directory (no App Group on macOS).
    init(options: BlockerOptions, container: SharedContainer) {
        self.options = options
        self.container = container
        self.configuration = container.loadConfiguration()
        self.tunnel = TunnelController(providerBundleIdentifier: options.tunnelBundleIdentifier,
                                       displayName: options.vpnDisplayName)
        self.downloader = ListDownloader(userAgent: options.userAgent)
        tunnel.onStateChange = { [weak self] state in self?.tunnelState = state }
        // One small JSON file: read synchronously so the status is there from the start.
        self.extensionStatus = container.loadStatus()
        refresh()
    }

    // MARK: - Protection (VPN)

    /// Reads the existing VPN profile. Call it at launch; it never prompts the user.
    ///
    /// Updates `tunnelState` (`.notConfigured` if there is no profile for this app's extension)
    /// and `isOnDemandEnabled`, and starts observing state changes.
    ///
    /// - Throws: Errors from loading the VPN preferences.
    public func loadTunnel() async throws {
        tunnelState = try await tunnel.load()
        isOnDemandEnabled = tunnel.isOnDemandEnabled
    }

    /// Starts filtering. The first time, iOS asks the user to add the VPN configuration.
    ///
    /// Creates or updates the VPN profile (keeping the current On Demand setting) and starts the
    /// tunnel. The call returns once the start is requested; follow `tunnelState` for the outcome.
    ///
    /// - Throws: Errors from saving the VPN profile (including the user declining the permission
    ///   prompt) or from starting the tunnel.
    public func startProtection() async throws {
        try await tunnel.start(onDemand: isOnDemandEnabled)
    }

    /// Stops filtering.
    ///
    /// If On Demand is enabled it is turned off first and the profile is saved, otherwise iOS
    /// would restart the tunnel right away; `isOnDemandEnabled` is updated accordingly. Does
    /// nothing if no profile has been loaded or created yet.
    ///
    /// - Throws: Errors from saving the VPN profile.
    public func stopProtection() async throws {
        try await tunnel.stop()
        isOnDemandEnabled = tunnel.isOnDemandEnabled
    }

    /// When enabled, iOS restarts the filter automatically (e.g. after a reboot).
    ///
    /// If the profile already exists it is saved immediately; otherwise the choice is remembered
    /// and applied by the next `startProtection()`. Does not start or stop the tunnel by itself.
    ///
    /// - Throws: Errors from saving the VPN profile.
    public func setOnDemand(_ enabled: Bool) async throws {
        try await tunnel.setOnDemand(enabled)
        isOnDemandEnabled = tunnel.isOnDemandEnabled
    }

    // MARK: - Custom rules
    //
    // Each method saves the configuration and asks the running extension to reload. Rules apply
    // to the domain and all its subdomains; "allow" wins over every block. Input is normalized
    // (lowercased, trailing dot removed). Throws `ConfigurationError.invalidDomain` for invalid
    // input, or a file error if the configuration cannot be saved.

    /// Blocks a domain and its subdomains, removing any "always allow" rule for it.
    public func blockDomain(_ domain: String) throws { try commit { try $0.block(domain) } }
    /// Always allows a domain and its subdomains, overriding lists and removing any custom block for it.
    public func allowDomain(_ domain: String) throws { try commit { try $0.allow(domain) } }
    /// Removes a custom block. Pass the value as stored in `configuration.customBlocked`.
    public func removeBlockedDomain(_ domain: String) throws { try commit { $0.removeBlocked(domain) } }
    /// Removes an "always allow" rule. Pass the value as stored in `configuration.allowed`.
    public func removeAllowedDomain(_ domain: String) throws { try commit { $0.removeAllowed(domain) } }

    // MARK: - Lists (injected by the app)

    /// The installed list with this id, if any.
    public func list(id: String) -> ListConfiguration? { configuration.list(id: id) }

    /// Installs (or replaces) a list from its text, in any supported format.
    ///
    /// Supported formats: hosts files, plain domain lists, AdBlock/AdGuard DNS syntax (`||domain^`,
    /// `@@` exceptions). Compilation runs on a background task; the compiled files are then written
    /// to the App Group, the configuration is saved and the extension reloads.
    ///
    /// Reinstalling an existing id replaces its content but keeps the user's name, enabled state
    /// and schedule.
    ///
    /// ```swift
    /// let list = try await blocker.installList(id: "ads", name: "Ads", text: hostsFileText)
    /// print(list.domainCount)
    /// ```
    ///
    /// - Parameters:
    ///   - id: Stable identifier; a random UUID by default. Must not start with `"builtin."`
    ///     (reserved for `BuiltInDomainSet`).
    ///   - name: Display name, used only when the list is new.
    ///   - text: The list content.
    ///   - source: Where the list came from (a URL string, `"bundle"`, …), stored for display and updates.
    /// - Returns: The saved list entry, with domain and exception counts.
    /// - Throws: `ReservedListIDError` for an id starting with `"builtin."` (nothing is compiled
    ///   or written), file-system errors while writing the list or the configuration.
    @discardableResult
    public func installList(id: String = UUID().uuidString, name: String, text: String,
                            source: String? = nil) async throws -> ListConfiguration {
        try FilterConfiguration.validateListID(id)
        let compiled = await Task.detached(priority: .userInitiated) { ListCompiler.compile(text) }.value
        return try install(compiled, id: id, name: name, source: source)
    }

    /// Downloads a list directly from its source (HTTPS only) and installs it.
    ///
    /// The request goes only to `url`, with `options.userAgent`. See
    /// `installList(id:name:text:source:)` for what happens after the download.
    ///
    /// - Returns: The saved list entry; its `source` is the URL.
    /// - Throws: `ReservedListIDError` for an id starting with `"builtin."` (before any download),
    ///   `ListDownloadError` (`insecureURL`, `httpStatus`, `emptyResponse` also for bodies above
    ///   the size limit), `URLError` for network failures, or file-system errors.
    @discardableResult
    public func installList(id: String = UUID().uuidString, name: String, from url: URL) async throws -> ListConfiguration {
        try FilterConfiguration.validateListID(id)
        let text = try await downloader.download(url)
        return try await installList(id: id, name: name, text: text, source: url.absoluteString)
    }

    /// Installs a list shipped with the app (e.g. from the bundle) only if it is not installed yet.
    ///
    /// Safe to call at every launch: once installed, the list (and the user's changes to it) is
    /// left alone. The list's `source` is `"bundle"`.
    ///
    /// - Throws: Errors reading the file (it must be UTF-8) or writing the list.
    public func installListIfMissing(id: String, name: String, contentsOf fileURL: URL) async throws {
        guard configuration.list(id: id) == nil else { return }
        let text = try String(contentsOf: fileURL, encoding: .utf8)
        try await installList(id: id, name: name, text: text, source: "bundle")
    }

    /// Artificial list to measure the extension's memory. Diagnostics only.
    ///
    /// Installs `count` generated domains under a new random id, named `"Synthetic <count>"`.
    /// Remove it with `removeList(_:)` when done.
    @discardableResult
    public func installSyntheticList(count: Int) async throws -> ListConfiguration {
        let compiled = await Task.detached(priority: .userInitiated) { ListCompiler.synthetic(count: count) }.value
        return try install(compiled, id: UUID().uuidString, name: "Synthetic \(count)", source: nil)
    }

    /// Enables or disables a list without uninstalling it. Disabled lists are not loaded by the
    /// extension, so they cost no memory there.
    ///
    /// - Throws: `ConfigurationError.unknownList`, or a file error if saving fails.
    public func setList(_ id: String, enabled: Bool) throws { try commit { try $0.setList(id, enabled: enabled) } }

    /// Restricts a list to a daily time window. `nil` = always active.
    ///
    /// ```swift
    /// // Active from 22:00 to 08:00 (windows may cross midnight).
    /// try blocker.setSchedule(Schedule(startMinute: 22 * 60, endMinute: 8 * 60), forList: "social")
    /// ```
    ///
    /// - Throws: `ConfigurationError.unknownList`, or a file error if saving fails.
    public func setSchedule(_ schedule: Schedule?, forList id: String) throws {
        try commit { try $0.setSchedule(schedule, forList: id) }
    }

    /// Uninstalls a list: removes it from the configuration, then deletes its compiled files.
    ///
    /// The configuration is saved first so the extension never looks for files that are gone.
    ///
    /// - Throws: A file error if the configuration cannot be saved (the files are then kept).
    public func removeList(_ id: String) throws {
        try commit { $0.removeList(id) }
        container.removeList(id: id)
    }

    // MARK: - Settings

    /// Chooses how blocked queries are answered (null IP or NXDOMAIN).
    public func setResponseMode(_ mode: BlockResponseMode) throws { try commit { $0.responseMode = mode } }
    /// Sets a single resolver allowed queries are forwarded to (plain DNS over UDP/53), e.g.
    /// `"9.9.9.9"`. Replaces the whole list: fallbacks set with `setUpstreams(_:)` are removed.
    ///
    /// - Throws: `ConfigurationError.invalidUpstream` if empty or containing spaces.
    public func setUpstreamDNS(_ host: String) throws { try commit { try $0.setUpstreamDNS(host) } }
    /// Sets the resolvers allowed queries are forwarded to, in order: the primary first, then
    /// fallbacks the tunnel switches to when the active one stops answering (3 failed queries in
    /// a row), returning to the primary once a probe shows it answers again (at most every 30 s).
    ///
    /// Only these resolvers are ever contacted: the SDK has no fallback of its own, and with a
    /// single entry nothing is sent anywhere else. Offering a fallback is the app's (or the
    /// user's) choice; a second address of the same provider keeps the same privacy policy:
    ///
    /// ```swift
    /// try blocker.setUpstreams(["1.1.1.1", "1.0.0.1"])           // Cloudflare
    /// try blocker.setUpstreams(["9.9.9.9", "149.112.112.112"])   // Quad9
    /// ```
    ///
    /// Entries are trimmed; duplicates are removed. Read the list back from
    /// `configuration.upstreams`; `extensionStatus?.activeUpstream` tells which one is in use.
    ///
    /// - Throws: `ConfigurationError.invalidUpstream` with the offending entry if one is empty or
    ///   contains spaces, or with `""` for an empty list.
    public func setUpstreams(_ hosts: [String]) throws { try commit { try $0.setUpstreams(hosts) } }
    /// When enabled, allowed queries are logged too, not only blocks and failures. Logs stay on
    /// the device.
    public func setLogAllQueries(_ enabled: Bool) throws { try commit { $0.logAllQueries = enabled } }
    /// Chooses what an app gets when the resolver does not answer in time (after the tunnel's
    /// own retransmissions) or cannot be reached: nothing (`.silence`, the default: the system
    /// resolver retries after about a second) or an immediate SERVFAIL (`.servfail`: apps fail
    /// fast, but the system may cache the failure for a short while).
    public func setDeadlineResponse(_ response: DeadlineResponse) throws {
        try commit { $0.setDeadlineResponse(response) }
    }

    // MARK: - Coverage

    /// CNAME uncloaking (on by default): when the resolver's answer for an allowed name is an
    /// alias (CNAME) of a blocked name, as trackers disguised under a site's own subdomain do,
    /// the app gets the block answer instead. Uses only the answer already received. An "always
    /// allow" rule for the queried name still wins. Such blocks are logged with
    /// `QueryEvent.cnameTarget` and counted in `TunnelStatus.blockedViaCNAME`.
    public func setCNAMEUncloaking(_ enabled: Bool) throws { try commit { $0.setCNAMEUncloaking(enabled) } }

    /// Enables or disables one of the SDK's built-in coverage sets. Their blocks are always
    /// answered with NXDOMAIN, whatever `responseMode`, and reported with the set's id as
    /// `QueryEvent.reason` (map it with `BuiltInDomainSet(listID:)`). "Always allow" and custom
    /// rules still win over them.
    ///
    /// - `.firefoxCanary` (on by default): Firefox's signal to keep using the system DNS. Harmless.
    /// - `.dohResolvers` (off by default): host names of public DNS-over-HTTPS resolvers, so apps
    ///   that resolve names on their own fall back to the system DNS. **Can break apps that
    ///   require their own DNS**: offer it as an explicit option.
    /// - `.privateRelay` (off by default): disables iCloud Private Relay so Safari's DNS passes
    ///   through the filter. **It removes a privacy protection from the user**: enable it only on
    ///   the user's explicit, informed choice, never by default.
    public func setBuiltInSet(_ set: BuiltInDomainSet, enabled: Bool) throws {
        try commit { $0.setBuiltInSet(set, enabled: enabled) }
    }

    // MARK: - Telemetry

    /// Reloads extension status and query log from the App Group, without blocking the caller.
    ///
    /// Files are read and decoded off the main actor; `extensionStatus` and `recentEvents` are
    /// then published on it. Only the events written since the previous refresh are read (a
    /// cursor on the log); after a trim or a clear the newest `recentEventsLimit` are read again.
    /// Calls made while a refresh is running are coalesced into one more refresh afterwards, so
    /// a timer can never stack reads. Await `refreshNow()` to know when the result is published.
    public func refresh() {
        if refreshTask != nil {
            refreshRequested = true
            return
        }
        refreshTask = Task { [weak self] in await self?.runRefreshes() }
    }

    /// Same as `refresh()`, returning once the result (including any refresh requested
    /// meanwhile) has been published.
    public func refreshNow() async {
        refresh()
        await refreshTask?.value
    }
    /// Calls `refresh()` periodically while the app is visible.
    ///
    /// Replaces any previous timer. Call `stopAutoRefresh()` when the UI goes to the background,
    /// to avoid needless file reads.
    ///
    /// - Parameter interval: Seconds between refreshes. The extension writes its status about every
    ///   3 seconds, so shorter intervals bring little.
    public func startAutoRefresh(every interval: TimeInterval = 2) {
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    /// Stops the timer started by `startAutoRefresh(every:)`.
    public func stopAutoRefresh() {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    /// Deletes the query log from the App Group, empties `recentEvents` and refreshes. Counters
    /// in `extensionStatus` are not reset. A refresh already reading when this is called has its
    /// events discarded.
    public func clearEvents() {
        container.clearEvents()
        eventsGeneration += 1
        eventFeed = RecentEventsFeed()
        if !recentEvents.isEmpty { recentEvents = [] }
        refresh()
    }

    // MARK: - Private

    /// Runs refreshes until no new one was requested. On the main actor except for the read.
    private func runRefreshes() async {
        repeat {
            refreshRequested = false
            let generation = eventsGeneration
            let limit = max(0, recentEventsLimit)
            let cursor = eventFeed.cursor(forLimit: limit)
            let container = container
            let afterRead = afterRefreshRead
            let (status, read) = await Task.detached(priority: .utility) {
                let result = (container.loadStatus(), container.readEvents(after: cursor, limit: limit))
                afterRead?()
                return result
            }.value
            if status != extensionStatus { extensionStatus = status }
            // `clearEvents()` ran during the read: its result describes a deleted log.
            guard generation == eventsGeneration else {
                refreshRequested = true
                continue
            }
            if eventFeed.apply(read.events, cursor: read.cursor, reset: read.reset, limit: limit) {
                recentEvents = eventFeed.events
            }
        } while refreshRequested
        refreshTask = nil
    }

    private func install(_ compiled: CompiledList, id: String, name: String, source: String?) throws -> ListConfiguration {
        // Files first, then the configuration: the extension only looks for lists the
        // configuration mentions, so it never sees an entry without its files.
        try container.install(compiled, id: id)
        let entry = ListConfiguration(id: id, name: name, domainCount: compiled.domains.count,
                                      exceptionCount: compiled.exceptions.count, source: source)
        try commit { try $0.upsertList(entry) }
        // Return the merged entry: for an existing id, upsert kept the user's name and state.
        return configuration.list(id: id) ?? entry
    }

    /// Applies a change, saves it for the extension and asks the extension to reload.
    ///
    /// The edit is applied to a copy and published only after a successful save, so a failure
    /// leaves `configuration` and the file in agreement.
    private func commit(_ change: (inout FilterConfiguration) throws -> Void) throws {
        var updated = configuration
        try change(&updated)
        updated.revision += 1
        try container.saveConfiguration(updated)
        configuration = updated
        tunnel.sendReload()
    }
}
