@testable import CarpenterApp
@testable import CarpenterKit
import CarpenterKitTesting
import Foundation
import Testing

@Suite("An open link needs the inviter's phone once", .timeLimit(.minutes(10)), .tags(.membership))
@MainActor
struct OpenInviteOneWakeTests {
    private func opened(_ mode: OpenInvite.Mode = .firstToOpen, access: RoomAccess? = nil) async throws
        -> (scene: OpenLinkScene, bea: AppSession, made: (invite: OpenInvite, link: URL))
    {
        let scene = try await OpenLinkScene.make(access: access)
        for item in ["milk", "eggs", "bread"] { try await scene.inviter.send(item, to: scene.room) }
        let bea = try await scene.person("Bea")
        let made = try await scene.link(mode)
        try await scene.take(made.link, by: bea)
        return (scene, bea, made)
    }

    // MARK: One round lets them in

    @Test("One round on the inviter's phone, then it sleeps: the opener has the room and everything said in it")
    func oneRoundIsEnough() async throws {
        let (scene, bea, made) = try await opened()

        try await scene.inviter.sync(through: scene.mailbox)
        #expect(scene.isIn(bea))
        #expect(scene.inviter.letSomebodyIn)
        #expect(scene.inviter.openInviteStatus(made.invite.id) == .joined(bea.me))

        try await bea.sync(through: scene.mailbox)
        #expect(bea.takenOpenInviteStatus(made.invite.id) == .joined)
        #expect(bea.rooms.first { $0.id == scene.room }?.name == "Kitchen")
        #expect(bea.messages(in: scene.room).map(\.body) == ["milk", "eggs", "bread"])

        try await bea.send("butter", to: scene.room)
        try await bea.sync(through: scene.mailbox)
        try await scene.inviter.sync(through: scene.mailbox)
        #expect(scene.inviter.messages(in: scene.room).last?.body == "butter", "what they added while the phone slept was lost")
    }

    @Test("What somebody else said is there too")
    func everybodysHistoryArrives() async throws {
        let scene = try await OpenLinkScene.make()
        let cal = try await scene.person("Cal")
        _ = try await joinByOpenLink(cal, into: scene.room, of: scene.inviter, mode: .firstToOpen, through: scene.mailbox)
        try await cal.send("from Cal", to: scene.room)
        try await scene.rounds(2, [cal, scene.inviter])

        let bea = try await scene.person("Bea")
        let made = try await scene.link(.firstToOpen)
        try await scene.take(made.link, by: bea)
        try await scene.inviter.sync(through: scene.mailbox)
        try await bea.sync(through: scene.mailbox)
        #expect(bea.messages(in: scene.room).contains { $0.body == "from Cal" })

        try await scene.rounds(4, [cal, scene.inviter, bea])
        #expect(scene.isIn(bea, by: cal))
        #expect(scene.isIn(cal, by: bea))
    }

    @Test("The opener writes no second note, and the link's space goes once their confirmation arrives")
    func theOpenerWritesOnce() async throws {
        let (scene, bea, made) = try await opened()
        try await scene.inviter.sync(through: scene.mailbox)
        try await bea.sync(through: scene.mailbox)
        let kinds = await scene.notes(of: made.invite.id).values.compactMap { $0[OpenDropWire.kind] }
        #expect(!kinds.contains(.string(OpenDropWire.reply)), "a reply would ring the inviter's phone a second time")

        try await scene.rounds(3, [bea, scene.inviter])
        #expect(!(await scene.dropExists(made.invite.id)))
        let accepted = try #require(bea.ownInvitation(to: scene.room)?.attestation)
        #expect(scene.inviter.roster(of: scene.room).hasOpened(accepted))
        #expect(scene.inviter.phrase(for: accepted) == bea.phrase(for: accepted))
        #expect(scene.payloadTypes().count { $0 == .epochChange } == 1, "the key was changed twice for one person")
    }

    @Test("An answer nobody has read stays put")
    func theAnswerWaitsForItsReader() async throws {
        let (scene, bea, made) = try await opened()
        try await scene.rounds(4, [scene.inviter])
        #expect(await scene.dropExists(made.invite.id))
        try await bea.sync(through: scene.mailbox)
        #expect(bea.takenOpenInviteStatus(made.invite.id) == .joined)
    }

    // MARK: One person, for one day

    @Test("Two people open it before the phone wakes: one is in, the other is told on their next look")
    func onlyOneOfTwo() async throws {
        let (scene, bea, made) = try await opened()
        let cal = try await scene.person("Cal")
        try await scene.take(made.link, by: cal)
        try await scene.inviter.sync(through: scene.mailbox)
        try await bea.sync(through: scene.mailbox)
        try await cal.sync(through: scene.mailbox)

        #expect([scene.isIn(bea), scene.isIn(cal)].count { $0 } == 1)
        let loser = scene.isIn(bea) ? cal : bea
        #expect(loser.takenOpenInviteStatus(made.invite.id) == .gone)
    }

    @Test("Opening a link somebody already took says so at once and writes nothing")
    func aTakenLinkSaysSo() async throws {
        let (scene, _, made) = try await opened()
        try await scene.inviter.sync(through: scene.mailbox)
        let before = await scene.notes(of: made.invite.id).keys.sorted()
        let cal = try await scene.person("Cal")
        await #expect(throws: OpenInviteError.gone) { try await scene.take(made.link, by: cal) }
        #expect(await scene.notes(of: made.invite.id).keys.sorted() == before)
        #expect(cal.takenOpenInviteStatus(made.invite.id) == nil)
    }

    @Test("A phone that wakes after the day is over lets nobody in")
    func nothingAfterTheDay() async throws {
        let (scene, bea, made) = try await opened()
        scene.clock.advance(by: OpenDropRules.lifetime + 1)
        try await scene.rounds(4, [scene.inviter, bea])
        #expect(!scene.isIn(bea))
        #expect(bea.takenOpenInviteStatus(made.invite.id) == .ended)
    }

    @Test("Somebody removed is not let back in by the consent they gave")
    func aConsentWorksOnce() async throws {
        let (scene, bea, _) = try await opened()
        try await scene.inviter.sync(through: scene.mailbox)
        let made = try #require(scene.inviter.persisted.openInvitesMade.first)
        let (first, consent) = (try #require(made.issued?.attestation), try #require(made.ahead?.consent))
        try await scene.inviter.remove(bea.me, from: scene.room)

        try await scene.inviter.requestJoin(first)
        try await scene.inviter.append(
            try Payload.joinConsented(JoinConsentedBody(invitation: first.signature, consent: consent)), to: scene.room)
        #expect(!scene.isIn(bea), "the same invitation worked twice")

        let again = try await scene.inviter.attest(code: try #require(made.code), joining: scene.room, lasting: .until(made.invite.expiresAt))
        try await scene.inviter.append(
            try Payload.joinConsented(JoinConsentedBody(invitation: again.signature, consent: consent)), to: scene.room)
        #expect(!scene.isIn(bea), "one consent was used for two invitations")
    }

    @Test("Once the phone has answered, taking the link back says they are already in")
    func rescindAfterTheAnswer() async throws {
        let (scene, bea, made) = try await opened()
        try await scene.inviter.sync(through: scene.mailbox)
        await #expect(throws: MembershipError.alreadyInTheRoom) {
            try await scene.inviter.rescindOpenInvite(made.invite.id, through: scene.mailbox)
        }
        try await bea.sync(through: scene.mailbox)
        #expect(bea.takenOpenInviteStatus(made.invite.id) == .joined)
    }

    @Test("Junk poured into a link that already let somebody in ends the link and leaves them in")
    func junkAfterTheAnswer() async throws {
        let (scene, bea, made) = try await opened()
        try await scene.inviter.sync(through: scene.mailbox)
        try await bea.sync(through: scene.mailbox)
        for index in 0...OpenDropRules.tripNotes {
            try await scene.mailbox.writeAnything(
                named: "junk-\(index)", kind: "junk", sealed: Data(count: 10), into: made.invite.drop,
                as: try await scene.account(of: bea))
        }
        try await scene.rounds(3, [scene.inviter, bea])
        #expect(scene.isIn(bea))
        #expect(scene.inviter.openInviteStatus(made.invite.id) == .joined(bea.me))
    }

    // MARK: A secure link and a voting room still wait

    @Test("A secure link carries no consent and lets nobody in on one round")
    func aSecureLinkWaits() async throws {
        let (scene, bea, made) = try await opened(.compareFirst)
        #expect(bea.taken(made.invite.id)?.claim.ahead == nil)
        try await scene.rounds(4, [scene.inviter, bea])
        #expect(!scene.isIn(bea))
        #expect(!scene.payloadTypes().contains(.joinConsented))
    }

    @Test("A consent written into a secure link's claim is ignored")
    func aSecureLinkIgnoresAConsent() async throws {
        let (_, bea, made) = try await opened(.firstToOpen)
        let ahead = try #require(bea.taken(made.invite.id)?.claim.ahead)
        var secure = made.invite
        secure.mode = .compareFirst
        let code = try #require(bea.taken(made.invite.id)?.claim.code)
        #expect(ahead.fits(made.invite, for: code))
        #expect(!ahead.fits(secure, for: code))
    }

    @Test("A room that votes waits for the vote")
    func aVotingRoomWaits() async throws {
        let (scene, bea, _) = try await opened(access: .anyMember)
        try await scene.rounds(4, [scene.inviter, bea])
        #expect(!scene.isIn(bea))
        #expect(!scene.payloadTypes().contains(.joinConsented))
    }

    // MARK: Falling back

    enum Older: CaseIterable, Sendable { case opener, inviter }

    @Test("With one phone on the older version, the link still works in two turns", arguments: Older.allCases)
    func anOlderVersionTakesTwoTurns(_ older: Older) async throws {
        let scene = try await OpenLinkScene.make()
        for item in ["milk", "eggs", "bread"] { try await scene.inviter.send(item, to: scene.room) }
        let bea = try await scene.person("Bea")
        let made = try await scene.link(.firstToOpen)
        switch older {
        case .opener:
            try await scene.takeAsAnOlderVersion(made.link, by: bea)
        case .inviter:
            try await scene.take(made.link, by: bea)
            try await scene.mailbox.sweepOwnOpenDrop(
                made.invite.id, removing: Set(await scene.notes(of: made.invite.id).keys),
                in: try #require(scene.inviter.pairs()))
            try await bea.sync(through: scene.mailbox)
        }
        try await scene.inviter.sync(through: scene.mailbox)
        #expect(!scene.isIn(bea))
        try await scene.rounds(6, [bea, scene.inviter])
        #expect(scene.isIn(bea))
        #expect(!scene.payloadTypes().contains(.joinConsented))
        #expect(bea.messages(in: scene.room).count == 3)
    }

    @Test("An opener whose phone was approved by another of theirs is let in on one round, and reads the room")
    func anOpenerWithTwoDevices() async throws {
        let scene = try await OpenLinkScene.make()
        try await scene.inviter.send("milk", to: scene.room)
        let relay = InMemoryEntrySync.Relay()
        let keychain = InMemoryKeychainStore()
        let phone = TestSession.make(keychain: keychain, clock: scene.clock)
        phone.syncDevices(through: InMemoryEntrySync(relay: relay))
        await phone.load()
        try await phone.createIdentity(displayName: "Bea")
        let tablet = TestSession.make(keychain: await keychain.sibling(), clock: scene.clock)
        tablet.syncDevices(through: InMemoryEntrySync(relay: relay))
        await tablet.load()
        try await phone.approveNewDevice(tablet)

        let made = try await scene.link(.firstToOpen)
        try await scene.take(made.link, by: tablet)
        #expect(tablet.taken(made.invite.id)?.claim.ahead?.devices.count == 2)
        try await scene.inviter.sync(through: scene.mailbox)
        try await tablet.sync(through: scene.mailbox)
        #expect(tablet.takenOpenInviteStatus(made.invite.id) == .joined)
        #expect(tablet.messages(in: scene.room).map(\.body) == ["milk"])
    }

    // MARK: Cut short

    @Test("A phone stopped between letting them in and answering answers when it is back")
    func stoppedBeforeTheAnswer() async throws {
        let (scene, bea, made) = try await opened()
        await scene.mailbox.failNextOpenDropWrite()
        try await scene.inviter.sync(through: scene.mailbox)
        try await bea.sync(through: scene.mailbox)
        #expect(bea.takenOpenInviteStatus(made.invite.id) == .waiting, "precondition: the answer did not land")

        let restarted = await scene.restartInviter()
        try await restarted.sync(through: scene.mailbox)
        try await bea.sync(through: scene.mailbox)
        #expect(bea.takenOpenInviteStatus(made.invite.id) == .joined)
        #expect(bea.messages(in: scene.room).count == 3)
        #expect(scene.payloadTypes().count { $0 == .joinConsented } == 1)
    }

    @Test("An opener stopped after reading the answer comes in when it is back")
    func theOpenerStoppedAfterTheAnswer() async throws {
        let scene = try await OpenLinkScene.make()
        try await scene.inviter.send("milk", to: scene.room)
        let keychain = InMemoryKeychainStore()
        let root = TestScratch.root.appending(path: "carpenter-test-\(UUID().uuidString)")
        let bea = try await scene.person("Bea", keychain: keychain, at: root)
        let made = try await scene.link(.firstToOpen)
        try await scene.take(made.link, by: bea)
        try await scene.inviter.sync(through: scene.mailbox)
        await scene.mailbox.failNextOpenDropWrite()
        try await bea.sync(through: scene.mailbox)

        let again = TestSession.make(keychain: keychain, at: root, clock: scene.clock)
        await again.load()
        try await again.sync(through: scene.mailbox)
        #expect(again.takenOpenInviteStatus(made.invite.id) == .joined)
        #expect(again.messages(in: scene.room).map(\.body) == ["milk"])
    }

    @Test("Removed before they looked, the opener is told the link is over and never sees the room")
    func removedBeforeTheyLooked() async throws {
        let (scene, bea, made) = try await opened()
        try await scene.inviter.sync(through: scene.mailbox)
        try await scene.inviter.remove(bea.me, from: scene.room)
        try await scene.inviter.sync(through: scene.mailbox)
        try await scene.rounds(3, [bea, scene.inviter])
        #expect(bea.takenOpenInviteStatus(made.invite.id) != .joined)
        #expect(!scene.isIn(bea))
    }
}

@Suite("What a consent covers", .tags(.membership))
struct JoinConsentTests {
    private let room = RoomID()
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func attestation(
        in room: RoomID, by inviter: Identity, for joiner: Identity, committing commitment: Data, lasting: TimeInterval = 100
    ) throws -> MembershipAttestation {
        try MembershipAttestation.issue(
            joining: room, joinerKeys: joiner.publicKeys, by: inviter, at: now, lifetime: lasting, joinerCommitment: commitment)
    }

    @Test("It covers one room, one inviter, one commitment and one day, and nobody else can write it")
    func everyFieldIsBound() throws {
        let (inviter, other, joiner) = (Identity.generate(), Identity.generate(), Identity.generate())
        let commitment = JoinCommitment.of(JoinCommitment.nonce())
        let until = now.addingTimeInterval(100)
        let consent = try JoinConsent.signed(
            joining: room, invitedBy: inviter.id, committingTo: commitment, until: until, by: joiner)

        try consent.verify(consentingTo: try attestation(in: room, by: inviter, for: joiner, committing: commitment))
        for wrong in [
            try attestation(in: RoomID(), by: inviter, for: joiner, committing: commitment),
            try attestation(in: room, by: other, for: joiner, committing: commitment),
            try attestation(in: room, by: inviter, for: other, committing: commitment),
            try attestation(in: room, by: inviter, for: joiner, committing: JoinCommitment.of(JoinCommitment.nonce())),
            try attestation(in: room, by: inviter, for: joiner, committing: commitment, lasting: 101),
        ] {
            #expect(throws: MembershipError.self) { try consent.verify(consentingTo: wrong) }
        }

        let forged = JoinConsent(
            room: room, inviter: inviter.id, joiner: joiner.id, commitment: commitment, until: until,
            signature: try inviter.sign(Data("anything".utf8)))
        #expect(throws: MembershipError.badSignature) {
            try forged.verify(consentingTo: try attestation(in: room, by: inviter, for: joiner, committing: commitment))
        }
    }
}
