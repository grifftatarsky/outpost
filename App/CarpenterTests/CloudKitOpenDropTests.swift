import CarpenterCloudKit
import CarpenterKit
import CarpenterKitTesting
import CloudKit
import Foundation
import Testing

enum LiveDrop {
    static func fresh() async throws -> CloudKitMailbox {
        let cloud = try await LiveCloudKit.mailbox()
        try await cloud.eraseEveryOpenDrop()
        return cloud
    }

    static var nobody: Pairs { Pairs(me: Identity.generate().id, hints: [:]) }

    static func zone(of invite: UUID) -> CKRecordZone.ID {
        CKRecordZone.ID(zoneName: OpenDropWire.zonePrefix + invite.uuidString)
    }

    static func share(of invite: UUID) async throws -> CKShare? {
        let id = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zone(of: invite))
        return try await CKContainer.default().privateCloudDatabase.record(for: id) as? CKShare
    }

    static func note(_ kind: String, weighing weight: Int = 600, named name: String? = nil) -> OpenDropNote {
        OpenDropNote(
            name: name ?? kind + "-" + LiveCloudKit.bytes(32).lowercaseHex, kind: kind,
            sealed: LiveCloudKit.bytes(weight - kind.utf8.count))
    }

    static func record(_ name: String, type: String, in zone: CKRecordZone.ID, fields: [String: any __CKRecordObjCValue])
        -> CKRecord
    {
        let record = CKRecord(recordType: type, recordID: CKRecord.ID(recordName: name, zoneID: zone))
        for (key, value) in fields { record[key] = value }
        return record
    }

    static func save(_ records: [CKRecord], in database: CKDatabase) async throws {
        let result = try await database.modifyRecords(saving: records, deleting: [], savePolicy: .allKeys, atomically: false)
        for (_, outcome) in result.saveResults { _ = try outcome.get() }
    }

    static func asset(of bytes: Int) throws -> CKAsset {
        let file = URL.temporaryDirectory.appending(path: "open-drop-asset-\(UUID().uuidString)")
        try LiveCloudKit.bytes(bytes).write(to: file)
        return CKAsset(fileURL: file)
    }
}

@Suite(
    "An open link's drop against a real CloudKit account",
    .enabled(if: LiveCloudKit.isAsked),
    .serialized)
struct CloudKitOpenDropTests {
    private func owner(_ rule: OpenDropContract.Rule, on cloud: CloudKitMailbox, board: MemoryBoard = MemoryBoard())
        async throws
    {
        try await OpenDropContract.run(rule, as: .owner, on: cloud, board: board, afterWrite: LiveCloudKit.afterWrite(cloud))
    }

    @Test("D1: a drop made is listed with iCloud's time, by its owner")
    func d1ADropMadeIsListed() async throws {
        let cloud = try await LiveDrop.fresh()
        try await owner(.d1, on: cloud)
        try await cloud.eraseEveryOpenDrop()
    }

    @Test("A drop is the zone Open-<invite id>, shared with anyone holding its link, read and write, with no title")
    func aDropCarriesItsNames() async throws {
        let cloud = try await LiveDrop.fresh()
        let invite = UUID()
        let link = try await cloud.makeOpenDrop(for: invite, in: LiveDrop.nobody)
        let zones = try await CKContainer.default().privateCloudDatabase.allRecordZones().map(\.zoneID.zoneName)
        #expect(zones.contains("Open-" + invite.uuidString))
        let share = try #require(try await LiveDrop.share(of: invite))
        #expect(share.publicPermission == .readWrite)
        #expect(share[CKShare.SystemFieldKey.title] == nil, "a drop's share carries a title")
        #expect(share[CKShare.SystemFieldKey.thumbnailImageData] == nil, "a drop's share carries a picture")
        #expect(share.url == link.url)
        #expect(link.account == (try await CKContainer.default().userRecordID().recordName))
        let listed = try await cloud.ownOpenDrops(in: LiveDrop.nobody).filter { $0.invite == invite }
        #expect(listed.map(\.openedAt) == [try #require(share.creationDate)], "the open time is not the share's iCloud time")
        try await cloud.eraseEveryOpenDrop()
    }

    @Test("D4: a note over the ceiling is refused before writing, from either side, and one at the ceiling goes")
    func aNoteOverTheCeilingIsRefusedBeforeWriting() async throws {
        let cloud = try await LiveDrop.fresh()
        let invite = UUID()
        _ = try await cloud.makeOpenDrop(for: invite, in: LiveDrop.nobody)
        let ceiling = OpenDropRules.noteByteCeiling
        let over = LiveDrop.note(OpenDropWire.claim, weighing: ceiling + 1)
        await #expect(throws: OpenInviteError.tooLarge(bytes: ceiling + 1, ceiling: ceiling)) {
            try await cloud.writeOwnOpenDrop(over, to: invite, in: LiveDrop.nobody)
        }
        let nowhere = PairLink(account: "_nobody", url: URL(string: "https://www.icloud.com/share/0000000000000000000000000")!)
        await #expect(throws: OpenInviteError.tooLarge(bytes: ceiling + 1, ceiling: ceiling)) {
            try await cloud.writeTheirOpenDrop(over, to: nowhere, in: LiveDrop.nobody)
        }
        let at = LiveDrop.note(OpenDropWire.answer, weighing: ceiling)
        try await cloud.writeOwnOpenDrop(at, to: invite, in: LiveDrop.nobody)
        let read = try await cloud.readOwnOpenDrop(invite, in: LiveDrop.nobody)
        #expect(read.map(\.name) == [at.name])
        #expect(read.first?.sealed == at.sealed)
        try await cloud.eraseEveryOpenDrop()
    }

    @Test("D5: once the owner deletes the drop it is not listed, reading it says gone, and deleting again is fine")
    func d5ADeletedDropIsGone() async throws {
        let cloud = try await LiveDrop.fresh()
        let board = MemoryBoard()
        await board.leave("joined", as: OpenDropContract.boardName(.d5, .participant, "joined"))
        try await owner(.d5, on: cloud, board: board)
        let invite = try #require(UUID(uuidString: try await board.read(OpenDropContract.boardName(.d5, .owner, "invite"))))
        try await cloud.deleteOwnOpenDrop(invite, in: LiveDrop.nobody)
        await #expect(throws: OpenInviteError.gone) {
            try await cloud.writeOwnOpenDrop(LiveDrop.note(OpenDropWire.answer), to: invite, in: LiveDrop.nobody)
        }
    }

    @Test("D6: the owner removing named notes removes only those")
    func d6TheOwnerRemovesOnlyTheNotesItNames() async throws {
        let cloud = try await LiveDrop.fresh()
        try await owner(.d6, on: cloud)
        try await cloud.eraseEveryOpenDrop()
    }

    @Test("D8: nothing in a drop is a packet or a space, and erasing spaces leaves a drop alone")
    func aDropIsNeverAPairSpace() async throws {
        let cloud = try await LiveDrop.fresh()
        try await owner(.d8, on: cloud)
        let listed = try await cloud.ownOpenDrops(in: LiveDrop.nobody)
        #expect(listed.count == 1)
        try await cloud.eraseEverySpace()
        #expect(try await cloud.ownOpenDrops(in: LiveDrop.nobody) == listed, "erasing pair spaces took a drop with it")
        try await cloud.eraseEveryOpenDrop()
    }

    @Test("Notes come back sorted by name, whatever order they were written in")
    func notesComeBackInNameOrder() async throws {
        let cloud = try await LiveDrop.fresh()
        let invite = UUID()
        _ = try await cloud.makeOpenDrop(for: invite, in: LiveDrop.nobody)
        let names = (0..<6).map { "claim-" + String(repeating: String($0), count: 64) }
        for name in names.reversed() {
            try await cloud.writeOwnOpenDrop(LiveDrop.note(OpenDropWire.claim, named: name), to: invite, in: LiveDrop.nobody)
        }
        for _ in 0..<4 {
            #expect(try await cloud.readOwnOpenDrop(invite, in: LiveDrop.nobody).map(\.name) == names)
        }
        try await cloud.eraseEveryOpenDrop()
    }

    @Test("A record of another type is left unread and weighs over the trip wire; one with a field missing is weighed whole")
    func aRecordOfAnotherTypeIsDeletedUnread() async throws {
        let cloud = try await LiveDrop.fresh()
        let invite = UUID()
        _ = try await cloud.makeOpenDrop(for: invite, in: LiveDrop.nobody)
        let zone = LiveDrop.zone(of: invite)
        let honest = LiveDrop.note(OpenDropWire.claim)
        try await cloud.writeOwnOpenDrop(honest, to: invite, in: LiveDrop.nobody)
        try await LiveDrop.save(
            [
                LiveDrop.record("claim-packet", type: "SyncPacket", in: zone, fields: ["ciphertext": LiveCloudKit.bytes(20_000) as NSData]),
                LiveDrop.record("claim-photo", type: "Attachment", in: zone, fields: ["blob": try LiveDrop.asset(of: 200_000)]),
                LiveDrop.record("claim-nokind", type: OpenDropWire.recordType, in: zone, fields: ["sealed": LiveCloudKit.bytes(2_000) as NSData]),
            ], in: CKContainer.default().privateCloudDatabase)

        let read = try await cloud.readOwnOpenDrop(invite, in: LiveDrop.nobody)
        #expect(Set(read.map(\.name)) == [honest.name, "claim-packet", "claim-photo", "claim-nokind"])
        for name in ["claim-packet", "claim-photo"] {
            let note = try #require(read.first { $0.name == name })
            #expect(note.kind == OpenDropWire.malformed && note.sealed.isEmpty, "\(name) was read")
            #expect(OpenDropRules.weigh(note) > OpenDropRules.tripBytes, "\(name) did not trip the drop")
        }
        let missing = try #require(read.first { $0.name == "claim-nokind" })
        #expect(missing.kind == OpenDropWire.malformed && missing.sealed.isEmpty)
        #expect(OpenDropRules.weigh(missing) >= 2_000, "a record with a field missing was weighed at less than it holds")
        #expect(read.first { $0.name == honest.name }?.sealed == honest.sealed)

        try await cloud.sweepOwnOpenDrop(invite, removing: ["claim-packet", "claim-photo", "claim-nokind"], in: LiveDrop.nobody)
        #expect(try await cloud.readOwnOpenDrop(invite, in: LiveDrop.nobody).map(\.name) == [honest.name])
        try await cloud.eraseEveryOpenDrop()
    }

    @Test("The share record is never read as a note and never swept")
    func theShareRecordIsNeverSwept() async throws {
        let cloud = try await LiveDrop.fresh()
        let invite = UUID()
        _ = try await cloud.makeOpenDrop(for: invite, in: LiveDrop.nobody)
        #expect(try await cloud.readOwnOpenDrop(invite, in: LiveDrop.nobody).isEmpty)
        try await cloud.sweepOwnOpenDrop(invite, removing: [CKRecordNameZoneWideShare, "claim-never-written"], in: LiveDrop.nobody)
        #expect(try await LiveDrop.share(of: invite) != nil, "a sweep deleted the drop's share")
        #expect(try await cloud.ownOpenDrops(in: LiveDrop.nobody).map(\.invite) == [invite])
        try await cloud.eraseEveryOpenDrop()
    }

    @Test("An Open- zone whose name is not an invite id is deleted when the drops are listed")
    func aMisnamedOpenZoneIsDeleted() async throws {
        let cloud = try await LiveDrop.fresh()
        let misnamed = CKRecordZone.ID(zoneName: OpenDropWire.zonePrefix + "not-an-invite")
        _ = try await CKContainer.default().privateCloudDatabase.modifyRecordZones(saving: [CKRecordZone(zoneID: misnamed)], deleting: [])
        #expect(try await cloud.ownOpenDrops(in: LiveDrop.nobody).isEmpty)
        let zones = try await CKContainer.default().privateCloudDatabase.allRecordZones().map(\.zoneID)
        #expect(!zones.contains(misnamed), "a misnamed Open- zone was left standing")
    }

    @Test("A second device on the account lists the drop and deletes it, and the first then finds it gone")
    func aSecondDeviceOnTheAccountDeletesTheDropAndTheFirstFindsItGone() async throws {
        let maker = try await LiveDrop.fresh()
        let other = CloudKitMailbox(container: CKContainer.default())
        let invite = UUID()
        _ = try await maker.makeOpenDrop(for: invite, in: LiveDrop.nobody)
        try await maker.writeOwnOpenDrop(LiveDrop.note(OpenDropWire.answer), to: invite, in: LiveDrop.nobody)

        #expect(try await other.ownOpenDrops(in: LiveDrop.nobody).map(\.invite) == [invite])
        try await other.deleteOwnOpenDrop(invite, in: LiveDrop.nobody)

        #expect(try await maker.ownOpenDrops(in: LiveDrop.nobody).isEmpty)
        await #expect(throws: OpenInviteError.gone) { _ = try await maker.readOwnOpenDrop(invite, in: LiveDrop.nobody) }
        await #expect(throws: OpenInviteError.gone) {
            try await maker.writeOwnOpenDrop(LiveDrop.note(OpenDropWire.answer), to: invite, in: LiveDrop.nobody)
        }
        await #expect(throws: OpenInviteError.gone) {
            try await maker.sweepOwnOpenDrop(invite, removing: ["claim-x"], in: LiveDrop.nobody)
        }
    }
}
