import CarpenterKit
import Foundation
import os

// MARK: A device adds itself with what iCloud Keychain brings

extension AppSession {
    public enum KeychainRecovery: Equatable, Sendable {
        case notKept
        case open
        case locked(backupCodesLeft: Int)
        case anotherMembers
    }

    public enum KeychainRecoveryFailure: Error, Equatable, Sendable {
        case notKept
        case needsThePassphrase
        case anotherMember
        case alreadyKept
        case notWaiting
        case notFoundedOnThisAccount
    }

    public func keychainRecovery() async -> KeychainRecovery {
        guard let kept = try? await IdentityStore(keychain: storage.keychain).syncedRecovery() else { return .notKept }
        if let enrolment, kept.recoveryKey != enrolment.identity.publicKeys.recovery { return .anotherMembers }
        return kept.isLocked ? .locked(backupCodesLeft: kept.backupCodesLeft) : .open
    }

    func joinThroughKeychain(_ store: IdentityStore) async -> Bool {
        let kept: SyncedRecovery
        do {
            guard let found = try await store.syncedRecovery() else { return false }
            kept = found
        } catch {
            guard enrolment == nil else { return true }
            state = .awaitingKeychain
            await prepareToJoin(store)
            Diagnostics.identity.error(
                "keychain: what iCloud Keychain brought would not read; waiting rather than making a member (\(String(describing: error), privacy: .public))")
            return true
        }
        guard enrolment == nil else { return true }
        guard !kept.isLocked else {
            state = .needsPassphrase
            await prepareToJoin(store)
            Diagnostics.identity.notice("keychain: this account's member set a passphrase; asking for it")
            return true
        }
        do {
            try await join(as: try kept.secret(), store)
        } catch {
            guard enrolment == nil else { return true }
            state = .awaitingKeychain
            await prepareToJoin(store)
            Diagnostics.identity.error(
                "keychain: this device could not add itself yet (\(String(describing: error), privacy: .public))")
        }
        return true
    }

    func prepareToJoin(_ store: IdentityStore) async {
        do {
            if let existing = try await store.loadDeviceKeys() {
                pendingDevice = existing
            } else {
                let made = DeviceKeys.generate()
                try await store.save(made)
                pendingDevice = made
            }
        } catch {
            Diagnostics.identity.error(
                "keychain: could not keep a key for this device while it waits (\(String(describing: error), privacy: .public))")
        }
    }

    func noteFounding(_ record: SiblingRecord) {
        guard case .authority = record.name.kind, let created = record.created else { return }
        for candidate in foundingCandidates.values {
            guard case .added(let certificate)? = try? AuthorityEvent(record: record, openedWith: candidate),
                certificate.isRecovery
            else { continue }
            var scratch = Replica()
            scratch.introduce(candidate.publicKeys)
            guard (try? scratch.admit(certificate, storedAt: created)) != nil else { continue }
            foundedHere[candidate.id] = max(foundedHere[candidate.id] ?? certificate.issuedAt, certificate.issuedAt)
        }
    }

    private func wasFoundedOnThisAccount(_ identity: Identity) async -> Bool {
        if foundedHere[identity.id] != nil { return true }
        guard let deviceSync else { return false }
        foundingCandidates[identity.id] = identity
        defer { foundingCandidates[identity.id] = nil }
        do {
            try await deviceSync.readEverything()
        } catch {
            Diagnostics.identity.error(
                "keychain: could not read this account's devices to check who founded it (\(String(describing: error), privacy: .public))")
            return false
        }
        return foundedHere[identity.id] != nil
    }

    public func join(with unlock: SyncedRecovery.Unlock) async throws {
        guard state == .needsPassphrase || state == .removed || state == .awaitingKeychain else {
            throw KeychainRecoveryFailure.notWaiting
        }
        let store = IdentityStore(keychain: storage.keychain)
        guard let kept = try await store.syncedRecovery() else { throw KeychainRecoveryFailure.notKept }
        let secret = kept.isLocked ? try await Self.opened(kept, with: unlock) : try kept.secret()
        try await join(as: secret, store)
        if case .backupCode(let code) = unlock { await spend(code, store) }
    }

    private func spend(_ code: String, _ store: IdentityStore) async {
        do {
            guard let current = try await store.syncedRecovery() else { return }
            let spent = current.spending(code)
            if spent != current { try await store.keepSynced(spent) }
        } catch {
            Diagnostics.identity.error(
                "keychain: a backup code added this device and could not be marked used (\(String(describing: error), privacy: .public))")
        }
    }

    public func rejoin() async throws {
        guard state == .removed else { throw KeychainRecoveryFailure.notWaiting }
        let store = IdentityStore(keychain: storage.keychain)
        guard let kept = try await store.syncedRecovery() else { throw KeychainRecoveryFailure.notKept }
        guard !kept.isLocked else { throw KeychainRecoveryFailure.needsThePassphrase }
        try await join(as: try kept.secret(), store)
    }

    private func join(as secret: RecoverySecret, _ store: IdentityStore) async throws {
        let identity = secret.identity
        if let existing = try await store.loadIdentity(), existing.id != identity.id {
            throw KeychainRecoveryFailure.anotherMember
        }
        guard await wasFoundedOnThisAccount(identity) else { throw KeychainRecoveryFailure.notFoundedOnThisAccount }
        try await store.clearRemoved()
        try await store.forgetCertificate()
        try await store.save(identity)
        let enrolled = try await store.enrol()

        var fresh = Replica()
        fresh.introduce(identity.publicKeys)
        let joinedAt = max(clock.now, foundedHere[identity.id] ?? .distantPast)
        let certificate = try DeviceCertificate.joined(for: enrolled.device, by: identity, at: joinedAt)
        try fresh.admit(certificate, storedAt: joinedAt)
        try await store.keepCertificate(certificate)
        pendingDevice = nil
        pendingIdentity = nil
        Diagnostics.identity.notice(
            "keychain: added this device to \(Diagnostics.fingerprint(identity.id.rawValue), privacy: .public)")
        await load()
        do {
            try await deviceSync?.readEverything()
        } catch {
            Diagnostics.identity.error(
                "keychain: could not read what this member's other devices left (\(String(describing: error), privacy: .public))")
        }
        sendOwnEntries()
    }

    // MARK: The passphrase

    public func keepRecoveryInKeychain(fromRecoveryKey text: String? = nil) async throws {
        guard let enrolment else { throw AppSessionError.noIdentity }
        let store = IdentityStore(keychain: storage.keychain)
        let secret: RecoverySecret
        if let text {
            do {
                secret = try RecoveryKey.secret(from: text)
            } catch let failure as RecoveryKey.Failure {
                throw RestoreFailure.keyRefused(failure)
            }
        } else {
            guard try await store.syncedRecovery() == nil else { throw KeychainRecoveryFailure.alreadyKept }
            guard let unsavedRecoveryKey else { throw KeychainRecoveryFailure.notKept }
            secret = unsavedRecoveryKey
        }
        guard secret.identity.id == enrolment.identity.id else { throw KeychainRecoveryFailure.anotherMember }
        try await store.keepSynced(.open(secret))
        Diagnostics.identity.notice("keychain: iCloud Keychain now brings what adds a device")
    }

    @discardableResult
    public func setRecoveryPassphrase(
        _ passphrase: String, using unlock: SyncedRecovery.Unlock? = nil, rounds: Int = SyncedRecovery.rounds
    ) async throws -> [String] {
        guard SyncedRecovery.isAcceptable(passphrase) else { throw SyncedRecovery.Failure.notAcceptable }
        let (store, secret) = try await recoverySecret(using: unlock)
        let (kept, codes) = try await Task.detached {
            try SyncedRecovery.locked(secret, with: passphrase, rounds: rounds)
        }.value
        try await store.keepSynced(kept)
        Diagnostics.identity.notice("keychain: a passphrase now guards what adds a device")
        return codes
    }

    public func removeRecoveryPassphrase(using unlock: SyncedRecovery.Unlock) async throws {
        let (store, secret) = try await recoverySecret(using: unlock)
        try await store.keepSynced(.open(secret))
        Diagnostics.identity.notice("keychain: the passphrase was removed")
    }

    private func recoverySecret(
        using unlock: SyncedRecovery.Unlock?
    ) async throws -> (IdentityStore, RecoverySecret) {
        guard let enrolment else { throw AppSessionError.noIdentity }
        let store = IdentityStore(keychain: storage.keychain)
        guard let kept = try await store.syncedRecovery() else { throw KeychainRecoveryFailure.notKept }
        let secret: RecoverySecret
        if kept.isLocked {
            guard let unlock else { throw KeychainRecoveryFailure.needsThePassphrase }
            secret = try await Self.opened(kept, with: unlock)
        } else {
            secret = try kept.secret()
        }
        guard secret.identity.id == enrolment.identity.id else { throw KeychainRecoveryFailure.anotherMember }
        return (store, secret)
    }

    private nonisolated static func opened(
        _ kept: SyncedRecovery, with unlock: SyncedRecovery.Unlock
    ) async throws -> RecoverySecret {
        try await Task.detached { try kept.secret(with: unlock) }.value
    }
}
