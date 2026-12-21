import CryptoKit
import Foundation

public struct OpenInvite: Hashable, Sendable, Codable {
    public enum Mode: String, Hashable, Sendable, Codable {
        case firstToOpen
        case compareFirst
    }

    public var id: UUID
    public var room: RoomID
    public var inviter: ParticipantID
    public var inviterKeys: IdentityPublicKeys
    public var issuedAt: Date
    public var expiresAt: Date
    public var mode: Mode
    public var claimKey: Data
    public var drop: PairLink
    public var signature: Data

    public static func issue(
        in room: RoomID, mode: Mode, by identity: Identity, at instant: Date, drop: PairLink
    ) throws -> (invite: OpenInvite, secret: Data) {
        try issue(UUID(), in: room, mode: mode, by: identity, at: instant, drop: drop)
    }

    public static func issue(
        _ id: UUID, in room: RoomID, mode: Mode, by identity: Identity, at instant: Date, drop: PairLink
    ) throws -> (invite: OpenInvite, secret: Data) {
        let claim = Curve25519.Signing.PrivateKey()
        var invite = OpenInvite(
            id: id, room: room, inviter: identity.id, inviterKeys: identity.publicKeys, issuedAt: instant,
            expiresAt: instant.addingTimeInterval(OpenDropRules.lifetime), mode: mode,
            claimKey: claim.publicKey.rawRepresentation, drop: drop, signature: Data())
        invite.signature = try identity.sign(invite.signingPayload)
        return (invite, claim.rawRepresentation)
    }

    var signingPayload: Data {
        CanonicalBytes.payload(
            domain: Domain.openInvite,
            fields: [
                Data(id.uuidString.utf8),
                room.canonicalBytes,
                inviter.rawValue,
                inviterKeys.signing,
                inviterKeys.agreement,
                inviterKeys.recovery,
                CanonicalBytes.timestamp(issuedAt),
                CanonicalBytes.timestamp(expiresAt),
                Data(mode.rawValue.utf8),
                claimKey,
                Data(drop.account.utf8),
                Data(drop.url.absoluteString.utf8),
            ])
    }

    public func verify(at instant: Date) throws {
        guard inviter == inviterKeys.participantID,
            (try? inviterKeys.isValidSignature(signature, for: signingPayload)) == true
        else { throw OpenInviteError.badSignature }
        guard instant < expiresAt, expiresAt.timeIntervalSince(issuedAt) <= OpenDropRules.lifetime else {
            throw OpenInviteError.ended
        }
    }

    public var lifetime: InvitationLifetime { .until(expiresAt) }
}
