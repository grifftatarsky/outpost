import CarpenterKit
import CloudKit
import Testing

@testable import CarpenterCloudKit

@Suite("The device feed sweeps only its own subscriptions", .tags(.sync))
struct TheDeviceFeedSweepsOnlyItsOwnSubscriptionsTests {
    @Test("A subscription the host app made is left alone")
    func hostSubscriptionsStay() {
        let standing = [
            PushChannel.deviceFeed.subscriptionID,
            "CKSyncEngine-private-database-subscription",
            "com.example.host.lists",
        ]
        #expect(
            CloudKitEntrySync.subscriptionsToSweep(from: standing).isEmpty,
            "the host app's own sync would stop hearing pushes")
    }

    @Test("A channel of its own that has no place in the private database is swept")
    func ownStraysGo() {
        let standing = [
            PushChannel.inbox.subscriptionID,
            "com.example.host.lists",
            PushChannel.ring.subscriptionID,
            PushChannel.deviceFeed.subscriptionID,
        ]
        #expect(
            CloudKitEntrySync.subscriptionsToSweep(from: standing)
                == [PushChannel.inbox.subscriptionID, PushChannel.ring.subscriptionID])
    }

    @Test("The device feed's own subscription is never swept")
    func feedStays() {
        #expect(
            CloudKitEntrySync.subscriptionsToSweep(from: [PushChannel.deviceFeed.subscriptionID])
                .isEmpty)
    }
}
