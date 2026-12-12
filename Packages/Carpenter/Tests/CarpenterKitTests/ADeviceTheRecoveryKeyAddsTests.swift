import CryptoKit
import Foundation
import Testing

@testable import CarpenterKit

@Suite("A device the recovery key adds", .tags(.crypto, .membership))
struct ADeviceTheRecoveryKeyAddsTests {
    private let start = Date(timeIntervalSince1970: 1_786_635_000)

    private func member() throws -> (identity: Identity, phone: DeviceKeys, registry: DeviceRegistry) {
        let identity = Identity.generate()
        let phone = DeviceKeys.generate()
        var registry = DeviceRegistry(identity: identity.publicKeys)
        try registry.admit(try DeviceCertificate.recovered(for: phone, by: identity, at: start))
        return (identity, phone, registry)
    }

    @Test("A device the recovery key adds counts, and the devices already there keep counting")
    func addsWithoutRemoving() throws {
        var (identity, phone, registry) = try member()
        let tablet = DeviceKeys.generate()
        try registry.admit(
            try DeviceCertificate.issue(for: tablet, by: identity, at: start + 10, approvedBy: phone))
        let laptop = DeviceKeys.generate()
        try registry.admit(try DeviceCertificate.joined(for: laptop, by: identity, at: start + 20))

        #expect(registry.activeDevices == [phone.id, tablet.id, laptop.id])
        #expect(registry.standing(of: laptop.id)?.joined == true)
        #expect(registry.lastRestoredDevice == nil, "adding a device read as a restore")
        #expect(registry.counts(laptop.id, storedAt: start + 21))
    }

    @Test("The identity alone cannot add a device this way")
    func identityAloneAddsNobody() throws {
        var (identity, _, registry) = try member()
        let thief = DeviceKeys.generate()
        var forged = DeviceCertificate(
            participant: identity.id, device: thief.id, devicePublicKey: thief.publicKey, issuedAt: start + 20,
            signature: Data(), sealingKey: thief.sealingPublicKey, joined: true)
        forged.signature = try identity.sign(forged.signingPayload)
        #expect(throws: CryptoError.badSignature) { try registry.admit(forged) }

        forged.recoverySignature = try identity.sign(forged.signingPayload)
        #expect(throws: CryptoError.badSignature) { try registry.admit(forged) }
        #expect(registry.standing(of: thief.id) == nil)
    }

    @Test("A certificate that adds a device cannot be turned into a restore, nor a restore into one that adds")
    func theTwoKindsDoNotSwap() throws {
        let (identity, _, registry) = try member()
        let laptop = DeviceKeys.generate()
        var asRestore = try DeviceCertificate.joined(for: laptop, by: identity, at: start + 20)
        asRestore.joined = nil
        #expect(throws: CryptoError.badSignature) { try asRestore.verify(against: registry.identity) }

        var asJoin = try DeviceCertificate.recovered(for: laptop, by: identity, at: start + 20)
        asJoin.joined = true
        #expect(throws: CryptoError.badSignature) { try asJoin.verify(against: registry.identity) }
    }

    @Test("A device added before a restore stops counting at the restore, and one added after it counts")
    func aRestoreStillRemovesEverything() throws {
        var (identity, phone, registry) = try member()
        let laptop = DeviceKeys.generate()
        let before = try DeviceCertificate.joined(for: laptop, by: identity, at: start + 20)
        try registry.admit(before)
        let restored = DeviceKeys.generate()
        try registry.admit(try DeviceCertificate.recovered(for: restored, by: identity, at: start + 100))

        #expect(registry.activeDevices == [restored.id])
        #expect(registry.standing(of: laptop.id)?.removedByRecovery == true)
        #expect(registry.standing(of: phone.id)?.removedByRecovery == true)

        try registry.admit(before, storedAt: start + 200)
        #expect(registry.activeDevices == [restored.id], "publishing the old certificate again brought the device back")

        let watch = DeviceKeys.generate()
        try registry.admit(try DeviceCertificate.joined(for: watch, by: identity, at: start + 150))
        #expect(registry.activeDevices == [restored.id, watch.id])
    }

    @Test("A device added this way can be removed, stays removed, and its certificate shown again changes nothing")
    func removalHolds() throws {
        var (identity, phone, registry) = try member()
        let laptop = DeviceKeys.generate()
        let joined = try DeviceCertificate.joined(for: laptop, by: identity, at: start + 20)
        try registry.admit(joined)
        try registry.revoke(
            try DeviceRevocation.issue(
                for: laptop.id, by: identity, at: start + 30, from: phone, cutoff: 0, head: nil,
                remaining: [phone.id]))

        #expect(registry.activeDevices == [phone.id])
        try registry.admit(joined, storedAt: start + 40)
        #expect(registry.activeDevices == [phone.id])
        #expect(!registry.counts(laptop.id, storedAt: start + 41))
    }

    @Test("A device added this way counts with no restore known yet only once a restore it follows arrives")
    func waitsForItsRoot() throws {
        let identity = Identity.generate()
        let phone = DeviceKeys.generate()
        let laptop = DeviceKeys.generate()
        var registry = DeviceRegistry(identity: identity.publicKeys)
        try registry.admit(try DeviceCertificate.joined(for: laptop, by: identity, at: start + 20))
        #expect(registry.standing(of: laptop.id) == nil)
        #expect(registry.isPending(laptop.id))

        try registry.admit(try DeviceCertificate.recovered(for: phone, by: identity, at: start))
        #expect(registry.activeDevices == [phone.id, laptop.id])
    }
}

@Suite("What iCloud Keychain brings a new device", .tags(.crypto))
struct WhatICloudKeychainBringsTests {
    private let rounds = SyncedRecovery.roundsAccepted.lowerBound

    @Test("With no passphrase, what is kept opens to the member's recovery secret")
    func openOpens() throws {
        let secret = RecoverySecret.generate()
        let read = try SyncedRecovery(reading: try SyncedRecovery.open(secret).written())
        #expect(!read.isLocked)
        #expect(try read.secret() == secret)
    }

    @Test("With a passphrase, what is kept holds the secret nowhere a reader can find it")
    func lockedHidesTheSecret() throws {
        let secret = RecoverySecret.generate()
        let (kept, codes) = try SyncedRecovery.locked(secret, with: "correct horse battery", rounds: rounds)
        let written = try kept.written()
        let read = try SyncedRecovery(reading: written)

        #expect(read.isLocked)
        #expect(throws: SyncedRecovery.Failure.locked) { try read.secret() }
        #expect(written.range(of: secret.material) == nil)
        #expect(String(decoding: written, as: UTF8.self).range(of: secret.material.base64EncodedString()) == nil)
        for seed in ["identity-signing", "identity-agreement", "recovery-authority"] {
            #expect(written.range(of: secret.seed(seed)) == nil)
        }
        #expect(codes.count == SyncedRecovery.codeCount)
        #expect(Set(codes).count == codes.count)
    }

    @Test("Only the passphrase opens it: a wrong one, a near one and an empty one do not")
    func onlyThePassphraseOpens() throws {
        let secret = RecoverySecret.generate()
        let (kept, _) = try SyncedRecovery.locked(secret, with: "correct horse battery", rounds: rounds)
        #expect(try kept.secret(with: .passphrase("correct horse battery")) == secret)
        #expect(try kept.secret(with: .passphrase("  correct horse battery\n")) == secret)
        for wrong in ["correct horse batter", "Correct horse battery", "", "correct horse battery!"] {
            #expect(throws: SyncedRecovery.Failure.wrongPassphrase) { try kept.secret(with: .passphrase(wrong)) }
        }
    }

    @Test("Each guess at the passphrase costs the rounds written beside it, and those cannot be lowered")
    func eachGuessCosts() throws {
        #expect(SyncedRecovery.rounds >= 600_000)
        let secret = RecoverySecret.generate()
        #expect(throws: SyncedRecovery.Failure.notAcceptable) {
            try SyncedRecovery.locked(secret, with: "correct horse battery", rounds: 1_000)
        }
        let (kept, _) = try SyncedRecovery.locked(secret, with: "correct horse battery", rounds: rounds)
        var weakened = try #require(
            JSONSerialization.jsonObject(with: try kept.written()) as? [String: Any])
        var lock = try #require(weakened["passphrase"] as? [String: Any])
        lock["rounds"] = 1
        weakened["passphrase"] = lock
        let rewritten = try JSONSerialization.data(withJSONObject: weakened)
        #expect(throws: SyncedRecovery.Failure.damaged) { try SyncedRecovery(reading: rewritten) }
    }

    @Test("A short passphrase is refused")
    func shortIsRefused() throws {
        #expect(throws: SyncedRecovery.Failure.notAcceptable) {
            try SyncedRecovery.locked(.generate(), with: "seven77", rounds: rounds)
        }
    }

    @Test("A backup code opens it once written down in any spacing, and a spent code opens nothing")
    func backupCodes() throws {
        let secret = RecoverySecret.generate()
        let (kept, codes) = try SyncedRecovery.locked(secret, with: "correct horse battery", rounds: rounds)
        let code = try #require(codes.first)
        #expect(try kept.secret(with: .backupCode(code)) == secret)
        #expect(try kept.secret(with: .backupCode(code.lowercased().replacingOccurrences(of: "-", with: " "))) == secret)
        #expect(throws: SyncedRecovery.Failure.wrongCode) { try kept.secret(with: .backupCode("0000-0000-0000-0000-0000-0000")) }
        #expect(throws: SyncedRecovery.Failure.wrongCode) { try kept.secret(with: .backupCode("correct horse battery")) }

        let spent = kept.spending(code)
        #expect(spent.backupCodesLeft == SyncedRecovery.codeCount - 1)
        #expect(throws: SyncedRecovery.Failure.wrongCode) { try spent.secret(with: .backupCode(code)) }
        #expect(try spent.secret(with: .backupCode(codes[1])) == secret)
        #expect(try spent.secret(with: .passphrase("correct horse battery")) == secret)
    }

    @Test("What is kept for one member does not open as another's")
    func boundToTheMember() throws {
        let secret = RecoverySecret.generate()
        let other = RecoverySecret.generate()
        let (kept, _) = try SyncedRecovery.locked(secret, with: "correct horse battery", rounds: rounds)
        var relabelled = try #require(JSONSerialization.jsonObject(with: try kept.written()) as? [String: Any])
        relabelled["recoveryKey"] = other.publicKey.base64EncodedString()
        let read = try SyncedRecovery(reading: try JSONSerialization.data(withJSONObject: relabelled))
        #expect(throws: SyncedRecovery.Failure.wrongPassphrase) {
            try read.secret(with: .passphrase("correct horse battery"))
        }

        var swapped = try #require(
            JSONSerialization.jsonObject(with: try SyncedRecovery.open(secret).written()) as? [String: Any])
        swapped["recoveryKey"] = other.publicKey.base64EncodedString()
        let rewritten = try JSONSerialization.data(withJSONObject: swapped)
        #expect(throws: SyncedRecovery.Failure.damaged) { try SyncedRecovery(reading: rewritten) }
    }

    @Test("Something written by a newer version is named as that, and nonsense as damaged")
    func versions() throws {
        var newer = try #require(
            JSONSerialization.jsonObject(with: try SyncedRecovery.open(.generate()).written()) as? [String: Any])
        newer["version"] = SyncedRecovery.version + 1
        let rewritten = try JSONSerialization.data(withJSONObject: newer)
        #expect(throws: SyncedRecovery.Failure.fromANewerVersion(SyncedRecovery.version + 1)) {
            try SyncedRecovery(reading: rewritten)
        }
        #expect(throws: SyncedRecovery.Failure.damaged) { try SyncedRecovery(reading: Data("{}".utf8)) }
    }
}
