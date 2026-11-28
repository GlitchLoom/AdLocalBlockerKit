# BlockerTunnel (base class for the app's extension)

`open class BlockerPacketTunnelProvider: NEPacketTunnelProvider`. Owner: `platform-engineer` agent.

The app's Packet Tunnel extension target contains only:
```swift
import BlockerTunnel
final class PacketTunnelProvider: BlockerPacketTunnelProvider {}
```
plus `AppGroupIdentifier` in its Info.plist and the usual entitlements.

- Network settings: fake DNS servers `198.18.0.2` and `fd00:ad10:ca1::2` (IPv6 is required: without it home Wi-Fi bypasses the tunnel) routed into the tunnel, no default route,
  `matchDomains = [""]` (override `makeNetworkSettings()` only if needed).
- All behavior lives in `DNSTunnelCore` (BlockerPlatform), testable on macOS. Keep this class thin.
- No UI code, mind the memory: the network extension limit is not officially documented.
- Reacts to the `TunnelMessage.reload` app message by reloading configuration and lists.
- Cannot run in the Simulator: verify on an iPhone.
