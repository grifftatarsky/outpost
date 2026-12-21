@testable import CarpenterApp
@testable import CarpenterKit
import CarpenterKitTesting
import Foundation
import Testing

@Suite("An open link, from making it to the person being in", .timeLimit(.minutes(10)), .tags(.membership))
@MainActor
struct OpenInviteEndToEndTests {
    @Test("A plain link: the first opener joins, and both phones say so")
    func aPlainLinkFromMakingToJoined() async throws {
        let scene = try await OpenLinkScene.make()
        let opener = try await scene.person("Opener")

        let invite = try await joinByOpenLink(
            opener, into: scene.room, of: scene.inviter, mode: .firstToOpen, through: scene.mailbox)

        #expect(scene.isIn(opener), "the opener of a plain link never got into the room")
        #expect(scene.inviter.openInviteStatus(invite.id) == .joined(opener.me))
        #expect(opener.takenOpenInviteStatus(invite.id) == .joined)
        #expect(scene.inviter.openInvites(in: scene.room).isEmpty, "a used link is still listed as open")

        try await scene.inviter.send("after the link", to: scene.room)
        try await scene.rounds(4, [scene.inviter, opener])
        #expect(opener.messages(in: scene.room).contains { $0.body == "after the link" })
    }

    @Test("A secure link: both compare the phrase, both press They Match, and the opener is in")
    func aSecureLinkFromMakingToJoined() async throws {
        let scene = try await OpenLinkScene.make()
        let opener = try await scene.person("Opener")

        let invite = try await joinByOpenLink(
            opener, into: scene.room, of: scene.inviter, mode: .compareFirst, through: scene.mailbox)

        #expect(scene.isIn(opener), "the opener of a secure link never got into the room")
        #expect(scene.inviter.openInviteStatus(invite.id) == .joined(opener.me))
        #expect(opener.takenOpenInviteStatus(invite.id) == .joined)

        try await scene.inviter.send("after the compare", to: scene.room)
        try await scene.rounds(4, [scene.inviter, opener])
        #expect(opener.messages(in: scene.room).contains { $0.body == "after the compare" })
    }
}
