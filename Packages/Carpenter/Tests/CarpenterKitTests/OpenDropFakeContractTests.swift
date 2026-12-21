import CarpenterKitTesting
import Foundation
import Testing

@testable import CarpenterKit

@Suite(
    "The in-memory mailbox keeps every rule the iCloud drop is held to", .serialized, .timeLimit(.minutes(10)),
    .tags(.sync))
struct OpenDropFakeContractTests {
    private let nothingToWaitFor: MailboxContract.AfterWrite = {}

    private func value(_ rule: OpenDropContract.Rule, _ role: OpenDropContract.Role, _ name: String, on board: MemoryBoard)
        async throws -> String
    {
        try await board.read(OpenDropContract.boardName(rule, role, name))
    }

    @Test("A drop made is listed with a store time, and only by its owner's account")
    func d1ADropMadeIsListedOnlyByItsOwner() async throws {
        try await OpenDropContract.runBothRoles(.d1, on: InMemoryMailbox(), afterWrite: nothingToWaitFor)
    }

    @Test("A participant holding the link writes a note, and the owner reads it with the same bytes")
    func d2TheOwnerReadsAParticipantsNoteAsItWent() async throws {
        try await OpenDropContract.runBothRoles(.d2, on: InMemoryMailbox(), afterWrite: nothingToWaitFor)
    }

    @Test("The same holds between two signed-in accounts")
    func d2HoldsBetweenTwoAccounts() async throws {
        let mailbox = InMemoryMailbox()
        try await OpenDropContract.runBothRoles(
            .d2, owner: mailbox.signedIn(as: "_alice"), participant: mailbox.signedIn(as: "_bob"),
            afterWrite: nothingToWaitFor)
    }

    @Test("The owner's note is read by the participant with the same bytes")
    func d3TheParticipantReadsTheOwnersNoteAsItWent() async throws {
        try await OpenDropContract.runBothRoles(.d3, on: InMemoryMailbox(), afterWrite: nothingToWaitFor)
    }

    @Test("A note over the ceiling is refused before anything is stored, from either side, and one at it goes")
    func d4ANoteOverTheCeilingIsRefusedBeforeAnythingIsStored() async throws {
        let mailbox = InMemoryMailbox()
        try await OpenDropContract.runBothRoles(.d4, on: mailbox, afterWrite: nothingToWaitFor)
        let stored = await mailbox.everyOpenDrop
        #expect(stored.count == 1)
        #expect(await mailbox.openDropNoteCount(of: try #require(stored.first).invite) == 2)
    }

    @Test("Once the owner deletes a drop, the participant hears it is gone, and it is not listed")
    func d5ADeletedDropIsGoneForBothSides() async throws {
        let mailbox = InMemoryMailbox()
        try await OpenDropContract.runBothRoles(.d5, on: mailbox, afterWrite: nothingToWaitFor)
        #expect(await mailbox.everyOpenDrop.isEmpty)
    }

    @Test("The owner removing named notes removes only those")
    func d6TheOwnerRemovesOnlyTheNotesItNames() async throws {
        try await OpenDropContract.runBothRoles(.d6, on: InMemoryMailbox(), afterWrite: nothingToWaitFor)
    }

    @Test("A participant writing over its own note replaces it and keeps its name")
    func d7WritingOverANoteReplacesIt() async throws {
        try await OpenDropContract.runBothRoles(.d7, on: InMemoryMailbox(), afterWrite: nothingToWaitFor)
    }

    @Test("Nothing in a drop reaches the packets or the pair spaces")
    func d8NothingInADropReachesThePacketsOrSpaces() async throws {
        let mailbox = InMemoryMailbox()
        try await OpenDropContract.runBothRoles(.d8, on: mailbox, afterWrite: nothingToWaitFor)

        let (toBob, asBob) = try peers(Identity.generate(), Identity.generate())
        let (alice, bob) = try await link(toBob, asBob, through: mailbox)
        let spacesBefore = await mailbox.view().spaces.count
        let drop = try await mailbox.makeOpenDrop(for: UUID(), in: alice)
        let bobsAccount = await mailbox.account(in: bob)
        for index in 0..<5 {
            try await mailbox.writeAnything(
                named: UUID().uuidString, kind: "packet", sealed: Data(count: 64 * index), into: drop, as: bobsAccount)
        }
        #expect(await mailbox.view().spaces.count == spacesBefore)
        #expect(await mailbox.storedPacketCount == 0)
        #expect(await mailbox.writtenPackets.isEmpty)
        #expect(await mailbox.sentPackets(in: alice).isEmpty)
        #expect(await mailbox.sentPackets(in: bob).isEmpty)
        #expect(await mailbox.fetch(from: asBob.them, for: [asBob.incomingTag(window: 1)], in: bob).isEmpty)
        #expect(await mailbox.fetch(from: toBob.them, for: [toBob.incomingTag(window: 1)], in: alice).isEmpty)
    }

    @Test("What the owner can learn of a participant is an account name and nothing else")
    func d9TheOwnerLearnsOnlyAnAccountName() async throws {
        let mailbox = InMemoryMailbox()
        let board = try await OpenDropContract.runBothRoles(.d9, on: mailbox, afterWrite: nothingToWaitFor)
        let invite = try #require(UUID(uuidString: try await value(.d9, .owner, "invite", on: board)))
        let account = try await value(.d9, .participant, "account", on: board)
        #expect(await mailbox.openDropParticipants(of: invite) == [account])
        let drop = try #require(await mailbox.storedOpenDrop(of: invite))
        #expect(
            Set(Mirror(reflecting: drop).children.compactMap(\.label)) == [
                "owner", "invite", "url", "openedAt", "participants", "notes", "order",
            ])
    }

    @Test("A participant can delete another participant's note in the fake, which is harsher than iCloud may be")
    func d10AParticipantCanDeleteAnotherParticipantsNote() async throws {
        let mailbox = InMemoryMailbox()
        let board = try await OpenDropContract.runBothRoles(.d10, on: mailbox, afterWrite: nothingToWaitFor)
        let invite = try #require(UUID(uuidString: try await value(.d10, .owner, "invite", on: board)))
        let drop = try #require(OpenDropContract.link(from: try await value(.d10, .owner, "link", on: board)))
        let ownersNote = try #require(try await value(.d10, .owner, "note", on: board).split(separator: "\n").first)
        let participant = try await value(.d10, .participant, "account", on: board)
        let theirNote = "claim-" + String(repeating: "0", count: 64)
        try await mailbox.writeAnything(named: theirNote, kind: "claim", sealed: Data(count: 8), into: drop, as: "_carol")
        #expect(await mailbox.openDropNoteCount(of: invite) == 3)

        try await mailbox.deleteAnything(named: String(ownersNote), from: drop, as: participant)
        try await mailbox.deleteAnything(named: theirNote, from: drop, as: participant)
        #expect(await mailbox.openDropNoteCount(of: invite) == 1)
    }

    @Test("A record with a field missing, of another type or extra is read whole, with no kind")
    func d11EveryRecordIsReadWhole() async throws {
        try await OpenDropContract.runBothRoles(.d11, on: InMemoryMailbox(), afterWrite: nothingToWaitFor)
    }

    @Test("The same holds between two signed-in accounts")
    func d11HoldsBetweenTwoAccounts() async throws {
        let mailbox = InMemoryMailbox()
        try await OpenDropContract.runBothRoles(
            .d11, owner: mailbox.signedIn(as: "_alice"), participant: mailbox.signedIn(as: "_bob"),
            afterWrite: nothingToWaitFor)
    }

    @Test("Every rule has a test here")
    func everyRuleIsHeld() {
        #expect(OpenDropContract.Rule.allCases.count == 11)
        #expect(OpenDropContract.Rule.allCases.filter { !$0.needsAParticipant } == [.d6, .d8])
    }
}
