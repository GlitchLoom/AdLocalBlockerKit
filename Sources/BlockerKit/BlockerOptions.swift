import Foundation

/// Everything the SDK needs to know about the host app. Injected by the app, never hard-coded.
///
/// The same App Group must be enabled for both the app and its Packet Tunnel extension, and the
/// extension's Info.plist must contain the same `AppGroupIdentifier`.
///
/// ```swift
/// // Explicit values:
/// let options = BlockerOptions(appGroupIdentifier: "group.com.example.blocker",
///                              tunnelBundleIdentifier: "com.example.blocker.tunnel",
///                              vpnDisplayName: "Example Blocker",
///                              userAgent: "ExampleBlocker/1.0 (iOS)")
/// // Or read from the app's Info.plist:
/// let options = try BlockerOptions.fromMainBundle(vpnDisplayName: "Example Blocker")
/// ```
public struct BlockerOptions: Sendable, Equatable {
    /// App Group shared by the app and the Packet Tunnel extension.
    public var appGroupIdentifier: String
    /// Bundle identifier of the app's Packet Tunnel extension.
    public var tunnelBundleIdentifier: String
    /// Name shown in Settings › VPN.
    public var vpnDisplayName: String
    /// User-Agent used when downloading lists, so maintainers can identify and contact the app.
    public var userAgent: String

    public init(appGroupIdentifier: String, tunnelBundleIdentifier: String,
                vpnDisplayName: String, userAgent: String) {
        self.appGroupIdentifier = appGroupIdentifier
        self.tunnelBundleIdentifier = tunnelBundleIdentifier
        self.vpnDisplayName = vpnDisplayName
        self.userAgent = userAgent
    }

    /// Reads `AppGroupIdentifier` and `TunnelBundleIdentifier` from the main bundle's Info.plist.
    ///
    /// Keeping the identifiers in Info.plist (typically filled from build settings) lets the app
    /// and the extension share one source of truth.
    ///
    /// - Parameters:
    ///   - vpnDisplayName: Name shown in Settings › VPN.
    ///   - userAgent: User-Agent for list downloads. Defaults to `"<CFBundleName>/<version> (iOS)"`.
    /// - Returns: Options built from the Info.plist values.
    /// - Throws: `BlockerError.missingInfoKey` naming the first key that is missing or empty.
    public static func fromMainBundle(vpnDisplayName: String, userAgent: String? = nil) throws -> BlockerOptions {
        let info = Bundle.main.infoDictionary ?? [:]
        guard let group = info["AppGroupIdentifier"] as? String, !group.isEmpty else {
            throw BlockerError.missingInfoKey("AppGroupIdentifier")
        }
        guard let tunnel = info["TunnelBundleIdentifier"] as? String, !tunnel.isEmpty else {
            throw BlockerError.missingInfoKey("TunnelBundleIdentifier")
        }
        let name = info["CFBundleName"] as? String ?? "App"
        let version = info["CFBundleShortVersionString"] as? String ?? "0"
        return BlockerOptions(appGroupIdentifier: group, tunnelBundleIdentifier: tunnel,
                              vpnDisplayName: vpnDisplayName,
                              userAgent: userAgent ?? "\(name)/\(version) (iOS)")
    }
}

/// Integration errors: they point to a misconfigured target rather than a runtime condition.
public enum BlockerError: Error, Equatable, Sendable {
    /// A required Info.plist key is missing or empty. The associated value is the key name.
    case missingInfoKey(String)
    /// The App Group container cannot be opened: the identifier is empty or the app lacks the
    /// App Group entitlement. The associated value is the identifier that was used.
    case appGroupUnavailable(String)
}

/// State of the on-device VPN, independent from NetworkExtension types.
///
/// Mirrors `NEVPNStatus`, so the app never needs to import NetworkExtension.
public enum TunnelState: Sendable, Equatable {
    /// No VPN profile has been installed yet (or it was removed in Settings). The first
    /// `startProtection()` installs it.
    case notConfigured
    /// The profile exists but the tunnel is not running.
    case disconnected
    case connecting
    /// The tunnel is running and filtering DNS queries.
    case connected
    /// The tunnel is reconnecting, for example after a network change.
    case reasserting
    case disconnecting

    /// True while the filter is (or is about to be) active.
    public var isActive: Bool {
        self == .connecting || self == .connected || self == .reasserting
    }
}
