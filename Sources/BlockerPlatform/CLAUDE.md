# BlockerPlatform

Extension-side layer: **tunnel logic** (`DNSTunnelCore`, `DNSRequestProcessor`) and the memory
footprint. Depends on `BlockerCore`, `BlockerStorage` (App Group files, models, configuration
editing, event log, list compilation: see `Sources/BlockerStorage/CLAUDE.md`, which also holds the
App Group layout contract) and `BlockerResolver` (upstream DNS forwarding, see
`Sources/BlockerResolver/CLAUDE.md`). No UI code. Used only by BlockerTunnel (BlockerKit does not
depend on it).
Owner: `platform-engineer` agent (who also owns BlockerKit and BlockerTunnel).

## Contents
| File | Role |
|---|---|
| `DNSRequestProcessor.swift` | Pure logic: incoming IP packet → ignore / block (ready-made answer) / forward / reset TCP |
| `DNSTunnelCore.swift` | Tunnel behavior, separate from `NEPacketTunnelProvider`: serial DNS queue, I/O queue for App Group writes, reload queue, batched replies, lifecycle, counters, events, reload, truncation to the client, session boundaries, signposts |
| `PendingClientQueries.swift` | Internal: forwarded queries pending upstream, keyed by client address/port, DNS id and question (`DNSQuery.question`); coalesces client retransmissions |
| `MemoryFootprint.swift` | Process `phys_footprint` (the metric iOS uses for the extension memory limit) |

## Public API
- `DNSTunnelCore(container:statusInterval:maxInFlight:writer:)`: `start()`, `stop()`,
  `reloadConfiguration()`, `handle(packets:)`; `DNSTunnelCore.tunnelMTU` (1500),
  `DNSTunnelCore.defaultMaxInFlight` (512)
- `DNSRequestProcessor(filter:mode:)`: `process(_:now:) -> Outcome`
  (`ignored`, `blocked`, `forward(payload:request:query:allowlisted:)`, `resetTCP(reply:)`)
- Upstream forwarding (`UpstreamSet`, `UDPUpstreamResolver`, `FailoverOptions`,
  `DatagramTransport`, `UpstreamTransportOptions`) lives in **BlockerResolver**: each resolver
  shares a small pool of long-lived UDP sockets (default 4, rotated after 1000 queries or 60 s),
  rewrites query ids, validates answers and retransmits unanswered queries (adaptive RTO, at most
  twice, budget of 32; fix 3); an `UpstreamSet` holds one lazily created resolver per configured
  upstream and fails over between them (fix 3, second part). `DNSTunnelCore` imports it and creates
  its sets on the DNS queue; the internal initializer takes `upstreamTransportOptions:`
  (default `UpstreamTransportOptions()`), `upstreamTransportFactory:` (default
  `NWDatagramTransportFactory()`, tests and benchmarks pass fakes or remapping factories) and
  `failoverOptions:` (default `FailoverOptions()`). BlockerPlatform does not re-export it.
- `MemoryFootprint.current()`
- `DNSRequestProcessor.mode(for:configured:)`: NXDOMAIN for reasons with a `builtin.` id, else the
  configured mode.
- Uses from BlockerStorage: `SharedContainer` (configuration, lists, `makeFilter`, status and
  event writes), the models, and the `package` member `TunnelStatus.recordPreviousSession(_:)`.

This module is internal to the SDK: apps use it only through BlockerTunnel.

## Invariants
- **Backward compatibility** of the App Group files (BlockerStorage): every field the tunnel adds
  to `TunnelStatus` or `QueryEvent` is decoded leniently there, with a test in
  `BlockerStorageTests` that reads the old format.
- **Extension memory**: no unbounded growth; lists only through memory-mapped
  `CompactDomainSet`; events flushed to disk at intervals; a trim reads only the kept ~512 KB.
- All `DNSTunnelCore` state is touched only from its serial queue, created with
  `qos: .userInitiated` (DNS gates every connection the user waits for). Upstream resolvers, their
  pooled UDP transports and TCP retry `NWConnection`s run on that same queue; only `queue.sync`
  from `stop()`/test accessors enters it from outside.
- **No disk writes on the DNS queue**: a flush takes a snapshot there (status value, pending
  events, memory footprint) and hands it to the serial I/O queue `adblocker.dns-tunnel-io`
  (`qos: .utility`), which writes `status.json` and appends to `events.jsonl` in snapshot order.
  `stop()` waits for that queue (`ioQueue.sync {}`) after its final flush, so it returns only once
  the final status (with `stoppedAt`) and events are on disk. The previous `status.json` and the
  first configuration load are read on the DNS queue at `start()`.
- **Three serial queues**, each with one job:
  | Queue | QoS | Runs |
  |---|---|---|
  | `adblocker.dns-tunnel-core` | `.userInitiated` | all core state: packets, decisions, upstream queries and completions, timer, flush snapshots, reload swap, `start()` (incl. first load), `stop()` |
  | `adblocker.dns-tunnel-io` | `.utility` | `status.json` writes and `events.jsonl` appends, in snapshot order |
  | `adblocker.dns-tunnel-reload` | `.utility` | `reloadConfiguration()` loading: reads `config.json`, maps the lists, builds the `DomainFilter` |
  The reload queue is separate from the I/O queue so a big reload never delays status writes. It
  never touches core state; only `reloadLock` (two counters) is shared across queues.
- **Reload**: `reloadConfiguration()` loads on the reload queue, then hops to the DNS queue and
  applies everything in one step (processor/filter, upstream set replacement with the
  retired-resolver rule, only when `FilterConfiguration.upstreams` changed (order included), so an
  unrelated reload keeps the failover state, `logAllQueries`, `loadedDomains`, `configRevision`, `lastReloadDuration` = time spent
  loading, `lastError`), then flushes at once. Queries handled meanwhile use the old filter
  entirely, later ones the new one entirely; no query ever sees a mix. Ordering: every load takes
  a sequence number right before reading the files, and the DNS queue applies a load only if its
  number is higher than the one in effect, so an older result never overwrites a newer one. A
  request still queued when a newer one arrives is skipped (coalescing). A result reaching the DNS
  queue when the core is not running (after `stop()`) is discarded: nothing applied, flushed or
  written.
- **First load at `start()`**: synchronous on the DNS queue, before any packet (packets handed
  over after `start()` are queued behind it), so no packet is ever filtered with the empty
  filter. It happens once per session; only later reloads move off the DNS queue.
- **Batched replies**: within one `handle(packets:)` pass the replies produced synchronously
  (blocked answers, TCP resets) are collected in order and written with a single writer call at
  the end of the pass (none if empty). Asynchronous replies (upstream answers, overload SERVFAILs
  delivered by `queue.async`) are still written one per writer call. No write after `stop()`.
- The extension writes status and events only from its I/O queue (BlockerStorage, "Invariants").
- The periodic flush timer (`statusInterval`, default 3 s) has a leeway of
  `min(1 s, statusInterval / 2)` (`DNSTunnelCore.flushLeeway(for:)`) so the system can coalesce
  wake-ups; each flush fires at most `statusInterval + leeway` after the previous deadline (4 s with
  the default; `1.5 × statusInterval` for short test intervals).
- `DNSTunnelCore` lifecycle: created → running → stopping → stopped. After `stop()` no packet is
  processed and no upstream completion writes, counts or logs anything; cancelled queries are
  never counted as upstream failures. Resolvers replaced by a reload are kept (until drained) so
  `stop()` cancels their queries too. A resolver is released (replaced with nothing in flight,
  or a retired one once drained, or at `stop()`) through `cancelAll()`, which closes its pooled
  sockets at once, and its `droppedAnswers` are added to a running total so
  `TunnelStatus.upstreamMismatchedAnswers` keeps counting across reloads (it is computed at each
  flush: released total + current and retired resolvers).
- **Answer at the deadline** (fix 3): when a forwarded query fails (no valid answer by the
  resolver's deadline, retransmissions included; transport errors; invalid resolver) the core
  writes nothing with `FilterConfiguration.deadlineResponse == .silence` (default, the behavior
  before fix 3: the client retries) and one SERVFAIL (`query.errorResponse(rcode: 2)`) with
  `.servfail`. Once per upstream query, so coalesced copies share it; unparsed queries never get
  one; cancelled queries (stop) never; overloaded queries keep their immediate SERVFAIL. Counted
  in `upstreamFailures` and logged with `failure` exactly as with `.silence`. The setting is read
  when the failure arrives, so a reload applies to queries already in flight.
- **Upstream list and failover** (fix 3, second part): the core forwards through one
  `UpstreamSet` built from `FilterConfiguration.upstreams` (`Sources/BlockerResolver/CLAUDE.md`,
  "Failover"). Only configured hosts are contacted; with one entry nothing else ever is. The
  placeholder set before the first load has no host (it can contact nothing). A reload rebuilds
  the set only when the list changed (same retired-resolver rule: a replaced set with queries in
  flight is kept until drained, `stop()` cancels it, `release` adds its counters to running totals
  and cancels its sockets and probe). `QueryEvent.upstream` is the host that answered (after a
  retry on the fallback, the fallback), or for failures the host the query was last sent to.
  `TunnelStatus.activeUpstream` is the current set's active host (set at every apply and flush);
  `upstreamFailovers` = released total + current and retired sets, like the other counters.
- **Retransmissions** (fix 3) happen inside the resolver (`Sources/BlockerResolver/CLAUDE.md`);
  `TunnelStatus.upstreamRetransmissions` is computed at each flush from the resolvers'
  `retransmittedQueries` (released total + current and retired), like
  `upstreamMismatchedAnswers`. The internal initializer passes
  `UpstreamTransportOptions.retransmission` through `upstreamTransportOptions:`.
- Upstream queries in flight are capped (`maxInFlight`, default 512 since fix 4; a pending query
  holds no socket, ~1 KB, so ≤ ~0.5 MB); beyond it the client gets SERVFAIL immediately
  (`TunnelStatus.overloadedQueries`), not logged as an event. The resolver's own clamp
  (`UDPUpstreamResolver.maxInFlightLimit`, 32768) stays far above it.
- Event logging: blocked queries always; forwarded ones when `logAllQueries` is on; failures and
  **unparsed queries** (`unparsedQueries`, event with empty domain and `unparsed: true`) always.
  Every event goes through the same buffer, flushed with the status. Overloaded queries never.
- Client retransmissions (same source address and port, DNS id, question with the name compared
  case-insensitively, type and class, while a copy is pending) are **coalesced** (fix 2): counted
  in `clientRetransmissions` and `totalQueries`, not forwarded again, and the reply of the pending
  upstream query is written **once** (the copies come from the same address and port; one answer
  per key is what the client expects). Outcomes are per upstream query, not per copy: one
  `forwarded` or `upstreamFailures` count and at most one event (failure, timeout or, with
  `logAllQueries`, success). A copy of a query that times out gets what the first copy gets
  (nothing with `.silence`, the one shared SERVFAIL with `.servfail`), and the next copy after the completion starts a new forward. After `stop()` nothing is
  written for any copy. Overloaded queries (SERVFAIL at once) and unparsed ones are never
  registered, so their copies are handled as new queries. The table (`PendingClientQueries`)
  lives on the core's queue, is capped at `maxInFlight` keys (a query beyond it is forwarded
  untracked; coalesced copies take no slot), loses a key on every completion and is cleared by
  `stop()`. The reply limit (EDNS size) is the first copy's.
- Session boundaries: `start()` reads the previous `status.json` before the first flush and fills
  `previousSessionStartedAt`, `previousSessionEndedAt` (`stoppedAt`, else `updatedAt`) and
  `previousSessionEndedCleanly` (false without `stoppedAt`: crash, jetsam, kill); `stop()` sets
  `stoppedAt` before its final flush.
- **Built-in coverage sets** (T13): `makeFilter` (BlockerStorage) puts `configuration.enabledBuiltInSets`'
  `filterSource`s first in `sources`, before the app's lists (a name in both reports the built-in
  id); allowlist and custom rules still win (`DomainFilter` checks them first). Their blocks are
  always NXDOMAIN (`DNSRequestProcessor.mode(for:configured:)`), whatever `responseMode`.
  `loadedDomains` excludes them (`DNSTunnelCore.userDomainCount`). App list ids starting with
  `builtin.` are rejected; an old configuration that already has one still loads it.
- **CNAME uncloaking** (T12, `cnameUncloaking`): on a successful forwarded answer to a parsed
  query, `DNSTunnelCore.cnameBlock(in:queriedName:filter:at:)` reads the CNAME targets
  (`DNSMessage.cnameTargets`, ≤ 16) and decides them with the filter **in effect when the answer
  arrives** (the setting too, like `deadlineResponse`), one `Date()` for all: skipped when the
  queried name is allowlisted; in order, the first target that is allowlisted (→ pass) or blocked
  decides. Blocked → the client gets `query.blockedResponse` (mode per the target's reason) instead
  of the upstream answer, subject to the same size limit; counted in `blocked` and
  `blockedViaCNAME`, **not** in `forwarded`; one event, always logged (`action .blocked`, reason
  of the target, `cnameTarget`, `upstream`, `latency`). Once per upstream query, so coalesced
  copies get the one reply. Unparsed queries, failures and answers without CNAME are untouched.
  Cost: ~4 µs per answer with a 3-CNAME chain, ~0.02 µs without CNAME (`uncloak/answer`).
- Responses written back never exceed `min(client EDNS size or 512, MTU − IP header − 8)`;
  larger ones become an empty TC answer (`truncatedToClient`). Truncated upstream answers are
  first retried over TCP by the resolver (`tcpUpstreamRetries`).
- DNS over TCP from clients is **not implemented**: segments to port 53 get an RST
  (`rejectedTCP`) so the client fails fast. A real TCP DNS responder is a later step.
- Network: only to the configured resolvers (`upstreams`). List downloads are in BlockerStorage
  and run in the app.
- No SwiftUI/UIKit and no NetworkExtension imports: this layer is tested on macOS. `os` is
  allowed for signposts and logging only.

## Signposts (Instruments)
`DNSTunnelCore` emits `os_signpost` through `OSSignposter(subsystem: "ADLocalBlockerKit",
category: "DNSTunnelCore")` – a fixed SDK name, the same in every app:
- intervals `handle` (one per packet batch on the queue, with the packet count), `flush`,
  `reload` (the loading, on the reload queue: it no longer blocks queries), `reload-apply` (the
  swap and its flush snapshot, on the DNS queue);
- event `overload` (a query answered SERVFAIL because the in-flight cap was reached).

They are skipped (`signposter.isEnabled`) unless a tool is recording. To see them: Instruments →
a blank or "Time Profiler" template → add the **os_signpost** instrument (the "Points of Interest"
instrument only shows the `PointsOfInterest` category, not this one) → attach to the PacketTunnel
extension process on the iPhone → record while browsing, then filter by subsystem
`ADLocalBlockerKit`. The `handle` lane shows queue occupancy per batch; long `flush` or
`reload-apply` intervals delay every query behind them (`reload` does not).

## Tests
```bash
swift test --filter BlockerPlatformTests
swift test --filter BlockerStorageTests                                 # files, models, editing, event log
swift test --filter BlockerResolverTests                                # the upstream resolver
NETWORK_TESTS=1 swift test --filter resolvesThroughRealUpstream
BENCHMARKS=1 swift test --filter BlockerBenchmarkTests                  # add -c release for release numbers
BENCHMARKS=1 NETWORK_TESTS=1 swift test --filter BlockerBenchmarkTests  # + real upstream (BENCHMARK_UPSTREAM)
```
- Shared helpers live in the test-only target `BlockerTestSupport` (`Tests/BlockerTestSupport`):
  `dnsQuery`, `ipPacket`, `udpPacket`, `tcpPacket`, `answer(to:count:truncated:)`, `cnameAnswer(to:chain:)`, `dnsID`,
  `waitUntil`, `PacketSink`, `FakeDNSServer` and `FakeDatagramTransport`(`Factory`). Use them
  instead of private copies.
- `DNSTunnelCore` test hooks (internal): `willWriteToContainer` (runs on the I/O queue before each
  flush write; set before `start()`), `willLoadConfiguration` (runs on the reload queue before each
  `reloadConfiguration()` load; block it to simulate a slow reload), `waitForPendingWrites()`,
  `queueQoS`, `ioQueueQoS`, `reloadQueueQoS`, `lastReloadApplyNanoseconds`. `sync(_:)` drains the
  reload queue before the DNS queue, so after `reloadConfiguration()` it sees the applied reload
  (do not call it while `willLoadConfiguration` is blocked).
- Storage-only tests (configuration decoding/editing and old formats, `SharedContainer`, event
  log trim and reads, `ListCompiler`) live in `Tests/BlockerStorageTests`; the suites here that
  touch the same features (`UpstreamListTests`, `DeadlineResponseTests`, `CNAMEUncloakingTests`,
  `BuiltInCoverageTests`, `EventLogTests` → `DNSTunnelCoreIOTests`) test the tunnel side.
- Resolver-only tests (`UpstreamResolverReliabilityTests`, `FakeDNSServerBehaviorTests`,
  `TransportSeamTests`, `SharedTransportTests`, `RTTEstimatorTests`, `RetransmissionTests`,
  `RetransmissionFakeServerTests`, `resolvesThroughRealUpstream`) live in
  `Tests/BlockerResolverTests`; `DNSTunnelCore` tests stay here.
- `UpstreamListTests` (the configuration side is `UpstreamListConfigurationTests` in
  BlockerStorageTests): through `DNSTunnelCore` with fake transports: a silent primary moves traffic to the fallback (events
  name the host, status `activeUpstream` / `upstreamFailovers`), **a single silent upstream is the
  only host ever contacted** (factory hosts), reload rebuilds the set only when the list changes
  (hook `currentUpstreams`; also `currentUpstreamsActive` for benchmarks).
- `CNAMEUncloakingTests`: pure decision (first blocked target, allowlisted name or earlier
  target, no CNAME, malformed/truncated answers) and through
  `DNSTunnelCore` with `FakeDNSServer` answering `cnameAnswer(to:chain:)`: block answer + event +
  counters, built-in target → NXDOMAIN with `.nullIP`, allowlisted name, option off, harmless chain,
  malformed answer passed unchanged, coalesced copies get one reply, reload applies the option.
- `BuiltInCoverageTests` (defaults, old configuration, editing and reserved ids are in
  BlockerStorageTests): each set on/off, allowlist and custom rules win, order before app
  lists, `loadedDomains` excludes the sets, NXDOMAIN whatever the mode, reload applies the options.
- `DeadlineResponseTests` (old configuration / status and editing are in BlockerStorageTests):
  SERVFAIL at the deadline once per
  key, `.silence` writes nothing, nothing after `stop()`, reload applies the setting,
  retransmissions counted in the status.
- `FakeDNSServer` listens on 127.0.0.1 on an ephemeral port (UDP through a BSD socket, TCP through
  `NWListener`). Behaviors compose: `.answer`, `.silent`, `.absent` (TCP), `.dropping(policy, _)`
  (`.everyKth`, seeded `.fraction`, `.indexes`), `.delayed`, `.wrongID`, `.wrongQuestion`,
  `.duplicate`. Counters: `queriesReceived`, `tcpQueriesReceived`, `answersSent`, `queriesDropped`.
  `FakeDNSServerBehaviorTests` pins the resolver's behavior for each one (wrong ids, wrong
  questions and duplicates are dropped by the shared-socket resolver and counted).
- `BlockerBenchmarkTests` reproduces the "Measurements" of `docs/tunnel-performance.md`: decision
  cost, queue dispatch time, bursts of 3/60/150/300 queries through `DNSTunnelCore` (shared-socket
  resolver since fix 1), a 150-query burst against a fake resolver dropping 20 % of datagrams
  with retransmission on and off (`burst/core/fake-loss20`, fix 3) and through a plain shared socket (reference), event log append (below
  the limit, trimming, 3000-flush run), CNAME uncloaking cost per answer (`uncloak/answer`;
`decision` includes the canary set like the default configuration), `recentEvents(limit: 1000)` vs incremental `readEvents`, process threads, DNS-queue time of a
  reload of a ~194k list before/after moving the load off the queue (`reload/dns-queue`), and
  failover with a silent or unreachable primary and a fake fallback (`failover/core/…`, through a
  factory that remaps the configured addresses to local ports). It
  uses the internal `DNSTunnelCore` initializer (`upstreamPort`, `upstreamTimeout`) through
  `@testable import`.
