import Foundation

public struct JoinConsent: Hashable, Sendable, Codable {
    public let room: RoomID
    public let inviter: ParticipantID
    public let joiner: ParticipantID
    public let commitment: Data
    public let until: Date
    public let signature: Data

    public static func signed(
        joining room: RoomID, invitedBy inviter: ParticipantID, committingTo commitment: Data, until: Date,
        by identity: Identity
    ) throws -> JoinConsent {
        JoinConsent(
            room: room, inviter: inviter, joiner: identity.id, commitment: commitment, until: until,
            signature: try identity.sign(
                signedBytes(room: room, inviter: inviter, joiner: identity.id, commitment: commitment, until: until)))
    }

    static func signedBytes(
        room: RoomID, inviter: ParticipantID, joiner: ParticipantID, commitment: Data, until: Date
    ) -> Data {
        CanonicalBytes.payload(
            domain: Domain.joinConsent,
            fields: [
                room.canonicalBytes, inviter.rawValue, joiner.rawValue, commitment, CanonicalBytes.timestamp(until),
            ])
    }

    public func verify(by keys: IdentityPublicKeys) throws {
        guard joiner == keys.participantID else { throw MembershipError.wrongJoiner }
        let bytes = Self.signedBytes(room: room, inviter: inviter, joiner: joiner, commitment: commitment, until: until)
        guard !commitment.isEmpty, try keys.isValidSignature(signature, for: bytes) else {
            throw MembershipError.badSignature
        }
    }

    public func verify(consentingTo attestation: MembershipAttestation) throws {
        guard room == attestation.room else { throw MembershipError.wrongRoom }
        guard inviter == attestation.inviter else { throw MembershipError.wrongInviter }
        guard joiner == attestation.joiner, commitment == attestation.joinerCommitment else {
            throw MembershipError.wrongJoiner
        }
        guard attestation.expiresAt <= until else { throw MembershipError.expired }
        try verify(by: attestation.joinerKeys)
    }
}
