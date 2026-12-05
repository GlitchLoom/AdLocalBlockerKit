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
- MTU `DNSTunnelCore.tunnelMTU` (1500): forwarded answers that do not fit are replaced by a TC answer.
- `open var maxInFlightQueries: Int` (default 512, `DNSTunnelCore.defaultMaxInFlight`): cap on DNS
  queries waiting for the upstream; beyond it clients get SERVFAIL at once. A pending query holds
  no socket, only ~1 KB (≤ ~0.5 MB at the default). Client retransmissions of a pending query are
  coalesced (forwarded and answered once) and take no slot. Override in the subclass only to tune it.
- `stopTunnel` cancels upstream queries in flight: nothing is written to `packetFlow` after it.
- All behavior lives in `DNSTunnelCore` (BlockerPlatform), testable on macOS. `SharedContainer`
  and `TunnelMessage` come from BlockerStorage. Keep this class thin.
- No UI code, mind the memory: the network extension limit is not officially documented.
- Reacts to the `TunnelMessage.reload` app message by reloading configuration and lists. The
  reload is built off the DNS queue and swapped in one step: queries keep being answered (with the
  old lists) meanwhile. The first load at start happens before any packet is filtered.
- Synchronous replies of one `readPackets` batch (blocked answers, TCP resets) reach
  `packetFlow.writePackets` in a single call; upstream answers are written one at a time.
- Cannot run in the Simulator: verify on an iPhone.
