// swift-tools-version: 5.9
import PackageDescription

// ADLocalBlockerKit – on-device DNS filtering SDK for iOS.
//
// Products used by an app:
//   BlockerKit     the public API for the app: VPN control, rules, lists, settings, telemetry.
//   BlockerTunnel  base class for the app's Packet Tunnel extension (subclass it, nothing else).
//
// Internal layers:
//   BlockerCore      pure Swift, no I/O: rules, compact lists, schedules, DNS protocol.
//   BlockerResolver  upstream DNS forwarding: datagram transports (NWConnection), UDP resolver, TCP retry.
//   BlockerStorage   App Group files and models: configuration (+ editing), status, event log,
//                    list compilation and download. Used by the app (through BlockerKit) and the tunnel.
//   BlockerPlatform  tunnel logic (DNSTunnelCore, DNSRequestProcessor), memory footprint.
//
// Test-only targets (never products):
//   BlockerTestSupport     packet builders, a fake DNS server and a fake datagram transport
//                          shared by the test targets.
//   BlockerBenchmarkTests  reproducible measurements; skipped unless BENCHMARKS=1.
//
// Rules: BlockerCore depends on nothing; BlockerResolver and BlockerStorage only on BlockerCore;
// BlockerPlatform on BlockerStorage, BlockerResolver and BlockerCore; BlockerKit on BlockerStorage
// and BlockerCore (the app never links the tunnel core); BlockerTunnel on BlockerPlatform and
// BlockerStorage. BlockerKit and BlockerTunnel are the only targets that import NetworkExtension.
let package = Package(
    name: "ADLocalBlockerKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "BlockerKit", targets: ["BlockerKit"]),
        .library(name: "BlockerTunnel", targets: ["BlockerTunnel"]),
    ],
    targets: [
        .target(name: "BlockerCore", exclude: ["CLAUDE.md"]),
        .target(name: "BlockerResolver", dependencies: ["BlockerCore"], exclude: ["CLAUDE.md"]),
        .target(name: "BlockerStorage", dependencies: ["BlockerCore"], exclude: ["CLAUDE.md"]),
        .target(name: "BlockerPlatform", dependencies: ["BlockerCore", "BlockerStorage", "BlockerResolver"],
                exclude: ["CLAUDE.md"]),
        .target(name: "BlockerKit", dependencies: ["BlockerCore", "BlockerStorage"], exclude: ["CLAUDE.md"]),
        .target(name: "BlockerTunnel", dependencies: ["BlockerPlatform", "BlockerStorage"], exclude: ["CLAUDE.md"]),

        // Test-only helpers: a regular target so any test target can depend on it, never a product.
        .target(name: "BlockerTestSupport", dependencies: ["BlockerCore", "BlockerResolver"],
                path: "Tests/BlockerTestSupport"),

        .testTarget(name: "BlockerCoreTests", dependencies: ["BlockerCore"]),
        .testTarget(name: "BlockerResolverTests", dependencies: ["BlockerResolver", "BlockerCore", "BlockerTestSupport"]),
        .testTarget(name: "BlockerStorageTests", dependencies: ["BlockerStorage", "BlockerCore"]),
        .testTarget(name: "BlockerPlatformTests",
                    dependencies: ["BlockerPlatform", "BlockerStorage", "BlockerResolver", "BlockerCore",
                                   "BlockerTestSupport"]),
        .testTarget(name: "BlockerKitTests", dependencies: ["BlockerKit", "BlockerStorage"]),
        .testTarget(name: "BlockerBenchmarkTests",
                    dependencies: ["BlockerPlatform", "BlockerStorage", "BlockerResolver", "BlockerCore",
                                   "BlockerTestSupport"]),
    ]
)
