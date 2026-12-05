# BlockerKit (public API for apps)

The only module an app imports. Owner: `platform-engineer` agent.

| File | Role |
|---|---|
| `BlockerClient.swift` | `@MainActor ObservableObject` facade: protection, rules, lists, settings, telemetry |
| `BlockerOptions.swift` | `BlockerOptions` (injected app settings), `BlockerError`, `TunnelState` |
| `RecentEventsFeed.swift` | Internal, pure: merges incremental event-log reads into `recentEvents` (prepend + cap, or replace on reset) |
| `TunnelController.swift` | Internal: `NETunnelProviderManager` handling (profile, start/stop, On Demand, reload message) |
| `Exports.swift` | Re-exports BlockerCore and aliases the BlockerStorage value types the app needs |

Dependencies: BlockerCore and BlockerStorage only (configuration, status, event log, list
compilation and download). BlockerKit does **not** depend on BlockerPlatform, so the app target
never links the tunnel core (`DNSTunnelCore`, BlockerResolver).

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
  - settings: `setResponseMode(_:)`, `setUpstreamDNS(_:)` (one resolver: replaces the whole list),
    `setUpstreams(_:)` (added with fix 3, additive: resolvers in order, primary first, fallbacks
    after; trimmed, duplicates removed, `ConfigurationError.invalidUpstream(entry)` for an empty or
    space-containing entry, `invalidUpstream("")` for an empty list), `setLogAllQueries(_:)`,
    `setDeadlineResponse(_:)` (added with fix 3: `.silence`, the default, or `.servfail` when the
    upstream does not answer in time; stored in `FilterConfiguration.deadlineResponse`)
  - coverage (added with T12/T13, additive): `setCNAMEUncloaking(_:)` (default on),
    `setBuiltInSet(_:enabled:)` for `BuiltInDomainSet` `.firefoxCanary` (default on),
    `.dohResolvers` (default off: **can break apps that require their own DNS**), `.privateRelay`
    (default off: **removes a privacy protection; only on the user's explicit, informed choice,
    never as an app default**)
  - `installList(id:…)` (both forms) throws `ReservedListIDError(id:)` for ids starting with
    `"builtin."` (reserved for `BuiltInDomainSet`), before compiling, downloading or writing
  - telemetry: `refresh()` (fire-and-forget, reads off the main actor, coalesces overlapping
    calls), `refreshNow() async` (same, returns once published; added in fix 5),
    `startAutoRefresh(every:)`, `stopAutoRefresh()`, `clearEvents()` (empties `recentEvents`
    at once), `recentEventsLimit` (a new value applies at the next refresh with a full tail read)
  - `extensionStatus` is read synchronously in `init`; `recentEvents` is filled by the first
    refresh, shortly after `init` (await `refreshNow()` to wait for it)
- `TunnelState` (`notConfigured`, `disconnected`, `connecting`, `connected`, `reasserting`,
  `disconnecting`, `isActive`), `BlockerError`
- Re-exported: everything public in BlockerCore (`Schedule`, `BlockResponseMode`, …) and the
  aliases `FilterConfiguration`, `ListConfiguration`, `QueryEvent`, `QueryAction`, `TunnelStatus`,
  `DeadlineResponse` (`silence`, `servfail`; `CaseIterable`; added with fix 3),
  `ConfigurationError`, `ListDownloadError`, `ReservedListIDError` (added with T13: a separate
  struct, not a new `ConfigurationError` case, so apps switching exhaustively over
  `ConfigurationError` keep compiling). `BuiltInDomainSet` comes from BlockerCore.
- `FilterConfiguration` coverage fields (T12/T13; read leniently, missing or wrongly typed → the
  default): `cnameUncloaking` (true), `blockFirefoxCanary` (true), `blockKnownDoHResolvers`
  (false), `blockPrivateRelay` (false); helpers `isEnabled(_:)`, `setBuiltInSet(_:enabled:)`,
  `setCNAMEUncloaking(_:)`, `enabledBuiltInSets`, `FilterConfiguration.validateListID(_:)`.
  **`upsertList(_:)` now `throws`** (`ReservedListIDError`): a source change for code calling it
  directly on a configuration copy (the app does not).
- Built-in sets in the filter: after allowlist and custom rules (they still win), before the app's
  lists (a name in both reports the built-in id). Their blocks are **always NXDOMAIN**, whatever
  `responseMode` (Firefox's canary check and Apple's Private Relay network check expect it), also
  when reached through a CNAME. `QueryEvent.reason` is the set id (`builtin.firefox-canary`, …):
  map it with `BuiltInDomainSet(listID:)` (`summary` gives an English description), and do not
  look it up among the installed lists. They are not counted in `loadedDomains`.
- CNAME uncloaking: on a forwarded answer, the CNAME targets (at most 16) are decided in order
  with the filter in effect **when the answer arrives** (a reload while the query is in flight
  applies to it); an allowlisted queried name skips it, and the first target that is allowlisted
  or blocked decides. A blocked target → the client gets the block answer for its query (the
  target's reason picks the mode: NXDOMAIN for built-in sets), coalesced copies share that one
  reply, and the event has `action == .blocked`, `reason` = the target's reason,
  `cnameTarget` = the target, `upstream`/`latency` of the round trip.
- `FilterConfiguration.deadlineResponse` (fix 3): read leniently, missing or unknown → `.silence`.
- `FilterConfiguration.upstreams: [String]` (fix 3): the configured resolvers, primary first.
  `upstreamDNS` still works (source compatible): it reads the primary, and assigning it replaces
  the list with that single resolver. A configuration saved before fix 3 reads as a list of one;
  `config.json` keeps `upstreamDNS` = primary so an older extension still forwards to it.
- **Upstream privacy rule**: the SDK contacts only the resolvers the app configured. There is no
  default fallback: with one entry, nothing is ever sent anywhere else. Offering a fallback is the
  app's (or the user's) choice; same-provider pairs such as `["1.1.1.1", "1.0.0.1"]` (Cloudflare)
  or `["9.9.9.9", "149.112.112.112"]` (Quad9) are examples an app may suggest, never SDK defaults.
  Failover: 3 failed queries in a row (after retransmissions) move new queries to the next
  upstream; a `. NS` probe to the primary at most every 30 s (only while queries arrive) brings
  them back.
- `TunnelStatus` counters: `totalQueries`, `blocked`, `forwarded`, `upstreamFailures`,
  `ignoredPackets`, `overloadedQueries` (SERVFAIL because too many queries were pending),
  `tcpUpstreamRetries` (truncated upstream answers retried over TCP), `truncatedToClient`
  (answers too large for the client, replaced by a TC answer), `rejectedTCP` (client DNS-over-TCP
  attempts reset), `unparsedQueries` (queries the parser could not read, forwarded unchanged; also
  in `totalQueries`/`forwarded`), `clientRetransmissions` (same client address and port, DNS id and
  question received again while the first copy was pending; since fix 2 such copies are
  coalesced: not forwarded again, the single answer is written once; they count in
  `totalQueries` but not in `forwarded`),
  `blockedViaCNAME` (forwarded queries answered with the block answer because a CNAME target is
  blocked; added with T12; **also in `blocked`, not in `forwarded`**, so blocked + forwarded +
  failures still partition the forwarded/blocked outcomes),
  `upstreamMismatchedAnswers` (datagrams from the upstream dropped because they matched no pending
  query: wrong id or question, duplicate, late; a steady growth hints at a misbehaving resolver or
  forged answers; added with fix 1), `upstreamRetransmissions` (forwarded queries the tunnel sent
  again to the upstream because no answer came within the retransmission timeout; a query sent
  again twice counts once; added with fix 3), `upstreamFailovers` (switches to the next configured
  upstream after failures; returning to the primary not counted; added with fix 3),
  `activeUpstream: String?` (the upstream in use; nil before the first load or in older
  statuses; added with fix 3); plus memory,
  `loadedDomains` (custom rules + enabled lists; built-in sets excluded), `configRevision`,
  `lastReloadDuration`, `lastError`.
  Decoding is lenient: a status written by an older extension reads the new counters as 0.
- `TunnelStatus` session boundaries (all optional): `stoppedAt` (set by a clean stop; nil while
  running or when the extension was killed), `previousSessionStartedAt`, `previousSessionEndedAt`
  (the previous `stoppedAt`, or its last `updatedAt` after a crash/jetsam),
  `previousSessionEndedCleanly` (false = killed). The gap with filtering off is
  `previousSessionEndedAt ... startedAt`. nil in statuses written by older versions.
- `QueryEvent` details (all optional, nil for events written by older versions; `hasDetails`):
  `ipVersion`, `querySize`, `responseSize`, `responseCode`, `truncated`, `answers: [DNSRecord]`,
  `upstream` (the host that answered, the fallback after a failover; for failures the host it was
  last sent to), `latency`, `failure`, `unparsed` (true for a query that could not be parsed: `domain`
  is empty and `queryType` 0; such events are logged even when `logAllQueries` is off, so show them
  with a placeholder label instead of filtering out empty domains), `cnameTarget` (T12: the blocked
  CNAME target of a query blocked through its alias chain).
  Use `DNSRecordType.name(_:)` and `DNSResponseCode.name(_:)` for labels.

## Invariants
- No UI imports. NetworkExtension types never appear in the public API (the app must not import it).
- Every mutation goes through `commit`: edit → `revision += 1` → save to the App Group → send
  `reload` to the extension.
- Heavy work (list compilation, reading and decoding `status.json` and `events.jsonl`) runs off
  the main actor; only publishing happens on it.
- `refresh()`: at most one refresh runs at a time; calls during it trigger one more afterwards.
  Each refresh reads only the event lines written since the previous one (`EventLogCursor`);
  after a trim, a clear or a limit change it reads the newest `recentEventsLimit` again.
  `clearEvents()` resets the cursor and bumps a generation counter, so a read that started
  before it is discarded instead of republishing deleted events.
- Tests use the internal `init(options:container:)` (no App Group on macOS) and the
  `afterRefreshRead` hook.
