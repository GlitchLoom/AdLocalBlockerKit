import Foundation
import Testing
@testable import BlockerKit
import BlockerStorage

// T12/T13: the coverage settings through the public facade (commit → saved configuration).

@Suite @MainActor struct CoverageSettingsTests {
    private func makeClient() -> (BlockerClient, SharedContainer) {
        let container = SharedContainer(baseURL: FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString))
        let options = BlockerOptions(appGroupIdentifier: "group.test", tunnelBundleIdentifier: "x",
                                     vpnDisplayName: "Test", userAgent: "Test")
        return (BlockerClient(options: options, container: container), container)
    }

    @Test func settersCommitAndSave() throws {
        let (client, container) = makeClient()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        #expect(client.configuration.cnameUncloaking)
        #expect(client.configuration.enabledBuiltInSets == [.firefoxCanary])

        let revision = client.configuration.revision
        try client.setCNAMEUncloaking(false)
        try client.setBuiltInSet(.privateRelay, enabled: true)
        try client.setBuiltInSet(.dohResolvers, enabled: true)
        try client.setBuiltInSet(.firefoxCanary, enabled: false)
        #expect(client.configuration.revision == revision + 4)

        let saved = container.loadConfiguration()
        #expect(saved == client.configuration)
        #expect(!saved.cnameUncloaking)
        #expect(saved.blockPrivateRelay && saved.blockKnownDoHResolvers && !saved.blockFirefoxCanary)
    }

    @Test func reservedListIDIsRejectedBeforeAnyWrite() async throws {
        let (client, container) = makeClient()
        defer { try? FileManager.default.removeItem(at: container.baseURL) }
        let revision = client.configuration.revision
        await #expect(throws: ReservedListIDError(id: "builtin.mine")) {
            try await client.installList(id: "builtin.mine", name: "Mine", text: "ads.example")
        }
        // Rejected before the download too (the URL is never contacted).
        await #expect(throws: ReservedListIDError(id: "builtin.remote")) {
            try await client.installList(id: "builtin.remote", name: "Remote",
                                         from: URL(string: "https://lists.invalid/x.txt")!)
        }
        #expect(client.configuration.revision == revision && client.configuration.lists.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: container.listURL(id: "builtin.mine").path))
        // Mapping a reason back to a built-in set through `import BlockerKit` alone.
        #expect(BuiltInDomainSet(listID: "builtin.private-relay") == .privateRelay)
        #expect(BuiltInDomainSet(listID: "ads") == nil)
    }
}
