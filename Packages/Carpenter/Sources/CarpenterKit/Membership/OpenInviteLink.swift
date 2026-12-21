import CryptoKit
import Foundation

public struct OpenInviteLink: Hashable, Sendable, Codable {
    public let invite: OpenInvite
    public let secret: Data

    public init(invite: OpenInvite, secret: Data) {
        self.invite = invite
        self.secret = secret
    }

    public func encoded() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(self).base64URLEncodedString()
    }

    public static func decoded(from text: String) throws -> OpenInviteLink {
        guard let data = Data(base64URLEncoded: InviteLink.payload(in: text)) else {
            throw MembershipError.malformedInvite
        }
        return try JSONDecoder().decode(OpenInviteLink.self, from: data)
    }

    public func verified(at instant: Date) throws -> OpenInvite {
        try invite.verify(at: instant)
        guard Self.claimKey(of: secret) == invite.claimKey else { throw OpenInviteError.badSignature }
        return invite
    }

    static func claimKey(of secret: Data) -> Data? {
        (try? Curve25519.Signing.PrivateKey(rawRepresentation: secret))?.publicKey.rawRepresentation
    }
}
