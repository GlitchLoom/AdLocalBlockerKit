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
  `NXDOMAIN`), everything else is forwarded to the upstream resolver of your choice (optionally a
  list: the primary, then fallbacks used only when it stops answering).
- Compiles blocklists (hosts files, plain domain lists, AdBlock/AdGuard DNS syntax with `@@`
  exceptions) into a compact, memory-mapped format suitable for the extension's memory limit.
- Custom block/allow rules, per-list schedules (including windows across midnight).
- Local telemetry: extension memory, counters, query log. Coverage gaps are measurable too:
  unparsed queries (forwarded unchanged and logged without a name), client retransmissions, and
  session boundaries (`stoppedAt`, previous session start/end and whether it ended cleanly), so an
  app can show when filtering was off.
- Forwarding is bounded and failure-aware: a cap on queries in flight (512 by default), client
  retransmissions of a pending query coalesced (forwarded and answered once), fast retransmission
  to the upstream of queries lost on the way (adaptive timeout, at most twice, with a budget so a
  burst of losses does not flood the resolver), TCP retry upstream for truncated answers, answers
  sized to what the client accepts. When the upstream does not answer in time the client gets
  nothing (default, it retries) or, with `setDeadlineResponse(.servfail)`, an immediate SERVFAIL.
  With several upstreams configured (`setUpstreams(_:)`), 3 failed queries in a row move traffic
  to the next one, and a tiny probe (`. NS`, at most every 30 s) brings it back to the primary.
  **Only resolvers your app configures are ever contacted**: there is no built-in fallback, and
  with one upstream nothing is sent anywhere else.
  DNS over TCP from clients is not served yet (it is reset so clients fail fast).
- Coverage beyond the queried name:
  - **CNAME uncloaking** (on by default, `setCNAMEUncloaking(_:)`): when the resolver's answer for
    an allowed name is an alias of a blocked one (trackers disguised under a site's own
    subdomain), the app gets the block answer instead. It uses only the answer already received;
    an "always allow" rule for the queried name still wins. Logged with `QueryEvent.cnameTarget`,
    counted in `TunnelStatus.blockedViaCNAME`.
  - **Built-in coverage sets** (`setBuiltInSet(_:enabled:)`, `BuiltInDomainSet`), always answered
    with NXDOMAIN whatever the response mode, reported with their `builtin.` id as the event
    reason; "always allow" and custom rules win over them:
    - `.firefoxCanary`, on by default: Firefox's signal to keep using the system DNS. Harmless.
    - `.dohResolvers`, off by default: host names of public DNS-over-HTTPS resolvers, so apps
      that resolve names on their own fall back to the system DNS. **It can break apps that
      require their own DNS.**
    - `.privateRelay`, off by default: disables iCloud Private Relay so Safari's DNS passes
      through the filter. **It removes a privacy protection from the user**: enable it only as an
      explicit, informed choice of the user, never by default.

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
   Optional tuning: override `maxInFlightQueries` (default 512), the cap on DNS queries waiting
   for the upstream resolver; beyond it clients get an immediate SERVFAIL. A pending query costs
   about 1 KB and no socket.
5. In the app:
   ```swift
   import BlockerKit

   let blocker = try BlockerClient(options: .fromMainBundle(vpnDisplayName: "My Blocker"))
   try await blocker.loadTunnel()

   // Your app decides which lists to offer: the SDK downloads, compiles and installs them.
   try await blocker.installList(name: "My list", from: URL(string: "https://example.com/list.txt")!)
   try blocker.blockDomain("tracker.example.com")
   try blocker.setSchedule(Schedule(startMinute: 22 * 60, endMinute: 8 * 60), forList: someListID)
   try blocker.setDeadlineResponse(.silence)   // or .servfail: fail fast when the resolver is silent
   // Resolvers in order: primary first, then fallbacks for networks that block it. Your choice:
   // the SDK has no default fallback. Same-provider pairs keep one privacy policy, e.g.
   // ["1.1.1.1", "1.0.0.1"] (Cloudflare) or ["9.9.9.9", "149.112.112.112"] (Quad9).
   try blocker.setUpstreams(["9.9.9.9", "149.112.112.112"])   // or setUpstreamDNS("9.9.9.9") for one
   // Coverage: CNAME uncloaking and the Firefox canary are on by default. The other built-in
   // sets are the user's explicit choice (Private Relay off removes a privacy protection; the
   // DoH list can break apps that require their own DNS).
   try blocker.setBuiltInSet(.privateRelay, enabled: userChoseToDisablePrivateRelay)

   try await blocker.startProtection()   // first time: iOS asks to add the VPN configuration
   blocker.startAutoRefresh()            // keeps extensionStatus and recentEvents up to date
                                         // (files are read off the main actor, incrementally)
   ```
   `BlockerClient` is an `ObservableObject`: use it directly from SwiftUI.
   `extensionStatus?.activeUpstream` shows which resolver is in use and `upstreamFailovers` how
   often the tunnel switched; each forwarded event's `upstream` names the resolver that answered.

Network Extensions do not run in the Simulator: test on a real device.

## Blocklists and licenses
The SDK ships **no blocklists** (only the three tiny built-in coverage sets above, ids
`builtin.…`; that prefix is reserved and `installList` rejects it with `ReservedListIDError`).
Your app chooses them and is responsible for respecting their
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
