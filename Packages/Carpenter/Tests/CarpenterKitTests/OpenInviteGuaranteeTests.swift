@testable import CarpenterApp
@testable import CarpenterKit
import CarpenterKitTesting
import Foundation
import Testing

@Suite("What an open link guarantees", .timeLimit(.minutes(10)), .tags(.membership))
@MainActor
struct OpenInviteGuaranteeTests {
    // MARK: 1, one joiner per link

    @Test("Three people open one link and one of them joins", arguments: [OpenInvite.Mode.firstToOpen, .compareFirst])
    func threePeopleOpenOneLinkAndOneJoins(_ mode: OpenInvite.Mode) async throws {
        let scene = try await OpenLinkScene.make()
        let openers = [try await scene.person("Bea"), try await scene.person("Cal"), try await scene.person("Dee")]
        let made = try await scene.link(mode)
        for opener in openers { try await scene.take(made.link, by: opener) }

        try await scene.rounds(10, [scene.inviter] + openers, matching: made.invite.id)

        let joined = openers.filter { scene.isIn($0) }
        #expect(joined.count == 1, "\(joined.count) people joined through one link")
        let names = try openers.map { try #require($0.taken(made.invite.id)).claim.noteName }
        let first = openers[try #require(names.indices.min { names[$0] < names[$1] })]
        #expect(joined.first === first, "the one who joined was not the first claim the making device read")
        for other in openers where other !== first {
            #expect(other.takenOpenInviteStatus(made.invite.id) == .gone)
        }
    }

    @Test("A copied link opened twice on one phone and once on another admits one person")
    func aCopiedLinkOpenedTwiceAdmitsOnePerson() async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let cal = try await scene.person("Cal")
        let made = try await scene.link(.firstToOpen)

        let once = try await scene.take(made.link, by: bea)
        let twice = try await scene.take(made.link, by: bea)
        #expect(once == twice)
        #expect(await scene.notes(of: made.invite.id).count == 1, "opening the link again wrote a second claim")
        try await scene.take(made.link, by: cal)

        try await scene.rounds(10, [scene.inviter, bea, cal])

        #expect([bea, cal].filter { scene.isIn($0) }.count == 1)
    }

    @Test(
        "The first is the first claim the making device reads in name order, whichever iCloud stored first",
        arguments: [false, true])
    func theFirstIsTheFirstTheMakerReadsNotTheEarliestStored(_ reversed: Bool) async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let cal = try await scene.person("Cal")
        let made = try await scene.link(.firstToOpen)

        for opener in reversed ? [cal, bea] : [bea, cal] {
            try await scene.take(made.link, by: opener)
            scene.clock.advance(by: 30)
        }
        let beaName = try #require(bea.taken(made.invite.id)).claim.noteName
        let calName = try #require(cal.taken(made.invite.id)).claim.noteName
        let winner = beaName < calName ? bea : cal

        try await scene.rounds(8, [scene.inviter, bea, cal])

        #expect(scene.isIn(winner), "the claim whose name sorts first did not win")
        #expect(!scene.isIn(winner === bea ? cal : bea))
    }

    @Test("A claim that arrives after the link was spent is never answered")
    func aClaimArrivingAfterTheSpendIsNeverAnswered() async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let cal = try await scene.person("Cal")
        let made = try await scene.link(.firstToOpen)

        try await scene.take(made.link, by: bea)
        try await scene.inviter.sync(through: scene.mailbox)
        await #expect(throws: OpenInviteError.gone) { try await scene.take(made.link, by: cal) }
        let late = try scene.claimNote(
            for: made.invite, secret: try scene.secret(of: made.link), by: try #require(cal.enrolment?.identity))
        try await scene.write(late, into: made.invite, as: try await scene.account(of: cal))
        try await scene.inviter.sync(through: scene.mailbox)

        let names = Set(await scene.notes(of: made.invite.id).keys)
        #expect(!names.contains(late.name), "the late claim was left in the drop")
        #expect(names.count(where: { $0.hasPrefix(OpenDropWire.answer + "-") }) == 1, "the late claim was answered")

        try await scene.rounds(8, [scene.inviter, bea, cal])
        #expect(scene.isIn(bea))
        #expect(!scene.isIn(cal))
    }

    @Test("The inviter's other device answers no claim")
    func theInvitersOtherDeviceAnswersNoClaim() async throws {
        let scene = try await OpenLinkScene.make(devices: true)
        let tablet = try await scene.sibling()
        let bea = try await scene.person("Bea")
        let made = try await scene.link(.firstToOpen)
        try await scene.take(made.link, by: bea)

        try await scene.rounds(6, [tablet, bea])

        #expect(Set(await scene.notes(of: made.invite.id).keys) == [try #require(bea.taken(made.invite.id)).claim.noteName])
        #expect(bea.takenOpenInviteStatus(made.invite.id) == .waiting)
        #expect(!scene.isIn(bea, by: tablet))

        try await scene.rounds(8, [scene.inviter, bea])
        #expect(scene.isIn(bea), "the making device did not answer once it ran")
    }

    // MARK: 2, restart safe

    @Test("A restart after the spend is saved, with the answer not yet written, lets nobody else in")
    func aRestartAfterTheSpendIsSavedAdmitsNobodyElse() async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let cal = try await scene.person("Cal")
        let made = try await scene.link(.firstToOpen)
        try await scene.take(made.link, by: bea)

        await scene.mailbox.failNextOpenDropWrite()
        try await scene.inviter.sync(through: scene.mailbox)
        #expect(scene.inviter.made(made.invite.id)?.stage == .spent, "precondition: the answer was not written")

        let restarted = await scene.restartInviter()
        #expect(restarted.made(made.invite.id)?.stage == .spent)
        try await scene.take(made.link, by: cal)
        try await scene.rounds(10, [restarted, bea, cal])

        #expect(scene.isIn(bea), "the person whose claim was spent never got in")
        #expect(!scene.isIn(cal), "a second claim was answered after a restart")
    }

    @Test("A restart after issuing writes the same answer again, and appends one join request")
    func aRestartAfterIssuingWritesTheSameAnswer() async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let made = try await scene.link(.firstToOpen)
        try await scene.take(made.link, by: bea)

        await scene.mailbox.failNextOpenDropWrite()
        try await scene.inviter.sync(through: scene.mailbox)
        let issued = try #require(scene.inviter.made(made.invite.id)?.issued)

        let restarted = await scene.restartInviter()
        try await restarted.sync(through: scene.mailbox)
        #expect(restarted.made(made.invite.id)?.stage == .answered)
        #expect(restarted.made(made.invite.id)?.issued == issued)

        try await scene.rounds(8, [restarted, bea])
        #expect(scene.isIn(bea))
        #expect(scene.payloadTypes().count(where: { $0 == .joinRequest }) == 1)
    }

    @Test("A spent mark that cannot be saved answers nothing")
    func aSaveThatFailsAnswersNothing() async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let made = try await scene.link(.firstToOpen)
        try await scene.take(made.link, by: bea)
        let failedBefore = scene.inviter.integrity.writesFailed

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: scene.inviterRoot.path)
        _ = try? await scene.inviter.sync(through: scene.mailbox)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scene.inviterRoot.path)

        #expect(scene.inviter.integrity.writesFailed > failedBefore, "the failed save went unreported")
        let claim = try #require(bea.taken(made.invite.id)).claim
        #expect(await scene.notes(of: made.invite.id)[OpenAnswer.noteName(for: claim.hash)] == nil, "a claim was answered without its spent mark on disk")
        #expect(!scene.payloadTypes().contains(.joinRequest))

        try await scene.rounds(6, [scene.inviter, bea])
        #expect(scene.isIn(bea), "the claim was dropped once the spent mark could be saved")
    }

    @Test("A connection lost while answering is tried again, for the same person and nobody else", arguments: [OpenInvite.Mode.firstToOpen, .compareFirst])
    func anAnswerCutShortIsTriedAgain(_ mode: OpenInvite.Mode) async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let cal = try await scene.person("Cal")
        let made = try await scene.link(mode)
        try await scene.take(made.link, by: bea)

        await scene.mailbox.failNextSpace()
        try await scene.inviter.sync(through: scene.mailbox)
        #expect(scene.inviter.made(made.invite.id)?.stage == .spent, "precondition: the answer was not made")
        #expect(scene.inviter.made(made.invite.id)?.issued == nil)
        #expect(!scene.payloadTypes().contains(.joinRequest), "a join request was left behind by an answer nobody got")

        let restarted = await scene.restartInviter()
        try await scene.take(made.link, by: cal)
        try await scene.rounds(10, [restarted, bea, cal], matching: made.invite.id)

        #expect(scene.isIn(bea))
        #expect(!scene.isIn(cal), "a second person got in")
        #expect(scene.payloadTypes().count(where: { $0 == .joinRequest }) == 1)
    }

    @Test("A reply that landed counts, even when iCloud's word that it did was lost")
    func aReplyWhoseAnswerWasLostStillCounts() async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let made = try await scene.link(.firstToOpen)
        try await scene.takeAsAnOlderVersion(made.link, by: bea)
        try await scene.inviter.sync(through: scene.mailbox)

        await scene.mailbox.loseNextOpenDropWriteAnswer()
        try await bea.sync(through: scene.mailbox)
        #expect(bea.taken(made.invite.id)?.stage == .answered, "precondition: the reply looked lost")
        try await scene.inviter.sync(through: scene.mailbox)
        #expect(!(await scene.dropExists(made.invite.id)), "precondition: the reply was read")

        try await scene.rounds(8, [bea, scene.inviter])
        #expect(scene.isIn(bea))
        #expect(bea.takenOpenInviteStatus(made.invite.id) == .joined)
    }

    @Test("Opening two links from the same person, answered a round apart, still lets them in")
    func twoLinksFromOnePersonLetThemIn() async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let first = try await scene.link(.firstToOpen)
        let second = try await scene.link(.firstToOpen)
        try await scene.take(first.link, by: bea)
        try await scene.take(second.link, by: bea)

        await scene.mailbox.failNextOpenDropWrite()
        try await scene.rounds(10, [scene.inviter, bea])

        #expect(scene.isIn(bea))
        #expect(bea.rooms.contains { $0.id == scene.room }, "let in, but the room never reached them")
        #expect(!(await scene.dropExists(first.invite.id)))
        #expect(scene.inviter.openInviteStatus(second.invite.id) == .waiting, "a link nobody needed was used up")
    }

    @Test("Links from two people, opened in any order, each offer a space of their own and both let them in")
    func linksFromTwoPeopleBothLetThemIn() async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let cal = try await scene.person("Cal")
        let calsRoom = try await cal.createRoom(named: "Garden")
        let first = try await scene.link(.firstToOpen)
        let second = try await scene.link(.firstToOpen, by: cal, in: calsRoom)
        let third = try await scene.link(.firstToOpen)
        for made in [first, second, third] { try await scene.take(made.link, by: bea) }

        let offered = try [first, second, third].map {
            try #require(bea.taken($0.invite.id)?.claim.code.verifiedPair).url
        }
        #expect(offered[0] != offered[1], "two people were offered one space")
        #expect(offered[0] == offered[2], "one person was offered two spaces")

        try await scene.rounds(10, [scene.inviter, cal, bea])
        #expect(scene.isIn(bea))
        #expect(cal.roster(of: calsRoom).members.contains(bea.me))
        #expect(Set(bea.rooms.map(\.id)).isSuperset(of: [scene.room, calsRoom]))
    }

    @Test("The app is told a link is under way from the claim to the join, and that somebody was let in")
    func theAppIsToldWhenToLookAgain() async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let made = try await scene.link(.firstToOpen)
        #expect(!scene.inviter.anOpenLinkIsUnderWay, "nobody has opened it")
        try await scene.takeAsAnOlderVersion(made.link, by: bea)
        #expect(!bea.anOpenLinkIsUnderWay, "it is the other phone's turn")
        #expect(bea.awaitsAnOpenLink)

        var letIn = 0
        try await scene.inviter.sync(through: scene.mailbox)
        #expect(scene.inviter.anOpenLinkIsUnderWay)
        for _ in 0..<8 {
            try await bea.sync(through: scene.mailbox)
            try await scene.inviter.sync(through: scene.mailbox)
            if scene.inviter.letSomebodyIn { letIn += 1 }
        }
        #expect(letIn == 1)
        #expect(scene.isIn(bea))
        #expect(!scene.inviter.anOpenLinkIsUnderWay)
        #expect(!bea.anOpenLinkIsUnderWay)

        try await scene.inviter.remove(bea.me, from: scene.room)
        try await scene.rounds(3, [scene.inviter, bea])
        #expect(!scene.inviter.anOpenLinkIsUnderWay, "removing them made a finished link look unfinished")
        #expect(!bea.anOpenLinkIsUnderWay)
        #expect(!bea.awaitsAnOpenLink)
    }

    // MARK: 3, a plain link is a bearer token

    @Test("Whoever opens a plain link first joins, in place of the person it was meant for")
    func whoeverOpensAPlainLinkFirstJoins() async throws {
        let scene = try await OpenLinkScene.make()
        let meant = try await scene.person("Meant")
        let stranger = try await scene.person("Stranger")
        let made = try await scene.link(.firstToOpen)

        try await scene.take(made.link, by: stranger)
        try await scene.inviter.sync(through: scene.mailbox)
        await #expect(throws: OpenInviteError.gone) { try await scene.take(made.link, by: meant) }
        try await scene.rounds(8, [scene.inviter, stranger, meant])

        #expect(scene.isIn(stranger))
        #expect(!scene.isIn(meant))
    }

    // MARK: 4, a secure link needs both matches

    enum Matcher: String, CaseIterable, Sendable { case inviterOnly, openerOnly, neither }

    @Test("Nobody joins through a secure link until both press They Match", arguments: Matcher.allCases)
    func nobodyJoinsUntilBothPressMatch(_ matcher: Matcher) async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let made = try await scene.link(.compareFirst)
        try await scene.take(made.link, by: bea)
        try await scene.rounds(3, [scene.inviter, bea])
        guard case .comparing? = scene.inviter.openInviteStatus(made.invite.id) else {
            Issue.record("the inviter never reached the compare")
            return
        }

        switch matcher {
        case .inviterOnly: try await scene.inviter.confirmOpenInviteMatch(made.invite.id, through: scene.mailbox)
        case .openerOnly: try await bea.confirmOpenInviteMatch(made.invite.id, through: scene.mailbox)
        case .neither: break
        }
        try await scene.rounds(10, [scene.inviter, bea])

        #expect(!scene.isIn(bea), "somebody joined a secure link with one match or none")
        #expect(!bea.roomsThisMemberIsIn.contains(scene.room))
    }

    @Test("The opener may press They Match first, and the join still completes once the inviter does")
    func theOpenerMayMatchFirst() async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let made = try await scene.link(.compareFirst)
        try await scene.take(made.link, by: bea)
        try await scene.rounds(3, [scene.inviter, bea])

        try await bea.confirmOpenInviteMatch(made.invite.id, through: scene.mailbox)
        try await scene.rounds(3, [scene.inviter, bea])
        #expect(!scene.isIn(bea))

        try await scene.inviter.confirmOpenInviteMatch(made.invite.id, through: scene.mailbox)
        try await scene.rounds(6, [scene.inviter, bea])
        #expect(scene.isIn(bea), "the confirmation sent before the inviter's match was never resent")
    }

    @Test("Both phones show the same phrase")
    func bothPhonesShowTheSamePhrase() async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let made = try await scene.link(.compareFirst)
        try await scene.take(made.link, by: bea)
        try await scene.rounds(3, [scene.inviter, bea])

        guard case .comparing(let inviterSees, let with)? = scene.inviter.openInviteStatus(made.invite.id),
            case .comparing(let openerSees)? = bea.takenOpenInviteStatus(made.invite.id)
        else {
            Issue.record("the two phones did not both reach the compare")
            return
        }
        #expect(with == bea.me)
        #expect(!inviterSees.isEmpty)
        #expect(inviterSees == openerSees)
    }

    @Test("Either They Do Not Match leaves the link spent and nobody in", arguments: [true, false])
    func eitherRefusalLeavesTheLinkSpentAndNobodyIn(_ inviterRefuses: Bool) async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let cal = try await scene.person("Cal")
        let made = try await scene.link(.compareFirst)
        try await scene.take(made.link, by: bea)
        try await scene.rounds(3, [scene.inviter, bea])

        if inviterRefuses {
            try await scene.inviter.refuseOpenInviteMatch(made.invite.id)
            try await bea.confirmOpenInviteMatch(made.invite.id, through: scene.mailbox)
            #expect(scene.inviter.openInviteStatus(made.invite.id) == .refused)
            await #expect(throws: OpenInviteError.notComparing) {
                try await scene.inviter.confirmOpenInviteMatch(made.invite.id, through: scene.mailbox)
            }
        } else {
            try await bea.refuseOpenInviteMatch(made.invite.id)
            try await scene.inviter.confirmOpenInviteMatch(made.invite.id, through: scene.mailbox)
            #expect(bea.takenOpenInviteStatus(made.invite.id) == .refused)
            await #expect(throws: OpenInviteError.notComparing) {
                try await bea.confirmOpenInviteMatch(made.invite.id, through: scene.mailbox)
            }
        }
        try await scene.rounds(10, [scene.inviter, bea])

        #expect(!scene.isIn(bea))
        await #expect(throws: OpenInviteError.gone) { try await scene.take(made.link, by: cal) }
    }

    // MARK: 5, an interceptor cannot pass the compare

    @Test("Somebody who intercepts a secure link compares their own phrase, and the person it was meant for has none")
    func anInterceptorsPhraseIsNotTheIntendedPersons() async throws {
        let scene = try await OpenLinkScene.make()
        let meant = try await scene.person("Meant")
        let interceptor = try await scene.person("Interceptor")
        let made = try await scene.link(.compareFirst)

        try await scene.take(made.link, by: interceptor)
        try await scene.inviter.sync(through: scene.mailbox)
        await #expect(throws: OpenInviteError.gone) { try await scene.take(made.link, by: meant) }
        try await scene.rounds(4, [scene.inviter, interceptor, meant])

        guard case .comparing(let phrase, let with)? = scene.inviter.openInviteStatus(made.invite.id) else {
            Issue.record("the inviter never reached the compare")
            return
        }
        #expect(with == interceptor.me, "the inviter's compare is not with the person who claimed first")
        #expect(interceptor.takenOpenInviteStatus(made.invite.id) == .comparing(phrase: phrase))
        #expect(meant.takenOpenInviteStatus(made.invite.id) == nil, "the person the link was meant for was shown a phrase")
    }

    @Test("A reply carrying a nonce that does not open the commitment is ignored")
    func aReplyWithAnotherNonceIsIgnored() async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let made = try await scene.link(.compareFirst)
        try await scene.take(made.link, by: bea)
        try await scene.inviter.sync(through: scene.mailbox)

        let claim = try #require(bea.taken(made.invite.id)).claim
        let identity = try #require(bea.enrolment?.identity)
        let reply = try OpenReply.signed(answering: claim.hash, nonce: JoinCommitment.nonce(), by: identity)
        let sealed = try OpenSeal.seal(
            try AppSession.noteEncoder.encode(reply), to: made.invite.inviterKeys, invite: made.invite.id,
            kind: OpenDropWire.reply)
        try await scene.write(
            OpenDropNote(name: reply.noteName, kind: OpenDropWire.reply, sealed: sealed), into: made.invite,
            as: try await scene.account(of: bea))
        try await scene.inviter.sync(through: scene.mailbox)

        #expect(scene.inviter.openInviteStatus(made.invite.id) == .answered(bea.me), "a steered nonce reached the compare")
        #expect(await scene.dropExists(made.invite.id))
    }

    // MARK: 6, rescind

    @Test("After a rescind a new opener gets nothing")
    func afterARescindANewOpenerGetsNothing() async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let made = try await scene.link(.firstToOpen)

        try await scene.inviter.rescindOpenInvite(made.invite.id, through: scene.mailbox)

        #expect(scene.inviter.openInviteStatus(made.invite.id) == .rescinded)
        await #expect(throws: OpenInviteError.gone) { try await scene.take(made.link, by: bea) }
        #expect(bea.taken(made.invite.id) == nil)
    }

    @Test("An opener on an older version, already answered, is stopped when the rescind comes before their confirmation")
    func anAnsweredOpenerIsStoppedIfTheRescindComesBeforeTheirConfirmation() async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let made = try await scene.link(.firstToOpen)
        try await scene.takeAsAnOlderVersion(made.link, by: bea)
        try await scene.inviter.sync(through: scene.mailbox)
        try await bea.sync(through: scene.mailbox)
        #expect(bea.takenOpenInviteStatus(made.invite.id) == .joining, "precondition: the opener took the invite")

        try await scene.inviter.rescindOpenInvite(made.invite.id, through: scene.mailbox)
        try await scene.rounds(8, [scene.inviter, bea])

        #expect(!scene.isIn(bea))
        #expect(scene.inviter.roster(of: scene.room).wasRescinded(bea.me))
    }

    @Test("Rescinding a link whose opener is already in throws, as rescinding a code invite does")
    func anOpenerAlreadyInMakesRescindThrowAlreadyInTheRoom() async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let invite = try await joinByOpenLink(bea, into: scene.room, of: scene.inviter, mode: .firstToOpen, through: scene.mailbox)
        #expect(scene.isIn(bea))

        await #expect(throws: MembershipError.alreadyInTheRoom) {
            try await scene.inviter.rescindOpenInvite(invite.id, through: scene.mailbox)
        }
        #expect(scene.isIn(bea))
    }

    @Test("A rescind whose zone delete fails still takes the invitation back, and trying again keeps it taken back")
    func aRescindThatFailsToDeleteTheZoneStillStopsTheOpener() async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let made = try await scene.link(.firstToOpen)
        try await scene.takeAsAnOlderVersion(made.link, by: bea)
        try await scene.inviter.sync(through: scene.mailbox)
        try await bea.sync(through: scene.mailbox)
        #expect(bea.takenOpenInviteStatus(made.invite.id) == .joining, "precondition: the opener took the invite")

        await scene.mailbox.failNextOpenDropDelete()
        await #expect(throws: MailboxError.unavailable) {
            try await scene.inviter.rescindOpenInvite(made.invite.id, through: scene.mailbox)
        }
        try await scene.inviter.rescindOpenInvite(made.invite.id, through: scene.mailbox)
        try await scene.rounds(8, [bea, scene.inviter])

        #expect(!scene.isIn(bea), "the opener got in after a rescind that failed once and was tried again")
        #expect(scene.inviter.roster(of: scene.room).wasRescinded(bea.me))
        #expect(!(await scene.dropExists(made.invite.id)))
    }

    @Test("A rescind that lands while the link is being answered stays, even when the zone delete fails", arguments: [true, false])
    func aRescindWhileAnsweringStays(_ beforeTheRequest: Bool) async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let made = try await scene.link(.firstToOpen)
        try await scene.takeAsAnOlderVersion(made.link, by: bea)
        let hooked = HookedMailbox(inner: scene.mailbox)
        let inviter = scene.inviter
        let rescind: @Sendable () async -> Void = {
            await scene.mailbox.failNextOpenDropDelete()
            try? await inviter.rescindOpenInvite(made.invite.id, through: hooked)
        }
        if beforeTheRequest {
            await hooked.onSpace(for: bea.me, rescind)
        } else {
            await hooked.onAnswerWritten(rescind)
        }
        try await inviter.sync(through: hooked)

        #expect(inviter.openInviteStatus(made.invite.id) == .rescinded, "the answer erased the rescind")
        try await scene.rounds(6, [bea, inviter])
        #expect(!scene.isIn(bea))
        #expect(bea.takenOpenInviteStatus(made.invite.id) == .gone)
    }

    @Test("A reply that never landed is not counted as read when the link is rescinded")
    func aReplyThatNeverLandedIsNotCountedAsRead() async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let made = try await scene.link(.firstToOpen)
        try await scene.takeAsAnOlderVersion(made.link, by: bea)
        try await scene.inviter.sync(through: scene.mailbox)

        await scene.mailbox.refuseOpenDropWrites(code: 15)
        try await bea.sync(through: scene.mailbox)
        #expect(bea.taken(made.invite.id)?.stage == .answered, "precondition: the reply was refused")
        await scene.mailbox.refuseOpenDropWrites(code: nil)
        try await scene.inviter.rescindOpenInvite(made.invite.id, through: scene.mailbox)

        try await scene.rounds(3, [bea, scene.inviter])
        #expect(bea.takenOpenInviteStatus(made.invite.id) == .gone)
    }

    @Test("A request that lands after a rescind is taken back before any confirmation is relayed")
    func aRequestThatLandsAfterARescindIsTakenBack() async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let made = try await scene.link(.compareFirst)
        try await scene.take(made.link, by: bea)
        try await scene.rounds(3, [scene.inviter, bea])
        let attestation = try #require(scene.inviter.made(made.invite.id)?.issued?.attestation)
        try await bea.confirmOpenInviteMatch(made.invite.id, through: scene.mailbox)

        try await scene.inviter.rescindOpenInvite(made.invite.id, through: scene.mailbox)
        try await scene.inviter.requestJoin(attestation)
        try await scene.rounds(8, [bea, scene.inviter])

        #expect(!scene.isIn(bea), "a request appended after the rescind admitted the opener")
        #expect(scene.inviter.roster(of: scene.room).wasRescinded(bea.me))
    }

    @Test("A rescind on the inviter's other device is found by the making device", arguments: [false, true])
    func aRescindOnAnotherDeviceIsFoundByTheMaker(_ afterTheAnswer: Bool) async throws {
        let scene = try await OpenLinkScene.make(devices: true)
        let tablet = try await scene.sibling()
        let bea = try await scene.person("Bea")
        let made = try await scene.link(.firstToOpen)
        try await scene.take(made.link, by: bea)
        if afterTheAnswer { try await scene.inviter.sync(through: scene.mailbox) }

        try await tablet.rescindOpenInvite(made.invite.id, through: scene.mailbox)
        #expect(!(await scene.dropExists(made.invite.id)))
        try await scene.inviter.sync(through: scene.mailbox)
        try await bea.sync(through: scene.mailbox)

        #expect(scene.inviter.openInviteStatus(made.invite.id) == .rescinded)
        #expect(bea.takenOpenInviteStatus(made.invite.id) == .gone)
        #expect(scene.inviter.roster(of: scene.room).invited.isEmpty, "the issued invitation was left open")
        try await scene.rounds(6, [scene.inviter, bea])
        #expect(!scene.isIn(bea))
    }

    // MARK: 7, one day

    @Test("Nothing joins after the end: a claim past it, an invitation issued at hour 23, or a late confirmation")
    func nothingJoinsAfterTheEnd() async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let late = try await scene.link(.firstToOpen)
        scene.clock.set(late.invite.expiresAt.addingTimeInterval(1))
        await #expect(throws: OpenInviteError.ended) { try await scene.take(late.link, by: bea) }

        let made = try await scene.link(.firstToOpen)
        scene.clock.advance(by: 23 * 60 * 60)
        try await scene.takeAsAnOlderVersion(made.link, by: bea)
        try await scene.inviter.sync(through: scene.mailbox)
        try await bea.sync(through: scene.mailbox)
        let issued = try #require(scene.inviter.made(made.invite.id)?.issued)
        #expect(issued.attestation.expiresAt == made.invite.expiresAt, "the invitation outlives the link")

        scene.clock.set(made.invite.expiresAt.addingTimeInterval(1))
        try await scene.rounds(8, [scene.inviter, bea])

        #expect(!scene.isIn(bea), "somebody joined after the link's end")
        #expect(!scene.payloadTypes().contains(.joinConfirmed))
        #expect(scene.inviter.openInviteStatus(made.invite.id) == .ended)
        #expect(bea.takenOpenInviteStatus(made.invite.id) == .ended)
    }

    @Test("They Match after the end is refused on both phones")
    func aMatchAfterTheEndIsRefused() async throws {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let made = try await scene.link(.compareFirst)
        try await scene.take(made.link, by: bea)
        try await scene.rounds(3, [scene.inviter, bea])

        scene.clock.set(made.invite.expiresAt)
        await #expect(throws: OpenInviteError.ended) {
            try await scene.inviter.confirmOpenInviteMatch(made.invite.id, through: scene.mailbox)
        }
        await #expect(throws: OpenInviteError.ended) {
            try await bea.confirmOpenInviteMatch(made.invite.id, through: scene.mailbox)
        }
        #expect(!scene.payloadTypes().contains(.joinRequest))
    }

    // MARK: 8, what the opener learns before joining

    @Test("The opener learns no room name, no member, no name and no content before joining")
    func theOpenerLearnsNoNameNoMemberAndNoContent() async throws {
        let scene = try await OpenLinkScene.make()
        let ann = try await scene.person("Annwyl Marchetti")
        let ben = try await scene.person("Benedikt Quarrie")
        let lighthouse = try await scene.inviter.createRoom(named: "The Lighthouse Keepers")
        try await join(ann, into: lighthouse, of: scene.inviter, through: scene.mailbox)
        try await join(ben, into: lighthouse, of: scene.inviter, through: scene.mailbox)
        for member in [scene.inviter, ann, ben] { await member.setSharesName(true) }
        try await scene.inviter.setDisplayName("Ottoline Fairweather")
        try await scene.inviter.send("the spare key is under the third stone", to: lighthouse)
        try await scene.rounds(4, [scene.inviter, ann, ben])

        let openerRoot = TestScratch.root.appending(path: "carpenter-test-\(UUID().uuidString)")
        let opener = try await scene.person("Opener", at: openerRoot)
        let made = try await scene.link(.compareFirst, in: lighthouse)
        try await scene.take(made.link, by: opener)
        try await scene.rounds(3, [scene.inviter, opener])
        let answer = try #require(opener.taken(made.invite.id)?.answer, "precondition: the opener read the answer")

        let link = try #require(InviteLink.readOpen(made.link, scheme: OpenLinkScene.scheme))
        let texts = [
            String(decoding: try AppSession.noteEncoder.encode(link), as: UTF8.self),
            String(decoding: try AppSession.noteEncoder.encode(answer), as: UTF8.self),
            try String(contentsOf: openerRoot.appending(path: "state.json"), encoding: .utf8),
        ]
        let secrets = [
            "Annwyl", "Marchetti", "Benedikt", "Quarrie", "Ottoline", "Fairweather", "Lighthouse", "Kitchen",
            "spare key", "third stone",
            ann.me.rawValue.base64EncodedString(), ben.me.rawValue.base64EncodedString(),
            ann.me.rawValue.lowercaseHex, ben.me.rawValue.lowercaseHex,
        ]
        for text in texts {
            for secret in secrets {
                #expect(!text.contains(secret), "the opener was told '\(secret)' before joining")
            }
        }
    }

    // MARK: 9, what members learn about the opener

    @Test("Members see the same kinds of entry for a link as for a code, and nothing names a link")
    func membersSeeTheSameEntriesAsForACode() async throws {
        let scene = try await OpenLinkScene.make()
        let byCode = try await scene.person("ByCode")
        let byLink = try await scene.person("ByLink")
        let codeRoom = try await scene.inviter.createRoom(named: "Code")
        let linkRoom = try await scene.inviter.createRoom(named: "Link")

        try await join(byCode, into: codeRoom, of: scene.inviter, through: scene.mailbox, rounds: 8)
        _ = try await joinByOpenLink(byLink, into: linkRoom, of: scene.inviter, mode: .firstToOpen, through: scene.mailbox)
        #expect(scene.inviter.roster(of: codeRoom).members.contains(byCode.me))
        #expect(scene.inviter.roster(of: linkRoom).members.contains(byLink.me))

        #expect(Set(scene.payloadTypes(in: linkRoom)).subtracting([.joinConsented]) == Set(scene.payloadTypes(in: codeRoom)))
        #expect(scene.payloadTypes(in: linkRoom).count(where: { $0 == .joinRequest }) == 1)
        #expect(scene.payloadTypes(in: linkRoom).count(where: { $0 == .joinConfirmed }) == 1)
    }

    // MARK: 10, other people's mail

    @Test("Junk written into a drop touches no packet and no pair space, and the next round removes it")
    func junkInADropTouchesNoPacketOrSpace() async throws {
        let scene = try await OpenLinkScene.make()
        let member = try await scene.person("Member")
        let hostile = try await scene.person("Hostile")
        try await join(member, into: scene.room, of: scene.inviter, through: scene.mailbox)
        let made = try await scene.link(.firstToOpen)

        let before = await scene.mailbox.storedRecords.map(\.name).sorted()
        let account = try await scene.account(of: hostile)
        for index in 0..<15 {
            try await scene.mailbox.writeAnything(
                named: UUID().uuidString, kind: index.isMultiple(of: 2) ? "packet" : OpenDropWire.claim,
                sealed: Data(repeating: UInt8(index), count: 200), into: made.invite.drop, as: account)
        }
        #expect(await scene.mailbox.storedRecords.map(\.name).sorted() == before, "a note in a drop reached the pair store")

        try await scene.inviter.sync(through: scene.mailbox)
        #expect(await scene.notes(of: made.invite.id).isEmpty, "the round left junk in the drop")

        try await scene.inviter.send("still arriving", to: scene.room)
        try await scene.rounds(4, [scene.inviter, member])
        #expect(member.messages(in: scene.room).contains { $0.body == "still arriving" })
    }

    @Test("A claim made for another link is deleted and spends nothing")
    func aClaimForAnotherLinkIsDeleted() async throws {
        let scene = try await OpenLinkScene.make()
        let hostile = try await scene.person("Hostile")
        let first = try await scene.link(.firstToOpen)
        let second = try await scene.link(.firstToOpen)

        let note = try scene.claimNote(
            for: second.invite, secret: try scene.secret(of: second.link),
            by: try #require(hostile.enrolment?.identity), sealedFor: first.invite)
        try await scene.write(note, into: first.invite, as: try await scene.account(of: hostile))
        try await scene.inviter.sync(through: scene.mailbox)

        #expect(await scene.notes(of: first.invite.id).isEmpty)
        #expect(scene.inviter.openInviteStatus(first.invite.id) == .waiting)
    }

    // MARK: 11, old flows

    @Test("A sync packet carries the same fields after a link join as after a code join")
    func aSyncPacketIsByteForByteWhatItWas() async throws {
        func joinRecordingPacketFields(
            _ scene: OpenLinkScene, _ opener: AppSession, start: () async throws -> UUID?
        ) async throws -> Set<String> {
            let id = try await start()
            var fields: Set<String> = []
            for _ in 0..<8 {
                for session in [scene.inviter, opener] {
                    try await session.sync(through: scene.mailbox)
                    for record in await scene.mailbox.storedRecords where UUID(uuidString: record.name) != nil {
                        fields.formUnion(record.fields.keys)
                    }
                }
                if let id { try await matchIfBothCompare(id, scene.inviter, opener, through: scene.mailbox) }
            }
            #expect(scene.isIn(opener))
            return fields
        }

        let coded = try await OpenLinkScene.make()
        let byCode = try await coded.person("ByCode")
        let codeFields = try await joinRecordingPacketFields(coded, byCode) {
            let invite = try await coded.inviter.invite(
                joinerCode: await byCode.joinerCode(through: coded.mailbox), joining: coded.room, through: coded.mailbox)
            try await byCode.redeem(inviteCode: try invite.encoded())
            return nil
        }
        let linked = try await OpenLinkScene.make()
        let byLink = try await linked.person("ByLink")
        let linkFields = try await joinRecordingPacketFields(linked, byLink) {
            let made = try await linked.link(.firstToOpen)
            try await linked.take(made.link, by: byLink)
            return made.invite.id
        }

        #expect(!codeFields.isEmpty, "precondition: the code join wrote packets")
        #expect(linkFields.isSubset(of: codeFields), "a link join wrote a packet field a code join does not")
    }

    // MARK: 12, admission rules hold

    @Test("A link into a room that votes waits for the vote")
    func aLinkInAVotingRoomWaitsForTheVote() async throws {
        let scene = try await OpenLinkScene.make(access: .founder)
        let bea = try await scene.person("Bea")
        _ = try await joinByOpenLink(bea, into: scene.room, of: scene.inviter, mode: .firstToOpen, through: scene.mailbox)
        #expect(!scene.isIn(bea), "a link skipped the room's vote")
        #expect(scene.inviter.roster(of: scene.room).hasConfirmed(bea.me))

        let attestation = try #require(scene.inviter.roster(of: scene.room).requests[bea.me])
        try await scene.inviter.decide(on: attestation, admit: true)
        try await scene.rounds(4, [scene.inviter, bea])
        #expect(scene.isIn(bea))
    }

    @Test("A removed member cannot make a link")
    func aRemovedMemberCannotMakeALink() async throws {
        let scene = try await OpenLinkScene.make()
        let member = try await scene.person("Member")
        try await join(member, into: scene.room, of: scene.inviter, through: scene.mailbox)
        try await scene.inviter.remove(member.me, from: scene.room)
        try await scene.rounds(4, [scene.inviter, member])

        await #expect(throws: MembershipError.notAMember) { try await scene.link(.firstToOpen, by: member) }
        #expect(await scene.mailbox.everyOpenDrop.isEmpty)
    }

    @Test("A link made by somebody who is no longer a member admits nobody", arguments: [OpenInvite.Mode.firstToOpen, .compareFirst])
    func aLinkFromSomeoneNoLongerAMemberAdmitsNobody(_ mode: OpenInvite.Mode) async throws {
        let scene = try await OpenLinkScene.make()
        let member = try await scene.person("Member")
        let bea = try await scene.person("Bea")
        try await join(member, into: scene.room, of: scene.inviter, through: scene.mailbox)
        let made = try await scene.link(mode, by: member)
        try await scene.inviter.remove(member.me, from: scene.room)
        try await scene.rounds(4, [scene.inviter, member])

        try await scene.take(made.link, by: bea)
        for _ in 0..<8 {
            try await scene.rounds(1, [member, bea, scene.inviter])
            try? await matchIfBothCompare(made.invite.id, member, bea, through: scene.mailbox)
        }

        #expect(!scene.isIn(bea), "a link from a removed member let somebody in")
        #expect(!bea.roomsThisMemberIsIn.contains(scene.room))
    }
}
