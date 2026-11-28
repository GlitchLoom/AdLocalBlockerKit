import Foundation
@preconcurrency import NetworkExtension
import BlockerPlatform

/// Manages the VPN profile (`NETunnelProviderManager`) on behalf of the app.
///
/// Internal: it keeps NetworkExtension types out of BlockerKit's public API. `BlockerClient`
/// wraps it and republishes its state as `TunnelState`. All members run on the main actor.
@MainActor
final class TunnelController {
    /// Called on the main actor whenever the connection status changes, and once each time a
    /// manager starts being observed.
    var onStateChange: ((TunnelState) -> Void)?
    /// Last known On Demand setting. Kept even without a profile, so the choice can be applied
    /// when the profile is first created.
    private(set) var isOnDemandEnabled = false

    private let providerBundleIdentifier: String
    private let displayName: String
    private var manager: NETunnelProviderManager?
    private var observer: NSObjectProtocol?

    init(providerBundleIdentifier: String, displayName: String) {
        self.providerBundleIdentifier = providerBundleIdentifier
        self.displayName = displayName
    }

    /// Loads the existing profile, if any. Never prompts the user.
    ///
    /// An app may own several VPN profiles; the one whose provider bundle identifier matches this
    /// app's extension is used.
    ///
    /// - Returns: The current state, `.notConfigured` when no matching profile exists.
    func load() async throws -> TunnelState {
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        manager = managers.first { manager in
            (manager.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == providerBundleIdentifier
        }
        guard let manager else { return .notConfigured }
        isOnDemandEnabled = manager.isOnDemandEnabled
        observe(manager)
        return TunnelState(manager.connection.status)
    }

    /// Creates or updates the profile and starts the tunnel. The first time, iOS asks the user
    /// to allow the VPN configuration.
    func start(onDemand: Bool) async throws {
        let manager = try await save(onDemand: onDemand)
        try manager.connection.startVPNTunnel()
    }

    /// Stops the tunnel, disabling On Demand first if needed. No-op without a profile.
    func stop() async throws {
        guard let manager else { return }
        if manager.isOnDemandEnabled {
            // With On Demand on, iOS would immediately restart the tunnel.
            manager.isOnDemandEnabled = false
            isOnDemandEnabled = false
            try await manager.saveToPreferences()
        }
        manager.connection.stopVPNTunnel()
    }

    /// Stores the On Demand choice and, if a profile exists, saves it right away.
    func setOnDemand(_ enabled: Bool) async throws {
        isOnDemandEnabled = enabled
        // Without a profile, saving would create one (and prompt the user) as a side effect of
        // a settings toggle; the choice is applied by the next `start(onDemand:)` instead.
        guard manager != nil else { return }
        _ = try await save(onDemand: enabled)
    }

    /// Asks the running extension to reload configuration and lists.
    ///
    /// Fire-and-forget: when the tunnel is not connected nothing is sent, because the extension
    /// reads the latest configuration when it starts anyway.
    func sendReload() {
        guard let session = manager?.connection as? NETunnelProviderSession,
              session.status == .connected else { return }
        try? session.sendProviderMessage(Data(TunnelMessage.reload.utf8)) { _ in }
    }

    /// Writes the profile to the system preferences, creating it on first use.
    private func save(onDemand: Bool) async throws -> NETunnelProviderManager {
        let manager = self.manager ?? NETunnelProviderManager()
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = providerBundleIdentifier
        // Required by the system but unused by a local tunnel; shown as "Server" in Settings › VPN.
        proto.serverAddress = "On-device DNS filter"
        manager.protocolConfiguration = proto
        manager.localizedDescription = displayName
        manager.isEnabled = true

        // A single "connect on any interface" rule: when On Demand is on, the filter is always up.
        let rule = NEOnDemandRuleConnect()
        rule.interfaceTypeMatch = .any
        manager.onDemandRules = [rule]
        manager.isOnDemandEnabled = onDemand

        try await manager.saveToPreferences()
        try await manager.loadFromPreferences() // avoids "configuration is stale" on first start
        self.manager = manager
        isOnDemandEnabled = onDemand
        observe(manager)
        return manager
    }

    /// Reports the current status, then follows `NEVPNStatusDidChange` for this manager only.
    /// Any previous observer is removed, so at most one is registered.
    private func observe(_ manager: NETunnelProviderManager) {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        onStateChange?(TunnelState(manager.connection.status))
        observer = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange, object: manager.connection, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.onStateChange?(TunnelState(manager.connection.status)) }
        }
    }
}

extension TunnelState {
    /// Maps the system status. `.invalid` means the profile is missing or was removed in Settings.
    init(_ status: NEVPNStatus) {
        switch status {
        case .invalid: self = .notConfigured
        case .disconnected: self = .disconnected
        case .connecting: self = .connecting
        case .connected: self = .connected
        case .reasserting: self = .reasserting
        case .disconnecting: self = .disconnecting
        @unknown default: self = .disconnected
        }
    }
}
