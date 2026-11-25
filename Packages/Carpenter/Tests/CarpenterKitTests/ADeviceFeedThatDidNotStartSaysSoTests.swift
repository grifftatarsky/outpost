import CarpenterKitTesting
import Foundation
import Testing

@testable import CarpenterApp
@testable import CarpenterKit

@MainActor
@Suite("A device feed that did not start says so", .tags(.sync))
struct ADeviceFeedThatDidNotStartSaysSoTests {
    private func settled(_ session: AppSession) async {
        await session.incomingTask?.value
    }

    @Test("A feed that fails to start is not said to have started, and one attached afterwards is")
    func aFailedStartIsKnown() async throws {
        let relay = InMemoryEntrySync.Relay()
        let session = TestSession.make()
        await session.load()
        try await session.createIdentity(displayName: "Alice")

        await relay.failNextStart()
        session.syncDevices(through: InMemoryEntrySync(relay: relay))
        await settled(session)
        #expect(!session.deviceFeedStarted, "the host has no other way to learn it should attach again")

        session.syncDevices(through: InMemoryEntrySync(relay: relay))
        await settled(session)
        #expect(session.deviceFeedStarted)
    }
}
