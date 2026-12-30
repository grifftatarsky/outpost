@testable import CarpenterApp
@testable import CarpenterKit
import CarpenterKitTesting
import Foundation
import Testing

@Suite("A secure link stays open until both people have answered", .serialized, .tags(.membership))
@MainActor
struct OpenInviteBothAnswerTests {
    private func compared() async throws -> (scene: OpenLinkScene, bea: AppSession, id: UUID) {
        let scene = try await OpenLinkScene.make()
        let bea = try await scene.person("Bea")
        let made = try await scene.link(.compareFirst)
        try await scene.take(made.link, by: bea)
        try await scene.rounds(3, [scene.inviter, bea])
        guard case .comparing? = scene.inviter.openInviteStatus(made.invite.id),
            case .comparing? = bea.takenOpenInviteStatus(made.invite.id)
        else {
            Issue.record("they never reached the compare")
            return (scene, bea, made.invite.id)
        }
        #expect(await scene.dropExists(made.invite.id), "the space was gone before anybody had answered")
        return (scene, bea, made.invite.id)
    }

    @Test("They Do Not Match reaches the other phone, whether or not it had matched", arguments: [true, false], [true, false])
    func aRefusalIsTold(_ inviterRefuses: Bool, _ otherMatchedFirst: Bool) async throws {
        let (scene, bea, id) = try await compared()
        let (refuser, other) = inviterRefuses ? (scene.inviter, bea) : (bea, scene.inviter)
        if otherMatchedFirst {
            try await other.confirmOpenInviteMatch(id, through: scene.mailbox)
            try await scene.rounds(2, [scene.inviter, bea])
        }

        try await refuser.refuseOpenInviteMatch(id)
        try await scene.rounds(3, [scene.inviter, bea])

        #expect(scene.inviter.openInviteStatus(id) == .refused)
        #expect(bea.takenOpenInviteStatus(id) == .refused)
        #expect(!(await scene.dropExists(id)), "the space outlived the answer")
        #expect(!scene.isIn(bea))
        #expect(scene.inviter.roster(of: scene.room).invited.isEmpty, "an invitation was left open")
    }

    @Test("A refusal made offline is told once iCloud is back")
    func aRefusalMadeOffline() async throws {
        let (scene, bea, id) = try await compared()
        await scene.mailbox.refuseOpenDropWrites(code: 15)
        try await bea.refuseOpenInviteMatch(id)
        try await scene.rounds(2, [bea, scene.inviter])
        guard case .comparing? = scene.inviter.openInviteStatus(id) else {
            Issue.record("precondition: the refusal was not to get through")
            return
        }

        await scene.mailbox.refuseOpenDropWrites(code: nil)
        try await scene.rounds(2, [bea, scene.inviter])
        #expect(scene.inviter.openInviteStatus(id) == .refused)
    }

    @Test("The space closes after both match, once the list has reached the opener", arguments: [true, false])
    func bothMatch(_ inviterFirst: Bool) async throws {
        let (scene, bea, id) = try await compared()
        for person in inviterFirst ? [scene.inviter, bea] : [bea, scene.inviter] {
            try await person.confirmOpenInviteMatch(id, through: scene.mailbox)
            try await person.sync(through: scene.mailbox)
        }

        for _ in 0..<8 {
            try await scene.rounds(1, [scene.inviter, bea])
            #expect(bea.takenOpenInviteStatus(id) != .refused, "the opener took the end of the link for a refusal")
            if !(await scene.dropExists(id)) { #expect(bea.takenOpenInviteStatus(id) == .joined) }
        }
        #expect(scene.isIn(bea))
        #expect(bea.takenOpenInviteStatus(id) == .joined)
        #expect(!(await scene.dropExists(id)), "the space outlived the join")
    }

    @Test("A rescind while they compare ends it on the opener's phone too")
    func rescindedWhileComparing() async throws {
        let (scene, bea, id) = try await compared()
        try await scene.inviter.rescindOpenInvite(id, through: scene.mailbox)
        try await bea.sync(through: scene.mailbox)
        #expect(bea.takenOpenInviteStatus(id) == .refused)
        #expect(!(await scene.dropExists(id)))
    }

    @Test("Nobody answers: the space goes with the day")
    func nobodyAnswers() async throws {
        let (scene, bea, id) = try await compared()
        scene.clock.set(try #require(scene.inviter.made(id)?.invite.expiresAt))
        try await scene.rounds(1, [scene.inviter, bea])
        #expect(!(await scene.dropExists(id)))
        #expect(scene.inviter.openInviteStatus(id) == .ended)
        #expect(bea.takenOpenInviteStatus(id) == .ended)
    }

    @Test("Nobody but the opener can refuse for them")
    func aForgedRefusal() throws {
        let fixture = OpenInviteFixture()
        let claim = Data(repeating: 7, count: 32)
        let nonce = JoinCommitment.nonce()
        let honest = try OpenReply.signed(answering: claim, nonce: nonce, by: fixture.opener)
        let turned = OpenReply(claim: claim, nonce: nonce, refuses: true, signature: honest.signature)
        #expect(throws: OpenInviteError.badReply) { try turned.verify(by: fixture.opener.publicKeys) }
        let refusal = try OpenReply.signed(answering: claim, nonce: nonce, refuses: true, by: fixture.opener)
        let read = try JSONDecoder().decode(OpenReply.self, from: try JSONEncoder().encode(refusal))
        #expect(read == refusal)
        try read.verify(by: fixture.opener.publicKeys)
    }
}
