@testable import CarpenterApp
@testable import CarpenterKit
import CarpenterKitTesting
import Foundation
import Testing

@Suite("The limits on an open link's drop", .timeLimit(.minutes(10)), .tags(.membership))
@MainActor
struct OpenInviteLimitTests {
    // MARK: L1, the zone is deleted at each of its times

    @Test("The zone goes once the answer is read", arguments: [OpenInvite.Mode.firstToOpen, .compareFirst])
    func theZoneGoesOnceTheAnswerIsRead(_ mode: OpenInvite.Mode) async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let made = try await scene.link(mode)
        try await scene.take(made.link, by: bea)

        try await scene.inviter.sync(through: scene.mailbox)
        try await bea.sync(through: scene.mailbox)
        #expect(await scene.dropExists(made.invite.id), "precondition: the reply is written and not yet read")
        try await scene.inviter.sync(through: scene.mailbox)

        #expect(!(await scene.dropExists(made.invite.id)), "the zone outlived the answer being read")
        #expect(scene.inviter.made(made.invite.id)?.stage == (mode == .firstToOpen ? .read : .comparing))
    }

    @Test("The zone goes at rescind")
    func theZoneGoesAtRescind() async throws {
        let scene = try await OpenLinkScene.make()
        let made = try await scene.link(.firstToOpen)
        try await scene.inviter.rescindOpenInvite(made.invite.id, through: scene.mailbox)
        #expect(!(await scene.dropExists(made.invite.id)))
    }

    @Test("The zone goes at the end, on the device that made the link")
    func theZoneGoesAtTheEndOnTheMaker() async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let made = try await scene.link(.firstToOpen)
        try await scene.take(made.link, by: bea)

        scene.clock.set(made.invite.expiresAt)
        try await scene.inviter.sync(through: scene.mailbox)

        #expect(!(await scene.dropExists(made.invite.id)))
        #expect(scene.inviter.openInviteStatus(made.invite.id) == .ended)
        #expect(!scene.payloadTypes().contains(.joinRequest), "a claim was answered at the end")
    }

    @Test("The zone goes at the end, on one of the inviter's devices that never saw the link")
    func theZoneGoesAtTheEndOnADeviceThatNeverSawTheLink() async throws {
        let scene = try await OpenLinkScene.make(devices: true)
        let tablet = try await scene.sibling()
        let made = try await scene.link(.firstToOpen)
        let opened = try #require(await scene.mailbox.everyOpenDrop.first { $0.invite == made.invite.id }).openedAt

        scene.clock.set(opened.addingTimeInterval(OpenDropRules.lifetime + OpenDropRules.expiryGrace - 1))
        try await tablet.sync(through: scene.mailbox)
        #expect(await scene.dropExists(made.invite.id), "another device deleted the zone inside the grace")

        scene.clock.set(opened.addingTimeInterval(OpenDropRules.lifetime + OpenDropRules.expiryGrace))
        try await tablet.sync(through: scene.mailbox)
        #expect(!(await scene.dropExists(made.invite.id)), "another device left a zone past its end")

        try await scene.inviter.sync(through: scene.mailbox)
        #expect(scene.inviter.openInviteStatus(made.invite.id) == .ended, "the maker read the end as a rescind")
    }

    @Test("The zone goes once the opener is in, even when no reply was read")
    func theZoneGoesOnceTheOpenerIsIn() async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let made = try await scene.link(.firstToOpen)
        try await scene.take(made.link, by: bea)
        try await scene.inviter.sync(through: scene.mailbox)
        try await bea.sync(through: scene.mailbox)

        let claim = try #require(bea.taken(made.invite.id)).claim
        try await scene.mailbox.deleteAnything(
            named: claim.noteName, from: made.invite.drop, as: try await scene.account(of: try await scene.person("Hostile")))
        try await scene.rounds(8, [scene.inviter, bea])

        #expect(scene.isIn(bea))
        #expect(!(await scene.dropExists(made.invite.id)), "the zone outlived the opener getting in")
    }

    // MARK: L2, one small note per opener

    @Test("A whole join leaves at most one note per opener in the drop, each under the ceiling")
    func anOrdinaryOpenerWritesOneNote() async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let made = try await scene.link(.compareFirst)
        try await scene.take(made.link, by: bea)

        for _ in 0..<8 {
            for session in [scene.inviter, bea] {
                try await session.sync(through: scene.mailbox)
                let notes = await scene.notes(of: made.invite.id)
                #expect(notes.keys.count(where: { $0.hasPrefix(OpenDropWire.claim + "-") }) <= 1)
                #expect(notes.keys.count(where: { $0.hasPrefix(OpenDropWire.answer + "-") }) <= 1)
                for fields in notes.values {
                    #expect(Set(fields.keys) == [OpenDropWire.kind, OpenDropWire.sealed])
                    guard case .string(let kind)? = fields[OpenDropWire.kind], case .data(let sealed)? = fields[OpenDropWire.sealed]
                    else {
                        Issue.record("a note in the drop is not a kind and a sealed blob")
                        continue
                    }
                    #expect(kind.utf8.count + sealed.count <= OpenDropRules.ceiling(for: kind))
                }
            }
            try await matchIfBothCompare(made.invite.id, scene.inviter, bea, through: scene.mailbox)
        }
        #expect(scene.isIn(bea))
    }

    @Test("Openers who lost the race do not write their claims again, and are told the link is gone")
    func losersDoNotWriteTheirClaimsAgain() async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let made = try await scene.link(.compareFirst)
        try await scene.take(made.link, by: bea)
        var losers: [AppSession] = []
        for index in 0..<10 {
            let loser = try await scene.person("Loser \(index)")
            try await scene.take(made.link, by: loser)
            losers.append(loser)
        }
        try await scene.inviter.sync(through: scene.mailbox)
        let everybody = [bea] + losers
        let first = try #require(scene.inviter.made(made.invite.id)?.code?.participantID)
        for _ in 0..<2 {
            try await scene.rounds(1, everybody.filter { $0.me != first })
            try await scene.inviter.sync(through: scene.mailbox)
            #expect(await scene.notes(of: made.invite.id).count == 2, "somebody who lost wrote again")
        }
        for loser in everybody where loser.me != first {
            #expect(loser.takenOpenInviteStatus(made.invite.id) == .gone)
        }
    }

    // MARK: L3, the sweep

    @Test("Every round deletes what is not a well-formed claim or the making device's own answer")
    func everyRoundDeletesWhatIsNotAClaimOrTheMakersAnswer() async throws {
        let scene = try await OpenLinkScene.make()
        let member = try await scene.person("Member")
        try await join(member, into: scene.room, of: scene.inviter, through: scene.mailbox)
        let hostile = try await scene.person("Hostile")
        let account = try await scene.account(of: hostile)
        let identity = try #require(hostile.enrolment?.identity)
        let made = try await scene.link(.firstToOpen)
        let other = try await scene.link(.firstToOpen)
        let secret = try scene.secret(of: made.link)

        let valid = try scene.claimNote(for: made.invite, secret: secret, by: identity)
        try await scene.mailbox.writeAnything(
            named: valid.name, kind: "packet", sealed: valid.sealed, into: made.invite.drop, as: account)
        try await scene.mailbox.writeAnything(
            named: OpenClaim.noteName(for: Data(repeating: 1, count: 32)), kind: OpenDropWire.claim,
            sealed: Data(repeating: 7, count: 300), into: made.invite.drop, as: account)
        let misnamed = try scene.claimNote(for: made.invite, secret: secret, by: Identity.generate())
        try await scene.mailbox.writeAnything(
            named: OpenClaim.noteName(for: Data(repeating: 0, count: 32)), kind: OpenDropWire.claim,
            sealed: misnamed.sealed, into: made.invite.drop, as: account)
        try await scene.write(
            try scene.claimNote(
                for: other.invite, secret: try scene.secret(of: other.link), by: Identity.generate(), sealedFor: made.invite),
            into: made.invite, as: account)
        try await scene.mailbox.writeAnything(
            named: OpenAnswer.noteName(for: Data(repeating: 2, count: 32)), kind: OpenDropWire.answer,
            sealed: Data(repeating: 8, count: 300), into: made.invite.drop, as: account)
        try await scene.write(
            try scene.claimNote(for: made.invite, secret: secret, by: try #require(member.enrolment?.identity)),
            into: made.invite, as: account)
        try await scene.write(
            try scene.claimNote(for: made.invite, secret: secret, by: try #require(scene.inviter.enrolment?.identity)),
            into: made.invite, as: account)
        #expect(await scene.notes(of: made.invite.id).count == 7, "precondition: the junk is in the drop")

        try await scene.inviter.sync(through: scene.mailbox)

        #expect(await scene.notes(of: made.invite.id).isEmpty, "the sweep left something that is not a claim")
        #expect(scene.inviter.openInviteStatus(made.invite.id) == .waiting, "junk spent the link")
    }

    @Test("After the spend only the taken claim and the answer stay")
    func afterTheSpendOnlyTheTakenClaimStays() async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let cal = try await scene.person("Cal")
        let made = try await scene.link(.firstToOpen)
        try await scene.take(made.link, by: bea)
        try await scene.inviter.sync(through: scene.mailbox)

        try await scene.write(
            try scene.claimNote(
                for: made.invite, secret: try scene.secret(of: made.link), by: try #require(cal.enrolment?.identity)),
            into: made.invite, as: try await scene.account(of: cal))
        try await scene.mailbox.writeAnything(
            named: "junk", kind: OpenDropWire.reply, sealed: Data(repeating: 3, count: 100), into: made.invite.drop,
            as: try await scene.account(of: cal))
        try await scene.inviter.sync(through: scene.mailbox)

        let claim = try #require(bea.taken(made.invite.id)).claim
        #expect(Set(await scene.notes(of: made.invite.id).keys) == [claim.noteName, OpenAnswer.noteName(for: claim.hash)])
    }

    @Test("A record with a field missing, of another type or extra is swept, and spends nothing")
    func malformedRecordsAreSwept() async throws {
        let scene = try await OpenLinkScene.make()
        let hostile = try await scene.person("Hostile")
        let account = try await scene.account(of: hostile)
        let made = try await scene.link(.firstToOpen)
        let valid = try scene.claimNote(
            for: made.invite, secret: try scene.secret(of: made.link), by: try #require(hostile.enrolment?.identity))
        let records: [String: [String: PacketField]] = [
            "claim-nokind": [OpenDropWire.sealed: .data(valid.sealed)],
            "claim-datakind": [OpenDropWire.kind: .data(Data(OpenDropWire.claim.utf8)), OpenDropWire.sealed: .data(valid.sealed)],
            "claim-textsealed": [OpenDropWire.kind: .string(OpenDropWire.claim), OpenDropWire.sealed: .string("x")],
            "claim-empty": [:],
            valid.name: [
                OpenDropWire.kind: .string(valid.kind), OpenDropWire.sealed: .data(valid.sealed),
                "padding": .data(Data(repeating: 1, count: 100_000)),
            ],
        ]
        for (name, fields) in records {
            try await scene.mailbox.writeAnything(named: name, fields: fields, into: made.invite.drop, as: account)
        }
        #expect(await scene.notes(of: made.invite.id).count == records.count, "precondition: the records are in the drop")

        try await scene.inviter.sync(through: scene.mailbox)

        #expect(await scene.notes(of: made.invite.id).isEmpty, "the sweep left a malformed record")
        #expect(scene.inviter.openInviteStatus(made.invite.id) == .waiting, "a claim with an extra field spent the link")
    }

    // MARK: L4, the trip wire

    private func fill(_ scene: OpenLinkScene, _ invite: OpenInvite, sizes: [Int]) async throws {
        let account = try await scene.account(of: try await scene.person("Hostile"))
        for (index, size) in sizes.enumerated() {
            try await scene.mailbox.writeAnything(
                named: "note-\(index)", kind: OpenDropWire.claim, sealed: Data(repeating: 9, count: size),
                into: invite.drop, as: account)
        }
    }

    @Test("Twenty-one notes kill the link")
    func twentyOneNotesKillTheLink() async throws {
        let scene = try await OpenLinkScene.make()
        let made = try await scene.link(.firstToOpen)
        try await fill(scene, made.invite, sizes: Array(repeating: 10, count: OpenDropRules.tripNotes + 1))
        try await scene.inviter.sync(through: scene.mailbox)

        #expect(scene.inviter.openInviteStatus(made.invite.id) == .tripped)
        #expect(!(await scene.dropExists(made.invite.id)))
        #expect(scene.inviter.openInvites(in: scene.room).isEmpty)
    }

    @Test("Twenty notes do not")
    func twentyNotesDoNot() async throws {
        let scene = try await OpenLinkScene.make()
        let made = try await scene.link(.firstToOpen)
        try await fill(scene, made.invite, sizes: Array(repeating: 10, count: OpenDropRules.tripNotes))
        try await scene.inviter.sync(through: scene.mailbox)

        #expect(scene.inviter.openInviteStatus(made.invite.id) == .waiting)
        #expect(await scene.dropExists(made.invite.id))
        #expect(await scene.notes(of: made.invite.id).isEmpty)
    }

    @Test("Twenty-one records with no kind kill the link")
    func twentyOneMalformedRecordsKillTheLink() async throws {
        let scene = try await OpenLinkScene.make()
        let made = try await scene.link(.firstToOpen)
        let account = try await scene.account(of: try await scene.person("Hostile"))
        for index in 0...OpenDropRules.tripNotes {
            try await scene.mailbox.writeAnything(
                named: "note-\(index)", fields: [OpenDropWire.sealed: .data(Data(count: 10))], into: made.invite.drop,
                as: account)
        }
        try await scene.inviter.sync(through: scene.mailbox)

        #expect(scene.inviter.openInviteStatus(made.invite.id) == .tripped)
        #expect(!(await scene.dropExists(made.invite.id)))
    }

    @Test("A field a note does not have counts toward 256 KB")
    func anExtraFieldCountsTowardTheBytes() async throws {
        let scene = try await OpenLinkScene.make()
        let made = try await scene.link(.firstToOpen)
        let account = try await scene.account(of: try await scene.person("Hostile"))
        for index in 0..<2 {
            try await scene.mailbox.writeAnything(
                named: "note-\(index)",
                fields: [
                    OpenDropWire.kind: .string(OpenDropWire.claim), OpenDropWire.sealed: .data(Data(count: 10)),
                    "padding": .data(Data(repeating: 2, count: OpenDropRules.tripBytes / 2)),
                ], into: made.invite.drop, as: account)
        }
        try await scene.inviter.sync(through: scene.mailbox)

        #expect(scene.inviter.openInviteStatus(made.invite.id) == .tripped)
        #expect(!(await scene.dropExists(made.invite.id)))
    }

    private let kindBytes = OpenDropWire.claim.utf8.count

    @Test("More than 256 KB kills the link")
    func overTwoHundredFiftySixKilobytesKillsTheLink() async throws {
        let scene = try await OpenLinkScene.make()
        let made = try await scene.link(.firstToOpen)
        let half = OpenDropRules.tripBytes / 2 - kindBytes
        try await fill(scene, made.invite, sizes: [half, half + 1])
        try await scene.inviter.sync(through: scene.mailbox)

        #expect(scene.inviter.openInviteStatus(made.invite.id) == .tripped)
        #expect(!(await scene.dropExists(made.invite.id)))
    }

    @Test("Exactly 256 KB does not")
    func exactlyTwoHundredFiftySixKilobytesDoesNot() async throws {
        let scene = try await OpenLinkScene.make()
        let made = try await scene.link(.firstToOpen)
        let half = OpenDropRules.tripBytes / 2 - kindBytes
        try await fill(scene, made.invite, sizes: [half, half])
        try await scene.inviter.sync(through: scene.mailbox)

        #expect(scene.inviter.openInviteStatus(made.invite.id) == .waiting)
        #expect(await scene.dropExists(made.invite.id))
    }

    @Test("A tripped link that had answered takes its invitation back")
    func aTrippedLinkWithAnAnswerRescindsIt() async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let made = try await scene.link(.firstToOpen)
        try await scene.takeAsAnOlderVersion(made.link, by: bea)
        try await scene.inviter.sync(through: scene.mailbox)
        #expect(scene.payloadTypes().contains(.joinRequest), "precondition: the answer appended its request")

        try await fill(scene, made.invite, sizes: Array(repeating: 10, count: OpenDropRules.tripNotes + 1))
        try await scene.inviter.sync(through: scene.mailbox)

        #expect(scene.inviter.openInviteStatus(made.invite.id) == .tripped)
        #expect(scene.inviter.roster(of: scene.room).wasRescinded(bea.me))
        try await scene.rounds(8, [scene.inviter, bea])
        #expect(!scene.isIn(bea))
    }

    // MARK: L5, live links per person

    @Test("A live link past the limit is refused")
    func aLinkPastTheLimitIsRefused() async throws {
        let scene = try await OpenLinkScene.make()
        for _ in 0..<OpenDropRules.liveLinksPerPerson { _ = try await scene.link(.firstToOpen) }
        await #expect(throws: OpenInviteError.tooManyLive) { try await scene.link(.compareFirst) }
        #expect(await scene.mailbox.everyOpenDrop.count == OpenDropRules.liveLinksPerPerson)
    }

    @Test("A link that ends, or is rescinded, frees its place")
    func aLinkThatEndsFreesItsPlace() async throws {
        let scene = try await OpenLinkScene.make()
        var made: [OpenInvite] = []
        for _ in 0..<OpenDropRules.liveLinksPerPerson { made.append(try await scene.link(.firstToOpen).invite) }

        try await scene.inviter.rescindOpenInvite(made[0].id, through: scene.mailbox)
        _ = try await scene.link(.firstToOpen)
        await #expect(throws: OpenInviteError.tooManyLive) { try await scene.link(.firstToOpen) }

        scene.clock.advance(by: OpenDropRules.lifetime + 1)
        _ = try await scene.link(.firstToOpen)
    }

    @Test("The count is the person's, across their devices")
    func theCountIsThePersonsAcrossDevices() async throws {
        let scene = try await OpenLinkScene.make(devices: true)
        let tablet = try await scene.sibling()
        for made in 0..<OpenDropRules.liveLinksPerPerson {
            _ = made.isMultiple(of: 2) ? try await scene.link(.firstToOpen) : try await scene.link(.firstToOpen, by: tablet)
        }

        await #expect(throws: OpenInviteError.tooManyLive) { try await scene.link(.firstToOpen) }
        await #expect(throws: OpenInviteError.tooManyLive) { try await scene.link(.firstToOpen, by: tablet) }
    }
}

@Suite("An open link when the drop cannot be had", .timeLimit(.minutes(10)), .tags(.membership))
@MainActor
struct OpenInviteUnavailableTests {
    @Test("A mailbox with no drop refuses at making time and writes nothing")
    func aMailboxWithNoDropRefusesAtMakingTime() async throws {
        let scene = try await OpenLinkScene.make()
        let dropless = FileMailbox(directory: TestScratch.root.appending(path: "dropless-\(UUID().uuidString)"))
        let before = scene.inviter.persisted

        await #expect(throws: OpenInviteError.unavailable) {
            try await scene.inviter.makeOpenInvite(in: scene.room, mode: .firstToOpen, scheme: OpenLinkScene.scheme, through: dropless)
        }
        #expect(scene.inviter.persisted == before)
    }

    @Test("A refused drop writes nothing on either phone, and codes still work")
    func aRefusedDropWritesNothingAndCodesStillWork() async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let made = try await scene.link(.firstToOpen)
        await scene.mailbox.refuseOpenDrops()

        await #expect(throws: OpenInviteError.unavailable) { try await scene.link(.firstToOpen) }
        #expect(scene.inviter.persisted.openInvitesMade.count == 1)
        await #expect(throws: OpenInviteError.unavailable) { try await scene.take(made.link, by: bea) }
        #expect(bea.persisted.openInvitesTaken.isEmpty)
        #expect(await scene.notes(of: made.invite.id).isEmpty)

        try await join(bea, into: scene.room, of: scene.inviter, through: scene.mailbox)
        #expect(scene.isIn(bea), "a refused drop stopped a code invite")
    }

    @Test("A claim iCloud refuses is said at once, and the same link works when it stops refusing")
    func aRefusedClaimIsSaidAtOnce() async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let made = try await scene.link(.firstToOpen)
        var said: [String] = []
        bea.openLinkTrouble = { said.append($0) }
        await scene.mailbox.refuseOpenDropWrites(code: 12)

        await #expect(throws: OpenInviteError.refusedByICloud(code: 12)) { try await scene.take(made.link, by: bea) }
        #expect(bea.takenOpenInviteStatus(made.invite.id) == nil, "the opener was left waiting on a claim nobody can read")
        #expect(said == ["the claim was refused, so the link was let go (refusedByICloud(code: 12))"])

        await scene.mailbox.refuseOpenDropWrites(code: nil)
        try await scene.take(made.link, by: bea)
        try await scene.rounds(4, [scene.inviter, bea])
        #expect(scene.isIn(bea))
    }

    @Test("A claim lost to a bad connection is kept, and the next round writes it")
    func aLostClaimIsWrittenAgain() async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let made = try await scene.link(.firstToOpen)
        await scene.mailbox.failNextOpenDropWrite()

        try await scene.take(made.link, by: bea)
        #expect(bea.takenOpenInviteStatus(made.invite.id) == .waiting)
        try await scene.rounds(5, [bea, scene.inviter])
        #expect(scene.isIn(bea))
    }
}

@Suite("What a device keeps about the open links it made and took", .timeLimit(.minutes(10)), .tags(.membership, .storage))
@MainActor
struct OpenInviteStateTests {
    @Test("A state file from before open links opens with none, and the device can make one")
    func anOldStateFileOpens() async throws {
        let scene = try await OpenLinkScene.make()
        try await scene.inviter.saveState()
        let file = scene.inviterRoot.appending(path: "state.json")
        let written = try Data(contentsOf: file)
        var object = try #require(try JSONSerialization.jsonObject(with: written) as? [String: Any])
        #expect(object["openInvitesMade"] != nil, "precondition: the build writes the field")
        object["openInvitesMade"] = nil
        object["openInvitesTaken"] = nil
        try JSONSerialization.data(withJSONObject: object).write(to: file)

        let restarted = await scene.restartInviter()
        #expect(restarted.enrolment != nil)
        #expect(restarted.persisted.openInvitesMade.isEmpty)
        #expect(restarted.persisted.openInvitesTaken.isEmpty)
        _ = try await scene.link(.firstToOpen)
    }

    @Test("A restart keeps the links made and taken, and the join finishes after it")
    func aRestartKeepsMadeAndTakenLinks() async throws {
        let scene = try await OpenLinkScene.make()
        let beaKeychain = InMemoryKeychainStore()
        let beaRoot = TestScratch.root.appending(path: "carpenter-test-\(UUID().uuidString)")
        let bea = try await scene.person("Bea", keychain: beaKeychain, at: beaRoot)
        let made = try await scene.link(.compareFirst)
        try await scene.take(made.link, by: bea)

        let inviter = await scene.restartInviter()
        let restartedBea = TestSession.make(keychain: beaKeychain, at: beaRoot, clock: scene.clock)
        await restartedBea.load()
        #expect(inviter.openInviteStatus(made.invite.id) == .waiting)
        #expect(inviter.openInviteLink(made.invite.id, scheme: OpenLinkScene.scheme) == made.link)
        #expect(restartedBea.takenOpenInviteStatus(made.invite.id) == .waiting)

        try await scene.rounds(8, [inviter, restartedBea], matching: made.invite.id)
        #expect(scene.isIn(restartedBea))
    }
}
