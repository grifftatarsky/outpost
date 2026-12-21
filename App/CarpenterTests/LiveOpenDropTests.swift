@testable import CarpenterApp
import CarpenterCloudKit
import CarpenterKit
import CarpenterKitTesting
import CloudKit
import Foundation
import Testing

extension LiveDrop {
    static let scheme = "opentest"

    static let twoAccountRules: [OpenDropContract.Rule] = [.d1, .d2, .d3, .d4, .d5, .d7]

    static func joinedZone(of drop: PairLink) async throws -> CKRecordZone.ID {
        try await CKContainer.default().shareMetadata(for: drop.url).share.recordID.zoneID
    }

    static func drop(of link: URL) throws -> PairLink {
        try #require(InviteLink.readOpen(link, scheme: LiveDrop.scheme)).invite.drop
    }

    static func link(_ name: String) async throws -> URL {
        try #require(URL(string: try await LivePair.waitFor(name)))
    }
}

@Suite(
    "An open link's drop keeps the contract between two iCloud accounts",
    .enabled(if: LiveCloudKit.isAsked && !LivePairRun.role.isEmpty),
    .serialized)
struct LiveOpenDropContractTests {
    @Test(.enabled(if: LivePairRun.role == "alice"), arguments: LiveDrop.twoAccountRules)
    func asAlice(_ rule: OpenDropContract.Rule) async throws {
        let cloud = try await LiveCloudKit.mailbox()
        try await OpenDropContract.run(
            rule, as: .owner, on: cloud, board: LivePairBoard(), afterWrite: LiveCloudKit.afterWrite(cloud))
    }

    @Test(.enabled(if: LivePairRun.role == "bob"), arguments: LiveDrop.twoAccountRules)
    func asBob(_ rule: OpenDropContract.Rule) async throws {
        let cloud = try await LiveCloudKit.mailbox()
        try await OpenDropContract.run(
            rule, as: .participant, on: cloud, board: LivePairBoard(), afterWrite: LiveCloudKit.afterWrite(cloud))
    }

    @Test("D9: the owner sees the participant who joined, and no name, email address or phone number",
        .enabled(if: LivePairRun.role == "alice"))
    func d9WhatTheOwnerSeesOfAParticipant() async throws {
        let cloud = try await LiveCloudKit.mailbox()
        let board = LivePairBoard()
        try await OpenDropContract.run(.d9, as: .owner, on: cloud, board: board, afterWrite: LiveCloudKit.afterWrite(cloud))
        let invite = try #require(UUID(uuidString: try await board.read(OpenDropContract.boardName(.d9, .owner, "invite"))))
        _ = try await board.read(OpenDropContract.boardName(.d9, .participant, "account"))
        try await Task.sleep(for: .seconds(3))

        let share = try #require(try await LiveDrop.share(of: invite))
        let others = share.participants.filter { $0.role != .owner }
        let seen = others.map { participant in
            [
                "role=\(participant.role.rawValue)",
                "permission=\(participant.permission.rawValue)",
                "acceptanceStatus=\(participant.acceptanceStatus.rawValue)",
                "nameComponents=\(participant.userIdentity.nameComponents == nil ? "nil" : "PRESENT")",
                "emailAddress=\(participant.userIdentity.lookupInfo?.emailAddress == nil ? "nil" : "PRESENT")",
                "phoneNumber=\(participant.userIdentity.lookupInfo?.phoneNumber == nil ? "nil" : "PRESENT")",
            ].joined(separator: " ")
        }
        try await LivePair.leave(
            "participants other than the owner: \(others.count)\n" + seen.joined(separator: "\n"), as: "participant-seen")
        #expect(!others.isEmpty, "the owner's share lists nobody who joined")
        for participant in others {
            #expect(participant.userIdentity.nameComponents == nil, "the owner sees a participant's name")
            #expect(participant.userIdentity.lookupInfo?.emailAddress == nil, "the owner sees a participant's email address")
            #expect(participant.userIdentity.lookupInfo?.phoneNumber == nil, "the owner sees a participant's phone number")
        }
        _ = try await board.read("owner-seen")
        try await cloud.deleteOwnOpenDrop(invite, in: LiveDrop.nobody)
    }

    @Test("D9, guarantee 8: the participant sees no name, email address or phone number of the owner, before joining or after",
        .enabled(if: LivePairRun.role == "bob"))
    func d9WhatAParticipantSeesOfTheOwner() async throws {
        let cloud = try await LiveCloudKit.mailbox()
        let board = LivePairBoard()
        let drop = try #require(OpenDropContract.link(from: try await board.read(OpenDropContract.boardName(.d9, .owner, "link"))))
        let container = CKContainer.default()
        let before = try await container.shareMetadata(for: drop.url)
        try await OpenDropContract.run(.d9, as: .participant, on: cloud, board: board, afterWrite: LiveCloudKit.afterWrite(cloud))
        let after = try await container.shareMetadata(for: drop.url)
        let me = after.share.currentUserParticipant?.userIdentity.userRecordID

        var seen: [(String, CKUserIdentity)] = [
            ("before joining, ownerIdentity", before.ownerIdentity),
            ("before joining, share.owner", before.share.owner.userIdentity),
            ("after joining, ownerIdentity", after.ownerIdentity),
            ("after joining, share.owner", after.share.owner.userIdentity),
        ]
        seen += after.share.participants.filter { $0.role != .owner && $0.userIdentity.userRecordID != me }
            .map { ("after joining, another participant", $0.userIdentity) }
        let lines = seen.map { place, identity in
            [
                place + ":",
                "nameComponents=\(identity.nameComponents == nil ? "nil" : "PRESENT")",
                "emailAddress=\(identity.lookupInfo?.emailAddress == nil ? "nil" : "PRESENT")",
                "phoneNumber=\(identity.lookupInfo?.phoneNumber == nil ? "nil" : "PRESENT")",
            ].joined(separator: " ")
        }
        try await LivePair.leave(lines.joined(separator: "\n"), as: "owner-seen")
        for (place, identity) in seen {
            #expect(identity.nameComponents == nil, "the participant sees a name, \(place)")
            #expect(identity.lookupInfo?.emailAddress == nil, "the participant sees an email address, \(place)")
            #expect(identity.lookupInfo?.phoneNumber == nil, "the participant sees a phone number, \(place)")
        }
    }

    @Test(.enabled(if: LivePairRun.role == "alice"))
    func d10MakeAndWrite() async throws {
        let cloud = try await LiveCloudKit.mailbox()
        let board = LivePairBoard()
        try await OpenDropContract.run(.d10, as: .owner, on: cloud, board: board, afterWrite: LiveCloudKit.afterWrite(cloud))
        _ = try await board.read("participant-delete")
        let invite = try #require(UUID(uuidString: try await board.read(OpenDropContract.boardName(.d10, .owner, "invite"))))
        try await cloud.deleteOwnOpenDrop(invite, in: LiveDrop.nobody)
    }

    @Test("D10, measured: whether a participant can delete a note the owner wrote", .enabled(if: LivePairRun.role == "bob"))
    func d10WhatAParticipantCanDelete() async throws {
        let cloud = try await LiveCloudKit.mailbox()
        let board = LivePairBoard()
        try await OpenDropContract.run(.d10, as: .participant, on: cloud, board: board, afterWrite: LiveCloudKit.afterWrite(cloud))
        let drop = try #require(OpenDropContract.link(from: try await board.read(OpenDropContract.boardName(.d10, .owner, "link"))))
        let ownersNote = try #require(
            try await board.read(OpenDropContract.boardName(.d10, .owner, "note")).split(separator: "\n").first.map(String.init))
        let shared = CKContainer.default().sharedCloudDatabase
        let id = CKRecord.ID(recordName: ownersNote, zoneID: try await LiveDrop.joinedZone(of: drop))

        let answer: String
        do {
            let result = try await shared.modifyRecords(saving: [], deleting: [id], savePolicy: .allKeys, atomically: false)
            try result.deleteResults[id]?.get()
            answer = "accepted"
        } catch {
            answer = "refused: \(String(describing: error))"
        }
        try await Task.sleep(for: .seconds(3))
        let stillThere = (try? await shared.record(for: id)) != nil
        try await LivePair.leave(
            """
            the owner's note: delete \(answer); the note is \(stillThere ? "still there" : "gone")
            another participant's note: not measured; it needs a third Apple Account
            """, as: "participant-delete")
    }
}

@Suite(
    "Two people on two iCloud accounts join by an open link, plain and secure",
    .enabled(if: LiveCloudKit.isAsked && !LivePairRun.role.isEmpty),
    .serialized)
@MainActor
struct LiveOpenInviteTests {
    private func comparing(_ id: UUID, _ session: AppSession) -> String? {
        if case .comparing(let phrase, _)? = session.openInviteStatus(id) { return phrase }
        if case .comparing(let phrase)? = session.takenOpenInviteStatus(id) { return phrase }
        return nil
    }

    @Test(.enabled(if: LivePairRun.role == "ann"))
    func ann() async throws {
        let cloud = try await LiveCloudKit.mailbox()
        try? await cloud.eraseEverySpace()
        try? await cloud.eraseEveryOpenDrop()
        let ann = LivePair.session()
        await ann.load()
        try await ann.createIdentity(displayName: "Ann")
        let porch = try await ann.createRoom(named: "Porch")
        let pairs = try #require(ann.pairs())

        let plain = try await ann.makeOpenInvite(in: porch, mode: .firstToOpen, scheme: LiveDrop.scheme, through: cloud)
        try LivePair.leave(plain.link.absoluteString, as: "ann-plain-link")
        _ = try await LivePair.waitFor("ben-junk-written")
        try await ann.sync(through: cloud, media: cloud)
        let left = try await cloud.readOwnOpenDrop(plain.invite.id, in: pairs).map(\.name)
        #expect(left.isEmpty, "a round left junk in the drop: \(left)")
        try LivePair.leave("swept", as: "ann-swept")

        try await LivePair.until("Ben to join by the plain link", ann, through: cloud) {
            guard case .joined? = ann.openInviteStatus(plain.invite.id) else { return false }
            return try await !cloud.ownOpenDrops(in: pairs).contains { $0.invite == plain.invite.id }
        }

        let tripped = try await ann.makeOpenInvite(in: porch, mode: .firstToOpen, scheme: LiveDrop.scheme, through: cloud)
        try LivePair.leave(tripped.link.absoluteString, as: "ann-trip-link")
        _ = try await LivePair.waitFor("ben-flooded")
        try await LivePair.until("the flooded link to trip", ann, through: cloud) {
            guard ann.openInviteStatus(tripped.invite.id) == .tripped else { return false }
            return try await !cloud.ownOpenDrops(in: pairs).contains { $0.invite == tripped.invite.id }
        }

        let foreign = try await ann.makeOpenInvite(in: porch, mode: .firstToOpen, scheme: LiveDrop.scheme, through: cloud)
        try LivePair.leave(foreign.link.absoluteString, as: "ann-foreign-link")
        _ = try await LivePair.waitFor("ben-foreign-written")
        try await LivePair.until("one record of another type to trip the link", ann, through: cloud) {
            guard ann.openInviteStatus(foreign.invite.id) == .tripped else { return false }
            return try await !cloud.ownOpenDrops(in: pairs).contains { $0.invite == foreign.invite.id }
        }

        let shed = try await ann.createRoom(named: "Shed")
        let secure = try await ann.makeOpenInvite(in: shed, mode: .compareFirst, scheme: LiveDrop.scheme, through: cloud)
        try LivePair.leave(secure.link.absoluteString, as: "ann-secure-link")
        try await LivePair.until("the secure link to reach the compare", ann, through: cloud) {
            comparing(secure.invite.id, ann) != nil
        }
        let phrase = try #require(comparing(secure.invite.id, ann))
        try LivePair.leave(phrase, as: "ann-phrase")
        let theirs = try await LivePair.waitFor("ben-phrase", running: ann, through: cloud)
        #expect(theirs == phrase, "the two phones show different phrases")
        #expect(!ann.roster(of: shed).members.contains { $0 != ann.enrolment?.identity.id }, "somebody joined before the compare")
        try LivePair.leave("compared", as: "ann-compared")
        _ = try await LivePair.waitFor("ben-compared", running: ann, through: cloud)
        try await ann.confirmOpenInviteMatch(secure.invite.id, through: cloud)
        try await LivePair.until("Ben to join by the secure link", ann, through: cloud) {
            guard case .joined? = ann.openInviteStatus(secure.invite.id) else { return false }
            return try await !cloud.ownOpenDrops(in: pairs).contains { $0.invite == secure.invite.id }
        }
        _ = try await LivePair.waitFor("ben-done")
        try? await cloud.eraseEveryOpenDrop()
        try? await cloud.eraseEverySpace()
    }

    @Test(.enabled(if: LivePairRun.role == "ben"))
    func ben() async throws {
        let cloud = try await LiveCloudKit.mailbox()
        try? await cloud.eraseEverySpace()
        try? await cloud.eraseEveryOpenDrop()
        let ben = LivePair.session()
        await ben.load()
        try await ben.createIdentity(displayName: "Ben")
        let me = try #require(ben.enrolment?.identity.id)
        await ben.pairUp(through: cloud)
        let pairs = try #require(ben.pairs())
        let shared = CKContainer.default().sharedCloudDatabase

        let plainLink = try await LiveDrop.link("ann-plain-link")
        let plainDrop = try LiveDrop.drop(of: plainLink)
        _ = try await cloud.readTheirOpenDrop(plainDrop, in: pairs)
        let plainZone = try await LiveDrop.joinedZone(of: plainDrop)
        try await LiveDrop.save(
            [
                LiveDrop.record("claim-nokind", type: OpenDropWire.recordType, in: plainZone, fields: ["sealed": LiveCloudKit.bytes(900) as NSData]),
                LiveDrop.record("claim-" + String(repeating: "f", count: 64), type: OpenDropWire.recordType, in: plainZone,
                    fields: ["kind": "claim" as NSString, "sealed": LiveCloudKit.bytes(900) as NSData]),
            ], in: shared)
        try LivePair.leave("written", as: "ben-junk-written")
        _ = try await LivePair.waitFor("ann-swept")

        let plain = try await ben.takeOpenInvite(from: plainLink, scheme: LiveDrop.scheme, through: cloud)
        try await LivePair.until("to be let in by the plain link", ben, through: cloud) {
            ben.roster(of: plain.room).members.contains(me)
        }
        #expect(ben.takenOpenInviteStatus(plain.id) == .joined)

        let tripDrop = try LiveDrop.drop(of: try await LiveDrop.link("ann-trip-link"))
        _ = try await cloud.readTheirOpenDrop(tripDrop, in: pairs)
        let tripZone = try await LiveDrop.joinedZone(of: tripDrop)
        let flood = (0...OpenDropRules.tripNotes).map { index in
            LiveDrop.record(
                "claim-" + String(format: "%064x", index), type: OpenDropWire.recordType, in: tripZone,
                fields: ["kind": "claim" as NSString, "sealed": LiveCloudKit.bytes(64) as NSData])
        }
        try await LiveDrop.save(flood, in: shared)
        try LivePair.leave("flooded", as: "ben-flooded")

        let foreignDrop = try LiveDrop.drop(of: try await LiveDrop.link("ann-foreign-link"))
        _ = try await cloud.readTheirOpenDrop(foreignDrop, in: pairs)
        let foreignZone = try await LiveDrop.joinedZone(of: foreignDrop)
        try await LiveDrop.save(
            [LiveDrop.record("claim-photo", type: "Attachment", in: foreignZone, fields: ["blob": try LiveDrop.asset(of: 200_000)])],
            in: shared)
        try LivePair.leave("written", as: "ben-foreign-written")

        let secure = try await ben.takeOpenInvite(
            from: try await LiveDrop.link("ann-secure-link"), scheme: LiveDrop.scheme, through: cloud)
        try await LivePair.until("the secure link to reach the compare", ben, through: cloud) {
            comparing(secure.id, ben) != nil
        }
        let phrase = try #require(comparing(secure.id, ben))
        try LivePair.leave(phrase, as: "ben-phrase")
        let theirs = try await LivePair.waitFor("ann-phrase", running: ben, through: cloud)
        #expect(theirs == phrase, "the two phones show different phrases")
        #expect(!ben.roster(of: secure.room).members.contains(me), "Ben joined before the compare")
        try LivePair.leave("compared", as: "ben-compared")
        _ = try await LivePair.waitFor("ann-compared", running: ben, through: cloud)
        try await ben.confirmOpenInviteMatch(secure.id, through: cloud)
        try await LivePair.until("to be let in by the secure link", ben, through: cloud) {
            ben.roster(of: secure.room).members.contains(me)
        }
        try LivePair.leave("done", as: "ben-done")
        try? await cloud.eraseEveryOpenDrop()
        try? await cloud.eraseEverySpace()
    }
}
