# BlockerKit (public API for apps)

The only module an app imports. Owner: `platform-engineer` agent.

| File | Role |
|---|---|
| `BlockerClient.swift` | `@MainActor ObservableObject` facade: protection, rules, lists, settings, telemetry |
| `BlockerOptions.swift` | `BlockerOptions` (injected app settings), `BlockerError`, `TunnelState` |
| `TunnelController.swift` | Internal: `NETunnelProviderManager` handling (profile, start/stop, On Demand, reload message) |
| `Exports.swift` | Re-exports BlockerCore and aliases the BlockerPlatform value types the app needs |

## Public API (contract with the app – changes are breaking)
- `BlockerOptions(appGroupIdentifier:tunnelBundleIdentifier:vpnDisplayName:userAgent:)`,
  `BlockerOptions.fromMainBundle(vpnDisplayName:userAgent:)` (Info.plist keys
  `AppGroupIdentifier`, `TunnelBundleIdentifier`)
- `BlockerClient(options:) throws`
  - published: `configuration`, `tunnelState`, `isOnDemandEnabled`, `extensionStatus`, `recentEvents`
  - protection: `loadTunnel()`, `startProtection()`, `stopProtection()`, `setOnDemand(_:)` (async throws)
  - rules: `blockDomain(_:)`, `allowDomain(_:)`, `removeBlockedDomain(_:)`, `removeAllowedDomain(_:)`
  - lists: `list(id:)`, `installList(id:name:text:source:)`, `installList(id:name:from:)`,
    `installListIfMissing(id:name:contentsOf:)`, `installSyntheticList(count:)`,
    `setList(_:enabled:)`, `setSchedule(_:forList:)`, `removeList(_:)`
  - settings: `setResponseMode(_:)`, `setUpstreamDNS(_:)`, `setLogAllQueries(_:)`
  - telemetry: `refresh()`, `startAutoRefresh(every:)`, `stopAutoRefresh()`, `clearEvents()`
- `TunnelState` (`notConfigured`, `disconnected`, `connecting`, `connected`, `reasserting`,
  `disconnecting`, `isActive`), `BlockerError`
- Re-exported: everything public in BlockerCore (`Schedule`, `BlockResponseMode`, …) and the
  aliases `FilterConfiguration`, `ListConfiguration`, `QueryEvent`, `QueryAction`, `TunnelStatus`,
  `ConfigurationError`, `ListDownloadError`.
- `TunnelStatus` counters: `totalQueries`, `blocked`, `forwarded`, `upstreamFailures`,
  `ignoredPackets`, `overloadedQueries` (SERVFAIL because too many queries were pending),
  `tcpUpstreamRetries` (truncated upstream answers retried over TCP), `truncatedToClient`
  (answers too large for the client, replaced by a TC answer), `rejectedTCP` (client DNS-over-TCP
  attempts reset); plus memory, `loadedDomains`, `configRevision`, `lastReloadDuration`, `lastError`.
  Decoding is lenient: a status written by an older extension reads the new counters as 0.
- `QueryEvent` details (all optional, nil for events written by older versions; `hasDetails`):
  `ipVersion`, `querySize`, `responseSize`, `responseCode`, `truncated`, `answers: [DNSRecord]`,
  `upstream`, `latency`, `failure`. Use `DNSRecordType.name(_:)` and `DNSResponseCode.name(_:)` for labels.

## Invariants
- No UI imports. NetworkExtension types never appear in the public API (the app must not import it).
- Every mutation goes through `commit`: edit → `revision += 1` → save to the App Group → send
  `reload` to the extension.
- Heavy work (list compilation) runs off the main actor.
