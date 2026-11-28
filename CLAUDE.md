# ADLocalBlockerKit – SDK repository instructions

On-device DNS filtering SDK for iOS: VPN profile control, a local "DNS-only" Packet Tunnel,
rules, blocklist compilation, storage shared with the extension, telemetry. No backend, no
accounts, no analytics. Consumed by the **ADLocalBlocker** app (sibling local repository
`../ADLocalBlocker`), and designed to be reusable by other apps.

Reference: [README.md](README.md) (integration guide), [docs/list-updates.md](docs/list-updates.md).

## Layers
```
App (other repo)  ──uses──▶  BlockerKit     public API: BlockerClient, BlockerOptions, TunnelState
App's extension   ──uses──▶  BlockerTunnel  BlockerPacketTunnelProvider (subclass and done)
                                   │
                             BlockerPlatform  App Group storage, configuration editing, events,
                                   │          DNSTunnelCore, upstream DNS, list compilation/download
                             BlockerCore      pure Swift: rules, compact lists, schedules, DNS protocol
```

| Target | Depends on | May import | Owner |
|---|---|---|---|
| BlockerCore | – | Foundation only | `core-engineer` |
| BlockerPlatform | BlockerCore | Foundation, Network, Darwin (no UI, no NetworkExtension) | `platform-engineer` |
| BlockerKit | BlockerCore, BlockerPlatform | + NetworkExtension, Combine (no UI) | `platform-engineer` |
| BlockerTunnel | BlockerPlatform | + NetworkExtension (no UI) | `platform-engineer` |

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
- `core-engineer` edits only BlockerCore; `platform-engineer` edits BlockerPlatform, BlockerKit,
  BlockerTunnel and `Package.swift`. Changes needed elsewhere go in the final report.
- **Definition of done**: `swift test` green, no new warnings, target `CLAUDE.md` updated when the
  API or an invariant changes.

## Commands
```bash
swift build            # builds everything, NetworkExtension included (macOS SDK)
swift test             # all tests
NETWORK_TESTS=1 swift test   # includes a real DNS forwarding test against 1.1.1.1
```
The real tunnel can only be verified on an iPhone, through the app repository.

## Conventions
- Swift 5 language mode, iOS 17+ / macOS 14+ (macOS only for building and testing).
- Documentation and new code comments in English (some older comments are still in Italian).
- Tests with Swift Testing (`import Testing`, `@Test`, `#expect`).
- App Group files must stay **backward compatible** (`decodeIfPresent` with defaults), with tests
  that read the old format.
- Privacy: networking only to the user-chosen upstream DNS and to list sources requested by the app.
