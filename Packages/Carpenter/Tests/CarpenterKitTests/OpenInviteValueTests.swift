import CarpenterKitTesting
import Foundation
import Testing

@testable import CarpenterKit

struct OpenInviteFixture {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static let drop = PairLink(
        account: "_" + String(repeating: "a", count: 32),
        url: URL(string: "https://www.icloud.com/share/0" + String(repeating: "Ab3", count: 8) + "#Open-" + UUID().uuidString)!)

    static let longestPair = PairLink(
        account: "_" + String(repeating: "f", count: 63),
        url: URL(string: "https://www.icloud.com/share/" + String(repeating: "Zz9", count: 57))!)

    let inviter = Identity.generate()
    let opener = Identity.generate()
    let room = RoomID()

    func link(_ mode: OpenInvite.Mode = .compareFirst) throws -> OpenInviteLink {
        let issued = try OpenInvite.issue(in: room, mode: mode, by: inviter, at: Self.now, drop: Self.drop)
        return OpenInviteLink(invite: issued.invite, secret: issued.secret)
    }

    func code(
        of identity: Identity? = nil, nonce: Data = JoinCommitment.nonce(), requires: PhraseLength = .standard,
        pair: PairLink? = nil
    ) throws -> JoinerCode {
        let holder = identity ?? opener
        return JoinerCode(
            keys: holder.publicKeys, commitment: JoinCommitment.of(nonce), requires: requires,
            pair: try pair.map { try SignedPairLink.sign($0, by: holder) })
    }
}

@Suite("What an open link's values promise", .tags(.membership, .crypto))
struct OpenInviteValueTests {
    private let fixture = OpenInviteFixture()
    private let now = OpenInviteFixture.now

    @Test("A link issued under the id its drop was made for keeps that id, and its signature covers it")
    func aLinkIssuedUnderItsDropsIDKeepsIt() throws {
        let id = UUID()
        var issued = try OpenInvite.issue(
            id, in: fixture.room, mode: .firstToOpen, by: fixture.inviter, at: now, drop: OpenInviteFixture.drop)
        #expect(issued.invite.id == id)
        _ = try OpenInviteLink(invite: issued.invite, secret: issued.secret).verified(at: now)

        issued.invite.id = UUID()
        #expect(throws: OpenInviteError.badSignature) { try issued.invite.verify(at: now) }
    }

    @Test("A reply whose nonce does not open the commitment gives no phrase, and the right one gives both sides the same")
    func aReplyWhoseNonceDoesNotOpenTheCommitmentGivesNoPhrase() throws {
        let link = try fixture.link()
        let nonce = JoinCommitment.nonce()
        let claim = try OpenClaim.make(for: link.invite, secret: link.secret, code: try fixture.code(nonce: nonce))
        let attestation = try MembershipAttestation.issue(
            joining: link.invite.room, code: claim.code, by: fixture.inviter, at: now, lasting: link.invite.lifetime)

        let honest = try OpenReply.signed(answering: claim.hash, nonce: nonce, by: fixture.opener)
        let steered = try OpenReply.signed(answering: claim.hash, nonce: JoinCommitment.nonce(), by: fixture.opener)
        try honest.verify(by: claim.code.keys)
        try steered.verify(by: claim.code.keys)

        #expect(attestation.verificationPhrase(opening: steered.nonce) == nil)
        let inviterSees = attestation.verificationPhrase(opening: honest.nonce)
        let openerSees = attestation.verificationPhrase(opening: nonce)
        #expect(inviterSees != nil)
        #expect(inviterSees == openerSees)
    }

    @Test("Changing any field of a link breaks its signature")
    func changingAnyFieldOfTheLinkBreaksItsSignature() throws {
        let invite = try fixture.link().invite
        try invite.verify(at: now)
        let stranger = Identity.generate()
        let changes: [(String, (inout OpenInvite) -> Void)] = [
            ("id", { $0.id = UUID() }),
            ("room", { $0.room = RoomID() }),
            ("inviter", { $0.inviter = stranger.id }),
            ("inviterKeys", { $0.inviterKeys = stranger.publicKeys }),
            ("inviter and inviterKeys", { $0.inviter = stranger.id; $0.inviterKeys = stranger.publicKeys }),
            ("issuedAt", { $0.issuedAt = $0.issuedAt.addingTimeInterval(60) }),
            ("expiresAt", { $0.expiresAt = $0.expiresAt.addingTimeInterval(-60) }),
            ("mode", { $0.mode = .firstToOpen }),
            ("claimKey", { $0.claimKey = Data(repeating: 7, count: 32) }),
            ("drop account", { $0.drop = PairLink(account: "_somebody", url: $0.drop.url) }),
            ("drop url", { $0.drop = PairLink(account: $0.drop.account, url: URL(string: "https://www.icloud.com/share/x")!) }),
            ("signature", { $0.signature = Data(repeating: 1, count: 64) }),
        ]
        for (field, change) in changes {
            var changed = invite
            change(&changed)
            #expect(throws: OpenInviteError.badSignature, "a link with its \(field) changed still verified") {
                try changed.verify(at: now)
            }
        }
    }

    @Test("A secret that is not the claim key's fails verification, and makes no claim")
    func aSecretThatIsNotTheClaimKeysFailsVerification() throws {
        let link = try fixture.link()
        #expect(try link.verified(at: now) == link.invite)
        for secret in [try fixture.link().secret, Data(count: 31), Data()] {
            #expect(throws: OpenInviteError.badSignature) {
                try OpenInviteLink(invite: link.invite, secret: secret).verified(at: now)
            }
            #expect(throws: OpenInviteError.badSignature) {
                try OpenClaim.make(for: link.invite, secret: secret, code: try fixture.code())
            }
        }
    }

    @Test("A link past its end is refused")
    func aLinkPastItsEndIsRefused() throws {
        let invite = try fixture.link().invite
        #expect(invite.expiresAt == now.addingTimeInterval(24 * 60 * 60))
        try invite.verify(at: invite.expiresAt.addingTimeInterval(-1))
        #expect(throws: OpenInviteError.ended) { try invite.verify(at: invite.expiresAt) }
        #expect(throws: OpenInviteError.ended) { try invite.verify(at: invite.expiresAt.addingTimeInterval(1)) }
    }

    @Test("A link its inviter signed for more than a day is refused, even on its first second")
    func aLinkClaimingMoreThanADayIsRefused() throws {
        var invite = try fixture.link().invite
        invite.expiresAt = invite.issuedAt.addingTimeInterval(OpenDropRules.lifetime + 1)
        invite.signature = try fixture.inviter.sign(invite.signingPayload)
        #expect(throws: OpenInviteError.ended) { try invite.verify(at: invite.issuedAt) }

        invite.expiresAt = invite.issuedAt.addingTimeInterval(OpenDropRules.lifetime)
        invite.signature = try fixture.inviter.sign(invite.signingPayload)
        try invite.verify(at: invite.issuedAt)
    }

    @Test("An attestation issued for a link ends when the link ends, however late it was opened")
    func theAttestationLifetimeIsTheLinksEnd() throws {
        let link = try fixture.link()
        let lateInTheDay = now.addingTimeInterval(23 * 60 * 60)
        let attestation = try MembershipAttestation.issue(
            joining: link.invite.room, code: try fixture.code(), by: fixture.inviter, at: lateInTheDay,
            lasting: link.invite.lifetime)
        #expect(attestation.expiresAt == link.invite.expiresAt)
        #expect(attestation.hasLapsed(at: link.invite.expiresAt))
    }

    @Test("A claim made for one link does not prove anything for another")
    func aClaimForAnotherInviteFailsItsProof() throws {
        let one = try fixture.link()
        let other = try fixture.link()
        let claim = try OpenClaim.make(for: one.invite, secret: one.secret, code: try fixture.code())
        try claim.verify(for: one.invite)
        #expect(throws: OpenInviteError.badClaim) { try claim.verify(for: other.invite) }

        let renamed = OpenClaim(invite: other.invite.id, code: claim.code, proof: claim.proof)
        #expect(throws: OpenInviteError.badClaim) { try renamed.verify(for: other.invite) }

        let swapped = OpenClaim(invite: one.invite.id, code: try fixture.code(of: Identity.generate()), proof: claim.proof)
        #expect(throws: OpenInviteError.badClaim) { try swapped.verify(for: one.invite) }
        #expect(swapped.hash != claim.hash)
    }

    @Test("A note sealed for one invite or kind does not open as another, nor for anybody else")
    func aNoteSealedForOneInviteOrKindDoesNotOpenAsAnother() throws {
        let invite = UUID()
        let words = Data("a claim".utf8)
        let sealed = try OpenSeal.seal(words, to: fixture.inviter.publicKeys, invite: invite, kind: OpenDropWire.claim)
        #expect(try OpenSeal.open(sealed, with: fixture.inviter, invite: invite, kind: OpenDropWire.claim) == words)

        #expect(throws: CryptoError.openFailed) {
            try OpenSeal.open(sealed, with: fixture.inviter, invite: UUID(), kind: OpenDropWire.claim)
        }
        #expect(throws: CryptoError.openFailed) {
            try OpenSeal.open(sealed, with: fixture.inviter, invite: invite, kind: OpenDropWire.answer)
        }
        #expect(throws: CryptoError.openFailed) {
            try OpenSeal.open(sealed, with: fixture.opener, invite: invite, kind: OpenDropWire.claim)
        }
        #expect(throws: CryptoError.openFailed) {
            try OpenSeal.open(sealed.prefix(31), with: fixture.inviter, invite: invite, kind: OpenDropWire.claim)
        }
        #expect(throws: OpenInviteError.tooLarge(bytes: 16_385, ceiling: 16_384)) {
            try OpenSeal.open(Data(count: 16_385), with: fixture.inviter, invite: invite, kind: OpenDropWire.claim)
        }
    }

    @Test("The largest claim an ordinary app makes seals under the ceiling")
    func theLargestOrdinaryClaimSealsUnderTheCeiling() throws {
        let link = try fixture.link()
        let code = try fixture.code(requires: .strict, pair: OpenInviteFixture.longestPair)
        let claim = try OpenClaim.make(for: link.invite, secret: link.secret, code: code)
        let sealed = try OpenSeal.seal(
            Self.encoded(claim), to: link.invite.inviterKeys, invite: link.invite.id, kind: OpenDropWire.claim)
        let weight = OpenDropRules.weigh(OpenDropNote(name: claim.noteName, kind: OpenDropWire.claim, sealed: sealed))
        print("open claim note weighs \(weight) bytes of \(OpenDropRules.noteByteCeiling)")
        #expect(weight <= OpenDropRules.noteByteCeiling)

        let opened = try OpenSeal.open(sealed, with: fixture.inviter, invite: link.invite.id, kind: OpenDropWire.claim)
        let read = try JSONDecoder().decode(OpenClaim.self, from: opened)
        try read.verify(for: link.invite)
        #expect(read.noteName == claim.noteName)
    }

    @Test("An answer and a reply, each as large as an ordinary app makes, seal under the ceiling")
    func anAnswerAndAReplySealUnderTheCeiling() throws {
        let link = try fixture.link()
        let nonce = JoinCommitment.nonce()
        let code = try fixture.code(nonce: nonce, requires: .strict, pair: OpenInviteFixture.longestPair)
        let claim = try OpenClaim.make(for: link.invite, secret: link.secret, code: code)
        let attestation = try MembershipAttestation.issue(
            joining: link.invite.room, code: code, by: fixture.inviter, at: now, lasting: link.invite.lifetime,
            requiring: .strict)
        let answer = OpenAnswer(
            claim: claim.hash,
            invite: Invite(
                attestation: attestation, pair: try SignedPairLink.sign(OpenInviteFixture.longestPair, by: fixture.inviter),
                opening: nonce))
        let reply = try OpenReply.signed(answering: claim.hash, nonce: nonce, by: fixture.opener)

        let answerSealed = try OpenSeal.seal(
            Self.encoded(answer), to: code.keys, invite: link.invite.id, kind: OpenDropWire.answer)
        let replySealed = try OpenSeal.seal(
            Self.encoded(reply), to: link.invite.inviterKeys, invite: link.invite.id, kind: OpenDropWire.reply)
        let answerWeight = OpenDropRules.weigh(
            OpenDropNote(name: answer.noteName, kind: OpenDropWire.answer, sealed: answerSealed))
        let replyWeight = OpenDropRules.weigh(
            OpenDropNote(name: reply.noteName, kind: OpenDropWire.reply, sealed: replySealed))
        print("open answer note weighs \(answerWeight) bytes, open reply note \(replyWeight)")
        #expect(answerWeight <= OpenDropRules.noteByteCeiling)
        #expect(replyWeight <= OpenDropRules.noteByteCeiling)
        #expect(reply.noteName == claim.noteName)
        #expect(answer.noteName == OpenAnswer.noteName(for: claim.hash))
    }

    @Test("A reply signed by anybody but the claimant, or changed after signing, is refused")
    func aReplySignedByAnyoneButTheClaimantIsRefused() throws {
        let link = try fixture.link()
        let claim = try OpenClaim.make(for: link.invite, secret: link.secret, code: try fixture.code())
        let nonce = JoinCommitment.nonce()
        let honest = try OpenReply.signed(answering: claim.hash, nonce: nonce, by: fixture.opener)
        try honest.verify(by: claim.code.keys)

        let forged = try OpenReply.signed(answering: claim.hash, nonce: nonce, by: Identity.generate())
        let byTheInviter = try OpenReply.signed(answering: claim.hash, nonce: nonce, by: fixture.inviter)
        let renonced = OpenReply(claim: claim.hash, nonce: JoinCommitment.nonce(), signature: honest.signature)
        let stripped = OpenReply(claim: claim.hash, nonce: nil, signature: honest.signature)
        let moved = OpenReply(claim: Data(repeating: 9, count: 32), nonce: nonce, signature: honest.signature)
        for reply in [forged, byTheInviter, renonced, stripped, moved] {
            #expect(throws: OpenInviteError.badReply) { try reply.verify(by: claim.code.keys) }
        }
    }

    static func encoded(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(value)
    }
}
