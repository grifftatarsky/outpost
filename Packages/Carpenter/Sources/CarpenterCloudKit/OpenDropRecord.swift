import CarpenterKit
import CloudKit
import Foundation

enum OpenDropRecord {
    static let type = OpenDropWire.recordType
    static let kind = OpenDropWire.kind
    static let sealed = OpenDropWire.sealed

    static func zone(for invite: UUID) -> CKRecordZone.ID {
        CKRecordZone.ID(zoneName: OpenDropWire.zonePrefix + invite.uuidString)
    }

    static func isDrop(_ zone: CKRecordZone.ID) -> Bool {
        zone.zoneName.hasPrefix(OpenDropWire.zonePrefix)
    }

    static func invite(of zone: CKRecordZone.ID) -> UUID? {
        guard isDrop(zone) else { return nil }
        let named = String(zone.zoneName.dropFirst(OpenDropWire.zonePrefix.count))
        guard let invite = UUID(uuidString: named), invite.uuidString == named else { return nil }
        return invite
    }

    static func share(in zone: CKRecordZone.ID) -> CKRecord.ID {
        CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zone)
    }

    static func record(of note: OpenDropNote, in zone: CKRecordZone.ID) -> CKRecord {
        let record = CKRecord(recordType: type, recordID: CKRecord.ID(recordName: note.name, zoneID: zone))
        record[kind] = note.kind
        record[sealed] = note.sealed
        return record
    }

    static func note(readWhole record: CKRecord) -> OpenDropNote {
        OpenDropNote(
            record: record.recordID.recordName, fields: everyField(of: record), storedAt: record.creationDate ?? .distantPast)
    }

    static func note(leftUnread record: CKRecord) -> OpenDropNote {
        OpenDropNote(
            record: record.recordID.recordName, fields: record.recordType == type ? [:] : overTheTripWire(record.recordType),
            storedAt: record.creationDate ?? .distantPast)
    }

    private static func overTheTripWire(_ type: String) -> [String: PacketField] {
        [type: .dataList([Data(count: OpenDropRules.tripBytes + 1)])]
    }

    private static func everyField(of record: CKRecord) -> [String: PacketField] {
        record.allKeys().reduce(into: [:]) { fields, key in
            switch record[key] {
            case let text as String: fields[key] = .string(text)
            case let list as [Data]: fields[key] = .dataList(list)
            case let data as Data: fields[key] = .data(data)
            case let other: fields[key] = .dataList([Data(count: min(bytes(of: other), OpenDropRules.tripBytes + 1))])
            }
        }
    }

    private static func bytes(of value: Any?) -> Int {
        switch value {
        case let asset as CKAsset:
            (try? asset.fileURL?.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        case let text as String: text.utf8.count
        case let data as Data: data.count
        case let reference as CKRecord.Reference: reference.recordID.recordName.utf8.count
        case let list as [Any]: list.reduce(0) { $0 + bytes(of: $1) }
        default: 8
        }
    }
}
