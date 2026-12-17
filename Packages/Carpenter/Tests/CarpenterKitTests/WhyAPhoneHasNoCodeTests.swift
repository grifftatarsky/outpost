@testable import CarpenterApp
@testable import CarpenterKit
import CarpenterKitTesting
import Foundation
import Testing

@Suite("A phone that could not make a code remembers why", .serialized, .tags(.membership))
@MainActor
struct WhyAPhoneHasNoCodeTests {
    private func someone() async throws -> AppSession {
        let session = TestSession.make()
        await session.load()
        try await session.createIdentity(displayName: "Bob")
        return session
    }

    @Test("A space for a code that iCloud refused is remembered with the error it threw")
    func aRefusedSpaceIsRemembered() async throws {
        let bob = try await someone()
        let mailbox = HookedMailbox()
        await mailbox.refuseEverySave(.noRoomInICloud)

        let code = await bob.joinerCode(through: mailbox)

        #expect(code.isEmpty, "precondition: no code without a space for it")
        #expect(bob.cannotMakeACode as? MailboxFailure == .noRoomInICloud, "the reason the code failed was dropped")
    }

    @Test("A space that is made later clears the reason the last one failed")
    func aLaterSpaceClearsTheReason() async throws {
        let bob = try await someone()
        let mailbox = HookedMailbox()
        await mailbox.fail(.spaceForACode, with: .unavailable)

        _ = await bob.joinerCode(through: mailbox)
        try #require(bob.cannotMakeACode as? MailboxError == .unavailable)
        let code = await bob.joinerCode(through: mailbox)

        #expect(!code.isEmpty, "precondition: the second attempt made a code")
        #expect(bob.cannotMakeACode == nil, "a reason outlived the code it explained")
    }
}
