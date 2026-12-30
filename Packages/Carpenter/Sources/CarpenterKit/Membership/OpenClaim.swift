import CryptoKit
import Foundation

public struct OpenClaim: Hashable, Sendable, Codable {
    public let invite: UUID
    public let code: JoinerCode
    public let proof: Data
    public let ahead: OpenClaimAhead?

    public init(invite: UUID, code: JoinerCode, proof: Data, ahead: OpenClaimAhead? = nil) {
        self.invite = invite
        self.code = code
        self.proof = proof
        self.ahead = ahead
    }

    public var withoutConsent: OpenClaim { OpenClaim(invite: invite, code: code, proof: proof) }

    public static func make(
        for invite: OpenInvite, secret: Data, code: JoinerCode, ahead: OpenClaimAhead? = nil
    ) throws -> OpenClaim {
        guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: secret),
            key.publicKey.rawRepresentation == invite.claimKey
        else { throw OpenInviteError.badSignature }
        let proof = try key.signature(for: proofPayload(invite: invite.id, code: code))
        return OpenClaim(invite: invite.id, code: code, proof: proof, ahead: ahead)
    }

    static func proofPayload(invite: UUID, code: JoinerCode) -> Data {
        let pairFields = code.pair.map { [Data($0.link.account.utf8), Data($0.link.url.absoluteString.utf8), $0.signature] }
        return CanonicalBytes.payload(
            domain: Domain.openClaim,
            fields: [
                Data(invite.uuidString.utf8),
                code.keys.signing,
                code.keys.agreement,
                code.keys.recovery,
                code.commitment,
                code.requires.canonicalBytes,
            ] + (pairFields ?? []))
    }

    var proofPayload: Data { Self.proofPayload(invite: invite, code: code) }

    public var hash: Data { Data(SHA256.hash(data: proofPayload + proof)) }

    public var noteName: String { Self.noteName(for: hash) }

    public static func noteName(for claim: Data) -> String { OpenDropWire.claim + "-" + claim.lowercaseHex }

    public func verify(for invite: OpenInvite) throws {
        guard self.invite == invite.id,
            let key = try? Curve25519.Signing.PublicKey(rawRepresentation: invite.claimKey),
            key.isValidSignature(proof, for: proofPayload)
        else { throw OpenInviteError.badClaim }
    }
}

public struct OpenClaimAhead: Hashable, Sendable, Codable {
    public let consent: JoinConsent
    public let devices: [DeviceCertificate]

    public init(consent: JoinConsent, devices: [DeviceCertificate]) {
        self.consent = consent
        self.devices = devices
    }

    public func fits(_ invite: OpenInvite, for code: JoinerCode) -> Bool {
        invite.mode == .firstToOpen && consent.room == invite.room && consent.inviter == invite.inviter
            && consent.commitment == code.commitment
            && (1...DeviceRegistry.mostDevices).contains(devices.count)
            && devices.allSatisfy { $0.participant == code.participantID }
            && (try? consent.verify(by: code.keys)) != nil
    }
}

public struct OpenAnswer: Hashable, Sendable, Codable {
    public let claim: Data
    public let invite: Invite
    public let letIn: Bool?
    public let staysOpen: Bool?

    public init(claim: Data, invite: Invite, letIn: Bool? = nil, staysOpen: Bool? = nil) {
        self.claim = claim
        self.invite = invite
        self.letIn = letIn
        self.staysOpen = staysOpen
    }

    public var noteName: String { Self.noteName(for: claim) }

    public static func noteName(for claim: Data) -> String { OpenDropWire.answer + "-" + claim.lowercaseHex }
}

public struct OpenReply: Hashable, Sendable, Codable {
    public let claim: Data
    public let nonce: Data?
    public let refuses: Bool?
    public let signature: Data

    public init(claim: Data, nonce: Data?, refuses: Bool? = nil, signature: Data) {
        self.claim = claim
        self.nonce = nonce
        self.refuses = refuses
        self.signature = signature
    }

    public static func signed(
        answering claim: Data, nonce: Data?, refuses: Bool = false, by identity: Identity
    ) throws -> OpenReply {
        let refuses = refuses ? true : nil
        return OpenReply(
            claim: claim, nonce: nonce, refuses: refuses,
            signature: try identity.sign(signingPayload(claim: claim, nonce: nonce, refuses: refuses)))
    }

    static func signingPayload(claim: Data, nonce: Data?, refuses: Bool? = nil) -> Data {
        CanonicalBytes.payload(
            domain: Domain.openReply,
            fields: [claim] + (nonce.map { [$0] } ?? []) + (refuses == true ? [Data("refuses".utf8)] : []))
    }

    public var noteName: String { OpenClaim.noteName(for: claim) }

    public func verify(by keys: IdentityPublicKeys) throws {
        guard (try? keys.isValidSignature(signature, for: Self.signingPayload(claim: claim, nonce: nonce, refuses: refuses)))
            == true
        else { throw OpenInviteError.badReply }
    }

    private enum CodingKeys: String, CodingKey {
        case claim, nonce, refuses, signature
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(claim, forKey: .claim)
        try container.encodeIfPresent(nonce, forKey: .nonce)
        try container.encodeIfPresent(refuses, forKey: .refuses)
        try container.encode(signature, forKey: .signature)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        claim = try container.decode(Data.self, forKey: .claim)
        nonce = try container.decodeIfPresent(Data.self, forKey: .nonce)
        refuses = try container.decodeIfPresent(Bool.self, forKey: .refuses)
        signature = try container.decode(Data.self, forKey: .signature)
    }
}
