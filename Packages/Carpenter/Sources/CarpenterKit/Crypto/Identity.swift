import CryptoKit
import Foundation

public struct ParticipantID: Hashable, Sendable, Codable {
    public static let width = SHA256.byteCount

    public let rawValue: Data

    public init(rawValue: Data) {
        self.rawValue = rawValue
    }

    private enum CodingKeys: String, CodingKey { case rawValue }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try container.decode(Data.self, forKey: .rawValue)
        guard raw.count == Self.width else {
            throw DecodingError.dataCorruptedError(
                forKey: .rawValue, in: container,
                debugDescription: IdentityWidth.reason("a participant", raw.count))
        }
        rawValue = raw
    }
}

public struct DeviceID: Hashable, Sendable, Codable {
    public static let width = SHA256.byteCount

    public let rawValue: Data

    public init(rawValue: Data) {
        self.rawValue = rawValue
    }

    public init(publicKey: Data) {
        let digest = SHA256.hash(
            data: CanonicalBytes.payload(domain: Domain.deviceID, fields: [publicKey]))
        self.init(rawValue: Data(digest))
    }

    private enum CodingKeys: String, CodingKey { case rawValue }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try container.decode(Data.self, forKey: .rawValue)
        guard raw.count == Self.width else {
            throw DecodingError.dataCorruptedError(
                forKey: .rawValue, in: container,
                debugDescription: IdentityWidth.reason("a device", raw.count))
        }
        rawValue = raw
    }
}

enum IdentityWidth {
    static func reason(_ what: String, _ found: Int) -> String {
        """
        \(what) identifier arrived \(found) bytes wide rather than 32. Both identifiers are SHA256 \
        digests, and `FeedKey.canonicalBytes` concatenates them without length prefixes, so a \
        different width would make two different feeds encode to the same bytes — in the vector \
        clock a signature is taken over, and in the associated data a payload is sealed against. \
        The fixed width is the invariant that makes that concatenation safe, and this is where it \
        is enforced, because decoding is where bytes this process did not write come in.
        """
    }
}

public struct IdentityPublicKeys: Hashable, Sendable, Codable {
    public let signing: Data
    public let agreement: Data
    public let recovery: Data

    public init(signing: Data, agreement: Data, recovery: Data) {
        self.signing = signing
        self.agreement = agreement
        self.recovery = recovery
    }

    public var participantID: ParticipantID {
        let digest = SHA256.hash(
            data: CanonicalBytes.payload(
                domain: Domain.participantID, fields: [signing, agreement, recovery]))
        return ParticipantID(rawValue: Data(digest))
    }

    public func isValidSignature(_ signature: Data, for message: Data) throws -> Bool {
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: signing) else {
            throw CryptoError.malformedKey
        }
        return key.isValidSignature(signature, for: message)
    }

    public func isValidRecoverySignature(_ signature: Data, for message: Data) -> Bool {
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: recovery) else {
            return false
        }
        return key.isValidSignature(signature, for: message)
    }
}

public struct Identity: Hashable, Sendable {
    public let signingSeed: Data
    public let agreementSeed: Data
    public let publicKeys: IdentityPublicKeys
    public let id: ParticipantID
    public let recovery: RecoverySecret?

    public init(signingSeed: Data, agreementSeed: Data, recoveryKey: Data) throws {
        guard let signing = try? Curve25519.Signing.PrivateKey(rawRepresentation: signingSeed),
            let agreement = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: agreementSeed),
            (try? Curve25519.Signing.PublicKey(rawRepresentation: recoveryKey)) != nil
        else {
            throw CryptoError.malformedKey
        }
        self.init(signing: signing, agreement: agreement, recoveryKey: recoveryKey, recovery: nil)
    }

    init(signingSeed: Data, agreementSeed: Data, recovery: RecoverySecret) throws {
        guard let signing = try? Curve25519.Signing.PrivateKey(rawRepresentation: signingSeed),
            let agreement = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: agreementSeed)
        else {
            throw CryptoError.malformedKey
        }
        self.init(signing: signing, agreement: agreement, recoveryKey: recovery.publicKey, recovery: recovery)
    }

    public static func generate() -> Identity {
        RecoverySecret.generate().identity
    }

    public var withoutRecovery: Identity {
        Identity(
            signing: signingKey, agreement: agreementKey, recoveryKey: publicKeys.recovery, recovery: nil)
    }

    private init(
        signing: Curve25519.Signing.PrivateKey, agreement: Curve25519.KeyAgreement.PrivateKey,
        recoveryKey: Data, recovery: RecoverySecret?
    ) {
        signingSeed = signing.rawRepresentation
        agreementSeed = agreement.rawRepresentation
        publicKeys = IdentityPublicKeys(
            signing: signing.publicKey.rawRepresentation,
            agreement: agreement.publicKey.rawRepresentation,
            recovery: recoveryKey)
        id = publicKeys.participantID
        self.recovery = recovery
    }

    public static func == (lhs: Identity, rhs: Identity) -> Bool {
        lhs.signingSeed == rhs.signingSeed && lhs.agreementSeed == rhs.agreementSeed
            && lhs.publicKeys == rhs.publicKeys
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(signingSeed)
        hasher.combine(agreementSeed)
        hasher.combine(publicKeys)
    }

    public func sign(_ message: Data) throws -> Data {
        try signingKey.signature(for: message)
    }

    public var vaultRecoverySecret: Data {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: signingSeed + agreementSeed),
            salt: Data(Domain.vaultRecovery.utf8),
            info: Data(Domain.vaultRecovery.utf8),
            outputByteCount: 32
        ).withUnsafeBytes { Data($0) }
    }

    public func sharedSecret(with peer: IdentityPublicKeys) throws -> SharedSecret {
        guard let peerKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peer.agreement)
        else {
            throw CryptoError.malformedKey
        }
        return try agreementKey.sharedSecretFromKeyAgreement(with: peerKey)
    }

    private var signingKey: Curve25519.Signing.PrivateKey {
        try! Curve25519.Signing.PrivateKey(rawRepresentation: signingSeed)
    }

    private var agreementKey: Curve25519.KeyAgreement.PrivateKey {
        try! Curve25519.KeyAgreement.PrivateKey(rawRepresentation: agreementSeed)
    }
}

public struct DeviceKeys: Hashable, Sendable {
    public let signingSeed: Data
    public let publicKey: Data
    public let id: DeviceID
    public let sealingPublicKey: Data
    let sealingKey: XWingMLKEM768X25519.PrivateKey

    public init(signingSeed: Data) throws {
        guard let signing = try? Curve25519.Signing.PrivateKey(rawRepresentation: signingSeed) else {
            throw CryptoError.malformedKey
        }
        self.init(signing: signing)
    }

    public static func generate() -> DeviceKeys {
        DeviceKeys(signing: Curve25519.Signing.PrivateKey())
    }

    private init(signing: Curve25519.Signing.PrivateKey) {
        signingSeed = signing.rawRepresentation
        publicKey = signing.publicKey.rawRepresentation
        id = DeviceID(publicKey: publicKey)
        sealingKey = Self.sealingKey(from: signingSeed)
        sealingPublicKey = sealingKey.publicKey.rawRepresentation
    }

    public static func == (lhs: DeviceKeys, rhs: DeviceKeys) -> Bool {
        lhs.signingSeed == rhs.signingSeed
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    private static func sealingKey(from signingSeed: Data) -> XWingMLKEM768X25519.PrivateKey {
        let seed = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: signingSeed),
            salt: Data(Domain.deviceSealing.utf8),
            info: Data(Domain.deviceSealing.utf8),
            outputByteCount: 32)
        return try! XWingMLKEM768X25519.PrivateKey(
            seedRepresentation: seed.withUnsafeBytes { Data($0) }, publicKey: nil)
    }

    public func sign(_ message: Data) throws -> Data {
        try signingKey.signature(for: message)
    }

    public static func isValidSignature(
        _ signature: Data, for message: Data, publicKey: Data
    ) throws -> Bool {
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey) else {
            throw CryptoError.malformedKey
        }
        return key.isValidSignature(signature, for: message)
    }

    private var signingKey: Curve25519.Signing.PrivateKey {
        try! Curve25519.Signing.PrivateKey(rawRepresentation: signingSeed)
    }
}

enum Domain {
    static let packetContent = "carpenter.packet-content.v1"
    static let deathmark = "carpenter.deathmark.v1"
    static let participantID = "carpenter.participant-id.v2"
    static let recoverySecret = "carpenter.recovery-secret.v2"
    static let recoveryCheck = "carpenter.recovery-check.v2"
    static let recoveryReset = "carpenter.recovery-reset.v2"
    static let recoveryJoin = "carpenter.recovery-join.v1"
    static let syncedRecovery = "carpenter.synced-recovery.v1"
    static let syncedRecoveryCode = "carpenter.synced-recovery-code.v1"
    static let deviceID = "carpenter.device-id.v1"
    static let deviceCertificate = "carpenter.device-certificate.v1"
    static let deviceSealing = "carpenter.device-sealing-key.v1"
    static let deviceSeal = "carpenter.device-seal.v2"
    static let deviceApproval = "carpenter.device-approval.v1"
    static let deviceApprovalCode = "carpenter.device-approval-code.v1"
    static let deviceRevocation = "carpenter.device-revocation.v1"
    static let authorityRecord = "carpenter.authority-record.v1"
    static let verificationPhrase = "carpenter.verification-phrase.v1"
    static let comparisonCode = "carpenter.comparison-code.v1"

    static let joinConfirmed = "carpenter.join-confirmed.v1"
    static let joinConsent = "carpenter.join-consent.v1"
    static let joinCommitment = "carpenter.join-commitment.v1"
    static let joinerCode = "carpenter.joiner-code.v1"

    static let siblingFeed = "carpenter.sibling-feed.v1"
    static let vectorClock = "carpenter.vector-clock.v1"
    static let payload = "carpenter.payload.v1"
    static let entry = "carpenter.entry.v1"
    static let entryHash = "carpenter.entry-hash.v1"
    static let pairwiseSecret = "carpenter.pairwise-secret.v1"
    static let recipientTag = "carpenter.recipient-tag.v1"
    static let pairSpace = "carpenter.pair-space.v1"
    static let pairLink = "carpenter.pair-link.v1"
    static let pairLinkSignature = "carpenter.pair-link-signature.v1"
    static let epochLink = "carpenter.epoch-link.v1"
    static let epochWrapping = "carpenter.epoch-wrapping.v1"
    static let epochSealing = "carpenter.epoch-sealing.v1"
    static let epochChange = "carpenter.epoch-change.v1"
    static let epochFingerprint = "carpenter.epoch-fingerprint.v1"
    static let epochGrant = "carpenter.epoch-grant.v1"
    static let epochGrantSignature = "carpenter.epoch-grant-signature.v1"
    static let grantEnvelope = "carpenter.grant-envelope.v1"
    static let packetReceipt = "carpenter.packet-receipt.v1"
    static let attachmentReceipt = "carpenter.attachment-receipt.v1"
    static let photoCopy = "carpenter.photo-copy.v1"
    static let photoCopyName = "carpenter.photo-copy-name.v1"
    static let photoCopyLabel = "carpenter.photo-copy-label.v1"
    static let tapSwap = "carpenter.tap-swap.v1"
    static let vaultKey = "carpenter.vault-key.v1"
    static let vaultDocument = "carpenter.vault-document.v1"
    static let vaultSecret = "carpenter.vault-secret.v1"
    static let vaultRecovery = "carpenter.vault-recovery.v1"
    static let tapCommitment = "carpenter.tap-commitment.v1"
    static let tapNumber = "carpenter.tap-number.v1"
    static let pairwiseAddress = "carpenter.pairwise-address.v1"
    static let addressAnnouncement = "carpenter.address-announcement.v1"
    static let addressAnnouncementSignature = "carpenter.address-announcement-signature.v1"
    static let siblingSignature = "carpenter.sibling-signature.v1"
    static let sealedPayload = "carpenter.sealed-payload.v1"
    static let syncPacket = "carpenter.sync-packet.v1"
    static let attachment = "carpenter.attachment.v1"
    static let membershipAttestation = "carpenter.membership-attestation.v1"
    static let roomFounding = "carpenter.room-founding.v1"

    static let openInvite = "carpenter.open-invite.v1"
    static let openClaim = "carpenter.open-claim.v1"
    static let openReply = "carpenter.open-reply.v1"
    static let openSeal = "carpenter.open-seal.v1"
}
