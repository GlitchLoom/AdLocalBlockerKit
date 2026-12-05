import Foundation
import NetworkExtension
import BlockerPlatform
import BlockerStorage

/// Base class for the app's Packet Tunnel extension. The app subclasses it and does nothing else:
///
/// ```swift
/// import BlockerTunnel
/// final class PacketTunnelProvider: BlockerPacketTunnelProvider {}
/// ```
///
/// "DNS-only" tunnel: the system gets fake DNS servers (198.18.0.2 and fd00:ad10:ca1::2) routed into the tunnel; all
/// other traffic does NOT enter the tunnel. Queries are decided by `DNSTunnelCore`.
/// The App Group is read from the extension's Info.plist key `AppGroupIdentifier`
/// (override `appGroupIdentifier` to provide it differently).
///
/// Lifecycle:
/// 1. `startTunnel` opens the App Group, applies `makeNetworkSettings()`, loads configuration and
///    lists, and starts reading packets.
/// 2. Each packet read from `packetFlow` goes to `DNSTunnelCore`; replies are written back to
///    `packetFlow`. Allowed queries are forwarded from the extension's own sockets, which do not
///    pass through the tunnel.
/// 3. The app's `TunnelMessage.reload` message triggers a reload of configuration and lists.
/// 4. `stopTunnel` flushes the final status and pending events to the App Group.
///
/// - Note: The extension runs under a memory limit that Apple does not document. Keep subclasses
///   thin and do not load lists or other large data here: everything goes through `DNSTunnelCore`,
///   which memory-maps the lists. The tunnel cannot run in the Simulator; test on a device.
open class BlockerPacketTunnelProvider: NEPacketTunnelProvider {
    /// IPv4 address of the tunnel interface.
    public static let tunnelAddress = "198.18.0.1"
    /// The fake IPv4 DNS server. 198.18.0.0/15 is reserved for benchmarking (RFC 2544), so it
    /// never collides with a real network the device joins.
    public static let dnsServerAddress = "198.18.0.2"
    /// IPv6 counterparts (unique local addresses). Without IPv6 settings, on dual-stack networks
    /// (typical home Wi-Fi) iOS can keep using the Wi-Fi's own IPv6 resolver and bypass the tunnel.
    public static let tunnelAddressV6 = "fd00:ad10:ca1::1"
    public static let dnsServerAddressV6 = "fd00:ad10:ca1::2"

    private var core: DNSTunnelCore?

    public override init() {
        super.init()
    }

    /// App Group shared with the app. Defaults to the `AppGroupIdentifier` key of the extension's
    /// Info.plist; override it to provide the identifier another way. An empty value makes
    /// `startTunnel` fail.
    open var appGroupIdentifier: String {
        Bundle.main.object(forInfoDictionaryKey: "AppGroupIdentifier") as? String ?? ""
    }

    /// Maximum number of DNS queries waiting for the upstream resolver at the same time; beyond
    /// it queries are answered with SERVFAIL at once. Defaults to 512
    /// (`DNSTunnelCore.defaultMaxInFlight`); override to tune it. A pending query holds no socket
    /// (the upstream resolver shares a small pool of UDP sockets), only about 1 KB of memory, so
    /// the default costs at most ~0.5 MB. Client retransmissions of a pending query are coalesced
    /// and do not count against the cap.
    open var maxInFlightQueries: Int {
        DNSTunnelCore.defaultMaxInFlight
    }

    /// Starts the DNS-only tunnel. Called by the system; subclasses that override it must call
    /// `super`.
    ///
    /// Fails with an `NSError` in the `"BlockerTunnel"` domain (code 1) when the App Group cannot
    /// be opened, or with the system error if the network settings are rejected.
    open override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        let group = appGroupIdentifier
        guard let container = SharedContainer(appGroupIdentifier: group) else {
            completionHandler(NSError(domain: "BlockerTunnel", code: 1,
                                      userInfo: [NSLocalizedDescriptionKey: "App Group '\(group)' unavailable"]))
            return
        }

        let core = DNSTunnelCore(container: container, maxInFlight: maxInFlightQueries) { [weak self] packets, protocols in
            self?.packetFlow.writePackets(packets, withProtocols: protocols)
        }
        self.core = core

        setTunnelNetworkSettings(makeNetworkSettings()) { [weak self] error in
            guard let self else { return }
            if let error {
                completionHandler(error)
                return
            }
            // Packets are read only after the settings are applied; `core.start()` is queued
            // before them, so the first query is already filtered with the loaded lists.
            core.start()
            self.readPackets()
            completionHandler(nil)
        }
    }

    /// Stops the tunnel: cancels the upstream queries in flight (nothing is written to
    /// `packetFlow` afterwards) and writes the final status and pending events before completing.
    open override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        core?.stop()
        core = nil
        completionHandler()
    }

    /// Handles messages from the app. `TunnelMessage.reload` reloads configuration and lists;
    /// other messages are ignored. Always completes with `nil`.
    open override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        if String(decoding: messageData, as: UTF8.self) == TunnelMessage.reload {
            core?.reloadConfiguration()
        }
        completionHandler?(nil)
    }

    /// Network settings of the DNS-only tunnel. Override only if you know what you are doing.
    ///
    /// Only the two fake DNS server addresses are routed into the tunnel, and they are set as the
    /// system DNS servers for every domain. All other traffic keeps using the physical interface,
    /// so the tunnel never sees, slows down or breaks non-DNS connections.
    open func makeNetworkSettings() -> NEPacketTunnelNetworkSettings {
        // The remote address is required by the API but meaningless for a local tunnel.
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")

        let ipv4 = NEIPv4Settings(addresses: [Self.tunnelAddress], subnetMasks: ["255.255.255.255"])
        // Only the fake DNS server address is routed into the tunnel. No default route.
        ipv4.includedRoutes = [NEIPv4Route(destinationAddress: Self.dnsServerAddress, subnetMask: "255.255.255.255")]
        settings.ipv4Settings = ipv4

        let ipv6 = NEIPv6Settings(addresses: [Self.tunnelAddressV6], networkPrefixLengths: [128])
        ipv6.includedRoutes = [NEIPv6Route(destinationAddress: Self.dnsServerAddressV6, networkPrefixLength: 128)]
        settings.ipv6Settings = ipv6

        let dns = NEDNSSettings(servers: [Self.dnsServerAddress, Self.dnsServerAddressV6])
        // [""] = use this DNS server for every domain even though the tunnel is not the default route.
        dns.matchDomains = [""]
        settings.dnsSettings = dns

        // Forwarded answers larger than this (minus IP/UDP headers) are replaced by a TC answer.
        settings.mtu = NSNumber(value: DNSTunnelCore.tunnelMTU)
        return settings
    }

    /// Reads packets in a loop: each callback hands the batch to the core and immediately
    /// requests the next one. The loop ends when the tunnel stops (`core` becomes `nil`).
    private func readPackets() {
        packetFlow.readPackets { [weak self] packets, _ in
            guard let self, let core = self.core else { return }
            core.handle(packets: packets)
            self.readPackets()
        }
    }
}
