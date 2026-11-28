import Foundation
import Testing
import BlockerKit

/// The facade must expose everything the app needs through `import BlockerKit` alone.
@Suite struct PublicSurfaceTests {
    @Test func coreAndPlatformTypesAreVisible() {
        let schedule = Schedule(startMinute: 22 * 60, endMinute: 8 * 60)
        var configuration = FilterConfiguration()
        #expect(throws: Never.self) { try configuration.block("Ads.Example.com") }
        #expect(configuration.customBlocked == ["ads.example.com"])
        #expect(BlockResponseMode.allCases.count == 2)
        #expect(TunnelState.connected.isActive)
        #expect(!TunnelState.disconnected.isActive)
        _ = schedule
    }

    @Test func optionsFromBundleFailWithoutInfoKeys() {
        // The test runner's bundle has no AppGroupIdentifier.
        #expect(throws: BlockerError.missingInfoKey("AppGroupIdentifier")) {
            try BlockerOptions.fromMainBundle(vpnDisplayName: "Test")
        }
    }

    @Test @MainActor func clientRequiresAValidAppGroup() {
        let options = BlockerOptions(appGroupIdentifier: "", tunnelBundleIdentifier: "x",
                                     vpnDisplayName: "Test", userAgent: "Test")
        #expect(throws: BlockerError.appGroupUnavailable("")) { try BlockerClient(options: options) }
    }
}
