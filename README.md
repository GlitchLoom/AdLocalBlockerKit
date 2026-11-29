# ADLocalBlockerKit

> ⚗️ **Experimental.** Part of a personal, open-source project built with an AI assistant
> ([Claude Code](https://claude.com/claude-code)) as a vibe-coding experiment, by an iOS engineer
> with 8+ years of experience. Proof-of-concept stage: APIs may change.

An iOS SDK that blocks ads, trackers and unwanted domains **entirely on the device**, using a
local "DNS-only" Packet Tunnel. No backend, no accounts, no analytics.

Used by the [ADLocalBlocker](../ADLocalBlocker) app, and designed so any app can embed it with
its own UI and its own blocklists.

## What it does
- Creates and controls the on-device VPN profile (start/stop, On Demand).
- Runs a Packet Tunnel that receives only DNS queries: blocked domains get `0.0.0.0` / `::` (or
  `NXDOMAIN`), everything else is forwarded to the upstream resolver of your choice.
- Compiles blocklists (hosts files, plain domain lists, AdBlock/AdGuard DNS syntax with `@@`
  exceptions) into a compact, memory-mapped format suitable for the extension's memory limit.
- Custom block/allow rules, per-list schedules (including windows across midnight).
- Local telemetry: extension memory, counters, query log.
- Forwarding is bounded and failure-aware: a cap on queries in flight, TCP retry upstream for
  truncated answers, answers sized to what the client accepts. DNS over TCP from clients is not
  served yet (it is reset so clients fail fast).

What it does **not** do: inspect HTTPS traffic, attribute queries to apps (not possible on iOS
without MDM), or block ads served from the same domain as the content.

## Products
| Product | Import it in | Purpose |
|---|---|---|
| `BlockerKit` | the app | `BlockerClient`: the whole API |
| `BlockerTunnel` | the Packet Tunnel extension | `BlockerPacketTunnelProvider` base class |

## Integration
1. Add the package (local path or, later, Git URL) and link `BlockerKit` to the app target and
   `BlockerTunnel` to a **Packet Tunnel extension** target.
2. Capabilities on both targets: **Network Extensions → Packet Tunnel** and the same **App Group**.
3. Info.plist keys:
   - app: `AppGroupIdentifier`, `TunnelBundleIdentifier`
   - extension: `AppGroupIdentifier`, plus `NSExtension` with
     `NSExtensionPointIdentifier = com.apple.networkextension.packet-tunnel` and
     `NSExtensionPrincipalClass = $(PRODUCT_MODULE_NAME).PacketTunnelProvider`
4. The extension's only source file:
   ```swift
   import BlockerTunnel
   final class PacketTunnelProvider: BlockerPacketTunnelProvider {}
   ```
   Optional tuning: override `maxInFlightQueries` (default 128), the cap on DNS queries waiting
   for the upstream resolver; beyond it clients get an immediate SERVFAIL.
5. In the app:
   ```swift
   import BlockerKit

   let blocker = try BlockerClient(options: .fromMainBundle(vpnDisplayName: "My Blocker"))
   try await blocker.loadTunnel()

   // Your app decides which lists to offer: the SDK downloads, compiles and installs them.
   try await blocker.installList(name: "My list", from: URL(string: "https://example.com/list.txt")!)
   try blocker.blockDomain("tracker.example.com")
   try blocker.setSchedule(Schedule(startMinute: 22 * 60, endMinute: 8 * 60), forList: someListID)

   try await blocker.startProtection()   // first time: iOS asks to add the VPN configuration
   blocker.startAutoRefresh()            // keeps extensionStatus and recentEvents up to date
   ```
   `BlockerClient` is an `ObservableObject`: use it directly from SwiftUI.

Network Extensions do not run in the Simulator: test on a real device.

## Blocklists and licenses
The SDK ships **no lists**. Your app chooses them and is responsible for respecting their
licenses (many popular lists are GPL-3.0 or CC BY-SA; some are non-commercial only). Download
them from their original sources and be gentle with the maintainers' servers:
see [docs/list-updates.md](docs/list-updates.md).

## App Store notes
Apps using a Packet Tunnel are reviewed under App Store Review Guideline 5.4 (VPN apps).
Read it before shipping; this SDK gives no guarantee of approval.

## Development
```bash
swift build
swift test
NETWORK_TESTS=1 swift test   # includes a real DNS forwarding test against 1.1.1.1
```
Architecture and rules for contributors (and AI agents): [CLAUDE.md](CLAUDE.md).

## License
Not decided yet. The intent is a permissive license (MIT or Apache-2.0) so the SDK can be reused
freely.
