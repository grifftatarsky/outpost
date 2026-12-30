import Foundation

struct RoomClaims {
    struct Cutter: Hashable {
        let subject: ParticipantID
        let own: EntryHash?
        let line: [Int]
        var kept: Set<EntryHash> = []

        func cuts(_ entry: EntryHash, in tree: RoomLinkTree) -> Bool {
            entry != own && !kept.contains(entry) && !holds(entry, in: tree)
        }

        fileprivate func holds(_ entry: EntryHash, in tree: RoomLinkTree) -> Bool {
            tree.node(of: entry).map { node in line.contains { tree.isOnLine(node, through: $0) } } ?? false
        }
    }

    struct Claim {
        let entry: RenderedEntry
        let cutter: Cutter

        var subject: ParticipantID { cutter.subject }
    }

    struct Tally {
        private var cutters: [ParticipantID: Int] = [:]
        private var holding: [Int]
        private var sparing: [EntryHash: Int] = [:]
        private let tree: RoomLinkTree

        init(_ counted: [Cutter: Int], in tree: RoomLinkTree) {
            self.tree = tree
            holding = [Int](repeating: 0, count: tree.count)
            for (cutter, count) in counted {
                cutters[cutter.subject, default: 0] += count
                for tip in cutter.line { holding[tip] += count }
                for junction in tree.junctions(among: cutter.line) { holding[junction] -= count }
                for entry in cutter.kept.union(cutter.own.map { [$0] } ?? []) where !cutter.holds(entry, in: tree) {
                    sparing[entry, default: 0] += count
                }
            }
            for node in holding.indices.reversed() where node != tree.parent(of: node) {
                holding[tree.parent(of: node)] += holding[node]
            }
        }

        func cutting(_ entry: RenderedEntry) -> Int {
            guard let all = cutters[entry.author] else { return 0 }
            return all - (tree.node(of: entry.id).map { holding[$0] } ?? 0) - (sparing[entry.id] ?? 0)
        }
    }

    struct Voider: Hashable {
        let cutter: Cutter
        let readmitted: Int?
    }

    struct Walk {
        var standing: Projection.Standing
        var took: Set<Int> = []
        var voided: Set<Int> = []
        fileprivate var readmitted: [Int: (by: RenderedEntry, at: Int)] = [:]

        func voider(_ index: Int, in claims: [Claim]) -> Voider {
            Voider(cutter: claims[index].cutter, readmitted: readmitted[index] == nil ? nil : index)
        }
    }

    let room: RoomID
    let entries: [RenderedEntry]
    let payloads: [EntryHash: Payload]
    let claims: [Claim]
    let neverTaking: Set<Int>
    private let tree: RoomLinkTree
    private let changes: [EntryHash: RoomRoster.Change]
    private let signatures: CheckedSignatures
    private let claimAt: [EntryHash: Int]
    private let positions: [Int]

    init(
        room: RoomID, entries: [RenderedEntry], payloads: [EntryHash: Payload], claims: [Claim], tree: RoomLinkTree,
        signatures: CheckedSignatures
    ) {
        self.room = room
        self.entries = entries
        self.payloads = payloads
        self.claims = claims
        self.tree = tree
        self.signatures = signatures
        changes = payloads.compactMapValues(RoomRoster.Change.init)
        let claimAt = Dictionary(uniqueKeysWithValues: claims.indices.map { (claims[$0].entry.id, $0) })
        self.claimAt = claimAt
        positions = entries.indices.filter { claimAt[entries[$0].id] != nil }
        neverTaking = Self.neverTaking(claims, at: positions, in: entries, changes: changes, tree: tree)
    }

    func voids(_ voider: Int, _ victim: Int, after walked: Walk) -> Bool {
        let entry = claims[victim].entry
        guard claims[voider].subject == entry.author, claims[voider].cutter.cuts(entry.id, in: tree) else { return false }
        guard let readmission = walked.readmitted[voider], readmission.at < positions[victim] else { return true }
        return !Projection.isAfterReadmission(entry, readmission.by)
    }

    func voiders(of victim: Int, among cutting: Set<Int>, after walked: Walk) -> Set<Int> {
        cutting.filter { voids($0, victim, after: walked) }
    }

    func walk(cutting: Set<Int>) -> Walk {
        var walked = Walk(standing: Projection.Standing(roster: RoomRoster(room: room)))
        let tally = Tally(cutting.reduce(into: [:]) { $0[claims[$1].cutter, default: 0] += 1 }, in: tree)
        var waiting: [ParticipantID: [Int]] = [:]
        var readmitted: [ParticipantID: [Int]] = [:]

        for (position, entry) in entries.enumerated() {
            let own = claimAt[entry.id]
            let cutters = tally.cutting(entry)
            let spared = cutters == 0 ? 0 : (readmitted[entry.author] ?? []).count { index in
                walked.readmitted[index].map { Projection.isAfterReadmission(entry, $0.by) } ?? false
                    && claims[index].cutter.cuts(entry.id, in: tree)
            }
            if cutters > spared {
                walked.standing.out.insert(entry.id)
                if let own { walked.voided.insert(own) }
                continue
            }
            guard let change = changes[entry.id] else { continue }
            let wasIn = own.map { walked.standing.roster.mayWrite(claims[$0].subject) } ?? false
            walked.standing.roster.apply(change, in: entry, signatures: signatures)
            if let own {
                let subject = claims[own].subject
                if wasIn, !walked.standing.roster.mayWrite(subject) {
                    walked.took.insert(own)
                    waiting[subject, default: []].append(own)
                }
            } else if let person = change.couldLetIn(from: entry), let took = waiting[person],
                walked.standing.roster.mayWrite(person)
            {
                for index in took where cutting.contains(index) {
                    walked.readmitted[index] = (entry, position)
                    readmitted[person, default: []].append(index)
                }
                waiting[person] = nil
            }
        }
        return walked
    }

    private static func neverTaking(
        _ claims: [Claim], at positions: [Int], in entries: [RenderedEntry],
        changes: [EntryHash: RoomRoster.Change], tree: RoomLinkTree
    ) -> Set<Int> {
        var lettingIn: [ParticipantID: [(at: Int, entry: RenderedEntry)]] = [:]
        for (position, entry) in entries.enumerated() {
            guard let person = changes[entry.id].flatMap({ letIn(by: entry, $0) }) else { continue }
            lettingIn[person, default: []].append((position, entry))
        }
        struct Ending: Hashable {
            let feed: FeedKey
            let of: ParticipantID
        }
        var latest: [Ending: Int] = [:]
        var never: Set<Int> = []
        for (index, claim) in claims.enumerated() {
            let (entry, feed) = (claim.entry, claim.entry.feedKey)
            guard entry.type == .departure || entry.author != claim.subject, let ofSubject = lettingIn[claim.subject]
            else {
                never.insert(index)
                continue
            }
            let earlier = Set([claim.subject, entry.author]).compactMap { latest[Ending(feed: feed, of: $0)] }
            latest[Ending(feed: feed, of: claim.subject)] = index
            let ofAuthor = lettingIn[entry.author] ?? []
            let isRepeat = earlier.contains { before in
                let first = claims[before].entry
                guard let node = tree.node(of: first.id), let own = tree.node(of: entry.id),
                    tree.isOnLine(node, through: own)
                else { return false }
                let between = positions[before]..<positions[index]
                return !ofSubject.contains { between.contains($0.at) }
                    && !ofAuthor.contains { between.contains($0.at) }
                    && !ofAuthor.contains {
                        $0.at < between.lowerBound && Projection.isAfterReadmission(entry, $0.entry)
                            && !Projection.isAfterReadmission(first, $0.entry)
                    }
            }
            if isRepeat { never.insert(index) }
        }
        return never
    }

    private static func letIn(by entry: RenderedEntry, _ change: RoomRoster.Change) -> ParticipantID? {
        if case .profile(let profile) = change {
            return profile.founds(entry.room, by: entry.author) ? entry.author : nil
        }
        return change.couldLetIn(from: entry).flatMap { $0 == entry.author ? nil : $0 }
    }
}

extension RoomRoster.Change {
    fileprivate func couldLetIn(from entry: RenderedEntry) -> ParticipantID? {
        switch self {
        case .profile: entry.author
        case .request(let attestation): attestation.joiner
        case .confirmation(let confirmation): confirmation.joiner
        case .consent(let consented): consented.consent.joiner
        case .admission(let decision): decision.joiner
        case .access, .rescinded, .removal, .departure: nil
        }
    }
}
