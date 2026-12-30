import Foundation

extension Projection {
    // MARK: Conversation

    func draws(_ entry: RenderedEntry, notIn out: Set<EntryHash>) -> Bool {
        !out.contains(entry.id) || entry.author == viewer
    }

    public func messages(in room: RoomID, outOfRoom out: Set<EntryHash> = []) -> [Message] {
        entries(in: room)
            .filter { $0.isConversation && draws($0, notIn: out) }
            .map(message)
    }

    public func transcript(
        in room: RoomID, opening: (RenderedEntry) -> Payload?, outOfRoom out: Set<EntryHash> = [],
        roster: RoomRoster
    ) -> [TranscriptEntry] {
        var items: [TranscriptEntry] = []
        let founder = foundings[room]?.author
        var named = false
        var offers: [Data: MembershipAttestation] = [:]
        var letIn: Set<Data> = []

        for entry in entries(in: room) {
            guard draws(entry, notIn: out) else { continue }
            if entry.isConversation {
                items.append(.message(message(entry)))
                continue
            }

            let kind: RoomNotice.Kind?
            switch entry.type {
            case .roomProfile:
                guard roster.counted.contains(entry.id), case .text(let name) = entry.content,
                    named || entry.founds != nil
                else { continue }
                kind = named
                    ? .renamed(by: member(entry.author), to: name)
                    : entry.founds == .solo
                        ? .startedSolo(by: member(entry.author))
                        : .created(by: member(entry.author), named: name)
                named = true

            case .joinRequest:
                guard roster.counted.contains(entry.id),
                    let body = try? opening(entry)?.decode(JoinRequestBody.self)
                else { continue }
                offers[body.attestation.signature] = body.attestation
                kind = .invited(
                    member(body.attestation.joiner), by: member(body.attestation.inviter))

            case .joinConfirmed:
                guard roster.counted.contains(entry.id),
                    let body = try? opening(entry)?.decode(JoinConfirmedBody.self),
                    !letIn.contains(body.invitation)
                else { continue }
                kind = .confirmed(member(body.joiner))

            case .joinConsented:
                guard roster.counted.contains(entry.id),
                    let body = try? opening(entry)?.decode(JoinConsentedBody.self),
                    letIn.insert(body.invitation).inserted
                else { continue }
                kind = .confirmed(member(body.consent.joiner))

            case .soloCheck:
                guard let body = try? opening(entry)?.decode(SoloCheckBody.self) else { continue }
                switch body.move {
                case .asked: kind = .checkAsked(member(entry.author))
                case .confirmed: kind = .checkConfirmed(member(entry.author))
                case .refused: kind = .checkRefused(member(entry.author))
                }

            case .invitationRescinded:
                guard let body = try? opening(entry)?.decode(InvitationRescindedBody.self),
                    let offer = offers[body.invitation]
                else { continue }
                kind = .tookBackInvitation(member(offer.joiner), by: member(entry.author))

            case .admission:
                guard let body = try? opening(entry)?.decode(AdmissionBody.self) else { continue }
                kind = body.admitted
                    ? .admitted(member(body.joiner), by: member(entry.author))
                    : .refused(member(body.joiner), by: member(entry.author))

            case .removal:
                guard let body = try? opening(entry)?.decode(RemovalBody.self) else { continue }
                kind = .removed(member(body.removed), by: member(entry.author))

            case .departure:
                kind = .left(member(entry.author))

            case .roomAccess:
                guard entry.author == founder,
                    let body = try? opening(entry)?.decode(RoomAccessBody.self)
                else { continue }
                kind = .accessChanged(by: member(entry.author), to: body.access)

            default:
                kind = nil
            }

            guard let kind else { continue }
            items.append(.notice(RoomNotice(id: entry.id, kind: kind, at: entry.wallTime)))
        }

        return items
    }

    public func readEvidence(
        in room: RoomID, opening: (RenderedEntry) -> Payload?
    ) -> ReadEvidence {
        var positionOfEntry: [EntryHash: Int] = [:]
        for (position, entry) in positioned(in: room) {
            positionOfEntry[entry.id] = position
        }

        var steps: [ReadEvidence.Mark] = []
        for entry in entries(in: room)
        where entry.type == .readReceipt && entry.author != viewer {
            guard let payload = opening(entry),
                let body = try? JSONDecoder().decode(ReadReceiptBody.self, from: payload.body),
                let position = positionOfEntry[body.target]
            else { continue }
            steps.append(ReadEvidence.Mark(position: position, at: entry.wallTime))
        }
        return ReadEvidence(steps)
    }

    public func readEvidence(
        in room: RoomID, byEachMember opening: (RenderedEntry) -> Payload?
    ) -> [ParticipantID: ReadEvidence] {
        var positionOfEntry: [EntryHash: Int] = [:]
        for (position, entry) in positioned(in: room) {
            positionOfEntry[entry.id] = position
        }

        var steps: [ParticipantID: [ReadEvidence.Mark]] = [:]
        for entry in entries(in: room)
        where entry.type == .readReceipt && entry.author != viewer {
            guard let payload = opening(entry),
                let body = try? JSONDecoder().decode(ReadReceiptBody.self, from: payload.body),
                let position = positionOfEntry[body.target]
            else { continue }
            steps[entry.author, default: []]
                .append(ReadEvidence.Mark(position: position, at: entry.wallTime))
        }
        return steps.mapValues { ReadEvidence($0) }
    }

    public func reportingMembers(
        in room: RoomID, opening: (RenderedEntry) -> Payload?
    ) -> Set<ParticipantID> {
        var reports: [ParticipantID: Bool] = [:]
        for entry in entries(in: room) where entry.type == .readPolicy {
            guard let payload = opening(entry),
                let body = try? JSONDecoder().decode(ReadPolicyBody.self, from: payload.body)
            else { continue }
            reports[entry.author] = body.reports
        }
        return Set(reports.filter(\.value).keys)
    }

    public func unsent(in room: RoomID, by author: ParticipantID, past sent: VectorClock) -> Set<EntryHash> {
        Set(entries(in: room).lazy.filter { $0.author == author && $0.seq > sent[$0.feedKey] }.map(\.id))
    }

    public func positions(in room: RoomID) -> [MessageID: Int] {
        var found: [MessageID: Int] = [:]
        for (position, entry) in positioned(in: room)
        where entry.isConversation {
            found[MessageID(entry: entry.id)] = position
        }
        return found
    }

    private func message(_ entry: RenderedEntry) -> Message {
        let media: MediaAttachment?
        let body: String
        if case .media(let photo) = entry.content {
            media = MediaAttachment(photo)
            body = photo.caption ?? ""
        } else {
            media = nil
            body = preview(entry)
        }
        return Message(
            id: MessageID(entry: entry.id),
            author: member(entry.author),
            body: body,
            sentAt: entry.wallTime,
            isMine: entry.author == viewer,
            editedAt: entry.editedAt,
            reactions: entry.reactions,
            myReaction: entry.reactions.first { $0.value.contains(viewer) }?.key,
            isWithdrawn: {
                if case .withdrawn = entry.content { return true }
                return false
            }(),
            revisions: entry.revisions,
            media: media
        )
    }
}

extension Projection {
    public func payloads(
        of type: PayloadType, in room: RoomID, outOfRoom out: Set<EntryHash> = [],
        opening: (RenderedEntry) -> Payload?
    ) -> [(entry: RenderedEntry, payload: Payload)] {
        entries(in: room)
            .filter { $0.type == type && draws($0, notIn: out) }
            .compactMap { entry in opening(entry).map { (entry: entry, payload: $0) } }
    }
}
