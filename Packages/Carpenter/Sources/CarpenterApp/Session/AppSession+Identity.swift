import CarpenterKit
import CryptoKit
import Foundation
import os

// MARK: Who this member is, on this device and the next

extension AppSession {
    // MARK: Lifecycle

    public func load() async {
        guard !storageIsSealed else {
            waitsForUnlock = true
            Diagnostics.identity.notice("load: this phone is locked and what it keeps is sealed; waiting for it to unlock")
            return
        }
        waitsForUnlock = false
        do {
            let store = IdentityStore(keychain: storage.keychain)
            if try await store.wasRemoved() {
                state = .removed
                if try await !store.wasErased() { await finishErasing() }
                if joinsThroughKeychain { await prepareToJoin(store) }
                Diagnostics.identity.notice("load: this device was removed; waiting for a recovery key")
                return
            }
            let identity: Identity
            do {
                guard let found = try await store.loadIdentity() else {
                    state = .checkingForRegistration
                    return
                }
                identity = found
            } catch CryptoError.retiredIdentity {
                Diagnostics.identity.notice(
                    "load: this device holds an identity from before the recovery key changed; starting over")
                await eraseWhatThisPhoneKeeps()
                state = .checkingForRegistration
                return
            }
            unsavedRecoveryKey = try await store.unsavedRecoveryKey()

            let existingDevice = try await store.loadDeviceKeys()
            let device = existingDevice ?? DeviceKeys.generate()
            if existingDevice == nil { try await store.save(device) }

            enrolment = Enrolment(
                identity: identity, device: device, deviceIsNew: existingDevice == nil)
            let onDisk = try await storage.documents.load(PersistedState.self)
            stateOnDisk = onDisk
            persisted = onDisk ?? PersistedState()
            organisation = persisted.organisation
            await loadAddressBook()

            try await restoreLog(identity: identity)
            let kept = try await store.keptCertificate()
            let registered = replica.registry(for: identity.id)?.standing(of: device.id) != nil
            let keptAt = kept.flatMap { persisted.authorityStored[$0.digest] ?? $0.issuedAt }
            if !registered, let kept, let keptAt, kept.device == device.id,
                kept.devicePublicKey == device.publicKey,
                (try? replica.admit(kept, storedAt: keptAt)) != nil
            {
                persisted.certificates = Array(Set(persisted.certificates + [kept]))
                persisted.authorityStored[kept.digest] = min(persisted.authorityStored[kept.digest] ?? keptAt, keptAt)
            }
            let known = replica.registry(for: identity.id).map {
                $0.standing(of: device.id) != nil || $0.isPending(device.id)
            } ?? false
            if known, kept == nil,
                let own = knownCertificates().first(where: { $0.device == device.id })
                    ?? persisted.certificates.first(where: { $0.device == device.id })
            {
                try? await store.keepCertificate(own)
            }

            guard known else {
                enrolment = nil
                pendingDevice = device
                if joinsThroughKeychain {
                    state = .awaitingKeychain
                    Diagnostics.identity.notice("load: this device did not finish adding itself; it will try again")
                    return
                }
                pendingIdentity = identity
                state = .awaitingApproval
                Diagnostics.identity.notice("load: this device has not been approved by another of your devices yet")
                if let deviceSync { await requestApproval(through: deviceSync) }
                return
            }

            if existingDevice == nil {
                Diagnostics.identity.notice("load: new device on a known account, enrolled itself")
            }
            if !replica.allEntries.contains(where: { $0.device == device.id }) {
                sendOwnEntries()
            }

            await adoptNewOutpostAuthors()

            countWhatIsHeldForOthers()
            await finishSealingIfItStoppedHalfWay()

            state = hasOwnName ? .ready : .needsProfile
            Diagnostics.identity.notice("load: \(String(describing: self.state), privacy: .public)")
        } catch where storageIsSealed {
            waitsForUnlock = true
            Diagnostics.identity.notice("load: this phone locked while loading; waiting for it to unlock")
        } catch {
            state = .failed(SessionProblem.sentence(for: error))
        }
    }

    public func settleRegistration(attempts: Int = 20) async {
        switch state {
        case .checkingForRegistration:
            break
        case .registrationStalled:
            state = .checkingForRegistration
        default:
            return
        }

        let store = IdentityStore(keychain: storage.keychain)

        var occupancy = await accountRegistry?.occupancy() ?? .offline
        var presence = await identityPresence(store)

        for _ in 0..<attempts {
            if presence == .found {
                await load()
                return
            }
            if presence != .unreadable, occupancy != .undetermined { break }
            try? await Task.sleep(for: .milliseconds(300))
            if occupancy == .undetermined {
                occupancy = await accountRegistry?.occupancy() ?? .offline
            }
            presence = await identityPresence(store)
        }

        if presence == .found {
            await load()
            return
        }

        guard presence == .absent else {
            Diagnostics.identity.notice(
                "load: the Keychain would not say whether this device holds a member; stopping rather than offering one")
            state = .registrationStalled(.keychainUnreadable)
            return
        }

        if joinsThroughKeychain, await joinThroughKeychain(store) { return }

        guard occupancy == .empty else {
            if occupancy == .occupied, joinsThroughKeychain {
                state = .awaitingKeychain
                await prepareToJoin(store)
                Diagnostics.identity.notice(
                    "load: this account already has a member; waiting for iCloud Keychain to bring what adds this device")
            } else if occupancy == .occupied {
                await awaitApprovalWithoutAnIdentity(store)
            } else if occupancy == .held {
                Diagnostics.identity.notice(
                    "load: iCloud is holding this device (not trusted yet); waiting rather than making a member")
                state = .registrationStalled(.heldBySecurity)
            } else if occupancy == .offline {
                Diagnostics.identity.notice(
                    "load: iCloud could not be reached; stopping rather than offering a member")
                state = .registrationStalled(.accountOffline)
            } else if occupancy == .signedOut {
                Diagnostics.identity.notice(
                    "load: this device is signed out of iCloud; stopping rather than offering a member")
                state = .registrationStalled(.signedOut)
            } else if occupancy == .restricted {
                Diagnostics.identity.notice(
                    "load: a restriction keeps this account out of iCloud; stopping rather than offering a member")
                state = .registrationStalled(.restricted)
            } else {
                Diagnostics.identity.notice(
                    "load: the account could not be read; stopping rather than offering a member")
                state = .registrationStalled(.accountUnreadable)
            }
            return
        }

        state = .needsIdentity
        Diagnostics.identity.notice(
            "load: nothing registered on this account; offering a new member")
    }

    private func awaitApprovalWithoutAnIdentity(_ store: IdentityStore) async {
        let device: DeviceKeys
        do {
            if let existing = try await store.loadDeviceKeys() {
                device = existing
            } else {
                device = DeviceKeys.generate()
                try await store.save(device)
            }
        } catch {
            state = .registrationStalled(.keychainUnreadable)
            return
        }
        pendingDevice = device
        pendingIdentity = nil
        state = .awaitingApproval
        Diagnostics.identity.notice(
            "load: this account already has a member; asking one of its devices to approve this one")
        if let deviceSync { await requestApproval(through: deviceSync) }
    }

    public var isWaitingForAnIdentity: Bool {
        switch state {
        case .needsIdentity, .checkingForRegistration, .registrationStalled, .awaitingKeychain, .needsPassphrase: true
        case .awaitingApproval: pendingIdentity == nil
        default: false
        }
    }

    public func retryRegistration() async {
        guard case .registrationStalled = state else { return }
        await settleRegistration()
    }

    public func recheckRegistration(attempts: Int = 20) async {
        guard state == .needsIdentity, accountRegistry != nil else { return }
        state = .checkingForRegistration
        await settleRegistration(attempts: attempts)
    }

    @discardableResult
    public func recheckForSyncedIdentity() async -> Bool {
        guard isWaitingForAnIdentity else { return false }
        let store = IdentityStore(keychain: storage.keychain)
        let unfinished = state == .awaitingKeychain || state == .needsPassphrase
        let presence = await identityPresence(store)
        if joinsThroughKeychain, presence == .absent || (unfinished && presence == .found) {
            return await joinThroughKeychain(store) && state != .needsPassphrase && state != .awaitingKeychain
        }
        guard presence == .found else { return false }

        await load()
        return state != .needsIdentity && state != .checkingForRegistration
    }

    private enum IdentityPresence: Sendable, Equatable {
        case found
        case absent
        case unreadable
    }

    private func identityPresence(_ store: IdentityStore) async -> IdentityPresence {
        do {
            return try await store.loadIdentity() == nil ? .absent : .found
        } catch {
            Diagnostics.identity.error(
                "load: the Keychain could not be read for this device's member (\(String(describing: error), privacy: .public))")
            return .unreadable
        }
    }

    public func createIdentity(displayName: String) async throws {
        let store = IdentityStore(keychain: storage.keychain)

        if try await store.loadIdentity() != nil {
            await load()
            return
        }

        let recovery = RecoverySecret.generate()
        let identity = recovery.identity
        if joinsThroughKeychain {
            guard try await store.syncedRecovery() == nil else { throw KeychainRecoveryFailure.alreadyKept }
        }
        try await store.keepUnsaved(recovery)
        try await store.save(identity)
        let enrolled = try await store.enrol(founding: true)
        enrolment = enrolled
        unsavedRecoveryKey = recovery

        replica = Replica()
        replica.introduce(enrolled.identity.publicKeys)
        let founding = try DeviceCertificate.recovered(for: enrolled.device, by: identity, at: clock.now)
        try replica.admit(founding, storedAt: authorityNow())
        recordAuthority()
        try await store.keepCertificate(founding)
        if joinsThroughKeychain { try await store.keepSynced(.open(recovery)) }

        try await setDisplayName(displayName)
    }

    public enum RestoreFailure: Error, Equatable, Sendable {
        case thisDeviceAlreadyHasAMember
        case keyRefused(RecoveryKey.Failure)
    }

    public func restore(
        fromRecoveryKey text: String, askingPeers: Bool = true
    ) async throws {
        let store = IdentityStore(keychain: storage.keychain)

        let recovery: RecoverySecret
        do {
            recovery = try RecoveryKey.secret(from: text)
        } catch let failure as RecoveryKey.Failure {
            throw RestoreFailure.keyRefused(failure)
        }
        let identity = recovery.identity

        let existing = try? await store.loadIdentity()
        if let existing {
            guard state == .awaitingApproval, existing.id == identity.id else {
                throw RestoreFailure.thisDeviceAlreadyHasAMember
            }
        }

        try await store.clearRemoved()
        try await store.forgetDevice()
        try await store.forgetCertificate()
        try await store.save(identity)
        let enrolled = try await store.enrol()
        enrolment = enrolled
        pendingDevice = nil
        pendingIdentity = nil

        replica = Replica()
        replica.introduce(enrolled.identity.publicKeys)
        let restored = try DeviceCertificate.recovered(for: enrolled.device, by: identity, at: clock.now)
        try replica.admit(restored, storedAt: authorityNow())
        recordAuthority()
        try await store.keepCertificate(restored)

        Diagnostics.sync.notice(
            "recovery: restored \(Diagnostics.fingerprint(enrolled.identity.id.rawValue), privacy: .public) onto a new device")

        cameBackFromARecoveryKey = true
        persisted.restoredWithTheRecoveryKey = true
        await loadAddressBook()
        await rotateAddress(because: "this member came back with the recovery key")
        persisted.preferences.setSavedRecoveryKey(clock.now, stamp: stamp())
        persisted.preferences.setAsksPeersForHistory(askingPeers, stamp: stamp())
        persisted.wantsWhatWasSaid = askingPeers
        projectionInputsChanged()
        if !askingPeers {
            Diagnostics.sync.notice(
                "recovery: restored without asking anybody for what was said")
        }
        await savePreferences()
        refresh()
        state = .ready
    }

    public func setDisplayName(_ displayName: String) async throws {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if persisted.preferences.displayName?.value != trimmed {
            persisted.preferences.setDisplayName(trimmed, stamp: stamp())
            projectionInputsChanged()
            await savePreferences()
        }

        guard persisted.preferences.isSharingName else {
            state = .ready
            return
        }
        try await shareNameEverywhere(trimmed)
        state = .ready
    }

    private func shareNameEverywhere(_ name: String) async throws {
        let current = enrolment.flatMap { projection.members[$0.identity.id]?.displayName }
        guard current != name else { return }

        try await append(try Payload.memberProfile(displayName: name), to: nil)

        if enrolment?.identity.id != nil {
            for room in roomsToTell() {
                await announceOrReport("your name into a room you joined") {
                    try await announceProfile(in: room)
                }
            }
        }
    }

    // MARK: Sharing names and avatars

    public var sharing: NameAndAvatarSharing { persisted.preferences.sharing }
    public var sharesName: Bool { persisted.preferences.isSharingName }
    public var showsOthersNames: Bool { persisted.preferences.isShowingOthersNames }
    public var sharesAvatar: Bool { persisted.preferences.isSharingAvatar }
    public var showsOthersAvatars: Bool { persisted.preferences.isShowingOthersAvatars }

    public func setSharesName(_ shares: Bool) async {
        guard persisted.preferences.hasAnswered(\.sharesName) == false
            || persisted.preferences.isSharingName != shares else { return }
        persisted.preferences.setSharesName(shares, stamp: stamp())
        await savePreferences()
        guard shares, let name = ownDisplayName else { return }
        await announceOrReport("your name") { try await shareNameEverywhere(name) }
    }

    public func setShowsOthersNames(_ shows: Bool) async {
        guard persisted.preferences.hasAnswered(\.showsOthersNames) == false
            || persisted.preferences.isShowingOthersNames != shows else { return }
        persisted.preferences.setShowsOthersNames(shows, stamp: stamp())
        projectionInputsChanged()
        await savePreferences()
    }

    public func setSharesAvatar(_ shares: Bool) async {
        guard persisted.preferences.hasAnswered(\.sharesAvatar) == false
            || persisted.preferences.isSharingAvatar != shares else { return }
        persisted.preferences.setSharesAvatar(shares, stamp: stamp())
        await savePreferences()
    }

    public func setShowsOthersAvatars(_ shows: Bool) async {
        guard persisted.preferences.hasAnswered(\.showsOthersAvatars) == false
            || persisted.preferences.isShowingOthersAvatars != shows else { return }
        persisted.preferences.setShowsOthersAvatars(shows, stamp: stamp())
        await savePreferences()
    }

    public var showsPhotoOnOutpost: Bool { persisted.preferences.isShowingPhotoOnOutpost }

    public func setShowsPhotoOnOutpost(_ shows: Bool) async {
        guard persisted.preferences.hasAnswered(\.showsPhotoOnOutpost) == false
            || persisted.preferences.isShowingPhotoOnOutpost != shows else { return }
        persisted.preferences.setShowsPhotoOnOutpost(shows, stamp: stamp())
        await savePreferences()
    }

    public func setSharing(_ sharing: NameAndAvatarSharing) async {
        await setShowsOthersNames(sharing.showsOthersNames)
        await setShowsOthersAvatars(sharing.showsOthersAvatars)
        await setSharesAvatar(sharing.sharesAvatar)
        await setSharesName(sharing.sharesName)
    }

    public func sharedName(of person: ParticipantID) -> String? {
        guard persisted.preferences.isShowingOthersNames else { return nil }
        return projection.members[person]?.displayName
    }

    // MARK: Nicknames

    public func nickname(for person: ParticipantID) -> String? {
        persisted.preferences.nickname(for: person)
    }

    public func setNickname(_ name: String?, for person: ParticipantID) async {
        let trimmed = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard (persisted.preferences.nickname(for: person) ?? "") != trimmed else { return }
        persisted.preferences.setNickname(trimmed, for: person, stamp: stamp())
        projectionInputsChanged()
        await savePreferences()
    }

    // MARK: Sharing a photo

    public var ownPhotoReference: AttachmentReference? {
        enrolment.flatMap { projection.photoReference(of: $0.identity.id) }
    }

    public func sharePhoto(_ jpeg: Data, through mailbox: any MediaMailbox) async throws {
        guard let enrolment else { throw AppSessionError.noIdentity }
        guard persisted.preferences.isSharingAvatar else { return }
        let me = enrolment.identity.id
        let previous = projection.photoReference(of: me)

        let (reference, ciphertext) = try SealedAttachment.seal(jpeg, kind: .image)
        let recipients = addressed(to: peers())
        uploading.insert(reference.id)
        defer { uploading.remove(reference.id) }
        try await uploadCopies(
            of: OutgoingAttachment(id: reference.id, ciphertext: ciphertext, recipients: recipients), through: mailbox)
        Diagnostics.sync.notice(
            "avatar: uploaded \(ciphertext.count, privacy: .public) bytes for \(recipients.count, privacy: .public) peer(s)")

        try await announcePhotoEverywhere(reference)

        if let previous, previous.id != reference.id {
            do { try await deleteEveryCopy(of: [previous.id], through: mailbox) } catch {
                Diagnostics.sync.error(
                    "avatar: could not delete the previous photo (\(String(describing: error), privacy: .public))")
            }
        }
    }

    public func withdrawPhoto(through mailbox: any MediaMailbox) async {
        await withdrawOutpostPhoto(through: mailbox)

        guard let me = enrolment?.identity.id, let current = projection.photoReference(of: me) else {
            return
        }
        await announceOrReport("taking your photo down") { try await announcePhotoEverywhere(nil) }
        do {
            try await deleteEveryCopy(of: [current.id], through: mailbox)
            Diagnostics.sync.notice("avatar: taken down")
        } catch {
            Diagnostics.sync.error(
                "avatar: could not delete the photo (\(String(describing: error), privacy: .public))")
        }
    }

    // MARK: The recovery key

    public func recoveryKeyText() -> String? {
        guard let unsavedRecoveryKey else { return nil }
        return RecoveryKey.text(for: unsavedRecoveryKey, createdAt: clock.now)
    }

    public var hasUnsavedRecoveryKey: Bool { unsavedRecoveryKey != nil }

    public func recoveryKeyOpens(_ text: String) -> Bool {
        guard let id = enrolment?.identity.id, let secret = try? RecoveryKey.secret(from: text) else { return false }
        return secret.identity.id == id
    }

    public var recoveryKeyFingerprint: String? {
        enrolment.map { RecoveryKey.fingerprint(of: $0.identity) }
    }

    public var recoveryKeySavedAt: Date? { persisted.preferences.recoveryKeySavedAt }

    public func noteRecoveryKeySaved() async {
        let store = IdentityStore(keychain: storage.keychain)
        do {
            try await store.forgetUnsavedRecoveryKey()
        } catch {
            Diagnostics.identity.error(
                "recovery: could not forget the recovery key after it was saved (\(String(describing: error), privacy: .public))")
            return
        }
        unsavedRecoveryKey = nil
        persisted.preferences.setSavedRecoveryKey(clock.now, stamp: stamp())
        await savePreferences()
    }

    // MARK: Devices

    public func deviceName(_ device: DeviceID) -> String? {
        persisted.preferences.name(of: device)
    }

    public func setDeviceName(_ name: String?, for device: DeviceID) async {
        let trimmed = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard persisted.preferences.name(of: device) != (trimmed.isEmpty ? nil : trimmed) else {
            return
        }
        persisted.preferences.setName(trimmed, for: device, stamp: stamp())
        await savePreferences()
    }

    public func nameThisDeviceIfUnnamed(_ name: String) async {
        guard let device = enrolment?.device.id else { return }
        guard persisted.preferences.name(of: device) == nil else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        persisted.preferences.setName(trimmed, for: device, stamp: stamp())
        await savePreferences()
        Diagnostics.identity.notice("devices: named this device from its hardware")
    }

    public var devices: [DeviceSummary] {
        guard let enrolment, let registry = replica.registry(for: enrolment.identity.id) else {
            return []
        }
        let spoken = Set(replica.allEntries.map(\.device))

        return registry.deviceIDs
            .compactMap { id -> DeviceSummary? in
                guard let standing = registry.standing(of: id) else { return nil }
                return DeviceSummary(
                    id: id,
                    isCurrent: id == enrolment.device.id,
                    addedAt: standing.addedAt == .distantPast ? nil : standing.addedAt,
                    revokedAt: standing.revokedAt,
                    hasSpoken: id == enrolment.device.id || spoken.contains(id),
                    name: persisted.preferences.name(of: id)
                )
            }
            .sorted {
                ($0.isCurrent ? 0 : 1, $0.addedAt ?? .distantPast)
                    < ($1.isCurrent ? 0 : 1, $1.addedAt ?? .distantPast)
            }
    }

    public func revoke(_ device: DeviceID) async throws {
        try await revoke([device])
    }

    public func revoke(_ devices: [DeviceID]) async throws {
        guard let enrolment else { throw AppSessionError.noIdentity }
        let wanted = devices.filter { $0 != enrolment.device.id }
        guard wanted.count == devices.count else {
            throw AppSessionError.cannotRevokeThisDevice
        }
        guard !wanted.isEmpty else { return }

        let remaining = (replica.registry(for: enrolment.identity.id)?.activeDevices ?? [])
            .subtracting(wanted).union([enrolment.device.id])
        for device in wanted {
            let top = replica.link(atTopOf: FeedKey(author: enrolment.identity.id, device: device))
            let revocation = try DeviceRevocation.issue(
                for: device, by: enrolment.identity, at: clock.now, from: enrolment.device,
                cutoff: top?.seq ?? 0, head: top?.hash, remaining: remaining)
            try replica.revoke(revocation, storedAt: authorityNow())
        }
        recordAuthority()
        try await saveState()
        await rotateAddress(because: "a device was removed")
        sendOwnEntries()

        Diagnostics.identity.notice(
            """
            revoke: cutting off \(wanted.count, privacy: .public) device(s); each room's key \
            is rotated once
            """)

        var notRotated: [RoomID] = []
        let me = enrolment.identity.id
        for room in persisted.knownRooms where chains[room] != nil && outpostOwner(of: room).map({ $0 == me }) ?? true {
            do {
                try await advanceEpoch(of: room)
            } catch {
                notRotated.append(room)
                Diagnostics.identity.error(
                    "revoke: could not rotate the key of a room — the revoked device can still read what is said in it (\(String(describing: error), privacy: .public))")
            }
        }
        refresh()

        guard notRotated.isEmpty else { throw AppSessionError.keyNotRotated(rooms: notRotated.count) }
    }
}
