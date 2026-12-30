import CarpenterKit
import CloudKit
import Foundation
import os

// MARK: One zone per open link, in the inviter's own iCloud, that anybody holding the link can write into

extension CloudKitMailbox: OpenDropMailbox {
    public static let makesOpenDrops = true

    public func makeOpenDrop(for invite: UUID, in pairs: Pairs) async throws -> PairLink {
        guard Self.makesOpenDrops else { throw OpenInviteError.unavailable }
        let account: String
        do { account = try await self.account(in: pairs) } catch { throw Self.makingFailure(error) }
        let database = container.privateCloudDatabase
        let zone = OpenDropRecord.zone(for: invite)
        do {
            let made = try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: zone)], deleting: [])
            for (_, outcome) in made.saveResults { _ = try outcome.get() }
        } catch {
            throw Self.makingFailure(error)
        }
        do {
            return PairLink(account: account, url: try await shareWithAnyoneHoldingTheLink(zone))
        } catch {
            _ = try? await database.modifyRecordZones(saving: [], deleting: [zone])
            Diagnostics.sync.error("open link: the drop could not be shared, so it was deleted: \(String(describing: error), privacy: .public)")
            throw Self.makingFailure(error)
        }
    }

    public func ownOpenDrops(in pairs: Pairs) async throws -> [OpenDropSummary] {
        let database = container.privateCloudDatabase
        let zones = try await database.allRecordZones().map(\.zoneID).filter(OpenDropRecord.isDrop)
        let misnamed = zones.filter { OpenDropRecord.invite(of: $0) == nil }
        if !misnamed.isEmpty { _ = try? await database.modifyRecordZones(saving: [], deleting: misnamed) }
        let drops = zones.compactMap { zone in OpenDropRecord.invite(of: zone).map { (zone: zone, invite: $0) } }
        guard !drops.isEmpty else { return [] }
        let shares = try await database.records(for: drops.map { OpenDropRecord.share(in: $0.zone) }, desiredKeys: [])
        var listed: [OpenDropSummary] = []
        for drop in drops {
            switch shares[OpenDropRecord.share(in: drop.zone)] {
            case .success(let share)?:
                guard let openedAt = share.creationDate else { throw MailboxError.unavailable }
                listed.append(OpenDropSummary(invite: drop.invite, openedAt: openedAt))
            case .failure(let error as CKError)? where Self.dropGone.contains(error.code):
                continue
            case .failure(let error)?:
                throw error
            case nil:
                throw MailboxError.unavailable
            }
        }
        return listed.sorted { ($0.openedAt, $0.invite.uuidString) < ($1.openedAt, $1.invite.uuidString) }
    }

    public func readOwnOpenDrop(_ invite: UUID, in pairs: Pairs) async throws -> [OpenDropNote] {
        try await readDrop(OpenDropRecord.zone(for: invite), in: container.privateCloudDatabase)
    }

    public func writeOwnOpenDrop(_ note: OpenDropNote, to invite: UUID, in pairs: Pairs) async throws {
        try OpenDropRules.refuseOverweight(note)
        try await writeDrop(note, into: OpenDropRecord.zone(for: invite), in: container.privateCloudDatabase)
    }

    public func sweepOwnOpenDrop(_ invite: UUID, removing names: Set<String>, in pairs: Pairs) async throws {
        let zone = OpenDropRecord.zone(for: invite)
        let doomed = names.subtracting([CKRecordNameZoneWideShare]).sorted().map { CKRecord.ID(recordName: $0, zoneID: zone) }
        guard !doomed.isEmpty else { return }
        do {
            let result = try await container.privateCloudDatabase.modifyRecords(
                saving: [], deleting: doomed, savePolicy: .allKeys, atomically: false)
            for (_, outcome) in result.deleteResults {
                do {
                    try outcome.get()
                } catch let error as CKError where error.code == .unknownItem {
                    continue
                }
            }
        } catch {
            throw Self.dropFailure(error)
        }
    }

    public func deleteOwnOpenDrop(_ invite: UUID, in pairs: Pairs) async throws {
        do {
            let result = try await container.privateCloudDatabase.modifyRecordZones(
                saving: [], deleting: [OpenDropRecord.zone(for: invite)])
            for (_, outcome) in result.deleteResults { try outcome.get() }
        } catch {
            let failure = Self.dropFailure(error)
            if failure as? OpenInviteError == .gone { return }
            throw failure
        }
    }

    public func readTheirOpenDrop(_ drop: PairLink, in pairs: Pairs) async throws -> [OpenDropNote] {
        try await readDrop(try await joined(drop), in: container.sharedCloudDatabase)
    }

    public func writeTheirOpenDrop(_ note: OpenDropNote, to drop: PairLink, in pairs: Pairs) async throws {
        try OpenDropRules.refuseOverweight(note)
        try await writeDrop(note, into: try await joined(drop), in: container.sharedCloudDatabase)
    }

    public func leaveTheirOpenDrop(_ drop: PairLink, in pairs: Pairs) async throws {
        let metadata: CKShare.Metadata
        do {
            metadata = try await shareOf(drop)
        } catch OpenInviteError.gone {
            return
        }
        guard metadata.participantStatus == .accepted else { return }
        do {
            let result = try await container.sharedCloudDatabase.modifyRecordZones(
                saving: [], deleting: [metadata.share.recordID.zoneID])
            for (_, outcome) in result.deleteResults { try outcome.get() }
        } catch {
            let failure = Self.dropFailure(error)
            if failure as? OpenInviteError == .gone { return }
            throw failure
        }
    }

    public func eraseEveryOpenDrop() async throws {
        let mine = try await container.privateCloudDatabase.allRecordZones().map(\.zoneID).filter(OpenDropRecord.isDrop)
        if !mine.isEmpty { _ = try await container.privateCloudDatabase.modifyRecordZones(saving: [], deleting: mine) }
        let joined = try await container.sharedCloudDatabase.allRecordZones().map(\.zoneID).filter(OpenDropRecord.isDrop)
        if !joined.isEmpty { _ = try await container.sharedCloudDatabase.modifyRecordZones(saving: [], deleting: joined) }
        Diagnostics.sync.notice(
            "mailbox: erased \(mine.count, privacy: .public) open link drop(s) and left \(joined.count, privacy: .public)")
    }

    // MARK: Making, joining, reading and writing a drop

    private func shareWithAnyoneHoldingTheLink(_ zone: CKRecordZone.ID) async throws -> URL {
        let share = CKShare(recordZoneID: zone)
        share.publicPermission = .readWrite
        let result = try await container.privateCloudDatabase.modifyRecords(saving: [share], deleting: [], savePolicy: .allKeys)
        guard let saved = try result.saveResults[share.recordID]?.get() as? CKShare, saved.publicPermission == .readWrite,
            let url = saved.url
        else { throw OpenInviteError.unavailable }
        return url
    }

    private func shareOf(_ drop: PairLink) async throws -> CKShare.Metadata {
        let metadata: CKShare.Metadata
        do {
            metadata = try await container.shareMetadata(for: drop.url)
        } catch {
            throw Self.dropFailure(error)
        }
        guard metadata.participantRole != .owner else { throw OpenInviteError.yourOwnLink }
        guard metadata.share.owner.userIdentity.userRecordID?.recordName == drop.account,
            OpenDropRecord.invite(of: metadata.share.recordID.zoneID) != nil
        else {
            Diagnostics.sync.error("open link: a link's drop is not an open link's zone of the person who made it")
            throw OpenInviteError.unavailable
        }
        return metadata
    }

    private func joined(_ drop: PairLink) async throws -> CKRecordZone.ID {
        let metadata = try await shareOf(drop)
        if metadata.participantStatus != .accepted {
            do {
                _ = try await container.accept(metadata)
            } catch {
                throw Self.dropFailure(error)
            }
        }
        return metadata.share.recordID.zoneID
    }

    private func readDrop(_ zone: CKRecordZone.ID, in database: CKDatabase) async throws -> [OpenDropNote] {
        do {
            let listed = try await recordsListed(in: zone, of: database)
            let ours = listed.filter { $0.recordType == OpenDropRecord.type }.map(\.recordID)
            let tripped = listed.count > OpenDropRules.tripNotes
            let whole = ours.isEmpty || tripped ? [:] : try await database.records(for: ours, desiredKeys: nil)
            var notes: [OpenDropNote] = []
            for record in listed {
                guard !tripped, record.recordType == OpenDropRecord.type else {
                    notes.append(OpenDropRecord.note(leftUnread: record))
                    continue
                }
                switch whole[record.recordID] {
                case .success(let full)?: notes.append(OpenDropRecord.note(readWhole: full))
                case .failure(let error as CKError)? where error.code == .unknownItem: continue
                case .failure(let error)?: throw error
                case nil: throw MailboxError.unavailable
                }
            }
            return notes.sorted { $0.name < $1.name }
        } catch {
            throw Self.dropFailure(error)
        }
    }

    private func recordsListed(in zone: CKRecordZone.ID, of database: CKDatabase) async throws -> [CKRecord] {
        var found: [String: CKRecord] = [:]
        var token: CKServerChangeToken?
        while true {
            let batch = try await database.recordZoneChanges(inZoneWith: zone, since: token, desiredKeys: [])
            for (id, result) in batch.modificationResultsByID where id.recordName != CKRecordNameZoneWideShare {
                if let record = try? result.get().record { found[id.recordName] = record }
            }
            guard batch.moreComing, found.count <= OpenDropRules.tripNotes else { break }
            token = batch.changeToken
        }
        return found.keys.sorted().compactMap { found[$0] }
    }

    private func writeDrop(_ note: OpenDropNote, into zone: CKRecordZone.ID, in database: CKDatabase) async throws {
        do {
            try await save([OpenDropRecord.record(of: note, in: zone)], in: database)
        } catch {
            throw Self.writeFailure(error)
        }
    }

    // MARK: What iCloud's answers mean for a drop

    static func dropFailure(_ error: any Error) -> any Error {
        if error is OpenInviteError || error is MailboxFailure { return error }
        if let refusal = refusal(for: error) { return refusal }
        guard let error = error as? CKError else { return error }
        let codes = codes(of: error)
        if !codes.isDisjoint(with: dropGone) { return OpenInviteError.gone }
        if !codes.isDisjoint(with: dropRefused) { return OpenInviteError.unavailable }
        return error
    }

    static func writeFailure(_ error: any Error) -> any Error {
        let failure = dropFailure(error)
        if (failure as? CKError)?.code == .networkUnavailable { return MailboxError.notSent }
        guard let error = failure as? CKError, let refused = codes(of: error).first(where: noteRefused.contains) else {
            return failure
        }
        return OpenInviteError.refusedByICloud(code: refused.rawValue)
    }

    private static func codes(of error: CKError) -> Set<CKError.Code> {
        Set([error.code] + (error.partialErrorsByItemID?.values.compactMap { ($0 as? CKError)?.code } ?? []))
    }

    private static let noteRefused: Set<CKError.Code> = [.invalidArguments, .serverRejectedRequest]

    private static let dropGone: Set<CKError.Code> = [.zoneNotFound, .userDeletedZone, .unknownItem]

    private static let dropRefused: Set<CKError.Code> = [
        .permissionFailure, .participantMayNeedVerification, .tooManyParticipants,
    ]

    private static func makingFailure(_ error: any Error) -> any Error {
        refusal(for: error) ?? OpenInviteError.unavailable
    }
}
