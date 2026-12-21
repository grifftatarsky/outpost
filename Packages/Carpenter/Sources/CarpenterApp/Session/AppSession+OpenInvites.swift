import CarpenterKit
import Foundation
import os

// MARK: Open links, on the inviter's phone

extension AppSession {
    public func makeOpenInvite(
        in room: RoomID, mode: OpenInvite.Mode, scheme: String, through mailbox: any Mailbox
    ) async throws -> (invite: OpenInvite, link: URL) {
        guard let enrolment else { throw AppSessionError.noIdentity }
        guard roster(of: room).members.contains(enrolment.identity.id) else { throw MembershipError.notAMember }
        guard let drops = mailbox as? any OpenDropMailbox else { throw OpenInviteError.unavailable }
        let pairs = try currentPairs()

        let listed: [OpenDropSummary]
        do { listed = try await drops.ownOpenDrops(in: pairs) } catch { throw OpenInviteError.unavailable }
        let dayAgo = clock.now.addingTimeInterval(-OpenDropRules.lifetime)
        guard listed.count(where: { $0.openedAt > dayAgo }) < OpenDropRules.liveLinksPerPerson else {
            throw OpenInviteError.tooManyLive
        }

        let id = UUID()
        let drop: PairLink
        do { drop = try await drops.makeOpenDrop(for: id, in: pairs) } catch { throw OpenInviteError.unavailable }
        do {
            let issued = try OpenInvite.issue(id, in: room, mode: mode, by: enrolment.identity, at: clock.now, drop: drop)
            let link = try InviteLink.url(opening: OpenInviteLink(invite: issued.invite, secret: issued.secret), scheme: scheme)
            persisted.openInvitesMade.append(OpenInviteMade(invite: issued.invite, secret: issued.secret))
            do {
                try await saveState()
            } catch {
                persisted.openInvitesMade.removeAll { $0.invite.id == id }
                throw error
            }
            return (issued.invite, link)
        } catch {
            try? await drops.deleteOwnOpenDrop(id, in: pairs)
            throw error
        }
    }

    public func openInvites(in room: RoomID) -> [OpenInvite] {
        persisted.openInvitesMade.filter { made in
            guard made.invite.room == room else { return false }
            switch status(of: made) {
            case .waiting, .answered, .comparing, .matched: return true
            case .joined, .refused, .ended, .rescinded, .tripped: return false
            }
        }
        .map(\.invite)
    }

    public func openInviteStatus(_ id: UUID) -> OpenInviteStatus? {
        made(id).map(status(of:))
    }

    public func openInviteLink(_ id: UUID, scheme: String) -> URL? {
        guard let made = made(id), status(of: made) == .waiting else { return nil }
        return try? InviteLink.url(opening: OpenInviteLink(invite: made.invite, secret: made.secret), scheme: scheme)
    }

    public func rescindOpenInvite(_ id: UUID, through mailbox: any Mailbox) async throws {
        guard let drops = mailbox as? any OpenDropMailbox else { throw OpenInviteError.unavailable }
        let pairs = try currentPairs()
        if let made = made(id), !Self.closedStages.contains(made.stage) {
            if let joiner = made.code?.participantID, roster(of: made.invite.room).members.contains(joiner) {
                throw MembershipError.alreadyInTheRoom
            }
            changeMade(id) { $0.stage = .rescinded }
            try await saveState()
        }
        try await takeBack(id)
        try await deleteDrop(id, drops, pairs)
    }

    func requestJoin(_ attestation: MembershipAttestation) async throws {
        try await append(try Payload.joinRequest(attestation), to: attestation.room)
    }

    func made(_ id: UUID) -> OpenInviteMade? {
        persisted.openInvitesMade.first { $0.invite.id == id }
    }

    private func changeMade(_ id: UUID, _ change: (inout OpenInviteMade) -> Void) {
        guard let index = persisted.openInvitesMade.firstIndex(where: { $0.invite.id == id }) else { return }
        change(&persisted.openInvitesMade[index])
    }

    private func status(of made: OpenInviteMade) -> OpenInviteStatus {
        switch made.stage {
        case .refused: return .refused
        case .ended: return .ended
        case .rescinded: return .rescinded
        case .tripped: return .tripped
        case .waiting, .spent, .answered, .read, .comparing, .matched: break
        }
        if let joiner = made.code?.participantID, roster(of: made.invite.room).members.contains(joiner) {
            return .joined(joiner)
        }
        guard clock.now < made.invite.expiresAt else { return .ended }
        switch made.stage {
        case .comparing:
            guard let code = made.code,
                let phrase = made.issued?.attestation.verificationPhrase(opening: made.opening)
            else { return .waiting }
            return .comparing(phrase: phrase, with: code.participantID)
        case .matched:
            return .matched
        case .spent, .answered, .read:
            return made.code.map { .answered($0.participantID) } ?? .waiting
        case .waiting, .refused, .ended, .rescinded, .tripped:
            return .waiting
        }
    }
}

// MARK: Open links, on the opener's phone

extension AppSession {
    public func takeOpenInvite(from url: URL, scheme: String, through mailbox: any Mailbox) async throws -> OpenInvite {
        guard let enrolment else { throw AppSessionError.noIdentity }
        guard let link = InviteLink.readOpen(url, scheme: scheme) else { throw MembershipError.malformedInvite }
        let invite = try link.verified(at: clock.now)
        if let taken = taken(invite.id) { return taken.invite }
        guard invite.inviter != enrolment.identity.id else { throw OpenInviteError.yourOwnLink }
        guard !roomsThisMemberIsIn.contains(invite.room) else { throw MembershipError.alreadyInTheRoom }
        guard let drops = mailbox as? any OpenDropMailbox else { throw OpenInviteError.unavailable }

        await pairUp(through: mailbox)
        guard persisted.codeLink != nil else { throw OpenInviteError.notReady }
        let pairs = try currentPairs()
        do {
            _ = try await drops.readTheirOpenDrop(invite.drop, in: pairs)
        } catch let refused as OpenInviteError {
            throw refused
        } catch {
            throw OpenInviteError.unavailable
        }
        if let taken = taken(invite.id) { return taken.invite }
        guard persisted.codeLink != nil else { throw OpenInviteError.notReady }

        let claim = try OpenClaim.make(for: invite, secret: link.secret, code: try JoinerCode.decoded(from: identityCode()))
        let note = try Self.claimNote(claim, for: invite)
        persisted.openInvitesTaken.append(OpenInviteTaken(invite: invite, claim: claim))
        do {
            try await saveState()
        } catch {
            persisted.openInvitesTaken.removeAll { $0.invite.id == invite.id }
            throw error
        }
        do {
            try await drops.writeTheirOpenDrop(note, to: invite.drop, in: pairs)
        } catch let refused as OpenInviteError {
            persisted.openInvitesTaken.removeAll { $0.invite.id == invite.id }
            await persistOrReport("an open link given up") { try await saveState() }
            throw refused
        } catch {
            Diagnostics.sync.error(
                "open link: the claim was not written; the next round writes it: \(String(describing: error), privacy: .public)")
        }
        return invite
    }

    public func takenOpenInviteStatus(_ id: UUID) -> TakenOpenInviteStatus? {
        guard let taken = taken(id) else { return nil }
        switch taken.stage {
        case .refused: return .refused
        case .gone: return .gone
        case .ended: return .ended
        case .claimed, .answered, .replied, .matched: break
        }
        if roomsThisMemberIsIn.contains(taken.invite.room) { return .joined }
        guard clock.now < taken.invite.expiresAt else { return .ended }
        switch taken.stage {
        case .claimed:
            return .waiting
        case .answered, .replied:
            guard taken.invite.mode == .compareFirst else { return .joining }
            return taken.answer.flatMap { phrase(for: $0.attestation) }.map { .comparing(phrase: $0) } ?? .waiting
        case .matched, .refused, .gone, .ended:
            return .joining
        }
    }

    func taken(_ id: UUID) -> OpenInviteTaken? {
        persisted.openInvitesTaken.first { $0.invite.id == id }
    }

    private func changeTaken(_ id: UUID, _ change: (inout OpenInviteTaken) -> Void) {
        guard let index = persisted.openInvitesTaken.firstIndex(where: { $0.invite.id == id }) else { return }
        change(&persisted.openInvitesTaken[index])
    }

    private static func claimNote(_ claim: OpenClaim, for invite: OpenInvite) throws -> OpenDropNote {
        OpenDropNote(
            name: claim.noteName, kind: OpenDropWire.claim,
            sealed: try OpenSeal.seal(
                try noteEncoder.encode(claim), to: invite.inviterKeys, invite: invite.id, kind: OpenDropWire.claim))
    }

    static var noteEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return encoder
    }
}

// MARK: The compare, on either phone

extension AppSession {
    public func confirmOpenInviteMatch(_ id: UUID, through mailbox: any Mailbox) async throws {
        if let made = made(id) {
            try await confirmAsInviter(made)
        } else if let taken = taken(id) {
            try await confirmAsOpener(taken)
        } else {
            throw OpenInviteError.notComparing
        }
    }

    public func refuseOpenInviteMatch(_ id: UUID) async throws {
        if let made = made(id), made.invite.mode == .compareFirst, made.stage == .comparing {
            changeMade(id) { $0.stage = .refused }
        } else if let taken = taken(id), taken.invite.mode == .compareFirst,
            taken.stage == .answered || taken.stage == .replied
        {
            changeTaken(id) { $0.stage = .refused }
        } else {
            throw OpenInviteError.notComparing
        }
        try await saveState()
    }

    private func confirmAsInviter(_ made: OpenInviteMade) async throws {
        let id = made.invite.id
        switch made.stage {
        case .rescinded: throw OpenInviteError.rescinded
        case .ended, .tripped: throw OpenInviteError.ended
        case .matched: return
        case .waiting, .spent, .answered, .read, .comparing, .refused: break
        }
        guard made.invite.mode == .compareFirst, made.stage == .comparing, let attestation = made.issued?.attestation else {
            throw OpenInviteError.notComparing
        }
        guard clock.now < made.invite.expiresAt, !attestation.hasLapsed(at: clock.now) else { throw OpenInviteError.ended }
        changeMade(id) { $0.stage = .matched }
        do {
            try await requestJoin(attestation)
        } catch {
            if self.made(id)?.stage == .matched { changeMade(id) { $0.stage = .comparing } }
            throw error
        }
        guard self.made(id)?.stage == .matched else {
            try await takeBack(id)
            throw OpenInviteError.rescinded
        }
        await persistOrReport("an open link's match") { try await saveState() }
    }

    private func confirmAsOpener(_ taken: OpenInviteTaken) async throws {
        let id = taken.invite.id
        switch taken.stage {
        case .gone: throw OpenInviteError.gone
        case .ended: throw OpenInviteError.ended
        case .matched: return
        case .claimed, .answered, .replied, .refused: break
        }
        guard taken.invite.mode == .compareFirst, taken.stage == .replied, let answer = taken.answer else {
            throw OpenInviteError.notComparing
        }
        guard clock.now < taken.invite.expiresAt else { throw OpenInviteError.ended }
        changeTaken(id) { $0.stage = .matched }
        do {
            try await redeem(inviteCode: try answer.encoded())
        } catch {
            changeTaken(id) { $0.stage = .replied }
            throw error
        }
        await persistOrReport("an open link's match") { try await saveState() }
    }
}

// MARK: What every round does for open links

extension AppSession {
    func settleOpenInvites(through mailbox: any Mailbox) async {
        if let settlingOpenInvites { return await settlingOpenInvites.value }
        let task = Task { await settleOpenInvitesOnce(through: mailbox) }
        settlingOpenInvites = task
        await task.value
        settlingOpenInvites = nil
    }

    private func settleOpenInvitesOnce(through mailbox: any Mailbox) async {
        guard let drops = mailbox as? any OpenDropMailbox, let pairs = pairs() else { return }
        let made = persisted.openInvitesMade.map(\.invite.id)
        let taken = persisted.openInvitesTaken.map(\.invite.id)

        if let listed = try? await drops.ownOpenDrops(in: pairs) {
            let standing = Set(listed.map(\.invite))
            for id in made { await settleMade(id, standing: standing.contains(id), through: mailbox, drops, pairs) }
            await deleteExpiredDrops(listed, drops, pairs)
        }
        for id in taken { await settleTaken(id, drops, pairs) }
    }

    private func deleteExpiredDrops(_ listed: [OpenDropSummary], _ drops: any OpenDropMailbox, _ pairs: Pairs) async {
        let now = clock.now
        for drop in listed where drop.openedAt.addingTimeInterval(OpenDropRules.lifetime + OpenDropRules.expiryGrace) <= now {
            try? await drops.deleteOwnOpenDrop(drop.invite, in: pairs)
        }
    }

    func takeBackWhatClosedOpenInvitesAnswered() async {
        for id in persisted.openInvitesMade.map(\.invite.id) {
            do {
                try await takeBack(id)
            } catch {
                Diagnostics.sync.error(
                    "open link: could not take back the invitation a closed link answered with; the next round tries again: \(String(describing: error), privacy: .public)")
            }
        }
    }

    private func settleMade(
        _ id: UUID, standing: Bool, through mailbox: any Mailbox, _ drops: any OpenDropMailbox, _ pairs: Pairs
    ) async {
        guard let made = made(id) else { return }
        guard [.waiting, .spent, .answered].contains(made.stage) else {
            if standing { try? await drops.deleteOwnOpenDrop(id, in: pairs) }
            return
        }
        guard standing else {
            return await close(id, as: clock.now >= made.invite.expiresAt ? .ended : .rescinded, drops, pairs)
        }
        guard clock.now < made.invite.expiresAt else { return await close(id, as: .ended, drops, pairs) }
        if let joiner = made.code?.participantID, roster(of: made.invite.room).members.contains(joiner) {
            return await finish(id, at: .read, drops, pairs)
        }
        if made.stage == .spent, made.issued == nil { return await close(id, as: .ended, drops, pairs) }

        guard let notes = try? await drops.readOwnOpenDrop(id, in: pairs) else { return }
        guard notes.count <= OpenDropRules.tripNotes,
            notes.reduce(0, { $0 + OpenDropRules.weigh($1) }) <= OpenDropRules.tripBytes
        else { return await close(id, as: .tripped, drops, pairs) }

        let kept = notesToKeep(notes, for: id)
        let keptNames = Set(kept.map(\.name))
        let removing = Set(notes.map(\.name)).subtracting(keptNames)
        if !removing.isEmpty { try? await drops.sweepOwnOpenDrop(id, removing: removing, in: pairs) }

        if self.made(id)?.stage == .waiting {
            guard await spend(id, onTheFirstOf: kept) else { return }
        }
        if self.made(id)?.stage == .spent { await answer(id, through: mailbox, drops, pairs) }
        if self.made(id)?.stage == .answered {
            await readReply(id, in: notes.filter { keptNames.contains($0.name) }, drops, pairs)
        }
    }

    private func notesToKeep(_ notes: [OpenDropNote], for id: UUID) -> [(name: String, claim: OpenClaim?)] {
        guard let made = made(id) else { return [] }
        if let taken = made.claim {
            let answer = OpenAnswer.noteName(for: taken)
            return notes.compactMap { note in
                guard OpenDropRules.weigh(note) <= OpenDropRules.noteByteCeiling else { return nil }
                if note.name == OpenClaim.noteName(for: taken), [OpenDropWire.claim, OpenDropWire.reply].contains(note.kind) {
                    return (note.name, nil)
                }
                if note.name == answer, note.kind == OpenDropWire.answer { return (note.name, nil) }
                return nil
            }
        }
        return notes.compactMap { note in wellFormedClaim(note, for: made.invite).map { (note.name, $0) } }
    }

    private func wellFormedClaim(_ note: OpenDropNote, for invite: OpenInvite) -> OpenClaim? {
        guard let identity = enrolment?.identity, note.kind == OpenDropWire.claim,
            note.name.hasPrefix(OpenDropWire.claim + "-"),
            OpenDropRules.weigh(note) <= OpenDropRules.noteByteCeiling,
            let opened = try? OpenSeal.open(note.sealed, with: identity, invite: invite.id, kind: OpenDropWire.claim),
            let claim = try? JSONDecoder().decode(OpenClaim.self, from: opened),
            (try? claim.verify(for: invite)) != nil,
            claim.noteName == note.name,
            claim.code.participantID != identity.id,
            !roster(of: invite.room).members.contains(claim.code.participantID)
        else { return nil }
        return claim
    }

    private func spend(_ id: UUID, onTheFirstOf kept: [(name: String, claim: OpenClaim?)]) async -> Bool {
        guard let first = kept.compactMap(\.claim).min(by: { $0.noteName < $1.noteName }) else { return false }
        changeMade(id) {
            $0.stage = .spent
            $0.claim = first.hash
            $0.code = first.code
        }
        return await keep("an open link's spent mark")
    }

    private func answer(_ id: UUID, through mailbox: any Mailbox, _ drops: any OpenDropMailbox, _ pairs: Pairs) async {
        guard let made = made(id), let code = made.code, let claim = made.claim else { return }
        let issued: Invite
        if let already = made.issued {
            issued = already
        } else {
            do {
                issued = try await issue(made.invite, to: code, through: mailbox)
            } catch {
                Diagnostics.sync.error(
                    "open link: could not answer the claim it took; the link is dead: \(String(describing: error), privacy: .public)")
                return
            }
            changeMade(id) { $0.issued = issued }
            guard await keep("the invite an open link answered with") else { return }
        }
        do {
            let answer = OpenAnswer(claim: claim, invite: issued)
            let sealed = try OpenSeal.seal(
                try Self.noteEncoder.encode(answer), to: code.keys, invite: id, kind: OpenDropWire.answer)
            try await drops.writeOwnOpenDrop(
                OpenDropNote(name: answer.noteName, kind: OpenDropWire.answer, sealed: sealed), to: id, in: pairs)
        } catch {
            Diagnostics.sync.error(
                "open link: the answer was not written; the next round writes it: \(String(describing: error), privacy: .public)")
            return
        }
        changeMade(id) { $0.stage = .answered }
        _ = await keep("an open link's answer")
    }

    private func issue(_ invite: OpenInvite, to code: JoinerCode, through mailbox: any Mailbox) async throws -> Invite {
        switch invite.mode {
        case .firstToOpen:
            return try await self.invite(
                joinerCode: try code.encoded(), joining: invite.room, through: mailbox, lasting: invite.lifetime)
        case .compareFirst:
            guard let enrolment else { throw AppSessionError.noIdentity }
            let attestation = try MembershipAttestation.issue(
                joining: invite.room, code: code, by: enrolment.identity, at: clock.now, lasting: invite.lifetime,
                requiring: phraseLengthThisMemberRequires)
            return Invite(attestation: attestation, pair: try await offerOurSpace(to: code, through: mailbox))
        }
    }

    private func readReply(_ id: UUID, in notes: [OpenDropNote], _ drops: any OpenDropMailbox, _ pairs: Pairs) async {
        guard let identity = enrolment?.identity, let made = made(id), let claim = made.claim, let code = made.code,
            let attestation = made.issued?.attestation,
            let note = notes.first(where: { $0.name == OpenClaim.noteName(for: claim) && $0.kind == OpenDropWire.reply }),
            let opened = try? OpenSeal.open(note.sealed, with: identity, invite: id, kind: OpenDropWire.reply),
            let reply = try? JSONDecoder().decode(OpenReply.self, from: opened),
            reply.claim == claim, (try? reply.verify(by: code.keys)) != nil
        else { return }

        switch made.invite.mode {
        case .firstToOpen:
            await finish(id, at: .read, drops, pairs)
        case .compareFirst:
            guard let nonce = reply.nonce, JoinCommitment.opens(nonce, attestation.joinerCommitment) else { return }
            changeMade(id) { $0.opening = nonce }
            await finish(id, at: .comparing, drops, pairs)
        }
    }

    private func finish(_ id: UUID, at stage: OpenInviteMade.Stage, _ drops: any OpenDropMailbox, _ pairs: Pairs) async {
        changeMade(id) { $0.stage = stage }
        guard await keep("an open link that was answered") else { return }
        try? await drops.deleteOwnOpenDrop(id, in: pairs)
    }

    private func close(_ id: UUID, as stage: OpenInviteMade.Stage, _ drops: any OpenDropMailbox, _ pairs: Pairs) async {
        changeMade(id) { $0.stage = stage }
        let kept = await keep("an open link's end")
        do {
            try await takeBack(id)
        } catch {
            Diagnostics.sync.error(
                "open link: could not take back the invitation it answered with; the next round tries again: \(String(describing: error), privacy: .public)")
        }
        guard kept else { return }
        try? await drops.deleteOwnOpenDrop(id, in: pairs)
    }

    private static let closedStages: Set<OpenInviteMade.Stage> = [.refused, .ended, .rescinded, .tripped]

    private func takeBack(_ id: UUID) async throws {
        guard let made = made(id), owesTakingBack(made), let attestation = appendedAttestation(of: made) else { return }
        try await rescind(attestation)
    }

    private func owesTakingBack(_ made: OpenInviteMade) -> Bool {
        switch made.stage {
        case .rescinded, .tripped: true
        case .ended, .refused: clock.now < made.invite.expiresAt
        case .waiting, .spent, .answered, .read, .comparing, .matched: false
        }
    }

    private func deleteDrop(_ id: UUID, _ drops: any OpenDropMailbox, _ pairs: Pairs) async throws {
        do {
            try await drops.deleteOwnOpenDrop(id, in: pairs)
        } catch OpenInviteError.gone {
            return
        }
    }

    private func appendedAttestation(of made: OpenInviteMade) -> MembershipAttestation? {
        guard let me = enrolment?.identity.id, let code = made.code else { return nil }
        let roster = roster(of: made.invite.room)
        guard let request = roster.requests[code.participantID], request.inviter == me,
            request.joinerCommitment == code.commitment, roster.isOpen(request),
            !roster.members.contains(code.participantID)
        else { return nil }
        return request
    }

    private func keep(_ what: String) async -> Bool {
        var kept = false
        await persistOrReport(what) {
            try await saveState()
            kept = true
        }
        return kept
    }

    private func settleTaken(_ id: UUID, _ drops: any OpenDropMailbox, _ pairs: Pairs) async {
        guard let taken = taken(id) else { return }
        switch taken.stage {
        case .claimed, .answered:
            break
        case .replied:
            if taken.invite.mode == .firstToOpen { await redeemTaken(id) }
            return
        case .matched, .refused, .gone, .ended:
            return
        }
        guard clock.now < taken.invite.expiresAt else {
            changeTaken(id) { $0.stage = .ended }
            _ = await keep("an open link that ended")
            try? await drops.leaveTheirOpenDrop(taken.invite.drop, in: pairs)
            return
        }

        let notes: [OpenDropNote]
        do {
            notes = try await drops.readTheirOpenDrop(taken.invite.drop, in: pairs)
        } catch OpenInviteError.gone {
            changeTaken(id) { $0.stage = .gone }
            _ = await keep("an open link that is gone")
            return
        } catch {
            return
        }

        if self.taken(id)?.stage == .claimed {
            if let answer = answer(in: notes, for: taken) {
                changeTaken(id) {
                    $0.answer = answer
                    $0.stage = .answered
                }
                guard await keep("the answer to an open link") else { return }
            } else if !notes.contains(where: { $0.name == taken.claim.noteName }), !Self.holdsAnAnswer(notes) {
                if let note = try? Self.claimNote(taken.claim, for: taken.invite) {
                    try? await drops.writeTheirOpenDrop(note, to: taken.invite.drop, in: pairs)
                }
                return
            }
        }
        if self.taken(id)?.stage == .answered { await reply(id, drops, pairs) }
    }

    private static func holdsAnAnswer(_ notes: [OpenDropNote]) -> Bool {
        notes.contains { $0.kind == OpenDropWire.answer && $0.name.hasPrefix(OpenDropWire.answer + "-") }
    }

    private func answer(in notes: [OpenDropNote], for taken: OpenInviteTaken) -> Invite? {
        guard let identity = enrolment?.identity,
            let note = notes.first(where: {
                $0.name == OpenAnswer.noteName(for: taken.claim.hash) && $0.kind == OpenDropWire.answer
            }),
            let opened = try? OpenSeal.open(note.sealed, with: identity, invite: taken.invite.id, kind: OpenDropWire.answer),
            let answer = try? JSONDecoder().decode(OpenAnswer.self, from: opened),
            answer.claim == taken.claim.hash,
            let invite = (try? answer.invite.encoded()).flatMap(inspect(inviteCode:)),
            invite.attestation.inviterKeys == taken.invite.inviterKeys,
            invite.attestation.inviter == taken.invite.inviter,
            invite.attestation.room == taken.invite.room,
            invite.attestation.joinerCommitment == taken.claim.code.commitment,
            invite.attestation.expiresAt <= taken.invite.expiresAt
        else { return nil }
        return invite
    }

    private func reply(_ id: UUID, _ drops: any OpenDropMailbox, _ pairs: Pairs) async {
        guard let identity = enrolment?.identity, let taken = taken(id) else { return }
        let nonce = taken.invite.mode == .compareFirst ? nonce(opening: taken.claim.code.commitment) : nil
        do {
            let reply = try OpenReply.signed(answering: taken.claim.hash, nonce: nonce, by: identity)
            let sealed = try OpenSeal.seal(
                try Self.noteEncoder.encode(reply), to: taken.invite.inviterKeys, invite: id, kind: OpenDropWire.reply)
            try await drops.writeTheirOpenDrop(
                OpenDropNote(name: reply.noteName, kind: OpenDropWire.reply, sealed: sealed), to: taken.invite.drop,
                in: pairs)
        } catch {
            Diagnostics.sync.error(
                "open link: the reply was not written; the next round writes it: \(String(describing: error), privacy: .public)")
            return
        }
        changeTaken(id) { $0.stage = .replied }
        guard await keep("an open link's reply") else { return }
        try? await drops.leaveTheirOpenDrop(taken.invite.drop, in: pairs)
        if taken.invite.mode == .firstToOpen { await redeemTaken(id) }
    }

    private func redeemTaken(_ id: UUID) async {
        guard let taken = taken(id), taken.stage == .replied, let answer = taken.answer,
            let code = try? answer.encoded()
        else { return }
        do {
            try await redeem(inviteCode: code)
        } catch {
            Diagnostics.sync.error(
                "open link: could not take the invite it was answered with: \(String(describing: error), privacy: .public)")
            return
        }
        changeTaken(id) { $0.stage = .matched }
        _ = await keep("an open link that was taken")
    }
}
