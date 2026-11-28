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
//   BlockerPlatform  App Group storage, configuration, events, tunnel logic, upstream DNS, list compilation.
//
// Rules: BlockerCore depends on nothing; BlockerPlatform only on BlockerCore;
// BlockerKit and BlockerTunnel are the only targets that import NetworkExtension.
let package = Package(
    name: "ADLocalBlockerKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "BlockerKit", targets: ["BlockerKit"]),
        .library(name: "BlockerTunnel", targets: ["BlockerTunnel"]),
    ],
    targets: [
        .target(name: "BlockerCore", exclude: ["CLAUDE.md"]),
        .target(name: "BlockerPlatform", dependencies: ["BlockerCore"], exclude: ["CLAUDE.md"]),
        .target(name: "BlockerKit", dependencies: ["BlockerCore", "BlockerPlatform"], exclude: ["CLAUDE.md"]),
        .target(name: "BlockerTunnel", dependencies: ["BlockerPlatform"], exclude: ["CLAUDE.md"]),

        .testTarget(name: "BlockerCoreTests", dependencies: ["BlockerCore"]),
        .testTarget(name: "BlockerPlatformTests", dependencies: ["BlockerPlatform", "BlockerCore"]),
        .testTarget(name: "BlockerKitTests", dependencies: ["BlockerKit"]),
    ]
)
