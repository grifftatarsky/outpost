import CarpenterKit
import Foundation
import os

// MARK: Open links, on the inviter's phone

extension AppSession {
    public func makeOpenInvite(
        in room: RoomID, mode: OpenInvite.Mode, scheme: String, through mailbox: any Mailbox
    ) async throws -> (invite: OpenInvite, link: URL) {
        await whenItMayWrite?()
        guard let enrolment else { throw AppSessionError.noIdentity }
        guard roster(of: room).members.contains(enrolment.identity.id) else { throw MembershipError.notAMember }
        guard let drops = mailbox as? any OpenDropMailbox else { throw OpenInviteError.unavailable }
        let pairs = try currentPairs()

        let listed: [OpenDropSummary]
        do {
            listed = try await drops.ownOpenDrops(in: pairs)
        } catch {
            reportOpenLink("a link was not made, because the links already made could not be listed", error)
            throw error is MailboxFailure ? error : OpenInviteError.unavailable
        }
        let dayAgo = clock.now.addingTimeInterval(-OpenDropRules.lifetime)
        guard listed.count(where: { $0.openedAt > dayAgo }) < OpenDropRules.liveLinksPerPerson else {
            throw OpenInviteError.tooManyLive
        }

        let id = UUID()
        let drop: PairLink
        do {
            drop = try await drops.makeOpenDrop(for: id, in: pairs)
        } catch {
            reportOpenLink("a link was not made, because its drop was not", error)
            throw error is MailboxFailure ? error : OpenInviteError.unavailable
        }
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
        await whenItMayWrite?()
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

    public var openInviteOutcomes: [UUID: OpenInviteStatus] {
        Dictionary(persisted.openInvitesMade.map { ($0.invite.id, status(of: $0)) }, uniquingKeysWith: { $1 })
    }

    public func openInviteClaimed(_ id: UUID) -> Date? { made(id)?.claimedAt }

    public func openInviteRoom(_ id: UUID) -> RoomID? { made(id)?.invite.room }

    public var peopleBesideLiveOpenInvites: Set<ParticipantID> {
        let rooms = Set(
            persisted.openInvitesMade.filter { [.waiting, .spent, .answered].contains($0.stage) && clock.now < $0.invite.expiresAt }
                .map(\.invite.room))
        let people = rooms.reduce(into: Set<ParticipantID>()) { $0.formUnion(roster(of: $1).members) }
        return people.filter { $0 != enrolment?.identity.id }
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
        await whenItMayWrite?()
        guard let enrolment else { throw AppSessionError.noIdentity }
        guard let link = InviteLink.readOpen(url, scheme: scheme) else { throw MembershipError.malformedInvite }
        let invite = try link.verified(at: clock.now)
        if let taken = taken(invite.id) { return taken.invite }
        guard invite.inviter != enrolment.identity.id else { throw OpenInviteError.yourOwnLink }
        guard !roomsThisMemberIsIn.contains(invite.room) else { throw MembershipError.alreadyInTheRoom }
        guard let drops = mailbox as? any OpenDropMailbox else { throw OpenInviteError.unavailable }

        await pairUp(through: mailbox)
        if spaceOffered(to: invite.inviter) == nil, codeSpaceIsOfferedInALink {
            persisted.codeLink = nil
            await pairUp(through: mailbox)
        }
        guard persisted.codeLink != nil else { throw OpenInviteError.notReady }
        let pairs = try currentPairs()
        do {
            let notes = try await drops.readTheirOpenDrop(invite.drop, in: pairs)
            guard !Self.holdsAnAnswer(notes) else { throw OpenInviteError.gone }
        } catch let refused as OpenInviteError {
            throw refused
        } catch {
            reportOpenLink("a link's drop could not be read before claiming it", error)
            throw OpenInviteError.unavailable
        }
        if let taken = taken(invite.id) { return taken.invite }
        let space = spaceOffered(to: invite.inviter) ?? (codeSpaceIsOfferedInALink ? nil : persisted.codeLink)
        guard let space else { throw OpenInviteError.notReady }

        let code = try JoinerCode.decoded(from: identityCode(offering: space))
        let claim = try OpenClaim.make(
            for: invite, secret: link.secret, code: code, ahead: consentAhead(of: invite, offering: code))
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
            changeTaken(invite.id) { $0.claimLanded = true }
            _ = await keep("an open link's claim that landed")
        } catch let refused as OpenInviteError {
            persisted.openInvitesTaken.removeAll { $0.invite.id == invite.id }
            await persistOrReport("an open link given up") { try await saveState() }
            reportOpenLink("the claim was refused, so the link was let go", refused)
            throw refused
        } catch {
            reportOpenLink("the claim was not written; the next round writes it", error)
        }
        return invite
    }

    private func consentAhead(of invite: OpenInvite, offering code: JoinerCode) -> OpenClaimAhead? {
        guard invite.mode == .firstToOpen, let enrolment,
            let devices = replica.registry(for: enrolment.identity.id)?.chain(vouchingFor: enrolment.device.id),
            let consent = try? JoinConsent.signed(
                joining: invite.room, invitedBy: invite.inviter, committingTo: code.commitment,
                until: invite.expiresAt, by: enrolment.identity)
        else { return nil }
        let ahead = OpenClaimAhead(consent: consent, devices: devices)
        let weight = (try? Self.noteEncoder.encode(ahead))?.count ?? .max
        return weight <= OpenDropRules.claimByteCeiling - OpenDropRules.noteByteCeiling ? ahead : nil
    }

    public func takenOpenInviteStatus(_ id: UUID) -> TakenOpenInviteStatus? {
        guard let taken = taken(id) else { return nil }
        switch taken.stage {
        case .refused: return roomsThisMemberIsIn.contains(taken.invite.room) ? .joined : .refused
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

    public func takenOpenInvite(_ id: UUID) -> OpenInvite? { taken(id)?.invite }

    public var awaitsAnOpenLink: Bool {
        persisted.openInvitesTaken.contains { taken in
            guard clock.now < taken.invite.expiresAt, taken.gotIn != true,
                !roomsThisMemberIsIn.contains(taken.invite.room)
            else { return false }
            switch taken.stage {
            case .claimed, .answered, .replied, .matched: return true
            case .refused, .gone, .ended: return false
            }
        }
    }

    public var anOpenLinkIsUnderWay: Bool {
        let now = clock.now
        let making = persisted.openInvitesMade.contains { made in
            guard now < made.invite.expiresAt, made.letIn != true, let joiner = made.code?.participantID,
                !roster(of: made.invite.room).members.contains(joiner)
            else { return false }
            switch made.stage {
            case .spent, .answered: return true
            case .read: return made.invite.mode == .firstToOpen
            case .waiting, .comparing, .matched, .refused, .ended, .rescinded, .tripped: return false
            }
        }
        let taking = persisted.openInvitesTaken.contains { taken in
            guard now < taken.invite.expiresAt, taken.gotIn != true,
                !roomsThisMemberIsIn.contains(taken.invite.room)
            else { return false }
            switch taken.stage {
            case .answered, .matched: return true
            case .replied: return taken.invite.mode == .firstToOpen
            case .claimed, .refused, .gone, .ended: return false
            }
        }
        return making || taking
    }

    func taken(_ id: UUID) -> OpenInviteTaken? {
        persisted.openInvitesTaken.first { $0.invite.id == id }
    }

    private func changeTaken(_ id: UUID, _ change: (inout OpenInviteTaken) -> Void) {
        guard let index = persisted.openInvitesTaken.firstIndex(where: { $0.invite.id == id }) else { return }
        change(&persisted.openInvitesTaken[index])
    }

    private func spaceOffered(to inviter: ParticipantID) -> SignedPairLink? {
        persisted.openInvitesTaken.lazy.filter { $0.invite.inviter == inviter }.compactMap(\.claim.code.pair).first
    }

    private var codeSpaceIsOfferedInALink: Bool {
        guard let space = persisted.codeLink?.link.url else { return false }
        return persisted.openInvitesTaken.contains { $0.claim.code.verifiedPair?.url == space }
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
        await whenItMayWrite?()
        if let made = made(id) {
            try await confirmAsInviter(made)
        } else if let taken = taken(id) {
            try await confirmAsOpener(taken)
        } else {
            throw OpenInviteError.notComparing
        }
    }

    public func refuseOpenInviteMatch(_ id: UUID) async throws {
        await whenItMayWrite?()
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
            try await redeem(inviteCode: try answer.encoded(), offering: taken.claim.code.verifiedPair)
        } catch {
            changeTaken(id) { $0.stage = .replied }
            throw error
        }
        await persistOrReport("an open link's match") { try await saveState() }
    }
}

// MARK: What every round does for open links

extension AppSession {
    enum OpenInviteSide { case made, taken }

    func settleOpenInvites(_ side: OpenInviteSide, through mailbox: any Mailbox) async {
        if let settling = settlingOpenInvites[side] { return await settling.value }
        let task = Task {
            switch side {
            case .made: await settleOpenInvitesMade(through: mailbox)
            case .taken: await settleOpenInvitesTaken(through: mailbox)
            }
        }
        settlingOpenInvites[side] = task
        await task.value
        settlingOpenInvites[side] = nil
    }

    private func settleOpenInvitesTaken(through mailbox: any Mailbox) async {
        noteWhoGotIn()
        guard let drops = mailbox as? any OpenDropMailbox, let pairs = pairs() else { return }
        for id in persisted.openInvitesTaken.map(\.invite.id) { await settleTaken(id, drops, pairs) }
    }

    private func settleOpenInvitesMade(through mailbox: any Mailbox) async {
        noteWhoGotIn()
        guard let drops = mailbox as? any OpenDropMailbox, let pairs = pairs() else { return }
        let made = persisted.openInvitesMade.map(\.invite.id)
        do {
            let listed = try await drops.ownOpenDrops(in: pairs)
            let standing = Set(listed.map(\.invite))
            for id in made { await settleMade(id, listed: standing.contains(id), through: mailbox, drops, pairs) }
            await deleteExpiredDrops(listed, drops, pairs)
        } catch {
            reportOpenLink("the links this person made could not be listed", error)
        }
    }

    private func noteWhoGotIn() {
        for made in persisted.openInvitesMade where made.letIn != true {
            guard let joiner = made.code?.participantID, roster(of: made.invite.room).members.contains(joiner) else { continue }
            changeMade(made.invite.id) { $0.letIn = true }
        }
        for taken in persisted.openInvitesTaken
        where taken.gotIn != true && roomsThisMemberIsIn.contains(taken.invite.room) {
            changeTaken(taken.invite.id) { $0.gotIn = true }
        }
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
                reportOpenLink("could not take back the invitation a closed link answered with; the next round tries again", error)
            }
        }
    }

    private func settleMade(
        _ id: UUID, listed: Bool, through mailbox: any Mailbox, _ drops: any OpenDropMailbox, _ pairs: Pairs
    ) async {
        guard let made = made(id) else { return }
        let isBeingCompared = isBeingCompared(made)
        guard isBeingCompared || [.waiting, .spent, .answered].contains(made.stage) else {
            if listed { try? await drops.deleteOwnOpenDrop(id, in: pairs) }
            return
        }
        let mayStillAnswer = clock.now < made.invite.expiresAt
        if isBeingCompared {
            guard mayStillAnswer else {
                if listed { try? await drops.deleteOwnOpenDrop(id, in: pairs) }
                return
            }
            if let joiner = made.code?.participantID, roster(of: made.invite.room).members.contains(joiner) {
                guard hasCollectedEverything(joiner) else { return }
                changeMade(id) { $0.staysOpen = nil }
                return await finish(id, at: made.stage, drops, pairs)
            }
        } else if let joiner = made.code?.participantID, roster(of: made.invite.room).members.contains(joiner) {
            guard mayStillAnswer, waitsToBeRead(made) else { return await finish(id, at: .read, drops, pairs) }
        } else {
            guard mayStillAnswer else { return await close(id, as: .ended, drops, pairs) }
            guard made.letIn != true else { return await finish(id, at: .read, drops, pairs) }
        }

        let notes: [OpenDropNote]
        do {
            notes = try await drops.readOwnOpenDrop(id, in: pairs)
        } catch OpenInviteError.gone {
            if waitsToBeRead(made), let joiner = made.code?.participantID { await showOut(joiner, of: made.invite.room) }
            return await close(id, as: .rescinded, drops, pairs)
        } catch {
            return reportOpenLink("a link's drop could not be read by the person who made it", error)
        }
        guard notes.count <= OpenDropRules.tripNotes,
            notes.reduce(0, { $0 + OpenDropRules.weigh($1) }) <= OpenDropRules.tripBytes
        else {
            guard made.letIn != true else { return await finish(id, at: .read, drops, pairs) }
            return await close(id, as: .tripped, drops, pairs)
        }

        let kept = notesToKeep(notes, for: id)
        let keptNames = Set(kept.map(\.name))
        let removing = Set(notes.map(\.name)).subtracting(keptNames)
        if !removing.isEmpty { try? await drops.sweepOwnOpenDrop(id, removing: removing, in: pairs) }

        if self.made(id)?.stage == .waiting {
            guard await spend(id, onTheFirstOf: kept) else { return }
        }
        if self.made(id)?.stage == .spent { await answer(id, through: mailbox, drops, pairs) }
        if let made = self.made(id), made.stage == .answered || self.isBeingCompared(made) {
            await readReply(id, in: notes.filter { keptNames.contains($0.name) }, drops, pairs)
        }
    }

    private func isBeingCompared(_ made: OpenInviteMade) -> Bool {
        made.staysOpen == true && [.comparing, .matched].contains(made.stage)
    }

    private func waitsToBeRead(_ made: OpenInviteMade) -> Bool {
        guard made.lettingIn == true, let attestation = made.issued?.attestation else { return false }
        let roster = roster(of: made.invite.room)
        return roster.requests[attestation.joiner]?.signature == attestation.signature && !roster.hasOpened(attestation)
    }

    private func showOut(_ joiner: ParticipantID, of room: RoomID) async {
        do {
            try await remove(joiner, from: room)
        } catch {
            reportOpenLink("a link taken back on another device let somebody in, and they could not be removed", error)
        }
    }

    private typealias KeptNote = (name: String, claim: OpenClaim?, storedAt: Date)

    private func notesToKeep(_ notes: [OpenDropNote], for id: UUID) -> [KeptNote] {
        guard let made = made(id) else { return [] }
        if let taken = made.claim {
            let answer = OpenAnswer.noteName(for: taken)
            return notes.compactMap { note in
                guard OpenDropRules.weigh(note) <= OpenDropRules.ceiling(for: note.kind) else { return nil }
                if note.name == OpenClaim.noteName(for: taken), [OpenDropWire.claim, OpenDropWire.reply].contains(note.kind) {
                    return (note.name, nil, note.storedAt)
                }
                if note.name == answer, note.kind == OpenDropWire.answer { return (note.name, nil, note.storedAt) }
                return nil
            }
        }
        return notes.compactMap { note in wellFormedClaim(note, for: made.invite).map { (note.name, $0, note.storedAt) } }
    }

    private func wellFormedClaim(_ note: OpenDropNote, for invite: OpenInvite) -> OpenClaim? {
        guard let identity = enrolment?.identity, note.kind == OpenDropWire.claim,
            note.name.hasPrefix(OpenDropWire.claim + "-"),
            OpenDropRules.weigh(note) <= OpenDropRules.claimByteCeiling,
            let opened = try? OpenSeal.open(note.sealed, with: identity, invite: invite.id, kind: OpenDropWire.claim),
            let claim = try? JSONDecoder().decode(OpenClaim.self, from: opened),
            (try? claim.verify(for: invite)) != nil,
            claim.noteName == note.name,
            claim.code.participantID != identity.id,
            !roster(of: invite.room).members.contains(claim.code.participantID)
        else { return nil }
        return claim
    }

    private func spend(_ id: UUID, onTheFirstOf kept: [KeptNote]) async -> Bool {
        guard let made = made(id), let first = kept.min(by: { $0.name < $1.name }), let claim = first.claim else { return false }
        changeMade(id) {
            $0.stage = .spent
            $0.claim = claim.hash
            $0.code = claim.code
            $0.ahead = claim.ahead.flatMap { $0.fits(made.invite, for: claim.code) ? $0 : nil }
            $0.claimedAt = first.storedAt
        }
        return await keep("an open link's spent mark")
    }

    private func answer(_ id: UUID, through mailbox: any Mailbox, _ drops: any OpenDropMailbox, _ pairs: Pairs) async {
        guard let made = made(id), let code = made.code, let claim = made.claim else { return }
        let issued: Invite
        if let already = made.issued {
            issued = already
        } else {
            guard await keep("an open link's spent mark"), isAnswering(id) else { return }
            do {
                issued = try await issue(made.invite, to: code, through: mailbox)
            } catch OpenInviteError.rescinded {
                return
            } catch let refused as MembershipError where isAnswering(id) {
                reportOpenLink("the claim it took may not be answered; the link is dead", refused)
                return await close(id, as: .ended, drops, pairs)
            } catch {
                reportOpenLink("could not answer the claim it took; the next round tries again", error)
                return
            }
            changeMade(id) { $0.issued = issued }
            guard await keep("the invite an open link answered with") else { return }
            guard isAnswering(id) else { return await withdrawAnswer(id, drops, pairs) }
        }
        let isLetIn: Bool
        do {
            isLetIn = try await letIn(id, holding: issued.attestation)
        } catch {
            reportOpenLink("could not let in the person it answered; the next round tries again", error)
            return
        }
        guard isAnswering(id) else { return await withdrawAnswer(id, drops, pairs) }
        do {
            let staysOpen = made.invite.mode == .compareFirst ? true : nil
            let answer = OpenAnswer(claim: claim, invite: issued, letIn: isLetIn ? true : nil, staysOpen: staysOpen)
            changeMade(id) { $0.staysOpen = staysOpen }
            let sealed = try OpenSeal.seal(
                try Self.noteEncoder.encode(answer), to: code.keys, invite: id, kind: OpenDropWire.answer)
            try await drops.writeOwnOpenDrop(
                OpenDropNote(name: answer.noteName, kind: OpenDropWire.answer, sealed: sealed), to: id, in: pairs)
        } catch {
            reportOpenLink("the answer was not written; the next round writes it", error)
            return
        }
        guard isAnswering(id) else { return await withdrawAnswer(id, drops, pairs) }
        changeMade(id) { $0.stage = .answered }
        _ = await keep("an open link's answer")
    }

    private func letIn(_ id: UUID, holding attestation: MembershipAttestation) async throws -> Bool {
        guard let made = made(id), let ahead = made.ahead else { return false }
        let (room, joiner) = (attestation.room, attestation.joiner)
        let consented = JoinConsentedBody(invitation: attestation.signature, consent: ahead.consent)
        guard roster(of: room).access.admitsOnInvitation, (try? consented.verify(consentingTo: attestation)) != nil
        else { return false }
        meet(joiner, holding: ahead.devices, storedAt: made.claimedAt ?? clock.now)
        guard !deviceRecipients(of: joiner).isEmpty else { return false }

        changeMade(id) { $0.lettingIn = true }
        try await oweKeyRotation(in: room)
        try await saveState()
        guard isAnswering(id) else { return false }

        if !roster(of: room).members.contains(joiner) {
            try await append(try Payload.joinConsented(consented), to: room)
        }
        guard roster(of: room).members.contains(joiner) else {
            changeMade(id) { $0.lettingIn = nil }
            return false
        }
        guard isAnswering(id) else {
            try await remove(joiner, from: room)
            return false
        }
        changeMade(id) { $0.letIn = true }
        owe(everythingSaidIn: room, to: joiner, for: id)
        update(\.letSomebodyIn, to: true)
        try await rotateOwedKey(in: room)
        return true
    }

    private func meet(_ person: ParticipantID, holding devices: [DeviceCertificate], storedAt: Date) {
        guard deviceRecipients(of: person).isEmpty else { return }
        for device in devices.approversFirst {
            do {
                try replica.admit(device, storedAt: storedAt)
            } catch {
                reportOpenLink("a device of the person it lets in was refused", error)
            }
        }
        recordAuthority()
    }

    private func owe(everythingSaidIn room: RoomID, to person: ParticipantID, for invite: UUID) {
        let request = RepairRequest(
            id: RepairID(rawValue: invite),
            authors: roster(of: room).members.sorted { $0.rawValue.lexicographicallyPrecedes($1.rawValue) },
            heads: VectorClock(), gaps: [], room: room)
        persisted.repairDuties.removeAll { $0.from == person && $0.request.scope == request.scope }
        persisted.repairDuties.append(RepairDuty(request: request, from: person))
    }

    private func isAnswering(_ id: UUID) -> Bool { made(id)?.stage == .spent }

    private func withdrawAnswer(_ id: UUID, _ drops: any OpenDropMailbox, _ pairs: Pairs) async {
        do {
            try await takeBack(id)
        } catch {
            reportOpenLink("could not take back an answer to a link closed while it was answered; the next round tries again", error)
        }
        try? await drops.deleteOwnOpenDrop(id, in: pairs)
    }

    private func issue(_ invite: OpenInvite, to code: JoinerCode, through mailbox: any Mailbox) async throws -> Invite {
        guard let enrolment else { throw AppSessionError.noIdentity }
        let pair = try await offerOurSpace(to: code, through: mailbox)
        guard isAnswering(invite.id) else { throw OpenInviteError.rescinded }
        switch invite.mode {
        case .firstToOpen:
            return Invite(attestation: try await attest(code: code, joining: invite.room, lasting: invite.lifetime), pair: pair)
        case .compareFirst:
            let attestation = try MembershipAttestation.issue(
                joining: invite.room, code: code, by: enrolment.identity, at: clock.now, lasting: invite.lifetime,
                requiring: phraseLengthThisMemberRequires)
            return Invite(attestation: attestation, pair: pair)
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

        if reply.refuses == true, made.invite.mode == .compareFirst {
            return await close(id, as: .refused, drops, pairs)
        }
        guard made.stage == .answered else { return }
        switch made.invite.mode {
        case .firstToOpen:
            await finish(id, at: .read, drops, pairs)
        case .compareFirst:
            guard let nonce = reply.nonce, JoinCommitment.opens(nonce, attestation.joinerCommitment) else { return }
            changeMade(id) { $0.opening = nonce }
            guard made.staysOpen == true else { return await finish(id, at: .comparing, drops, pairs) }
            changeMade(id) { $0.stage = .comparing }
            _ = await keep("an open link that is being compared")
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
            reportOpenLink("could not take back the invitation it answered with; the next round tries again", error)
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
        if [.claimed, .answered].contains(taken.stage), roomsThisMemberIsIn.contains(taken.invite.room) {
            changeTaken(id) { $0.stage = .matched }
            _ = await keep("an open link to a room this person is already in")
            try? await drops.leaveTheirOpenDrop(taken.invite.drop, in: pairs)
            return
        }
        if taken.staysOpen == true, [.replied, .matched, .refused].contains(taken.stage) {
            return await settleCompared(taken, drops, pairs)
        }
        switch taken.stage {
        case .claimed, .answered:
            break
        case .replied:
            if taken.invite.mode == .firstToOpen { await redeemTaken(id) }
            return
        case .matched, .refused, .gone, .ended:
            return
        }
        if taken.stage == .answered, taken.isLetIn == true { return await comeIn(id, drops, pairs) }
        guard clock.now < taken.invite.expiresAt else {
            changeTaken(id) { $0.stage = .ended }
            _ = await keep("an open link that ended")
            try? await drops.leaveTheirOpenDrop(taken.invite.drop, in: pairs)
            return
        }

        let notes: [OpenDropNote]
        do {
            notes = try await drops.readTheirOpenDrop(taken.invite.drop, in: pairs)
        } catch OpenInviteError.gone where taken.stage == .answered && taken.triedToReply == true {
            changeTaken(id) { $0.stage = .replied }
            guard await keep("an open link's reply that was read") else { return }
            if taken.invite.mode == .firstToOpen { await redeemTaken(id) }
            return
        } catch OpenInviteError.gone {
            changeTaken(id) { $0.stage = .gone }
            _ = await keep("an open link that is gone")
            return
        } catch {
            return reportOpenLink("a link's drop could not be read by the person who opened it", error)
        }

        if self.taken(id)?.stage == .claimed {
            if let answer = answer(in: notes, for: taken) {
                changeTaken(id) {
                    $0.answer = answer.invite
                    $0.isLetIn = answer.letIn
                    $0.staysOpen = answer.staysOpen
                    $0.stage = .answered
                }
                guard await keep("the answer to an open link") else { return }
                if answer.letIn == true { return await comeIn(id, drops, pairs) }
            } else if Self.holdsAnAnswer(notes, besides: OpenAnswer.noteName(for: taken.claim.hash)) {
                changeTaken(id) { $0.stage = .gone }
                _ = await keep("an open link somebody else took")
                try? await drops.leaveTheirOpenDrop(taken.invite.drop, in: pairs)
                return
            } else if !notes.contains(where: { $0.name == taken.claim.noteName }), !Self.holdsAnAnswer(notes) {
                do {
                    let claim = taken.claimLanded == true ? taken.claim.withoutConsent : taken.claim
                    try await drops.writeTheirOpenDrop(
                        try Self.claimNote(claim, for: taken.invite), to: taken.invite.drop, in: pairs)
                    changeTaken(id) { $0.claimLanded = true }
                    _ = await keep("an open link's claim that landed")
                } catch {
                    reportOpenLink("the claim was not written again", error)
                }
                return
            }
        }
        if self.taken(id)?.stage == .answered { await reply(id, drops, pairs) }
    }

    private func settleCompared(_ taken: OpenInviteTaken, _ drops: any OpenDropMailbox, _ pairs: Pairs) async {
        let id = taken.invite.id
        if roomsThisMemberIsIn.contains(taken.invite.room) || clock.now >= taken.invite.expiresAt {
            return await letGo(id, drops, pairs)
        }
        do {
            if taken.stage == .refused {
                try await write(try reply(to: taken, refuses: true), for: taken, drops, pairs)
                return await letGo(id, drops, pairs)
            }
            _ = try await drops.readTheirOpenDrop(taken.invite.drop, in: pairs)
        } catch OpenInviteError.gone {
            changeTaken(id) {
                $0.stage = .refused
                $0.staysOpen = nil
            }
            _ = await keep("that the inviter ended an open link while it was compared")
        } catch {
            reportOpenLink("what the inviter said to a compared link could not be read, or a refusal not written", error)
        }
    }

    private func letGo(_ id: UUID, _ drops: any OpenDropMailbox, _ pairs: Pairs) async {
        guard let taken = taken(id) else { return }
        changeTaken(id) { $0.staysOpen = nil }
        guard await keep("an open link both people have answered") else { return }
        try? await drops.leaveTheirOpenDrop(taken.invite.drop, in: pairs)
    }

    private func reply(to taken: OpenInviteTaken, refuses: Bool = false) throws -> OpenReply {
        guard let identity = enrolment?.identity else { throw AppSessionError.noIdentity }
        let nonce = taken.invite.mode == .compareFirst ? nonce(opening: taken.claim.code.commitment) : nil
        return try OpenReply.signed(answering: taken.claim.hash, nonce: nonce, refuses: refuses, by: identity)
    }

    private func write(
        _ reply: OpenReply, for taken: OpenInviteTaken, _ drops: any OpenDropMailbox, _ pairs: Pairs
    ) async throws {
        let sealed = try OpenSeal.seal(
            try Self.noteEncoder.encode(reply), to: taken.invite.inviterKeys, invite: taken.invite.id,
            kind: OpenDropWire.reply)
        try await drops.writeTheirOpenDrop(
            OpenDropNote(name: reply.noteName, kind: OpenDropWire.reply, sealed: sealed), to: taken.invite.drop, in: pairs)
    }

    private func comeIn(_ id: UUID, _ drops: any OpenDropMailbox, _ pairs: Pairs) async {
        guard let taken = taken(id) else { return }
        changeTaken(id) { $0.stage = .replied }
        guard await keep("an open link that let this person in") else { return }
        await redeemTaken(id)
        try? await drops.leaveTheirOpenDrop(taken.invite.drop, in: pairs)
    }

    private static func holdsAnAnswer(_ notes: [OpenDropNote], besides own: String? = nil) -> Bool {
        notes.contains {
            $0.kind == OpenDropWire.answer && $0.name.hasPrefix(OpenDropWire.answer + "-") && $0.name != own
        }
    }

    private func answer(in notes: [OpenDropNote], for taken: OpenInviteTaken) -> OpenAnswer? {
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
        return OpenAnswer(claim: answer.claim, invite: invite, letIn: answer.letIn, staysOpen: answer.staysOpen)
    }

    private func reply(_ id: UUID, _ drops: any OpenDropMailbox, _ pairs: Pairs) async {
        guard let taken = taken(id) else { return }
        let mayHaveLanded = taken.triedToReply == true
        changeTaken(id) { $0.triedToReply = true }
        guard await keep("that an open link is being replied to") else { return }
        do {
            try await write(try reply(to: taken), for: taken, drops, pairs)
        } catch {
            reportOpenLink("the reply was not written; the next round writes it", error)
            guard !mayHaveLanded, Self.neverLanded(error) else { return }
            changeTaken(id) { $0.triedToReply = nil }
            _ = await keep("that an open link's reply never landed")
            return
        }
        guard self.taken(id)?.stage == .answered else { return }
        changeTaken(id) { $0.stage = .replied }
        guard await keep("an open link's reply"), taken.staysOpen != true else { return }
        try? await drops.leaveTheirOpenDrop(taken.invite.drop, in: pairs)
        if taken.invite.mode == .firstToOpen { await redeemTaken(id) }
    }

    private static func neverLanded(_ error: any Error) -> Bool {
        error is OpenInviteError || error is MailboxFailure || error as? MailboxError == .notSent
    }

    private func redeemTaken(_ id: UUID) async {
        guard let taken = taken(id), taken.stage == .replied, let answer = taken.answer,
            let code = try? answer.encoded()
        else { return }
        do {
            try await redeem(inviteCode: code, offering: taken.claim.code.verifiedPair)
        } catch {
            reportOpenLink("could not take the invite it was answered with", error)
            return
        }
        changeTaken(id) { $0.stage = .matched }
        _ = await keep("an open link that was taken")
    }
}

// MARK: Saying what went wrong, with no name, link or record in it

extension AppSession {
    private func reportOpenLink(_ what: String, _ error: any Error) {
        Diagnostics.sync.error(
            "open link: \(what, privacy: .public): \(String(describing: error), privacy: .public)")
        openLinkTrouble?("\(what) (\(Self.kind(of: error)))")
    }

    public static func kind(of error: any Error) -> String {
        if error is OpenInviteError || error is MailboxFailure || error is MailboxError { return String(describing: error) }
        let bridged = error as NSError
        return "\(bridged.domain) \(bridged.code)"
    }
}
