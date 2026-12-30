import CarpenterKit
import CryptoKit
import Foundation
import os

// MARK: Filling a hole in what was said, and the way back to a peer's outbox

extension AppSession {
    // MARK: History repair

    public func missingHistory(in room: RoomID) -> [FeedGap] {
        holes(from: membersToCheck(in: room), in: room)
    }

    private func holes(from authors: Set<ParticipantID>, in room: RoomID) -> [FeedGap] {
        replica.gaps(from: authors).subtracting(persisted.unverifiable)
            .subtracting(saidElsewhereByEverybody(in: room))
    }

    private func saidElsewhereByEverybody(in room: RoomID) -> [FeedGap] {
        let others = roster(of: room).members.subtracting([enrolment?.identity.id].compactMap(\.self))
        guard !others.isEmpty else { return [] }
        return others.reduce(nil) { (agreed: [FeedGap]?, person) in
            let said = persisted.saidElsewhere[person] ?? []
            return agreed.map { said.intersecting($0) } ?? said
        } ?? []
    }

    private func membersToCheck(in room: RoomID) -> Set<ParticipantID> {
        let roster = roster(of: room)
        return roster.members.union(roster.requests.keys)
    }

    @discardableResult
    public func startRepair(in room: RoomID, asking: ParticipantID? = nil) async -> HistoryRepairStatus? {
        await beginRepair(in: room, asking: asking, quiet: false)
        return repairStatus(of: room)
    }

    @discardableResult
    private func beginRepair(
        in room: RoomID, asking: ParticipantID?, quiet: Bool, reason: RepairReason = .gap
    ) async -> Bool {
        guard enrolment != nil else { return false }
        let authors = membersToCheck(in: room)
        let reachable = Set(peers().map(\.them)).intersection(authors)
        let asked = (asking.map { reachable.intersection([$0]) } ?? reachable)
            .sorted { $0.rawValue.lexicographicallyPrecedes($1.rawValue) }
        guard !asked.isEmpty else { return false }

        let request = RepairRequest(
            authors: authors.sorted { $0.rawValue.lexicographicallyPrecedes($1.rawValue) },
            heads: replica.heads(of: authors),
            gaps: holes(from: authors, in: room),
            room: room, reason: reason)
        persisted.repairs.removeAll { $0.room == room }
        persisted.repairs.append(
            HistoryRepair(
                id: request.id, room: room, startedAt: clock.now, request: request, asked: asked,
                quiet: quiet))
        do {
            try await saveState()
        } catch {
            Diagnostics.sync.error(
                "repair: could not save the request: \(String(describing: error), privacy: .public)")
        }
        Diagnostics.sync.notice(
            """
            repair: asking \(asked.count, privacy: .public) peer(s) for \
            \(request.namedCount, privacy: .public) named entr(ies) and anything past \
            \(request.heads.keys.count, privacy: .public) head(s)\
            \(quiet ? " (on its own)" : "", privacy: .public)
            """)
        return true
    }

    func askEverybodyForWhatWasSaid() async {
        guard persisted.wantsWhatWasSaid, enrolment != nil else { return }
        let reachable = Set(peers().map(\.them))
        guard !reachable.isEmpty else { return }

        var asked = false
        for room in rooms.map(\.id) {
            if await beginRepair(in: room, asking: nil, quiet: true, reason: .recovery) {
                asked = true
            }
        }
        guard asked else { return }
        persisted.wantsWhatWasSaid = false
        Diagnostics.sync.notice(
            "recovery: asked \(reachable.count, privacy: .public) peer(s) for what was said")
    }

    public static let holeSettlingDelay: TimeInterval = 120

    public static let automaticRepairInterval: TimeInterval = 3600

    public static let repairPatience: TimeInterval = 86_400

    func repairWhatHasNotFilledItself() async {
        guard enrolment != nil else { return }
        var changed = false

        for room in rooms.map(\.id) {
            guard missingHistory(in: room).isEmpty == false else {
                if persisted.holesNoticed[room] != nil {
                    persisted.holesNoticed[room] = nil
                    changed = true
                }
                continue
            }
            let noticed = persisted.holesNoticed[room] ?? clock.now
            if persisted.holesNoticed[room] == nil {
                persisted.holesNoticed[room] = noticed
                changed = true
            }
            guard clock.now.timeIntervalSince(noticed) >= Self.holeSettlingDelay else { continue }
            if let asked = persisted.askedAutomatically[room],
                clock.now.timeIntervalSince(asked) < Self.automaticRepairInterval
            {
                continue
            }
            if let standing = persisted.repairs.first(where: { $0.room == room }) {
                guard standing.quiet else { continue }
                let uncovered = missingHistory(in: room).subtracting(standing.request.gaps)
                guard !uncovered.isEmpty
                    || standing.isStale(at: clock.now, patience: Self.repairPatience)
                else { continue }
            }

            if await beginRepair(in: room, asking: nil, quiet: true) {
                persisted.askedAutomatically[room] = clock.now
                changed = true
            }
        }

        if changed {
            do { try await saveState() } catch {
                Diagnostics.sync.error(
                    "repair: could not save what it has noticed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    func askForWall(of owner: ParticipantID) async {
        guard enrolment != nil else { return }
        let wall = outpostRoom(for: owner)
        guard
            !persisted.repairs.contains(where: {
                $0.room == wall && !$0.isStale(at: clock.now, patience: Self.repairPatience)
            })
        else { return }
        persisted.repairs.removeAll { $0.room == wall }

        let request = RepairRequest(
            authors: [], heads: VectorClock(), gaps: [], room: nil, wallOf: owner)
        persisted.repairs.append(
            HistoryRepair(
                id: request.id, room: wall, startedAt: clock.now, request: request, asked: [owner],
                quiet: true))
        do { try await saveState() } catch {
            Diagnostics.sync.error(
                "repair: could not save a request for an Outpost: \(String(describing: error), privacy: .public)")
        }
        Diagnostics.sync.notice("repair: asking for an Outpost this device was just let into")
    }

    public func dismissRepair(in room: RoomID) async {
        guard persisted.repairs.contains(where: { $0.room == room && !$0.quiet }) else { return }
        persisted.repairs.removeAll { $0.room == room && !$0.quiet }
        do {
            try await saveState()
        } catch {
            Diagnostics.sync.error(
                "repair: could not save the dismissal: \(String(describing: error), privacy: .public)")
        }
    }

    public func repairStatus(of room: RoomID) -> HistoryRepairStatus? {
        guard let repair = persisted.repairs.first(where: { $0.room == room && !$0.quiet })
        else { return nil }
        let authors = Set(repair.request.authors)
        let named = holes(from: authors, in: room).intersecting(repair.request.gaps)
        let refused = persisted.unverifiable.stillMissing(of: repair.request.gaps)
        let notForThisMember = saidElsewhereByEverybody(in: room).stillMissing(of: repair.request.gaps)
        let answered = repair.asked.filter { repair.answers[$0] != nil }
        let waiting = repair.asked.filter { repair.answers[$0] == nil }
        let answers = answered.compactMap { repair.answers[$0] }

        let recovered = repair.request.namedCount - named.total - refused - notForThisMember

        var shortfall: UInt64 = 0
        var furthest = VectorClock()
        for answer in answers { furthest = furthest.merging(answer.heads) }
        for feed in furthest.keys where authors.contains(feed.author) {
            let held = replica.highestSequence(in: feed) ?? 0
            guard furthest[feed] > held else { continue }
            let beyond = [SequenceSpan(held + 1, furthest[feed])]
            shortfall = shortfall.addingSaturated(
                beyond.subtracting(persisted.unverifiable.spans(of: feed)).sequenceCount)
        }

        var nobody = 0
        if !answers.isEmpty {
            var unheldByAll = named
            for answer in answers { unheldByAll = answer.unheld.intersecting(unheldByAll) }
            nobody = unheldByAll.total
        }
        let stillMissing = Int(clamping: UInt64(named.total).addingSaturated(shortfall))
        return HistoryRepairStatus(
            id: repair.id, room: room, startedAt: repair.startedAt,
            asked: repair.asked.map(member), answered: answered.map(member),
            waiting: waiting.map(member), recovered: recovered, stillMissing: stillMissing,
            heldByNobodyAsked: nobody,
            sentButNotArrived: answers.isEmpty ? 0 : stillMissing - nobody,
            unverifiable: refused)
    }

    func runRepairs(_ session: SyncSession, excluding justSent: Set<EntryHash>) async {
        var report = SyncReport()
        let byID = Dictionary(uniqueKeysWithValues: peers().map { ($0.them, $0) })

        for repair in persisted.repairs {
            let unsent = repair.asked.filter { !repair.sent.contains($0) }.compactMap { byID[$0] }
            guard !unsent.isEmpty else { continue }
            let authors = Set(repair.request.authors)
            let request = RepairRequest(
                id: repair.request.id, authors: repair.request.authors,
                heads: replica.heads(of: authors),
                gaps: holes(from: authors, in: repair.room),
                room: repair.request.room, wallOf: repair.request.wallOf,
                reason: repair.request.reason)
            do {
                let sent = try await session.send(
                    [], to: unsent, at: clock.now,
                    ringing: repair.request.reason == .recovery ? unsent : [],
                    requests: [request])
                noteWritten(sent)
                if sent.packetsWritten > 0,
                    let index = persisted.repairs.firstIndex(where: { $0.id == repair.id })
                {
                    persisted.repairs[index].sent.formUnion(unsent.map(\.them))
                    persisted.repairs[index].request = request
                }
                report = report.adding(sent)
            } catch {
                Diagnostics.sync.error(
                    "repair: could not ask a peer: \(String(describing: error), privacy: .public)")
            }
        }

        var answered: Set<RepairDuty> = []
        let withheld = heldBack()
        for duty in persisted.repairDuties {
            let hold = restoreHold(on: duty.from)
            if hold == .held { continue }
            guard hold != .refused, let peer = byID[duty.from] else {
                answered.insert(duty)
                Diagnostics.sync.notice("repair: dropped a request from a peer this device cannot address")
                continue
            }
            let allowance = repairBytesLeft(for: duty.from)
            guard allowance > 0 else { continue }
            let fill = replica.fill(duty.request, allowing: mayBeHanded(to: duty.from))
            let entries = fill.entries.filter {
                $0.seq <= persisted.syncedFrontier[$0.feedKey] && !justSent.contains($0.hash)
            }
            let fitting = Self.prefix(of: entries, within: allowance)
            let answer = RepairAnswer(
                request: duty.request.id, unheld: fill.unheld,
                heads: replica.heads(of: Set(duty.request.authors)), elsewhere: fill.elsewhere)
            do {
                let sent = try await session.send(
                    fitting, to: [peer], certificates: knownCertificates(),
                    revocations: removalsToTellFriends(), at: clock.now, answers: [answer],
                    identities: knownIdentities(), withholding: withheld)
                noteWritten(sent)
                report = report.adding(sent)
                spendRepairBytes(sent.bytesWritten, on: duty.from)
                guard sent.sendFailure == nil else { continue }
                if fitting.count < entries.count {
                    carryOn(duty, past: fitting)
                } else {
                    answered.insert(duty)
                    repairsAnswered.insert(duty.request.id)
                }
            } catch {
                Diagnostics.sync.error(
                    "repair: could not answer a peer: \(String(describing: error), privacy: .public)")
            }
        }
        if !answered.isEmpty {
            persisted.repairDuties.removeAll { answered.contains($0) }
        }
        let now = clock.now
        let isFinished = { (repair: HistoryRepair) in
            repair.quiet && (repair.isAnswered || repair.isStale(at: now, patience: Self.repairPatience))
        }
        if persisted.repairs.contains(where: isFinished) {
            persisted.repairs.removeAll(where: isFinished)
        }
        if report.packetsWritten > 0 {
            Diagnostics.sync.notice(
                """
                repair: wrote \(report.packetsWritten, privacy: .public) packet(s) carrying \
                \(report.entriesSent, privacy: .public) entr(ies); \
                \(answered.count, privacy: .public) request(s) answered
                """)
        }
    }

    func takeRepairRequests(_ requests: [RepairRequest], from person: ParticipantID) {
        for asked in requests where !repairsAnswered.contains(asked.id) {
            let request = asked.bounded
            guard mayAsk(request, from: person) else {
                Diagnostics.sync.notice("repair: ignored a request for a room its asker is not in")
                continue
            }
            noteRestore(asking: request, from: person)
            persisted.repairDuties.removeAll { $0.from == person && $0.request.scope == request.scope }
            persisted.repairDuties.append(RepairDuty(request: request, from: person))
        }
    }

    private func mayAsk(_ request: RepairRequest, from person: ParticipantID) -> Bool {
        if let owner = request.wallOf {
            return owner == enrolment?.identity.id && outpostReaders().contains(person)
        }
        return request.room.map { membersToCheck(in: $0).contains(person) } ?? false
    }

    private func noteRestore(asking request: RepairRequest, from person: ParticipantID) {
        let restored = replica.registry(for: person)?.lastRestoredDevice
        let unseen = restored.map { device in
            !persisted.restoreAsks.contains { $0.from == person && $0.device == device }
        } ?? false
        guard request.reason == .recovery || unseen else { return }
        let holding = persisted.preferences.isHoldingHistoryForRestores && !refusesToDraw(from: person)
        persisted.restoreAsks.removeAll { $0.from == person && $0.room == request.room }
        persisted.restoreAsks.append(
            RestoreAskRecord(
                request: request.id, from: person, room: request.room, at: clock.now,
                hold: holding ? .held : .allowed, device: restored))
        while persisted.restoreAsks.count > RestoreAskRecord.kept {
            let oldest = persisted.restoreAsks.firstIndex { $0.hold == .allowed } ?? 0
            persisted.restoreAsks.remove(at: oldest)
        }
        Diagnostics.sync.notice(
            """
            recovery: \(Diagnostics.fingerprint(person.rawValue), privacy: .public) \
            came back and asked for history\
            \(holding ? "; held until this device's member checks" : "", privacy: .public)
            """)
    }

    private func mayBeHanded(to person: ParticipantID) -> (Entry) -> Bool {
        let me = enrolment?.identity.id
        let rooms = projection.namedRoomIDs().filter { membersToCheck(in: $0).contains(person) }
        let readsMyOutpost = outpostReaders().contains(person)
        let myOutpost = me.map(outpostRoom(for:))
        return { entry in
            guard let room = entry.room else { return readsMyOutpost && entry.author == me }
            return rooms.contains(room) || (readsMyOutpost && room == myOutpost)
        }
    }

    public static let repairBytesPerPersonPerDay = 16 * 1024 * 1024

    public static let leastAnAnswerCosts = 4 * 1024

    private func repairBytesLeft(for person: ParticipantID) -> Int {
        guard let spent = persisted.repairSpend[person], spent.day == SyncSession.window(at: clock.now) else {
            return Self.repairBytesPerPersonPerDay
        }
        return Self.repairBytesPerPersonPerDay - spent.bytes
    }

    private func spendRepairBytes(_ bytes: Int, on person: ParticipantID) {
        let day = SyncSession.window(at: clock.now)
        let before = persisted.repairSpend[person].flatMap { $0.day == day ? $0.bytes : nil } ?? 0
        persisted.repairSpend[person] = RepairSpend(day: day, bytes: before + max(bytes, Self.leastAnAnswerCosts))
    }

    private static func prefix(of entries: [Entry], within allowance: Int) -> [Entry] {
        var total = 0
        var count = 0
        for bytes in SyncSession.bytes(of: entries) {
            guard total + bytes <= allowance else { break }
            total += bytes
            count += 1
        }
        return Array(entries.prefix(count))
    }

    private func carryOn(_ duty: RepairDuty, past sent: [Entry]) {
        guard let index = persisted.repairDuties.firstIndex(of: duty) else { return }
        persisted.repairDuties[index].request = duty.request.resumed(past: sent)
    }

    func undeliveredEntries() -> Set<EntryHash> {
        var waiting: Set<EntryHash> = []
        for entries in persisted.outstandingPackets.values { waiting.formUnion(entries) }
        return waiting
    }

    func hasCollectedEverything(_ person: ParticipantID) -> Bool {
        guard pairwiseSecret(with: person) != nil, unsentEntries().isEmpty, persisted.entriesOwed[person, default: []].isEmpty
        else { return false }
        let current = SyncSession.window(at: clock.now)
        let oldest = current >= SyncSession.windowLookback ? current - SyncSession.windowLookback : 0
        let theirs = Set(
            secrets(with: person).flatMap { secret in (oldest...current).map { secret.recipientTag(window: $0, for: person) } })
        return persisted.outstandingPackets.keys.allSatisfy { packet in
            (pendingRecipients?[packet] ?? persisted.packetsWritten[packet]?.recipients)?.isDisjoint(with: theirs) ?? false
        }
    }

    func announceOrReport(_ what: String, _ write: () async throws -> Void) async {
        do {
            try await write()
        } catch {
            Diagnostics.sync.error(
                "room: could not write \(what, privacy: .public) — peers will go on seeing what they saw before (\(String(describing: error), privacy: .public))")
        }
    }

    func persistOrReport(_ what: String, _ write: () async throws -> Void) async {
        do {
            try await write()
        } catch {
            if !storageIsSealed { integrity.writesFailed += 1 }
            Diagnostics.sync.error(
                "storage: could not write \(what, privacy: .public) — it is in memory and will be gone on the next launch (\(String(describing: error), privacy: .public))")
        }
    }
}
