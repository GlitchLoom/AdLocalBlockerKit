# ADLocalBlockerKit – SDK repository instructions

On-device DNS filtering SDK for iOS: VPN profile control, a local "DNS-only" Packet Tunnel,
rules, blocklist compilation, storage shared with the extension, telemetry. No backend, no
accounts, no analytics. Consumed by the **ADLocalBlocker** app (local repository
`~/Projects/ADBlocker/ADLocalBlocker`), and designed to be reusable by other apps.

Reference: [README.md](README.md) (integration guide), [docs/list-updates.md](docs/list-updates.md).

## Layers
```
App (other repo)  ──uses──▶  BlockerKit     public API: BlockerClient, BlockerOptions, TunnelState
                                   │
App's extension   ──uses──▶  BlockerTunnel  BlockerPacketTunnelProvider (subclass and done)
                                   │        │
                                   │  BlockerPlatform  tunnel logic: DNSTunnelCore, DNSRequestProcessor,
                                   │        │          memory footprint
                                   │        ├──▶ BlockerResolver  upstream DNS forwarding: pooled DatagramTransports
                                   │        │                     (NWConnection), id rewriting + answer validation, TCP retry
                             BlockerStorage   App Group files and models: configuration (+ editing), status,
                                   │          event log, list compilation/download
                             BlockerCore      pure Swift: rules, compact lists, schedules, DNS protocol
```

| Target | Depends on | May import | Owner |
|---|---|---|---|
| BlockerCore | – | Foundation only | `core-engineer` |
| BlockerResolver | BlockerCore | Foundation, Network, Darwin, os (no UI, no NetworkExtension) | `platform-engineer` |
| BlockerStorage | BlockerCore | Foundation only (no UI, no Network, no NetworkExtension) | `platform-engineer` |
| BlockerPlatform | BlockerCore, BlockerStorage, BlockerResolver | Foundation, Network, Darwin, os (signposts and logging only; no UI, no NetworkExtension) | `platform-engineer` |
| BlockerKit | BlockerCore, BlockerStorage (not BlockerPlatform: the app never links the tunnel core) | + NetworkExtension, Combine (no UI) | `platform-engineer` |
| BlockerTunnel | BlockerPlatform, BlockerStorage | + NetworkExtension (no UI) | `platform-engineer` |
| BlockerTestSupport (test-only, not a product; `Tests/BlockerTestSupport`) | BlockerCore, BlockerResolver | Foundation, Network (no Testing) | `platform-engineer` |
| BlockerResolverTests (test-only) | BlockerResolver, BlockerTestSupport | + Testing | `platform-engineer` |
| BlockerStorageTests (test-only) | BlockerStorage, BlockerCore | + Testing | `platform-engineer` |
| BlockerBenchmarkTests (test-only) | BlockerPlatform, BlockerStorage, BlockerResolver, BlockerCore, BlockerTestSupport | + Testing, Darwin | `platform-engineer` |

`BlockerTestSupport` holds the packet builders, the `FakeDNSServer` (loss, delay, wrong ids or
questions, duplicates, silence) and the in-memory `FakeDatagramTransport`, shared by the test targets.
Dependency chains: BlockerKit → BlockerStorage → BlockerCore (app side);
BlockerTunnel → BlockerPlatform → {BlockerStorage, BlockerResolver} → BlockerCore (extension side).
Cross-module internals (e.g. `TunnelStatus.recordPreviousSession`, event log size constants) use
Swift `package` access, never `public`, so the apps' public surface stays unchanged.

**Rules (non-negotiable):**
1. No UI code (SwiftUI/UIKit) anywhere in the SDK. UI belongs to the app.
2. Only BlockerKit and BlockerTunnel import NetworkExtension; lower layers stay testable on macOS.
3. Everything app-specific is **injected** (`BlockerOptions`, lists, catalog): no hard-coded bundle
   ids, App Groups, list URLs or brand names.
4. The app talks to the SDK only through `BlockerKit` (and `BlockerTunnel` for the extension).
   Public API changes there are **breaking changes for the app**: document them in the target's
   `CLAUDE.md` and in the README, and report them.
5. No external dependencies without explicit approval. No circular dependencies.

## Working with agents
- The main session acts as the architect: it splits work, delegates, verifies integration.
- `core-engineer` edits only BlockerCore; `platform-engineer` edits BlockerResolver, BlockerStorage,
  BlockerPlatform, BlockerKit, BlockerTunnel, the test-support targets and `Package.swift`. Changes needed elsewhere go in the final report.
- **Definition of done**: `swift test` green, no new warnings, target `CLAUDE.md` updated when the
  API or an invariant changes.

## Commands
```bash
swift build            # builds everything, NetworkExtension included (macOS SDK)
swift test             # all tests
NETWORK_TESTS=1 swift test   # includes a real DNS forwarding test against 1.1.1.1
BENCHMARKS=1 swift test --filter BlockerBenchmarkTests                  # benchmarks, local fake upstream
BENCHMARKS=1 NETWORK_TESTS=1 swift test --filter BlockerBenchmarkTests  # + real upstream (BENCHMARK_UPSTREAM, default 1.1.1.1)
BENCHMARKS=1 swift test -c release --filter BlockerBenchmarkTests       # release-build numbers
```
Benchmarks print one `BENCH …` line per scenario (the numbers in `docs/tunnel-performance.md`)
and are skipped without `BENCHMARKS=1`.
The real tunnel can only be verified on an iPhone, through the app repository.

## Conventions
- Swift 5 language mode, iOS 17+ / macOS 14+ (macOS only for building and testing).
- Documentation and new code comments in English (some older comments are still in Italian).
- Tests with Swift Testing (`import Testing`, `@Test`, `#expect`).
- App Group files must stay **backward compatible** (`decodeIfPresent` with defaults), with tests
  that read the old format.
- Privacy: networking only to the upstream DNS servers the app configured (primary and optional
  fallbacks; the SDK never adds one) and to list sources requested by the app.
