@testable import CarpenterApp
@testable import CarpenterKit
import CarpenterKitTesting
import Foundation
import Testing

extension Gathering {
    func deviceOnTheSameAccount(_ name: String, of person: String, joins: Bool = true) async throws -> AppSession {
        let first = try #require(devices.first { $0.person == person })
        let new = try makeDevice(name, of: person, keychain: await first.keychain.sibling()).session
        new.joinsThroughKeychain = joins
        await new.load()
        if new.state == .checkingForRegistration {
            new.checkAccount(with: StubAccountRegistry(hasMember: true))
            await new.settleRegistration()
        }
        try await quiesce()
        return new
    }
}

@MainActor
@Suite(
    "A new device on the account", .serialized, .timeLimit(.minutes(10)), .tags(.crypto, .membership, .manyDevices))
struct ANewDeviceOnTheAccountTests {
    private let rounds = SyncedRecovery.roundsAccepted.lowerBound
    private typealias Failure = AppSession.KeychainRecoveryFailure

    @Test("With no passphrase, a new device adds itself with nothing asked, and every other device keeps working")
    func addsItselfSilently() async throws {
        let g = try await Gathering.of("alice", "bob")
        try await g["alice"].keepRecoveryInKeychain()
        let room = try await g.room("Lists", host: "alice", guests: ["bob"])
        try await g.secondDevice("tablet", of: "alice")

        let laptop = try await g.deviceOnTheSameAccount("laptop", of: "alice")
        try await g.settle()

        #expect(laptop.enrolment != nil)
        #expect(laptop.state == .ready)
        #expect(g["alice"].deviceRequests.isEmpty && g["tablet"].deviceRequests.isEmpty, "a device was asked to let it in")
        let three: Set = [g.device("alice"), g.device("tablet"), g.device("laptop")]
        for viewer in ["alice", "tablet", "laptop", "bob"] {
            #expect(g.devices(of: "alice", seenBy: viewer) == three, "\(viewer) counts other devices")
        }
        #expect(g["alice"].replica.registry(for: g.id("alice"))?.lastRestoredDevice == nil)
        #expect(laptop.rooms.map(\.id) == [room])

        for sender in ["alice", "tablet", "laptop", "bob"] { try await g[sender].send("from \(sender)", to: room) }
        try await g.settle()
        g.sameRoom(room, on: ["alice", "tablet", "laptop", "bob"])
        for sender in ["alice", "tablet", "laptop"] {
            #expect(g.shows("from \(sender)", in: room, on: "bob"), "bob never read what \(sender) wrote")
        }
    }

    @Test("With a passphrase, a new device is nobody until the passphrase is entered")
    func waitsForThePassphrase() async throws {
        let g = try await Gathering.of("alice", "bob")
        try await g["alice"].keepRecoveryInKeychain()
        try await g["alice"].setRecoveryPassphrase("correct horse battery", rounds: rounds)
        let room = try await g.room("Lists", host: "alice", guests: ["bob"])

        let laptop = try await g.deviceOnTheSameAccount("laptop", of: "alice")
        try await g.settle()
        #expect(laptop.state == .needsPassphrase)
        #expect(laptop.enrolment == nil)
        #expect(try await IdentityStore(keychain: g.find("laptop").keychain).loadIdentity() == nil)
        #expect(g.devices(of: "alice", seenBy: "bob") == [g.device("alice")])
        #expect(g["alice"].deviceRequests.isEmpty)

        await #expect(throws: SyncedRecovery.Failure.wrongPassphrase) {
            try await laptop.join(with: .passphrase("correct horse batter"))
        }
        #expect(laptop.state == .needsPassphrase && laptop.enrolment == nil)

        try await laptop.join(with: .passphrase("correct horse battery"))
        try await g.settle()
        let two: Set = [g.device("alice"), g.device("laptop")]
        for viewer in ["alice", "laptop", "bob"] { #expect(g.devices(of: "alice", seenBy: viewer) == two) }
        try await laptop.send("from the laptop", to: room)
        try await g["alice"].send("from the phone", to: room)
        try await g.settle()
        g.sameRoom(room, on: ["alice", "laptop", "bob"])
    }

    @Test("A backup code adds a device once, and the same code adds no second one")
    func aBackupCodeWorksOnce() async throws {
        let g = try await Gathering.of("alice")
        try await g["alice"].keepRecoveryInKeychain()
        let codes = try await g["alice"].setRecoveryPassphrase("correct horse battery", rounds: rounds)

        let laptop = try await g.deviceOnTheSameAccount("laptop", of: "alice")
        try await laptop.join(with: .backupCode(codes[0]))
        try await g.settle()
        #expect(g.devices(of: "alice", seenBy: "alice") == [g.device("alice"), g.device("laptop")])
        #expect(await g["alice"].keychainRecovery() == .locked(backupCodesLeft: SyncedRecovery.codeCount - 1))

        let watch = try await g.deviceOnTheSameAccount("watch", of: "alice")
        await #expect(throws: SyncedRecovery.Failure.wrongCode) { try await watch.join(with: .backupCode(codes[0])) }
        #expect(watch.enrolment == nil)
        try await watch.join(with: .backupCode(codes[1]))
        try await g.settle()
        #expect(g.devices(of: "alice", seenBy: "alice").count == 3)
    }

    @Test("Setting, changing or removing the passphrase takes the passphrase in force or a backup code")
    func changingTakesTheCurrentOne() async throws {
        let g = try await Gathering.of("alice")
        let alice = g["alice"]
        #expect(await alice.keychainRecovery() == .notKept)
        try await alice.keepRecoveryInKeychain()
        #expect(await alice.keychainRecovery() == .open)

        let first = try await alice.setRecoveryPassphrase("first passphrase", rounds: rounds)
        #expect(await alice.keychainRecovery() == .locked(backupCodesLeft: SyncedRecovery.codeCount))

        await #expect(throws: Failure.needsThePassphrase) {
            try await alice.setRecoveryPassphrase("second passphrase", rounds: rounds)
        }
        await #expect(throws: SyncedRecovery.Failure.wrongPassphrase) {
            try await alice.setRecoveryPassphrase("second passphrase", using: .passphrase("guess guess"), rounds: rounds)
        }
        await #expect(throws: SyncedRecovery.Failure.wrongPassphrase) {
            try await alice.removeRecoveryPassphrase(using: .passphrase("guess guess"))
        }
        await #expect(throws: Failure.alreadyKept) { try await alice.keepRecoveryInKeychain() }
        #expect(await alice.keychainRecovery() == .locked(backupCodesLeft: SyncedRecovery.codeCount))

        let second = try await alice.setRecoveryPassphrase(
            "second passphrase", using: .passphrase("first passphrase"), rounds: rounds)
        await #expect(throws: SyncedRecovery.Failure.wrongPassphrase) {
            try await alice.removeRecoveryPassphrase(using: .passphrase("first passphrase"))
        }
        await #expect(throws: SyncedRecovery.Failure.wrongCode) {
            try await alice.removeRecoveryPassphrase(using: .backupCode(first[0]))
        }

        let third = try await alice.setRecoveryPassphrase(
            "third passphrase", using: .backupCode(second[0]), rounds: rounds)
        try await alice.removeRecoveryPassphrase(using: .backupCode(third[0]))
        #expect(await alice.keychainRecovery() == .open)
    }

    @Test("The recovery key, which is the member, sets what is kept again when the passphrase and the codes are lost")
    func theRecoveryKeyResets() async throws {
        let g = try await Gathering.of("alice", "mallory")
        let alice = g["alice"]
        let key = try #require(alice.recoveryKeyText())
        try await alice.keepRecoveryInKeychain()
        try await alice.setRecoveryPassphrase("a passphrase since forgotten", rounds: rounds)

        let hers = try #require(g["mallory"].recoveryKeyText())
        await #expect(throws: Failure.anotherMember) { try await alice.keepRecoveryInKeychain(fromRecoveryKey: hers) }
        #expect(await alice.keychainRecovery() == .locked(backupCodesLeft: SyncedRecovery.codeCount))

        try await alice.keepRecoveryInKeychain(fromRecoveryKey: key)
        #expect(await alice.keychainRecovery() == .open)
    }

    @Test("One device's passphrase holds on every device of the account")
    func heldOnEveryDevice() async throws {
        let g = try await Gathering.of("alice")
        try await g["alice"].keepRecoveryInKeychain()
        let laptop = try await g.deviceOnTheSameAccount("laptop", of: "alice")
        try await g.settle()
        try await laptop.setRecoveryPassphrase("set on the laptop", rounds: rounds)

        #expect(await g["alice"].keychainRecovery() == .locked(backupCodesLeft: SyncedRecovery.codeCount))
        await #expect(throws: Failure.needsThePassphrase) {
            try await g["alice"].setRecoveryPassphrase("set on the phone", rounds: rounds)
        }
        let watch = try await g.deviceOnTheSameAccount("watch", of: "alice")
        #expect(watch.state == .needsPassphrase)
    }

    @Test("An app that does not ask for this keeps nothing in iCloud Keychain and lets a new device in as before")
    func appsThatDoNotOptIn() async throws {
        let g = try await Gathering.of("alice")
        #expect(await g.find("alice").keychain.synchronizedItems.isEmpty)

        let asBefore = try await g.deviceOnTheSameAccount("tablet", of: "alice", joins: false)
        #expect(asBefore.state == .awaitingApproval)

        try await g["alice"].keepRecoveryInKeychain()
        let stillAsBefore = try await g.deviceOnTheSameAccount("laptop", of: "alice", joins: false)
        #expect(stillAsBefore.state == .awaitingApproval)
        #expect(stillAsBefore.enrolment == nil)
    }

    @Test("A member made by an app that asks for this has what adds a device in iCloud Keychain from the start")
    func keptFromTheStart() async throws {
        let keychain = InMemoryKeychainStore()
        let phone = TestSession.make(keychain: keychain)
        phone.joinsThroughKeychain = true
        await phone.load()
        try await phone.createIdentity(displayName: "alice")
        #expect(await phone.keychainRecovery() == .open)
        #expect(await keychain.scope(for: IdentityStore.syncedRecoveryKey) == .synchronized)
        #expect(await keychain.scope(for: IdentityStore.identityKey) == .device)
    }

    @Test("With nothing in iCloud Keychain yet, a new device waits and adds itself when it arrives")
    func waitsForTheKeychain() async throws {
        let g = try await Gathering.of("alice")
        let laptop = try await g.deviceOnTheSameAccount("laptop", of: "alice")
        #expect(laptop.state == .awaitingKeychain)
        #expect(laptop.pendingDevice == nil && g["alice"].deviceRequests.isEmpty)

        try await g["alice"].keepRecoveryInKeychain()
        #expect(await laptop.recheckForSyncedIdentity())
        try await g.settle()
        #expect(g.devices(of: "alice", seenBy: "alice") == [g.device("alice"), g.device("laptop")])
    }

    @Test("A removed device stays removed until somebody adds it again, and with a passphrase that takes the passphrase")
    func aRemovedDeviceDoesNotComeBackByItself() async throws {
        let g = try await Gathering.of("alice", "bob")
        try await g["alice"].keepRecoveryInKeychain()
        let room = try await g.room("Lists", host: "alice", guests: ["bob"])
        _ = try await g.deviceOnTheSameAccount("laptop", of: "alice")
        try await g.settle()
        let removed = g.device("laptop")

        try await g["alice"].revoke(removed)
        try await g.settle()
        #expect(g["laptop"].state == .removed)
        await g.relaunch("laptop")
        g["laptop"].joinsThroughKeychain = true
        await g["laptop"].load()
        try await g.settle()
        #expect(g["laptop"].state == .removed, "the removed device added itself again")
        #expect(g.devices(of: "alice", seenBy: "bob") == [g.device("alice")])

        try await g["alice"].setRecoveryPassphrase("correct horse battery", rounds: rounds)
        await #expect(throws: Failure.needsThePassphrase) { try await g["laptop"].rejoin() }
        #expect(g["laptop"].state == .removed)

        try await g["laptop"].join(with: .passphrase("correct horse battery"))
        try await g.settle()
        let back = try #require(g["laptop"].enrolment?.device.id)
        #expect(back != removed)
        #expect(g.devices(of: "alice", seenBy: "bob") == [g.device("alice"), back])
        try await g["laptop"].send("back again", to: room)
        try await g.settle()
        #expect(g.shows("back again", in: room, on: "bob"))
    }
}
