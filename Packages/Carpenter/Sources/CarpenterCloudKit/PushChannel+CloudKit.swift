import CarpenterKit
import CloudKit

extension PushChannel {
    func notificationInfo(saying words: String?) -> CKSubscription.NotificationInfo {
        let info = CKSubscription.NotificationInfo()

        guard isVisible else {
            info.shouldSendContentAvailable = true
            return info
        }

        info.alertBody = words ?? MessageNotification.generic.title
        info.shouldSendMutableContent = true
        if self == .openers {
            info.shouldSendContentAvailable = true
            info.collapseIDKey = subscriptionID
        } else {
            info.soundName = "default"
        }
        return info
    }

    func subscription(inZone zone: CKRecordZone.ID? = nil, saying words: String? = nil) -> CKSubscription {
        let subscription: CKSubscription

        if let zone {
            let zoned = CKRecordZoneSubscription(zoneID: zone, subscriptionID: subscriptionID)
            zoned.recordType = recordType
            subscription = zoned
        } else {
            let database = CKDatabaseSubscription(subscriptionID: subscriptionID)
            database.recordType = recordType
            subscription = database
        }

        subscription.notificationInfo = notificationInfo(saying: words)
        return subscription
    }
}
