# BlockerPlatform

iOS integration layer: **files shared through the App Group, configuration, events, tunnel logic
and DNS forwarding**. Depends only on `BlockerCore`. No UI code.
Owner: `platform-engineer` agent (who also owns BlockerKit and BlockerTunnel).

## Contents
| File | Role |
|---|---|
| `Models.swift` | `FilterConfiguration`, `ListConfiguration`, `QueryEvent`/`QueryAction`, `TunnelStatus` |
| `SharedContainer.swift` | Paths and read/write in the App Group; builds the `DomainFilter` from the configuration |
| `DNSRequestProcessor.swift` | Pure logic: incoming IP packet → ignore / block (ready-made answer) / forward / reset TCP |
| `DNSTunnelCore.swift` | Tunnel behavior, separate from `NEPacketTunnelProvider`: serial queue, lifecycle, counters, events, reload, truncation to the client |
| `UDPUpstreamResolver.swift` | UDP/53 forwarding to the chosen resolver, one connection per query, timeout, TCP retry of truncated answers, in-flight limit, `cancelAll()` |
| `MemoryFootprint.swift` | Process `phys_footprint` (the metric iOS uses for the extension memory limit) |
| `ConfigurationEditing.swift` | Pure editing of `FilterConfiguration`: block/allow, lists, schedules, upstream; `ConfigurationError` |
| `ListCompiler.swift` | `ListCompiler` (text → `CompiledList`), `ListDownloader` (HTTPS from the source), `TunnelMessage` |

## App Group layout (contract between app and extension)
```
config.json             FilterConfiguration – written by the app
lists/<id>.dset         compiled lists – written by the app, memory-mapped by the extension
lists/<id>.allow.dset   the list's `@@` exceptions, if any
status.json             TunnelStatus – written by the extension every ~3 s
events.jsonl            QueryEvent, one JSON line per event – written by the extension, trimmed above 1 MB.
                        Since the details change each event also carries IP version, sizes, rcode,
                        answers (max 16), upstream, latency, failure; forwarded queries are logged
                        when the response (or the failure) arrives
```
After every change the app sends the `"reload"` message to the extension.

## Public API
- `SharedContainer(appGroupIdentifier:)` / `SharedContainer(baseURL:)`;
  `loadConfiguration()`, `saveConfiguration(_:)`, `installList(id:domains:exceptions:)`,
  `removeList(id:)`, `makeFilter(for:)`, `loadStatus()`, `saveStatus(_:)`,
  `appendEvents(_:)`, `recentEvents(limit:)`, `clearEvents()`
- `DNSTunnelCore(container:statusInterval:maxInFlight:writer:)`: `start()`, `stop()`,
  `reloadConfiguration()`, `handle(packets:)`; `DNSTunnelCore.tunnelMTU` (1500),
  `DNSTunnelCore.defaultMaxInFlight` (128)
- `DNSRequestProcessor(filter:mode:)`: `process(_:now:) -> Outcome`
  (`ignored`, `blocked`, `forward(payload:request:query:allowlisted:)`, `resetTCP(reply:)`)
- `UDPUpstreamResolver(host:port:timeout:maxInFlight:retriesTruncatedOverTCP:queue:)`:
  `resolve(_:completion:)` (→ `Result<UDPUpstreamResolver.Response, Error>`), `cancelAll()`,
  `inFlightCount`; `ResolverError` (`timeout`, `emptyResponse`, `invalidHost`, `overloaded`,
  `cancelled`). All calls on the resolver's serial queue.
- `MemoryFootprint.current()`
- `FilterConfiguration` editing: `block(_:)`, `allow(_:)`, `removeBlocked(_:)`, `removeAllowed(_:)`,
  `upsertList(_:)`, `removeList(_:)`, `setList(_:enabled:)`, `setSchedule(_:forList:)`,
  `setUpstreamDNS(_:)`, `list(id:)`
- `ListCompiler.compile(_:)`, `ListCompiler.synthetic(count:)`, `SharedContainer.install(_:id:)`,
  `ListDownloader(userAgent:maximumSize:).download(_:)`, `TunnelMessage.reload`

This module is internal to the SDK: apps use it only through BlockerKit and BlockerTunnel.

## Invariants
- **Backward compatibility** of the App Group files: models use `decodeIfPresent` with defaults.
  The phone may hold data written by previous versions. Every new field must be covered by a
  test that reads the old format.
- **Extension memory**: no unbounded growth; lists only through memory-mapped
  `CompactDomainSet`; events flushed to disk at intervals.
- All `DNSTunnelCore` state is touched only from its serial queue.
- `DNSTunnelCore` lifecycle: created → running → stopping → stopped. After `stop()` no packet is
  processed and no upstream completion writes, counts or logs anything; cancelled queries are
  never counted as upstream failures. Resolvers replaced by a reload are kept (until drained) so
  `stop()` cancels their queries too.
- Upstream queries in flight are capped (`maxInFlight`, default 128); beyond it the client gets
  SERVFAIL immediately (`TunnelStatus.overloadedQueries`), not logged as an event.
- Responses written back never exceed `min(client EDNS size or 512, MTU − IP header − 8)`;
  larger ones become an empty TC answer (`truncatedToClient`). Truncated upstream answers are
  first retried over TCP by the resolver (`tcpUpstreamRetries`).
- DNS over TCP from clients is **not implemented**: segments to port 53 get an RST
  (`rejectedTCP`) so the client fails fast. A real TCP DNS responder is a later step.
- Network: only to the configured resolver and, from the app, to list sources.
- No SwiftUI/UIKit and no NetworkExtension imports: this layer is tested on macOS.

## Tests
```bash
swift test --filter BlockerPlatformTests
NETWORK_TESTS=1 swift test --filter resolvesThroughRealUpstream
```
