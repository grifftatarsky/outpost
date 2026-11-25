import CarpenterKit
import CarpenterKitTesting
import Foundation
import Testing

@testable import CarpenterApp

@Suite("Checking for an existing registration", .serialized, .tags(.storage))
@MainActor
struct ExistingRegistrationTests {
    private func session(
        _ keychain: InMemoryKeychainStore = InMemoryKeychainStore(),
        registry: StubAccountRegistry
    ) -> AppSession {
        let session = TestSession.make(keychain: keychain)
        session.checkAccount(with: registry)
        return session
    }

    @Test("A device with no identity checks before it offers anything")
    func checkingComesFirstAndBlocks() async {
        let app = session(registry: StubAccountRegistry(hasMember: false))
        await app.load()

        #expect(app.state == .checkingForRegistration, "the welcome screen was reachable unchecked")
    }

    @Test("An empty account then offers to make a member")
    func emptyAccountOffersOnboarding() async {
        let app = session(registry: StubAccountRegistry(hasMember: false))
        await app.load()
        await app.settleRegistration(attempts: 2)

        #expect(app.state == .needsIdentity)
    }

    @Test("An account that already has a member never offers a fresh start")
    func occupiedAccountWaitsInstead() async {
        let app = session(registry: StubAccountRegistry(hasMember: true))
        await app.load()
        await app.settleRegistration(attempts: 2)

        #expect(app.state != .needsIdentity, "offered a new member to an occupied account")
        #expect(
            app.state == .awaitingApproval,
            "an occupied account did not ask one of its devices to approve this one")
        #expect(app.enrolment == nil)
    }

    @Test("An identity appearing in the keychain does not skip approval")
    func theKeyArrivingDoesNotSkipApproval() async throws {
        let keychain = InMemoryKeychainStore()
        let app = session(keychain, registry: StubAccountRegistry(hasMember: true))
        await app.load()
        await app.settleRegistration(attempts: 2)
        #expect(app.state == .awaitingApproval)

        try await IdentityStore(keychain: keychain).save(Identity.generate())

        #expect(await app.recheckForSyncedIdentity())
        #expect(app.state == .awaitingApproval, "the key arriving let the device in without an approval")
        #expect(app.enrolment == nil)
    }

    @Test("A device that already has an identity does not wait on the network")
    func enrolledDeviceSkipsTheCheck() async throws {
        let keychain = InMemoryKeychainStore()
        let first = TestSession.make(keychain: keychain)
        await first.load()
        try await first.createIdentity(displayName: "Griff")

        let registry = StubAccountRegistry(hasMember: true)
        let second = session(keychain, registry: registry)
        await second.load()

        #expect(second.state == .needsProfile || second.state == .ready)
        #expect(registry.asked == 0, "asked the network about an account it was already a member of")
    }

    @Test("An account that cannot be reached waits rather than offering a member")
    func unreachableAccountWaits() async {
        let registry = StubAccountRegistry(.offline, .empty)
        let app = session(registry: registry)
        await app.load()
        await app.settleRegistration(attempts: 2)

        #expect(
            app.state == .registrationStalled(.accountOffline),
            "offered a member without knowing whether the account already has one")

        await app.retryRegistration()
        #expect(app.state == .needsIdentity, "once iCloud answered, the fresh start never came")
    }

    @Test("An account that gains a member while this device is still being offered one stops offering")
    func askingAgainFindsTheMemberMadeElsewhere() async {
        let keychain = InMemoryKeychainStore()
        let registry = StubAccountRegistry(.empty, .occupied)
        let app = session(keychain, registry: registry)
        await app.load()
        await app.settleRegistration(attempts: 2)
        #expect(app.state == .needsIdentity)

        await app.settleRegistration(attempts: 2)
        #expect(registry.asked == 1, "settling twice is not how the account gets asked again")

        await app.recheckRegistration(attempts: 2)

        #expect(app.state == .awaitingApproval, "a rival member was still on offer")
        #expect(app.enrolment == nil)
        #expect(app.thisDeviceID != nil, "the device has nothing to ask approval for")
        #expect(
            (try? await IdentityStore(keychain: keychain).loadIdentity()) == nil,
            "a member was made on the way to asking")
    }

    @Test("An account that is still empty when asked again still offers a member")
    func askingAgainOnAnEmptyAccountChangesNothing() async throws {
        let registry = StubAccountRegistry(.empty)
        let app = session(registry: registry)
        await app.load()
        await app.settleRegistration(attempts: 2)

        await app.recheckRegistration(attempts: 2)

        #expect(registry.asked == 2)
        #expect(app.state == .needsIdentity)
        try await app.createIdentity(displayName: "Griff")
        #expect(app.enrolment != nil)
    }

    @Test("An account that cannot be reached when asked again stops offering until it answers")
    func askingAgainOfflineStalls() async {
        let app = session(registry: StubAccountRegistry(.empty, .offline, .empty))
        await app.load()
        await app.settleRegistration(attempts: 2)

        await app.recheckRegistration(attempts: 2)
        #expect(app.state == .registrationStalled(.accountOffline))

        await app.retryRegistration()
        #expect(app.state == .needsIdentity)
    }

    @Test("Asking again does nothing for a device that is not being offered a member")
    func askingAgainOnlyActsOnAnOffer() async throws {
        let registry = StubAccountRegistry(.occupied)
        let waiting = session(registry: registry)
        await waiting.load()
        await waiting.settleRegistration(attempts: 2)
        let asked = registry.asked

        await waiting.recheckRegistration(attempts: 2)
        #expect(waiting.state == .awaitingApproval)
        #expect(registry.asked == asked)

        let member = TestSession.make()
        await member.load()
        try await member.createIdentity(displayName: "Griff")
        let before = member.state
        await member.recheckRegistration(attempts: 2)
        #expect(member.state == before)
    }

    @Test("A signed-out or restricted account stops with its own reason, and offers nobody a member")
    func signedOutAndRestrictedSayWhy() async {
        for (answer, stall) in [(AccountOccupancy.signedOut, RegistrationStall.signedOut), (.restricted, .restricted)] {
            let app = session(registry: StubAccountRegistry(answer))
            await app.load()
            await app.settleRegistration(attempts: 2)
            #expect(app.state == .registrationStalled(stall), "\(answer) stalled as \(app.state)")
        }
    }

    @Test("A session that was never given a way to ask the account does not offer a member")
    func noRegistryWaits() async {
        let app = AppSession(storage: TestSession.storage(), clock: TestClock(now: TestSession.now))
        await app.load()
        await app.settleRegistration(attempts: 1)

        #expect(app.state == .registrationStalled(.accountOffline))
    }

    @Test("An account that will not answer holds rather than offering a member")
    func undeterminedAccountHoldsInsteadOfOffering() async {
        let app = session(registry: StubAccountRegistry(.undetermined))
        await app.load()
        await app.settleRegistration(attempts: 2)

        #expect(app.state != .needsIdentity, "offered a member on an answer that was not an answer")
        #expect(app.state == .registrationStalled(.accountUnreadable))
    }

    @Test("An account that answers on the second ask is believed")
    func undeterminedThenEmptyProceeds() async {
        let registry = StubAccountRegistry(.undetermined, .empty)
        let app = session(registry: registry)
        await app.load()
        await app.settleRegistration(attempts: 4)

        #expect(app.state == .needsIdentity)
        #expect(registry.asked > 1, "never asked again after an answer that said to ask again")
    }

    @Test("An account that turns out to be occupied stops offering, and asks for approval")
    func undeterminedThenOccupiedWaits() async {
        let app = session(registry: StubAccountRegistry(.undetermined, .occupied))
        await app.load()
        await app.settleRegistration(attempts: 4)

        #expect(app.state == .awaitingApproval)
    }

    @Test("The wait ends by saying what it ended on, never by spinning")
    func theWaitEndsWithAnAnswer() async {
        let app = session(registry: StubAccountRegistry(hasMember: true))
        await app.load()
        await app.settleRegistration(attempts: 2)

        #expect(app.state != .checkingForRegistration, "still claiming to be checking")
        #expect(app.state == .awaitingApproval, "the wait ended somewhere that says nothing: \(app.state)")
    }

    @Test("Asking again from a stalled screen re-runs the whole check")
    func retryFromAStallAsksAgain() async throws {
        let registry = StubAccountRegistry(.offline, .empty)
        let app = session(registry: registry)
        await app.load()
        await app.settleRegistration(attempts: 2)
        try #require(app.state == .registrationStalled(.accountOffline))

        await app.retryRegistration()

        #expect(app.state == .needsIdentity, "asking again did not ask anything")
        #expect(registry.asked > 1, "the retry reused the answer it was stuck on")
    }

    @Test("A device waiting for approval still notices the key arriving, and keeps waiting")
    func aLateKeyIsNoticedWhileWaiting() async throws {
        let keychain = InMemoryKeychainStore()
        let app = session(keychain, registry: StubAccountRegistry(hasMember: true))
        await app.load()
        await app.settleRegistration(attempts: 2)
        try #require(app.state == .awaitingApproval)
        #expect(app.isWaitingForAnIdentity, "the ladder would have stopped looking")

        try await IdentityStore(keychain: keychain).save(Identity.generate())

        #expect(await app.recheckForSyncedIdentity())
        #expect(app.state == .awaitingApproval)
        #expect(!app.isWaitingForAnIdentity, "it kept looking for a key it already has")
    }

    @Test("A definite answer is asked for once, not once per attempt")
    func definiteAnswerIsNotRefetched() async {
        let registry = StubAccountRegistry(.occupied)
        let app = session(registry: registry)
        await app.load()
        await app.settleRegistration(attempts: 5)

        #expect(registry.asked == 1, "asked \(registry.asked) times for an answer that was definite")
    }
}

final class StubAccountRegistry: AccountRegistry, @unchecked Sendable {
    private let answers: [AccountOccupancy]
    private(set) var asked = 0

    init(hasMember: Bool = false, failing: Bool = false) {
        self.answers = [failing ? .offline : (hasMember ? .occupied : .empty)]
    }

    init(_ answers: AccountOccupancy...) {
        self.answers = answers.isEmpty ? [.empty] : answers
    }

    func occupancy() async -> AccountOccupancy {
        defer { asked += 1 }
        return answers[min(asked, answers.count - 1)]
    }
}

@MainActor
@Suite("Handing over a room after a relaunch", .serialized, .tags(.storage))
struct EpochLinkRestoreTests {
    @Test("A joiner can read a room whose host has relaunched since making it")
    func aRelaunchedHostStillHandsOverHistory() async throws {
        let mailbox = InMemoryMailbox()
        let directory = TestScratch.root.appending(path: "carpenter-links-\(UUID().uuidString)")
        let keychain = InMemoryKeychainStore()

        let host = TestSession.make(keychain: keychain, at: directory)
        await host.load()
        try await host.createIdentity(displayName: "Alice")
        let room = try await host.createRoom(named: "Hangar 7")

        let joiner = TestSession.make()
        await joiner.load()
        try await joiner.createIdentity(displayName: "Bob")

        let invite = try await host.invite(joinerCode: await joiner.joinerCode(through: mailbox), joining: room, through: mailbox)
        try await joiner.redeem(inviteCode: try invite.encoded())

        let relaunched = TestSession.make(keychain: keychain, at: directory)
        await relaunched.load()
        try await relaunched.sync(through: mailbox)

        try await joiner.accept(
            invite.attestation, from: try #require(relaunched.enrolment?.identity.publicKeys))
        for _ in 0..<4 {
            try await relaunched.sync(through: mailbox)
            try await joiner.sync(through: mailbox)
        }

        #expect(
            joiner.rooms.contains { $0.name == "Hangar 7" },
            "the joiner was handed the room's key and still cannot see the room")
    }
}
