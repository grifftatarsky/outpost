import CryptoKit
import Foundation

public enum OpenSeal {
    public static let encapsulatedByteCount = 32

    public static func seal(_ plaintext: Data, to keys: IdentityPublicKeys, invite: UUID, kind: String) throws -> Data {
        guard let recipient = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: keys.agreement) else {
            throw CryptoError.malformedKey
        }
        var sender = try HPKE.Sender(recipientKey: recipient, ciphersuite: suite, info: info(invite: invite, kind: kind))
        let sealed = sender.encapsulatedKey + (try sender.seal(plaintext))
        guard sealed.count <= OpenDropRules.noteByteCeiling else {
            throw OpenInviteError.tooLarge(bytes: sealed.count, ceiling: OpenDropRules.noteByteCeiling)
        }
        return sealed
    }

    public static func open(_ sealed: Data, with identity: Identity, invite: UUID, kind: String) throws -> Data {
        guard sealed.count <= OpenDropRules.noteByteCeiling else {
            throw OpenInviteError.tooLarge(bytes: sealed.count, ceiling: OpenDropRules.noteByteCeiling)
        }
        guard sealed.count >= encapsulatedByteCount,
            let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: identity.agreementSeed),
            var recipient = try? HPKE.Recipient(
                privateKey: key, ciphersuite: suite, info: info(invite: invite, kind: kind),
                encapsulatedKey: Data(sealed.prefix(encapsulatedByteCount))),
            let plaintext = try? recipient.open(Data(sealed.dropFirst(encapsulatedByteCount)))
        else { throw CryptoError.openFailed }
        return plaintext
    }

    private static let suite = HPKE.Ciphersuite.Curve25519_SHA256_ChachaPoly

    private static func info(invite: UUID, kind: String) -> Data {
        CanonicalBytes.payload(domain: Domain.openSeal, fields: [Data(invite.uuidString.utf8), Data(kind.utf8)])
    }
}
