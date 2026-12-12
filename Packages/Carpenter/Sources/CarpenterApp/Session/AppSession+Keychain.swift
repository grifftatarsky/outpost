import CarpenterKit
import Foundation
import os

// MARK: A device adds itself with what iCloud Keychain brings

extension AppSession {
    public enum KeychainRecovery: Equatable, Sendable {
        case notKept
        case open
        case locked(backupCodesLeft: Int)
    }

    public enum KeychainRecoveryFailure: Error, Equatable, Sendable {
        case notKept
        case needsThePassphrase
        case anotherMember
        case alreadyKept
        case notWaiting
    }

    public func keychainRecovery() async -> KeychainRecovery {
        guard let kept = try? await IdentityStore(keychain: storage.keychain).syncedRecovery() else { return .notKept }
        return kept.isLocked ? .locked(backupCodesLeft: kept.backupCodesLeft) : .open
    }

    func joinThroughKeychain(_ store: IdentityStore) async -> Bool {
        let kept: SyncedRecovery
        do {
            guard let found = try await store.syncedRecovery() else { return false }
            kept = found
        } catch {
            Diagnostics.identity.error(
                "keychain: what iCloud Keychain brought would not read (\(String(describing: error), privacy: .public))")
            return false
        }
        guard !kept.isLocked else {
            state = .needsPassphrase
            Diagnostics.identity.notice("keychain: this account's member set a passphrase; asking for it")
            return true
        }
        do {
            try await join(as: try kept.secret(), store)
            return true
        } catch {
            Diagnostics.identity.error(
                "keychain: this device could not add itself (\(String(describing: error), privacy: .public))")
            return false
        }
    }

    public func join(with unlock: SyncedRecovery.Unlock) async throws {
        guard state == .needsPassphrase || state == .removed || state == .awaitingKeychain else {
            throw KeychainRecoveryFailure.notWaiting
        }
        let store = IdentityStore(keychain: storage.keychain)
        guard let kept = try await store.syncedRecovery() else { throw KeychainRecoveryFailure.notKept }
        let secret = try await Self.opened(kept, with: unlock)
        try await join(as: secret, store)
        if case .backupCode(let code) = unlock { try await store.keepSynced(kept.spending(code)) }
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
        try await store.clearRemoved()
        try await store.forgetDevice()
        try await store.forgetCertificate()
        try await store.save(identity)
        let enrolled = try await store.enrol()

        var fresh = Replica()
        fresh.introduce(identity.publicKeys)
        let certificate = try DeviceCertificate.joined(for: enrolled.device, by: identity, at: clock.now)
        try fresh.admit(certificate, storedAt: clock.now)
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
