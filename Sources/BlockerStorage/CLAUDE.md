# BlockerStorage

The **files shared through the App Group** and their models: configuration (and its editing),
tunnel status, event log, compiled lists, list compilation and download. Used on both sides: by
the app through BlockerKit (which depends only on this module and BlockerCore, so the app never
links the tunnel core) and by the extension through BlockerPlatform/BlockerTunnel.
Depends only on `BlockerCore`; imports Foundation only (`URLSession` for list downloads, `fstat`
through Foundation's Darwin re-export). No UI, no Network, no NetworkExtension.
Owner: `platform-engineer` agent.

## Contents
| File | Role |
|---|---|
| `Models.swift` | `FilterConfiguration`, `DeadlineResponse`, `ListConfiguration`, `QueryEvent`/`QueryAction`, `TunnelStatus` |
| `SharedContainer.swift` | Paths and read/write in the App Group; builds the `DomainFilter` from the configuration |
| `EventLog.swift` | `events.jsonl`: batched appends, trim by size, tail reads, incremental reads with `EventLogCursor` |
| `ConfigurationEditing.swift` | Pure editing of `FilterConfiguration`: block/allow, lists, schedules, upstreams, deadline response, coverage options; `ConfigurationError`, `ReservedListIDError` |
| `ListCompiler.swift` | `ListCompiler` (text → `CompiledList`), `ListDownloader` (HTTPS from the source), `SharedContainer.install(_:id:)`, `TunnelMessage` |

List compilation and download live here, not in BlockerPlatform: they are app-side preparation of
App Group files (compile, then write `lists/<id>.dset`), need only Foundation and BlockerCore, and
keeping them here is what lets BlockerKit drop its BlockerPlatform dependency.

## App Group layout (contract between app and extension)
```
config.json             FilterConfiguration – written by the app
lists/<id>.dset         compiled lists – written by the app, memory-mapped by the extension
lists/<id>.allow.dset   the list's `@@` exceptions, if any
status.json             TunnelStatus – written by the extension every ~3 s; read once at start to
                        record the previous session's boundaries (`stoppedAt` set by a clean stop)
events.jsonl            QueryEvent, one JSON line per event – appended by the extension in batches; when
                        it exceeds 1 MB it is rewritten atomically with the newest ~512 KB (whole lines),
                        so a trim happens about every 512 KB of new events. Read by the app from the
                        tail or incrementally (`EventLogCursor`: byte offset + inode).
                        Since the details change each event also carries IP version, sizes, rcode,
                        answers (max 16), upstream, latency, failure; forwarded queries are logged
                        when the response (or the failure) arrives. Unparsed queries are logged
                        with an empty domain and `unparsed: true`
```
After every change the app sends the `"reload"` message (`TunnelMessage.reload`) to the extension.

## Public API
Internal to the SDK: apps see these types only through BlockerKit's typealiases
(`FilterConfiguration`, `ListConfiguration`, `QueryEvent`, `QueryAction`, `TunnelStatus`,
`DeadlineResponse`, `ConfigurationError`, `ReservedListIDError`, `ListDownloadError`); the
extension uses them through BlockerTunnel.
- `SharedContainer(appGroupIdentifier:)` / `SharedContainer(baseURL:)`;
  `loadConfiguration()`, `saveConfiguration(_:)`, `installList(id:domains:exceptions:)`,
  `removeList(id:)`, `makeFilter(for:)`, `loadStatus()`, `saveStatus(_:)`,
  `appendEvents(_:)`, `recentEvents(limit:)` (reads only the tail), `clearEvents()`,
  `readEvents(after:limit:)` → `(events, cursor, reset)`: events after an `EventLogCursor`,
  newest first; `reset == true` (replace, not prepend) for a nil cursor or a replaced/shorter file
- `EventLogCursor(offset:fileNumber:)` (public, `Sendable`, `Equatable`): byte offset just after
  the last complete line read, and the file's inode
- `FilterConfiguration` editing: `block(_:)`, `allow(_:)`, `removeBlocked(_:)`, `removeAllowed(_:)`,
  `upsertList(_:)`, `removeList(_:)`, `setList(_:enabled:)`, `setSchedule(_:forList:)`,
  `setUpstreamDNS(_:)` (sets a **single-element** list), `setUpstreams(_:)` (fix 3: trims, rejects
  an empty list or an empty / space-containing entry with `invalidUpstream(entry)` (`""` for an
  empty list) without changing anything, removes duplicates case-insensitively keeping order),
  `setDeadlineResponse(_:)`, `list(id:)`
- `FilterConfiguration.upstreams: [String]` (fix 3): the resolvers in order, primary first; only
  these are ever contacted, no SDK fallback. `upstreamDNS` is now computed: `upstreams.first`
  (get), replaces the list with `[value]` (set). `init(…, upstreamDNS:, upstreams:, …)`: a non-empty
  `upstreams` wins, else `[upstreamDNS]`. Decoding: `upstreams` when present, non-empty after
  dropping blank entries and duplicates (a wrong type is ignored), else `[upstreamDNS ?? "1.1.1.1"]`.
  Encoding always writes **both** `upstreamDNS` (= primary, what an extension built before fix 3
  reads) and `upstreams`.
- `TunnelStatus.activeUpstream: String?` (the upstream new queries go to; nil before the first
  load and in older statuses) and `upstreamFailovers: Int` (switches away from an upstream after
  failures, cumulative for the session across reloads; 0 in older statuses), fix 3.
- `DeadlineResponse` (`silence`, `servfail`; lenient decoding: an unknown value reads as
  `.silence`), `FilterConfiguration.deadlineResponse` (default `.silence`; missing in older files)
- Coverage (T12/T13): `FilterConfiguration.cnameUncloaking` (default true), `blockFirefoxCanary`
  (true), `blockKnownDoHResolvers` (false), `blockPrivateRelay` (false); missing or wrongly typed
  → default. Editing: `setCNAMEUncloaking(_:)`, `setBuiltInSet(_:enabled:)`, `isEnabled(_:)`,
  `enabledBuiltInSets`; `validateListID(_:)` and `upsertList(_:)` (now `throws`) reject ids with the
  reserved `builtin.` prefix with `ReservedListIDError(id:)`, and so does
  `SharedContainer.installList(id:…)` before writing anything.
- `QueryEvent.cnameTarget: String?`, `TunnelStatus.blockedViaCNAME: Int` (lenient).
- `ListCompiler.compile(_:)`, `ListCompiler.synthetic(count:)`, `SharedContainer.install(_:id:)`,
  `ListDownloader(userAgent:maximumSize:).download(_:)`, `ListDownloadError`, `TunnelMessage.reload`

### `package` members (used by BlockerPlatform and the test targets, invisible to apps)
- `TunnelStatus.recordPreviousSession(_:)` (called by `DNSTunnelCore.start()`)
- `SharedContainer.maxEventFileSize` (1 MB), `SharedContainer.eventFileSizeAfterTrim` (512 KB)

Prefer `package` over `public` for anything another SDK module needs: the public surface is what
apps can see. `EventLog` itself stays internal (tests use `@testable import BlockerStorage`).

## Invariants
- **Backward compatibility** of the App Group files: models use `decodeIfPresent` with defaults.
  The phone may hold data written by previous versions, and app and extension may briefly run
  different versions after an update. Every new field must be covered by a test that reads the
  old format. Never rename or remove a coding key; add a new one instead.
- File names in the layout above are stable.
- Event log trim rule: above `SharedContainer.maxEventFileSize` (1 MB) keep the newest
  `SharedContainer.eventFileSizeAfterTrim` (512 KB) cut at a line boundary; never by line count.
  A trim reads only the kept ~512 KB (extension memory).
- Writers of a file serialize themselves: the extension writes status and events only from its
  I/O queue; the app writes configuration and lists and may delete the event log. Readers in the
  other process never see a partial file (atomic rewrites) and skip a partial last event line.
- Lists are written as `CompactDomainSet` files so the extension can memory-map them; compiling
  happens in the app only (it needs far more memory than loading the result).
- Network: only `ListDownloader`, only to the HTTPS URL the app asks for, with the app's
  `User-Agent`.
- Foundation and BlockerCore only: no UI, no Network, no NetworkExtension.

## Tests
```bash
swift test --filter BlockerStorageTests
```
`Tests/BlockerStorageTests` (no tunnel, no network):
- `StorageTests`: `SharedContainerTests` (paths, lists, old configuration and events),
  `QueryEventDetailsTests`, `ConfigurationEditingTests`, `ListCompilerTests` (incl. the downloader
  refusing plain HTTP).
- `EventLogTests`: trim by size, tail and incremental reads (`EventLogTrimTests`,
  `EventLogReadTests`). The tunnel writing the log from its I/O queue is tested in
  BlockerPlatformTests (`DNSTunnelCoreIOTests`).
- Old-format and editing tests per feature: `TunnelStatusCompatibilityTests`,
  `UpstreamListConfigurationTests`, `DeadlineResponseConfigurationTests`,
  `CNAMEUncloakingConfigurationTests`, `BuiltInCoverageConfigurationTests`. The matching tunnel
  behavior is tested in BlockerPlatformTests.
