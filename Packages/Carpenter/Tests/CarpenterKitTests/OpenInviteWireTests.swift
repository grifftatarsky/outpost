import CarpenterKitTesting
import Foundation
import Testing

@testable import CarpenterKit

@Suite("What an open link puts on the wire, pinned", .tags(.membership))
struct OpenInviteWireTests {
    private let fixture = OpenInviteFixture()
    private let scheme = "bullet"

    private func json(of link: OpenInviteLink) throws -> [String: Any] {
        let payload = try link.encoded()
        let bytes = try #require(Data(base64URLEncoded: payload))
        return try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    }

    private func everyKey(in value: Any) -> Set<String> {
        if let object = value as? [String: Any] {
            return object.reduce(into: Set(object.keys)) { $0.formUnion(everyKey(in: $1.value)) }
        }
        if let list = value as? [Any] { return list.reduce(into: Set<String>()) { $0.formUnion(everyKey(in: $1)) } }
        return []
    }

    private static func framed(_ domain: String, _ fields: [Data]) -> Data {
        func length(_ bytes: Data) -> Data {
            let count = UInt32(bytes.count)
            return Data([UInt8(count >> 24), UInt8(count >> 16 & 0xFF), UInt8(count >> 8 & 0xFF), UInt8(count & 0xFF)])
        }
        let tag = Data(domain.utf8)
        return fields.reduce(length(tag) + tag) { $0 + length($1) + $1 }
    }

    @Test("The link carries exactly these keys, and no name, picture, member or list")
    func theLinkCarriesExactlyTheseKeys() throws {
        let object = try json(of: try fixture.link())
        #expect(Set(object.keys) == ["invite", "secret"])
        let invite = try #require(object["invite"] as? [String: Any])
        #expect(
            Set(invite.keys) == [
                "id", "room", "inviter", "inviterKeys", "issuedAt", "expiresAt", "mode", "claimKey", "drop", "signature",
            ])
        #expect(Set(try #require(invite["inviterKeys"] as? [String: Any]).keys) == ["signing", "agreement", "recovery"])
        #expect(Set(try #require(invite["drop"] as? [String: Any]).keys) == ["account", "url"])
        #expect(invite["mode"] as? String == "compareFirst")
        #expect(
            everyKey(in: object) == [
                "invite", "secret", "id", "room", "rawValue", "inviter", "inviterKeys", "signing", "agreement",
                "recovery", "issuedAt", "expiresAt", "mode", "claimKey", "drop", "account", "url", "signature",
            ])
    }

    @Test("The link is under two thousand characters")
    func theLinkIsUnderTwoThousandCharacters() throws {
        let url = try InviteLink.url(opening: try fixture.link(), scheme: scheme).absoluteString
        print("an open link is \(url.count) characters")
        #expect(url.count < 2_000)
    }

    @Test("An open link reads as nothing through the old reader")
    func anOpenLinkReadsAsNothingThroughTheOldReader() throws {
        let link = try fixture.link()
        let url = try InviteLink.url(opening: link, scheme: scheme)
        #expect(InviteLink.read(url, scheme: scheme) == nil)
        #expect(InviteLink.readOpen(url, scheme: scheme) == link)
        #expect(InviteLink.namesSomebody(url.absoluteString) == false)
    }

    @Test("Code and invite links read exactly as before, and never as an open link")
    func codeAndInviteLinksReadExactlyAsBefore() throws {
        let code = try fixture.code()
        let codeURL = try InviteLink.url(offering: code, scheme: scheme)
        #expect(codeURL.absoluteString == "bullet://code?c=" + (try code.encoded()))
        #expect(InviteLink.read(codeURL, scheme: scheme) == .code(code))
        #expect(InviteLink.readOpen(codeURL, scheme: scheme) == nil)

        let invite = Invite(
            attestation: try MembershipAttestation.issue(
                joining: fixture.room, code: code, by: fixture.inviter, at: OpenInviteFixture.now))
        let inviteURL = try InviteLink.url(inviting: invite, scheme: scheme)
        #expect(inviteURL.absoluteString == "bullet://invite?c=" + (try invite.encoded()))
        #expect(InviteLink.read(inviteURL, scheme: scheme) == .invite(invite))
        #expect(InviteLink.readOpen(inviteURL, scheme: scheme) == nil)
    }

    @Test("The link uses the scheme it was given, and no domain")
    func theLinkUsesTheSchemeItWasGivenAndNoDomain() throws {
        let link = try fixture.link()
        let url = try InviteLink.url(opening: link, scheme: scheme)
        #expect(url.scheme == "bullet")
        #expect(url.host() == "open")
        #expect(url.absoluteString.hasPrefix("bullet://open?c="))
        #expect(InviteLink.readOpen(url, scheme: "outposttest") == nil)
        for web in ["http", "https", "HTTPS"] {
            #expect(throws: MembershipError.malformedInvite) { try InviteLink.url(opening: link, scheme: web) }
        }
    }

    @Test("A web address is never read as an open link, whatever its host")
    func aWebURLWithHostOpenIsNotRead() throws {
        let payload = try fixture.link().encoded()
        for (text, scheme) in [
            ("https://open?c=\(payload)", "https"),
            ("http://open?c=\(payload)", "http"),
            ("https://example.com/open?c=\(payload)", "bullet"),
            ("https://open.example.com/?c=\(payload)", "https"),
            ("bullet://code?c=\(payload)", "bullet"),
            ("bullet://open?c=not-a-link", "bullet"),
            ("bullet://open?x=\(payload)", "bullet"),
        ] {
            let url = try #require(URL(string: text))
            #expect(InviteLink.readOpen(url, scheme: scheme) == nil, "\(text) was read as an open link")
        }
    }

    @Test("The bytes an invite's signature covers are these")
    func theSignedBytesOfAnInviteAreThese() throws {
        let id = try #require(UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF"))
        let room = RoomID(rawValue: try #require(UUID(uuidString: "FFEEDDCC-BBAA-9988-7766-554433221100")))
        let invite = OpenInvite(
            id: id, room: room, inviter: ParticipantID(rawValue: Data(repeating: 0x01, count: 32)),
            inviterKeys: IdentityPublicKeys(
                signing: Data(repeating: 0x02, count: 32), agreement: Data(repeating: 0x03, count: 32),
                recovery: Data(repeating: 0x04, count: 32)),
            issuedAt: Date(timeIntervalSince1970: 1_800_000_000), expiresAt: Date(timeIntervalSince1970: 1_800_086_400),
            mode: .firstToOpen, claimKey: Data(repeating: 0x05, count: 32),
            drop: PairLink(account: "_owner", url: try #require(URL(string: "https://www.icloud.com/share/abc"))),
            signature: Data())

        let expected = Self.framed(
            "carpenter.open-invite.v1",
            [
                Data("00112233-4455-6677-8899-AABBCCDDEEFF".utf8),
                Data([0xFF, 0xEE, 0xDD, 0xCC, 0xBB, 0xAA, 0x99, 0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11, 0x00]),
                Data(repeating: 0x01, count: 32),
                Data(repeating: 0x02, count: 32),
                Data(repeating: 0x03, count: 32),
                Data(repeating: 0x04, count: 32),
                Data([0x00, 0x00, 0x01, 0xA3, 0x18, 0x5C, 0x50, 0x00]),
                Data([0x00, 0x00, 0x01, 0xA3, 0x1D, 0x82, 0xAC, 0x00]),
                Data("firstToOpen".utf8),
                Data(repeating: 0x05, count: 32),
                Data("_owner".utf8),
                Data("https://www.icloud.com/share/abc".utf8),
            ])
        #expect(invite.signingPayload == expected)
    }

    @Test("The bytes a claim's proof covers are these, with the pair link appended only when there is one")
    func theProofBytesOfAClaimAreThese() throws {
        let id = try #require(UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF"))
        let keys = IdentityPublicKeys(
            signing: Data(repeating: 0x0A, count: 32), agreement: Data(repeating: 0x0B, count: 32),
            recovery: Data(repeating: 0x0C, count: 32))
        let pair = SignedPairLink(
            link: PairLink(account: "_opener", url: try #require(URL(string: "https://www.icloud.com/share/def"))),
            signature: Data(repeating: 0x0E, count: 64))
        let code = JoinerCode(keys: keys, commitment: Data(repeating: 0x0D, count: 32), requires: .strict, pair: pair)

        let expected = Self.framed(
            "carpenter.open-claim.v1",
            [
                Data("00112233-4455-6677-8899-AABBCCDDEEFF".utf8),
                Data(repeating: 0x0A, count: 32),
                Data(repeating: 0x0B, count: 32),
                Data(repeating: 0x0C, count: 32),
                Data(repeating: 0x0D, count: 32),
                Data([0, 0, 0, 0, 0, 0, 0, 20]),
                Data("_opener".utf8),
                Data("https://www.icloud.com/share/def".utf8),
                Data(repeating: 0x0E, count: 64),
            ])
        #expect(OpenClaim.proofPayload(invite: id, code: code) == expected)
    }

    @Test("A claim without a pair link signs no pair fields, not even a marker")
    func aClaimWithoutAPairLinkSignsNoPairFields() throws {
        let id = try #require(UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF"))
        let keys = IdentityPublicKeys(
            signing: Data(repeating: 0x0A, count: 32), agreement: Data(repeating: 0x0B, count: 32),
            recovery: Data(repeating: 0x0C, count: 32))
        let code = JoinerCode(keys: keys, commitment: Data(repeating: 0x0D, count: 32))
        let expected = Self.framed(
            "carpenter.open-claim.v1",
            [
                Data("00112233-4455-6677-8899-AABBCCDDEEFF".utf8),
                Data(repeating: 0x0A, count: 32),
                Data(repeating: 0x0B, count: 32),
                Data(repeating: 0x0C, count: 32),
                Data(repeating: 0x0D, count: 32),
                Data([0, 0, 0, 0, 0, 0, 0, 10]),
            ])
        #expect(OpenClaim.proofPayload(invite: id, code: code) == expected)
    }

    @Test("A reply without a nonce has no nonce key, and signs no nonce field")
    func aReplyWithoutANonceHasNoNonceKey() throws {
        let claim = Data(repeating: 0x0F, count: 32)
        let plain = try OpenReply.signed(answering: claim, nonce: nil, by: fixture.opener)
        let plainKeys = try #require(
            try JSONSerialization.jsonObject(with: try JSONEncoder().encode(plain)) as? [String: Any]).keys
        #expect(Set(plainKeys) == ["claim", "signature"])
        #expect(OpenReply.signingPayload(claim: claim, nonce: nil) == Self.framed("carpenter.open-reply.v1", [claim]))
        #expect(try JSONDecoder().decode(OpenReply.self, from: try JSONEncoder().encode(plain)) == plain)

        let nonce = Data(repeating: 0x10, count: 32)
        let secure = try OpenReply.signed(answering: claim, nonce: nonce, by: fixture.opener)
        let secureKeys = try #require(
            try JSONSerialization.jsonObject(with: try JSONEncoder().encode(secure)) as? [String: Any]).keys
        #expect(Set(secureKeys) == ["claim", "nonce", "signature"])
        #expect(
            OpenReply.signingPayload(claim: claim, nonce: nonce) == Self.framed("carpenter.open-reply.v1", [claim, nonce]))
        #expect(try JSONDecoder().decode(OpenReply.self, from: try JSONEncoder().encode(secure)) == secure)
    }

    @Test("The signed bytes of a consent are these")
    func theSignedBytesOfAConsentAreThese() throws {
        let (inviter, joiner) = (Identity.generate(), Identity.generate())
        let (room, commitment) = (RoomID(), Data(repeating: 9, count: 32))
        let until = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(
            JoinConsent.signedBytes(room: room, inviter: inviter.id, joiner: joiner.id, commitment: commitment, until: until)
                == Self.framed(
                    "carpenter.join-consent.v1",
                    [room.canonicalBytes, inviter.id.rawValue, joiner.id.rawValue, commitment, CanonicalBytes.timestamp(until)]))
    }

    @Test("A claim with no consent has no key for one, and a consent changes neither its proof nor its name")
    func aConsentIsOutsideTheProof() throws {
        let person = Identity.generate()
        let commitment = JoinCommitment.of(JoinCommitment.nonce())
        let plain = OpenClaim(
            invite: UUID(), code: JoinerCode(keys: person.publicKeys, commitment: commitment), proof: Data(repeating: 1, count: 64))
        let consent = try JoinConsent.signed(
            joining: RoomID(), invitedBy: person.id, committingTo: commitment, until: .now, by: person)
        let ahead = OpenClaim(
            invite: plain.invite, code: plain.code, proof: plain.proof, ahead: OpenClaimAhead(consent: consent, devices: []))
        #expect(!String(decoding: try JSONEncoder().encode(plain), as: UTF8.self).contains("ahead"))
        #expect(ahead.proofPayload == plain.proofPayload)
        #expect(ahead.hash == plain.hash)
    }

    @Test("Every name that reaches a device is the one chosen for it")
    func theNamesThatReachDevicesAreThese() throws {
        #expect(Domain.openInvite == "carpenter.open-invite.v1")
        #expect(Domain.openClaim == "carpenter.open-claim.v1")
        #expect(Domain.openReply == "carpenter.open-reply.v1")
        #expect(Domain.openSeal == "carpenter.open-seal.v1")
        #expect(OpenInvite.Mode.firstToOpen.rawValue == "firstToOpen")
        #expect(OpenInvite.Mode.compareFirst.rawValue == "compareFirst")
        #expect(
            [OpenDropWire.zonePrefix, OpenDropWire.recordType, OpenDropWire.kind, OpenDropWire.sealed]
                == ["Open-", "OpenDrop", "kind", "sealed"])
        #expect([OpenDropWire.claim, OpenDropWire.answer, OpenDropWire.reply] == ["claim", "answer", "reply"])
        #expect(OpenDropRules.noteByteCeiling == 4_096)
        #expect(OpenDropRules.claimByteCeiling == 16_384)
        #expect(Domain.joinConsent == "carpenter.join-consent.v1")
        #expect(PayloadType.joinConsented.rawValue == 27)
        #expect(OpenDropRules.lifetime == 86_400)
        #expect(OpenDropRules.expiryGrace == 600)
        #expect(OpenDropRules.tripNotes == 20)
        #expect(OpenDropRules.tripBytes == 262_144)
        #expect(OpenDropRules.liveLinksPerPerson == 20)

        let hash = Data(repeating: 0xAB, count: 32)
        #expect(OpenClaim.noteName(for: hash) == "claim-" + String(repeating: "ab", count: 32))
        #expect(OpenAnswer.noteName(for: hash) == "answer-" + String(repeating: "ab", count: 32))

        let link = try fixture.link()
        let claim = try OpenClaim.make(for: link.invite, secret: link.secret, code: try fixture.code())
        let claimKeys = try #require(
            try JSONSerialization.jsonObject(with: try JSONEncoder().encode(claim)) as? [String: Any]).keys
        #expect(Set(claimKeys) == ["invite", "code", "proof"])
        #expect(claim.noteName.count == "claim-".count + 64)
        let answer = OpenAnswer(
            claim: claim.hash,
            invite: Invite(
                attestation: try MembershipAttestation.issue(
                    joining: fixture.room, code: claim.code, by: fixture.inviter, at: OpenInviteFixture.now)))
        let answerKeys = try #require(
            try JSONSerialization.jsonObject(with: try JSONEncoder().encode(answer)) as? [String: Any]).keys
        #expect(Set(answerKeys) == ["claim", "invite"])
    }
}
