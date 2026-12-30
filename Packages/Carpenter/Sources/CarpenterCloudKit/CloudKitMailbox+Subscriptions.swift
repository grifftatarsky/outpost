import CloudKit
import CarpenterKit
import Foundation
import os

// MARK: What this device asks to be told about

extension CloudKitMailbox {
    @discardableResult
    public func subscribeForInbox(_ wanted: [PushChannel] = [.inbox, .ring]) async -> [CKSubscription.ID] {
        do {
            try await seedRecordTypes()
        } catch {
            Diagnostics.sync.error(
                "push: could not make sure the ring's record type exists: \(String(describing: error), privacy: .public)")
            return []
        }
        do {
            var standing: [CKSubscription] = []
            do {
                standing = try await container.sharedCloudDatabase.allSubscriptions()
            } catch {
                Diagnostics.sync.error(
                    """
                    push: could not read the standing subscriptions, so nothing was swept — one \
                    naming a record type this container does not have fails the whole read, and \
                    then every stale subscription keeps firing: \
                    \(String(describing: error), privacy: .public)
                    """)
            }
            let keep = Set(wanted.map(\.subscriptionID))
            let stale = standing.map(\.subscriptionID).filter { !keep.contains($0) }
            let answered = try await container.sharedCloudDatabase.modifySubscriptions(
                saving: wanted.map { $0.subscription() }, deleting: stale)
            let saved = wanted.map(\.subscriptionID).filter { id in
                guard case .failure(let error)? = answered.saveResults[id] else { return true }
                Diagnostics.sync.error(
                    "push: \(id, privacy: .public) was refused: \(String(describing: error), privacy: .public)")
                return false
            }
            let hearsOpeners = wanted.contains(.openDrop) ? await listenForOpenersOfOwnLinks() : true
            Diagnostics.sync.notice(
                """
                push: watching contacts' spaces — silently for packets, visibly for rings only; \
                swept \(stale.count, privacy: .public) stale
                """)
            return hearsOpeners ? saved : saved.filter { $0 != PushChannel.openDrop.subscriptionID }
        } catch {
            Diagnostics.sync.error(
                "push: could not subscribe: \(String(describing: error), privacy: .public)")
            return []
        }
    }

    private func listenForOpenersOfOwnLinks() async -> Bool {
        do {
            let answered = try await container.privateCloudDatabase.modifySubscriptions(
                saving: [PushChannel.openDrop.subscription()], deleting: [])
            for (_, outcome) in answered.saveResults { _ = try outcome.get() }
            return true
        } catch {
            Diagnostics.sync.error(
                "push: could not listen for openers of this person's links: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    private func seedRecordTypes() async throws {
        let schema = CKRecordZone.ID(zoneName: "Schema")
        let database = container.privateCloudDatabase
        _ = try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: schema)], deleting: [])
        func seed(_ type: String) -> CKRecord {
            CKRecord(recordType: type, recordID: CKRecord.ID(recordName: "seed-\(type)", zoneID: schema))
        }
        let packet = seed(PacketRecord.type)
        packet[PacketWire.packetID] = "seed"
        let ring = seed(PairWire.ringType)
        ring[PairWire.ring] = "0"
        let receipt = seed(PairWire.receiptType)
        receipt[PairWire.receiptTag] = Data()
        let info = seed(PairWire.infoType)
        info[PairWire.hint] = Data()
        let seeds = [packet, ring, receipt, info]
        _ = try await database.modifyRecords(saving: seeds, deleting: [], savePolicy: .allKeys)
        _ = try? await database.modifyRecords(saving: [], deleting: seeds.map(\.recordID))
    }

    public func subscriptionReport() async -> String {
        func describe(_ database: CKDatabase, _ label: String) async -> [String] {
            guard let all = try? await database.allSubscriptions() else {
                return ["\(label): could not read subscriptions"]
            }
            if all.isEmpty { return ["\(label): none"] }
            return all.map { subscription in
                let type =
                    (subscription as? CKDatabaseSubscription)?.recordType
                    ?? (subscription as? CKRecordZoneSubscription)?.recordType
                    ?? (subscription as? CKQuerySubscription)?.recordType
                let info = subscription.notificationInfo
                let visible = info?.alertBody != nil || info?.shouldBadge == true
                return """
                    \(label): \(subscription.subscriptionID) \
                    recordType=\(type ?? "nil — FIRES ON EVERYTHING") \
                    \(visible ? "VISIBLE" : "silent") \
                    contentAvailable=\(info?.shouldSendContentAvailable == true)
                    """
            }
        }

        var lines = await describe(container.sharedCloudDatabase, "shared")
        lines.append(contentsOf: await describe(container.privateCloudDatabase, "private"))
        return lines.joined(separator: "\n")
    }
}
