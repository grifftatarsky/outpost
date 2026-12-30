import Foundation

extension Projection {
    // MARK: Standing — who is in a room, and what counts from those who are not

    struct Standing {
        var roster: RoomRoster
        var out: Set<EntryHash> = []
    }

    public static let claimTypes: Set<PayloadType> = [.removal, .departure]

    private static let readForStanding = RoomRoster.rosterShaping.union([.removalNoted])

    private static let namesWhatItSaw: Set<PayloadType> = [.readReceipt, .epochChange, .soloCheck]

    private static func entriesNamed(by payload: Payload) -> [EntryHash] {
        switch payload.type {
        case .readReceipt: (try? payload.decode(ReadReceiptBody.self)).map { [$0.target] } ?? []
        case .epochChange: (try? payload.decode(EpochChangeBody.self))?.heads ?? []
        case .soloCheck: (try? payload.decode(SoloCheckBody.self))?.answering.map { [$0] } ?? []
        default: []
        }
    }

    private struct Note {
        let entry: RenderedEntry
        let removal: EntryHash
        let storedAt: Date
    }

    func standing(in room: RoomID, opening: (RenderedEntry) -> Payload?) -> Standing {
        let settling = claims(in: room, opening: opening)
        let notes: [Note] = settling.entries.compactMap { note($0, settling.payloads[$0.id]) }
        let authors = Dictionary(
            settling.claims.map { ($0.entry.id, $0.entry.author) }, uniquingKeysWith: { first, _ in first })

        var cutting = Set(settling.claims.indices)
        while true {
            let walked = settling.walk(cutting: cutting)
            let losing = losers(
                among: cutting, after: walked, in: settling,
                noted: { Self.earliest(notes, besides: walked.standing.out, authors: authors) })
            guard !losing.isEmpty else { return withoutWhatStrangersSealed(walked.standing, in: room) }
            cutting.subtract(losing)
        }
    }

    private struct Voiding {
        let victims: [Int]
        let voiders: Set<Int>
    }

    private func losers(
        among cutting: Set<Int>, after walked: RoomClaims.Walk, in settling: RoomClaims,
        noted: () -> [EntryHash: Date]
    ) -> Set<Int> {
        let claims = settling.claims
        let voided = walked.voided.intersection(cutting)
        let free = cutting.subtracting(voided)
        let taking = free.intersection(walked.took)
        let unsettled = free.subtracting(walked.took)
        guard !voided.isEmpty || !unsettled.isEmpty else { return [] }

        let upheld = upheld(from: free, over: voided, taking: taking, after: walked, in: settling)

        let answeredAfterTheirRemoval = upheld.flatMap { voiding in
            let lowest = Self.lowestNumbers(of: voiding.voiders, in: claims)
            return voiding.victims.filter { victim in
                lowest.contains { feed, numbers in claims[victim].entry.clock[feed] >= numbers[0].seq }
            }
        }
        if !answeredAfterTheirRemoval.isEmpty { return Set(answeredAfterTheirRemoval) }

        let noted = noted()
        let storedAfterTheirRemoval = upheld.flatMap { voiding in
            storedAfter(voiding.voiders, among: voiding.victims, in: claims, noted: noted)
        }
        if !storedAfterTheirRemoval.isEmpty { return Set(storedAfterTheirRemoval) }

        if !unsettled.isEmpty {
            let contested = Dictionary(grouping: voided.subtracting(settling.neverTaking)) { victim in
                settling.voiders(of: victim, among: cutting, after: walked)
            }
            let viable = contested.flatMap { voiders, victims in
                let took = settling.walk(cutting: cutting.subtracting(voiders)).took
                return victims.filter(took.contains)
            }
            let idle = unsettled.subtracting(settling.walk(cutting: taking.union(viable)).took)
            if !idle.isEmpty { return idle }
        }

        let defeated = upheld.flatMap(\.victims)
        if !defeated.isEmpty { return Set(defeated) }

        let undone = unsettled.filter { !settling.walk(cutting: taking.union([$0])).took.contains($0) }
        if !undone.isEmpty { return undone }

        if let first = firstOf(voided, in: claims, noted: noted) {
            return settling.voiders(of: first, among: cutting, after: walked)
        }
        return lastOf(unsettled, in: claims, noted: noted).map { [$0] } ?? []
    }

    private func upheld(
        from free: Set<Int>, over voided: Set<Int>, taking: Set<Int>, after walked: RoomClaims.Walk,
        in settling: RoomClaims
    ) -> [Voiding] {
        let cutting = free.union(voided)
        let byAuthor = Dictionary(grouping: voided.sorted(), by: { settling.claims[$0].entry.author })
        let couldBe = free.filter { taking.contains($0) || !settling.neverTaking.contains($0) }
        var victims: [RoomClaims.Voider: [Int]] = [:]
        for index in couldBe {
            let voider = walked.voider(index, in: settling.claims)
            guard victims[voider] == nil else { continue }
            victims[voider] = (byAuthor[settling.claims[index].subject] ?? []).filter {
                settling.voids(index, $0, after: walked)
            }
        }
        let voiding = Dictionary(grouping: couldBe) { victims[walked.voider($0, in: settling.claims)] ?? [] }
        return voiding.compactMap { victims, voiders in
            guard !victims.isEmpty else { return nil }
            let untaken = voiders.contains { !taking.contains($0) }
            let took = untaken ? settling.walk(cutting: cutting.subtracting(victims)).took : []
            let upheld = voiders.filter { taking.contains($0) || took.contains($0) }
            return upheld.isEmpty ? nil : Voiding(victims: victims, voiders: Set(upheld))
        }
    }

    private static func lowestNumbers(
        of indices: Set<Int>, in claims: [RoomClaims.Claim]
    ) -> [FeedKey: [(seq: UInt64, claim: Int)]] {
        var lowest: [FeedKey: [(seq: UInt64, claim: Int)]] = [:]
        for index in indices where claims[index].entry.seq > 0 {
            var numbers = lowest[claims[index].entry.feedKey] ?? []
            numbers.append((claims[index].entry.seq, index))
            lowest[claims[index].entry.feedKey] = Array(numbers.sorted { $0.seq < $1.seq }.prefix(2))
        }
        return lowest
    }

    private struct Sighting: Hashable {
        let sawUpTo: UInt64
        let here: Date?
        let noted: Date?
    }

    private func storedAfter(
        _ voiders: Set<Int>, among victims: [Int], in claims: [RoomClaims.Claim], noted: [EntryHash: Date]
    ) -> [Int] {
        guard !voiders.isEmpty else { return [] }
        return Dictionary(grouping: victims, by: { claims[$0].entry.feedKey }).flatMap { feed, victims in
            let removals = Set(
                voiders.map { voider in
                    let entry = claims[voider].entry
                    return Sighting(
                        sawUpTo: entry.clock[feed], here: timeThisPhoneSaw(entry, noted: noted), noted: noted[entry.id])
                })
            return victims.filter { victim in
                let answer = claims[victim].entry
                let (here, written) = (timeThisPhoneSaw(answer, noted: noted), noted[answer.id])
                return removals.contains { removal in
                    guard answer.seq == 0 || removal.sawUpTo < answer.seq else { return false }
                    if let first = removal.here, let here, first != here { return first < here }
                    guard let first = removal.noted, let written else { return false }
                    return first < written
                }
            }
        }
    }

    private func withoutWhatStrangersSealed(_ standing: Standing, in room: RoomID) -> Standing {
        let known = standing.roster.members.union(standing.roster.absent).union(standing.roster.requests.keys)
        var kept = standing
        for entry in entries(in: room) where entry.content == .sealed && !known.contains(entry.author) {
            kept.out.insert(entry.id)
        }
        return kept
    }

    private func firstOf(_ indices: Set<Int>, in claims: [RoomClaims.Claim], noted: [EntryHash: Date]) -> Int? {
        let lowest = Self.lowestNumbers(of: indices, in: claims)
        let unpreceded = indices.filter { index in
            !lowest.contains { feed, numbers in
                numbers.first { $0.claim != index }.map { claims[index].entry.clock[feed] >= $0.seq } ?? false
            }
        }
        return (unpreceded.isEmpty ? indices : unpreceded)
            .min { comesFirst(claims[$0].entry, claims[$1].entry, noted: noted) }
    }

    private func lastOf(_ indices: Set<Int>, in claims: [RoomClaims.Claim], noted: [EntryHash: Date]) -> Int? {
        let unfollowed = indices.filter { index in
            !indices.contains { Self.hadSeen(claims[index].entry, before: claims[$0].entry) }
        }
        return (unfollowed.isEmpty ? indices : unfollowed)
            .max { comesFirst(claims[$0].entry, claims[$1].entry, noted: noted) }
    }

    private func timeThisPhoneSaw(_ claim: RenderedEntry, noted: [EntryHash: Date]) -> Date? {
        guard claim.author == viewer else { return claimTimes[claim.id] }
        return [claimTimes[claim.id], noted[claim.id]].compactMap { $0 }.min()
    }

    static func hadSeen(_ earlier: RenderedEntry, before later: RenderedEntry) -> Bool {
        earlier.id != later.id && earlier.seq > 0 && later.clock[earlier.feedKey] >= earlier.seq
    }

    func comesFirst(_ one: RenderedEntry, _ other: RenderedEntry, noted: [EntryHash: Date]) -> Bool {
        let yoursUnnoted = { (claim: RenderedEntry) in claim.author == viewer && noted[claim.id] == nil }
        if yoursUnnoted(one) != yoursUnnoted(other) { return yoursUnnoted(one) }
        let stored = { (claim: RenderedEntry) in noted[claim.id] ?? claimTimes[claim.id] ?? .distantFuture }
        if stored(one) != stored(other) { return stored(one) < stored(other) }
        return one.id.rawValue.lexicographicallyPrecedes(other.id.rawValue)
    }

    private static func earliest(
        _ notes: [Note], besides out: Set<EntryHash>, authors: [EntryHash: ParticipantID]
    ) -> [EntryHash: Date] {
        var noted: [EntryHash: Date] = [:]
        for note in notes where !out.contains(note.entry.id) {
            guard let author = authors[note.removal], author != note.entry.author else { continue }
            noted[note.removal] = min(noted[note.removal] ?? note.storedAt, note.storedAt)
        }
        return noted
    }

    public func noters(of removal: EntryHash, in room: RoomID, opening: (RenderedEntry) -> Payload?) -> Set<ParticipantID> {
        var noters: Set<ParticipantID> = []
        for entry in entries(in: room) where entry.type == .removalNoted {
            if note(entry, opening(entry))?.removal == removal { noters.insert(entry.author) }
        }
        return noters
    }

    public func removalsToNote(
        reading timed: Set<EntryHash>, arriving: Set<EntryHash>, in room: RoomID, shownBy roster: RoomRoster,
        opening: (RenderedEntry) -> Payload?
    ) -> [EntryHash] {
        let invitations = invitations(in: room, opening: opening)
        let firstNamed = Set(invitations.filter { $0.value.allSatisfy { arriving.contains($0.id) } }.keys)
        let numbers = invitations.mapValues { invited in
            Dictionary(grouping: invited.filter { $0.seq > 0 }, by: \.feedKey).mapValues { $0.map(\.seq).sorted() }
        }
        let founder = foundings[room]?.author
        var latest: [FeedKey: [ParticipantID: RenderedEntry]] = [:]
        var toNote: [EntryHash] = []
        for entry in entries(in: room) where entry.type == .removal && entry.author != viewer {
            guard let removed = (try? opening(entry)?.decode(RemovalBody.self))?.removed, removed != viewer,
                removed == founder ? timed.contains(entry.id)
                    : firstNamed.contains(removed) || timed.contains(entry.id) && invitations[removed] != nil
            else { continue }
            let isRepeat = latest[entry.feedKey]?[removed].map { earlier in
                !(numbers[removed] ?? [:]).contains { feed, numbers in
                    numbers.sortedCount { $0 <= entry.clock[feed] } > numbers.sortedCount { $0 <= earlier.clock[feed] }
                }
            } ?? false
            guard !isRepeat || roster.removal(of: removed)?.entry == entry.id else { continue }
            latest[entry.feedKey, default: [:]][removed] = entry
            toNote.append(entry.id)
        }
        return toNote
    }

    private func invitations(
        in room: RoomID, opening: (RenderedEntry) -> Payload?
    ) -> [ParticipantID: [RenderedEntry]] {
        var invitations: [ParticipantID: [RenderedEntry]] = [:]
        for entry in entries(in: room) where entry.type == .joinRequest {
            guard let request = try? opening(entry)?.decode(JoinRequestBody.self) else { continue }
            invitations[request.attestation.joiner, default: []].append(entry)
        }
        return invitations
    }

    private func note(_ entry: RenderedEntry, _ payload: Payload?) -> Note? {
        guard payload?.type == .removalNoted, let body = try? payload?.decode(RemovalNotedBody.self) else { return nil }
        return Note(entry: entry, removal: body.removal, storedAt: body.storedAt)
    }

    func claims(in room: RoomID, opening: (RenderedEntry) -> Payload?) -> RoomClaims {
        let entries = Array(entries(in: room))
        var payloads: [EntryHash: Payload] = [:]
        for entry in entries where Self.readForStanding.contains(entry.type) { payloads[entry.id] = opening(entry) }
        let endings = entries.compactMap { ending($0, payloads[$0.id]) }
        let seen = whatWasSeen(by: Set(endings.map(\.entry.feedKey)), in: entries, opening: opening)

        var tree = RoomLinkTree(chains)
        func line(_ tips: [Int], joining heads: [EntryHash], of subject: ParticipantID) -> [Int] {
            heads.filter { chains.author(of: $0) == subject }.compactMap { tree.place($0) }
                .reduce(tips) { tree.tips($0, joining: $1) }
        }
        var sighted: [FeedKey: [ParticipantID: [(seq: UInt64, line: [Int])]]] = [:]
        for (feed, subjects) in seen {
            for (subject, sightings) in subjects {
                var tips: [Int] = []
                sighted[feed, default: [:]][subject] = sightings.map { sighting in
                    tips = line(tips, joining: [sighting.entry], of: subject)
                    return (sighting.seq, tips)
                }
            }
        }
        let bare = endings.map { ending in
            _ = tree.place(ending.entry.id)
            let seen = ending.isDeparture ? nil : sighted[ending.entry.feedKey]?[ending.subject]
            let tips = seen.flatMap { $0.prefix($0.sortedCount { $0.seq < ending.entry.seq }).last?.line } ?? []
            return RoomClaims.Cutter(
                subject: ending.subject, own: ending.entry.author == ending.subject ? ending.entry.id : nil,
                line: line(tips, joining: ending.heads, of: ending.subject).sorted())
        }
        let tally = RoomClaims.Tally(bare.reduce(into: [:]) { $0[$1, default: 0] += 1 }, in: tree)
        let answered = answeredInvitations(
            of: Set(endings.map(\.subject)), in: entries, payloads: payloads, isCut: { tally.cutting($0) > 0 })

        let claims = zip(endings, bare).map { ending, bare in
            var cutter = bare
            for kept in answered[ending.subject] ?? []
            where kept.answer.clock[ending.entry.feedKey] < ending.entry.seq { cutter.kept.formUnion(kept.offer) }
            return RoomClaims.Claim(entry: ending.entry, cutter: cutter)
        }
        return RoomClaims(room: room, entries: entries, payloads: payloads, claims: claims, tree: tree, signatures: signatures)
    }

    private struct Ending {
        let entry: RenderedEntry
        let subject: ParticipantID
        let heads: [EntryHash]
        let isDeparture: Bool
    }

    private func ending(_ entry: RenderedEntry, _ payload: Payload?) -> Ending? {
        switch payload?.type {
        case .removal?:
            guard let body = try? payload?.decode(RemovalBody.self) else { return nil }
            return Ending(entry: entry, subject: body.removed, heads: body.heads, isDeparture: false)
        case .departure?:
            guard let body = try? payload?.decode(DepartureBody.self) else { return nil }
            return Ending(entry: entry, subject: entry.author, heads: body.heads + [entry.id], isDeparture: true)
        default:
            return nil
        }
    }

    private func whatWasSeen(
        by feeds: Set<FeedKey>, in entries: [RenderedEntry], opening: (RenderedEntry) -> Payload?
    ) -> [FeedKey: [ParticipantID: [(seq: UInt64, entry: EntryHash)]]] {
        var seen: [FeedKey: [ParticipantID: [(seq: UInt64, entry: EntryHash)]]] = [:]
        for entry in entries where Self.namesWhatItSaw.contains(entry.type) && feeds.contains(entry.feedKey) {
            guard let payload = opening(entry) else { continue }
            for named in Self.entriesNamed(by: payload) {
                guard let author = positionByID[named].map({ rendered[$0].author }) else { continue }
                seen[entry.feedKey, default: [:]][author, default: []].append((entry.seq, named))
            }
        }
        return seen.mapValues { $0.mapValues { $0.sorted { $0.seq < $1.seq } } }
    }

    private func answeredInvitations(
        of subjects: Set<ParticipantID>, in entries: [RenderedEntry], payloads: [EntryHash: Payload],
        isCut: (RenderedEntry) -> Bool
    ) -> [ParticipantID: [(answer: RenderedEntry, offer: [EntryHash])]] {
        guard !subjects.isEmpty else { return [:] }
        var offered: [Data: [ParticipantID: (entry: EntryHash, joiner: ParticipantID)]] = [:]
        var relayed: [Data: [ParticipantID: [EntryHash]]] = [:]
        var answers: [(invitation: Data, by: RenderedEntry)] = []
        for entry in entries {
            guard let payload = payloads[entry.id] else { continue }
            switch payload.type {
            case .joinRequest where subjects.contains(entry.author):
                guard let attestation = (try? payload.decode(JoinRequestBody.self))?.attestation else { continue }
                offered[attestation.signature, default: [:]][entry.author] = (entry.id, attestation.joiner)
            case .joinConfirmed:
                guard let body = try? payload.decode(JoinConfirmedBody.self) else { continue }
                relayed[body.invitation, default: [:]][entry.author, default: []].append(entry.id)
                answers.append((body.invitation, entry))
            case .joinConsented:
                guard let body = try? payload.decode(JoinConsentedBody.self) else { continue }
                relayed[body.invitation, default: [:]][entry.author, default: []].append(entry.id)
            case .admission:
                guard let invitation = (try? payload.decode(AdmissionBody.self))?.invitation else { continue }
                answers.append((invitation, entry))
            default:
                continue
            }
        }
        var answered: [ParticipantID: [(answer: RenderedEntry, offer: [EntryHash])]] = [:]
        for answer in answers {
            guard let offers = offered[answer.invitation], !isCut(answer.by) else { continue }
            for (inviter, offer) in offers where answer.by.author != inviter && answer.by.author != offer.joiner {
                let relays = relayed[answer.invitation]?[inviter] ?? []
                answered[inviter, default: []].append((answer.by, [offer.entry] + relays))
            }
        }
        return answered
    }

    static func isAfterReadmission(_ entry: RenderedEntry, _ readmitted: RenderedEntry) -> Bool {
        guard readmitted.seq > 0, entry.seq > 0 else { return false }
        return entry.clock[readmitted.feedKey] >= readmitted.seq
            && readmitted.clock[entry.feedKey] < entry.seq
    }

    public func outOfRoom(in room: RoomID, opening: (RenderedEntry) -> Payload?) -> Set<EntryHash> {
        standing(in: room, opening: opening).out
    }

    public func summary(
        of room: RoomID,
        named stored: String?,
        memberCount: Int? = nil,
        others: [ParticipantID] = [],
        unreadFor viewer: ParticipantID? = nil,
        readThrough: EntryHash? = nil,
        undrawn: Set<EntryHash> = [],
        outOfRoom out: Set<EntryHash> = []
    ) -> RoomSummary? {
        guard let stored, foundings[room] != nil, let positions = roomPositions[room] else { return nil }
        let kind = kind(of: room)

        let partner = kind == .solo ? others.first(where: { $0 != self.viewer }).map(member) : nil
        let name = partner?.displayName ?? stored

        let drawn = { (position: Int) in
            !undrawn.contains(self.rendered[position].id) && self.draws(self.rendered[position], notIn: out)
        }
        let last = positions.last { rendered[$0].isConversation && drawn($0) }.map { rendered[$0] }
        let newest = positions.last(where: drawn) ?? positions[0]

        return RoomSummary(
            id: room,
            name: name,
            memberCount: memberCount ?? Set(positions.map { rendered[$0].author }).count,
            lastAuthor: last.map { member($0.author) },
            lastMessage: last.map { preview($0) } ?? "",
            lastActivity: last?.wallTime ?? rendered[newest].wallTime,
            hasUnread: hasUnread(in: room, at: positions, for: viewer, readThrough: readThrough, drawn: drawn),
            isDirect: kind == .solo,
            initials: partner?.initials,
            partner: partner?.id,
            recentSpeakers: kind == .solo ? [] : recentSpeakers(at: positions, drawn: drawn)
        )
    }

    static let speakersShown = 3
    static let speakersSearched = 200

    private func recentSpeakers(at positions: [Int], drawn: (Int) -> Bool) -> [Member] {
        var found: [ParticipantID] = []
        for position in positions.reversed().prefix(Self.speakersSearched) {
            let entry = rendered[position]
            guard entry.isConversation, entry.author != viewer, !found.contains(entry.author), drawn(position)
            else { continue }
            found.append(entry.author)
            if found.count == Self.speakersShown { break }
        }
        return found.map(member)
    }

    private func hasUnread(
        in room: RoomID, at positions: [Int], for viewer: ParticipantID?, readThrough: EntryHash?,
        drawn: (Int) -> Bool
    ) -> Bool {
        guard let viewer else { return false }
        let mark = readThrough.flatMap { positionByID[$0] }
            .flatMap { rendered[$0].isConversation && rendered[$0].room == room ? $0 : nil }
        for position in positions.reversed() {
            if let mark, position <= mark { return false }
            let entry = rendered[position]
            guard entry.isConversation, entry.author != viewer, drawn(position) else { continue }
            if case .withdrawn = entry.content { continue }
            return true
        }
        return false
    }
}

extension Array {
    fileprivate func sortedCount(where holds: (Element) -> Bool) -> Int {
        var (low, high) = (0, count)
        while low < high {
            let middle = (low + high) / 2
            if holds(self[middle]) { low = middle + 1 } else { high = middle }
        }
        return low
    }
}
