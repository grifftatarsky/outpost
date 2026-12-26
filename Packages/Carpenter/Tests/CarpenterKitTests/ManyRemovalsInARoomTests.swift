import CarpenterKitTesting
import Foundation
import Testing

@testable import CarpenterApp
@testable import CarpenterKit

@Suite("Every removal in a room counts, however many there are", .serialized, .tags(.membership))
struct ManyRemovalsInARoomTests {
    private let start = Date(timeIntervalSince1970: 1_786_635_000)

    private struct Room {
        var alice: Author
        let id: RoomID
        var entries: [Entry]
        var clock: Date

        mutating func alice(_ payload: Payload, seeing seen: [Entry] = []) throws -> Entry {
            clock += 1
            let entry = try alice.append(payload, clock: Self.having(seen), at: clock, room: id)
            entries.append(entry)
            return entry
        }

        mutating func letIn(_ person: Identity) throws {
            let invite = try TestInvite.issue(joining: id, joinerKeys: person.publicKeys, by: alice.identity, at: clock)
            _ = try alice(try Payload.joinRequest(invite))
            _ = try alice(try Payload.joinConfirmed(try JoinConfirmedBody.signed(confirming: invite, by: person)))
        }

        mutating func write(_ payload: Payload, by author: inout Author, at when: Date? = nil) throws -> Entry {
            clock += 1
            let entry = try author.append(payload, clock: Self.having(entries), at: when ?? clock, room: id)
            entries.append(entry)
            return entry
        }

        static func having(_ entries: [Entry]) -> VectorClock {
            entries.reduce(into: VectorClock()) { $0.observe($1.feedKey, seq: $1.seq) }
        }

        func projection(viewer: ParticipantID, _ order: [Entry]) -> Projection {
            Projection(
                viewer: viewer, rendered: LogRenderer.render(order, using: alice.chain), chains: RoomChains(order))
        }

        func standing(viewer: ParticipantID? = nil, in order: [Entry]? = nil) -> Projection.Standing {
            let order = order ?? entries
            let opened = Dictionary(uniqueKeysWithValues: order.map { ($0.hash, $0.opened(using: alice.chain)) })
            return projection(viewer: viewer ?? alice.identity.id, order).standing(in: id) { opened[$0.id] ?? nil }
        }

        func toNote(
            viewer: ParticipantID, in held: [Entry], reading timed: [Entry], arriving: [Entry]
        ) -> [EntryHash] {
            let opened = Dictionary(uniqueKeysWithValues: held.map { ($0.hash, $0.opened(using: alice.chain)) })
            return projection(viewer: viewer, held).removalsToNote(
                reading: Set(timed.map(\.hash)), arriving: Set(arriving.map(\.hash)), in: id,
                shownBy: standing(viewer: viewer, in: held).roster) { opened[$0.id] ?? nil }
        }
    }

    private func letIn(_ person: Identity, by author: inout Author, to room: inout Room) throws {
        let invite = try TestInvite.issue(
            joining: room.id, joinerKeys: person.publicKeys, by: author.identity, at: room.clock)
        _ = try room.write(try Payload.joinRequest(invite), by: &author)
        _ = try room.write(
            try Payload.joinConfirmed(try JoinConfirmedBody.signed(confirming: invite, by: person)), by: &author)
    }

    private func room() throws -> Room {
        let (alice, id, profile) = try Author.founding()
        var room = Room(alice: alice, id: id, entries: [], clock: start)
        _ = try room.alice(profile)
        return room
    }

    private static func nobody() -> ParticipantID {
        ParticipantID(rawValue: Data((0..<32).map { _ in UInt8.random(in: 0...255) }))
    }

    @Test("A thousand removals of people the room never knew leave it as it was, quickly")
    func removalsOfPeopleTheRoomNeverKnew() throws {
        var room = try room()
        var sam = Author(chain: room.alice.chain)
        try room.letIn(sam.identity)
        for _ in 0..<1_000 { _ = try room.write(try Payload.removal(of: Self.nobody(), heads: []), by: &sam) }

        var standing: Projection.Standing?
        let took = ContinuousClock().measure { standing = room.standing() }
        #expect(standing?.roster.members == [room.alice.identity.id, sam.identity.id])
        #expect(standing?.out.isEmpty == true)
        #expect(took < .seconds(2), "a thousand removals of nobody took \(took) to settle")
    }

    @Test("However many people one device removes, each removal cuts what was written alongside it")
    func everyRemovalCuts() throws {
        var room = try room()
        for _ in 0..<100 { _ = try room.alice(try Payload.removal(of: Self.nobody(), heads: [])) }
        var unseen: Set<EntryHash> = []
        var gone: Set<ParticipantID> = []
        for _ in 0..<70 {
            var guest = Author(chain: room.alice.chain)
            try room.letIn(guest.identity)
            _ = try room.alice(try Payload.removal(of: guest.identity.id, heads: []))
            let entry = try guest.append(try Payload.post("unseen"), at: start - 60, room: room.id)
            room.entries.append(entry)
            unseen.insert(entry.hash)
            gone.insert(guest.identity.id)
        }
        for order in [room.entries, room.entries.shuffled(), room.entries.reversed()] {
            let standing = room.standing(viewer: gone.first, in: order)
            #expect(standing.roster.members == [room.alice.identity.id])
            #expect(standing.roster.absent == gone)
            #expect(standing.out == unseen)
        }
    }

    @Test("Removals numbered before somebody's departure do not change what the departure cuts")
    func removalsNumberedBeforeADeparture() throws {
        var room = try room()
        var sam = Author(chain: room.alice.chain)
        try room.letIn(sam.identity)
        let known = (0..<70).map { _ in Identity.generate() }
        for person in known { try room.letIn(person) }
        let earlier = sam
        let hello = try room.write(try Payload.post("hello"), by: &sam)
        _ = try room.write(try Payload.departure(heads: [hello.hash]), by: &sam)
        let before = room.standing()
        try #require(before.roster.absent == [sam.identity.id])

        let friend = Identity.generate()
        let invite = try TestInvite.issue(joining: room.id, joinerKeys: friend.publicKeys, by: sam.identity, at: start)
        var later = try known.map { try Payload.removal(of: $0.id, heads: []) }
        later.append(try Payload.joinRequest(invite))
        later.append(try Payload.joinConfirmed(try JoinConfirmedBody.signed(confirming: invite, by: friend)))
        let added = try later.map { payload in
            var other = earlier
            return try other.append(payload, at: start - 100, room: room.id)
        }
        room.entries += added

        for order in [room.entries, room.entries.shuffled(), room.entries.shuffled()] {
            let standing = room.standing(in: order)
            #expect(standing.roster.members == before.roster.members)
            #expect(standing.out == Set(added.map(\.hash)))
        }
    }

    @Test("Removals numbered before an older one by the same device do not change what the older one cuts")
    func removalsNumberedBeforeAnOlderOne() throws {
        var room = try room()
        var sam = Author(chain: room.alice.chain)
        try room.letIn(sam.identity)
        let known = (0..<70).map { _ in Identity.generate() }
        for person in known { try room.letIn(person) }
        let earlier = room.alice
        _ = try room.alice(try Payload.post("hello"))
        _ = try room.alice(try Payload.removal(of: sam.identity.id, heads: []))
        let unseen = try sam.append(try Payload.post("unseen"), at: start - 60, room: room.id)
        room.entries.append(unseen)
        for person in known {
            var other = earlier
            room.entries.append(
                try other.append(try Payload.removal(of: person.id, heads: []), at: start - 100, room: room.id))
        }

        for order in [room.entries, room.entries.shuffled(), room.entries.shuffled()] {
            let standing = room.standing(viewer: sam.identity.id, in: order)
            #expect(!standing.roster.members.contains(sam.identity.id))
            #expect(standing.out == [unseen.hash])
        }
    }

    @Test("A removed person's answer to an invitation does not keep it, even while their own is missing from the log")
    func anAnswerFromSomebodyRemovedWhoseInvitationIsMissing() throws {
        var room = try room()
        var (sam, carol) = (Author(chain: room.alice.chain), Author(chain: room.alice.chain))
        try room.letIn(carol.identity)
        let samsInvitation = room.entries.count
        try room.letIn(sam.identity)
        _ = try room.alice(try Payload.removal(of: sam.identity.id, heads: []))
        _ = try room.write(try Payload.departure(heads: []), by: &carol)

        let friend = Identity.generate()
        let invite = try TestInvite.issue(joining: room.id, joinerKeys: friend.publicKeys, by: carol.identity, at: start)
        var elsewhere = Author(identity: carol.identity, chain: room.alice.chain)
        let offer = try elsewhere.append(try Payload.joinRequest(invite), at: start - 60, room: room.id)
        let answer = try sam.append(
            try Payload.joinConfirmed(try JoinConfirmedBody.signed(confirming: invite, by: friend)), at: start - 50,
            room: room.id)
        room.entries += [offer, answer]

        var missing = room.entries
        missing.remove(at: samsInvitation)
        for order in [room.entries, missing, missing.shuffled()] {
            #expect(room.standing(in: order).out.contains(offer.hash), "the offer came back")
        }
    }

    @Test("Removed, invited back and removed again, every phone agrees at each step")
    func removedInvitedBackAndRemovedAgain() throws {
        var room = try room()
        let sam = Identity.generate()
        for _ in 0..<5 {
            try room.letIn(sam)
            for order in [room.entries, room.entries.shuffled()] {
                #expect(room.standing(in: order).roster.members.contains(sam.id), "an invitation back did not count")
            }
            _ = try room.alice(try Payload.removal(of: sam.id, heads: []))
            for order in [room.entries, room.entries.shuffled()] {
                #expect(!room.standing(in: order).roster.members.contains(sam.id), "a second removal did not count")
            }
        }
    }

    @Test("Somebody removed over and over by a person others are removing is settled quickly")
    func removingSomebodyWhoIsRemoving() throws {
        var room = try room()
        var (sam, carol) = (Author(chain: room.alice.chain), Author(chain: room.alice.chain))
        let dave = Identity.generate()
        try room.letIn(sam.identity)
        try room.letIn(carol.identity)
        try room.letIn(dave)
        let seen = Room.having(room.entries)
        for second in 1...200 {
            let at = room.clock + TimeInterval(second)
            room.entries.append(
                try sam.append(
                    try Payload.removal(of: carol.identity.id, heads: []), clock: seen, at: at, room: room.id))
            room.entries.append(
                try carol.append(try Payload.removal(of: dave.id, heads: []), clock: seen, at: at, room: room.id))
        }
        var standing: Projection.Standing?
        let took = ContinuousClock().measure { standing = room.standing() }
        #expect(standing?.roster.absent == [carol.identity.id])
        #expect(took < .seconds(2), "it took \(took) to settle")
    }

    @Test("Somebody who says they left over and over, removing people in between, is settled quickly")
    func leavingManyTimes() throws {
        var room = try room()
        var sam = Author(chain: room.alice.chain)
        let carol = Identity.generate()
        try room.letIn(sam.identity)
        try room.letIn(carol)
        let seen = Room.having(room.entries)
        var after: Set<EntryHash> = []
        for turn in 0..<1_500 {
            let payload = turn.isMultiple(of: 2) ? try Payload.departure(heads: []) : try Payload.removal(of: carol.id, heads: [])
            let entry = try sam.append(payload, clock: seen, at: room.clock + TimeInterval(turn + 1), room: room.id)
            room.entries.append(entry)
            if turn > 0 { after.insert(entry.hash) }
        }
        var standing: Projection.Standing?
        let took = ContinuousClock().measure { standing = room.standing() }
        #expect(standing?.roster.members == [room.alice.identity.id, carol.id])
        #expect(standing?.out == after)
        #expect(took < .seconds(2), "it took \(took) to settle")
    }

    @Test("Leaving and coming back several times, the last invitation or departure decides")
    func leavingAndComingBack() throws {
        var room = try room()
        var sam = Author(chain: room.alice.chain)
        for _ in 0..<4 {
            try room.letIn(sam.identity)
            #expect(room.standing(in: room.entries.shuffled()).roster.members.contains(sam.identity.id))
            let word = try room.write(try Payload.post("here"), by: &sam)
            for _ in 0..<3 { _ = try room.write(try Payload.departure(heads: [word.hash]), by: &sam) }
            let standing = room.standing(in: room.entries.shuffled())
            #expect(!standing.roster.members.contains(sam.identity.id))
            #expect(!standing.out.contains(word.hash))
        }
    }

    @Test("A line through several entries is every entry their room links lead back to")
    func linesFollowTheRoomLinks() throws {
        let (alice, id, _) = try Author.founding()
        var written = [alice]
        var entries: [CarpenterKit.Entry] = []
        var before: [EntryHash: EntryHash] = [:]
        for number in 0..<120 {
            var author = try #require(written.randomElement())
            let previous = author.roomHeads[id]
            let entry = try author.append(try Payload.post("\(number)"), at: start, room: id)
            before[entry.hash] = previous
            written.append(author)
            entries.append(entry)
        }
        func ancestors(_ entry: EntryHash) -> Set<EntryHash> {
            Set(sequence(first: entry) { before[$0] })
        }
        let rendered = LogRenderer.render(entries, using: alice.chain)
        var tree = RoomLinkTree(RoomChains(entries))
        let placed = entries.compactMap { tree.place($0.hash) }
        try #require(placed.count == entries.count)
        for _ in 0..<200 {
            let picked = (0..<4).map { _ in entries.indices.randomElement() ?? 0 }
            let tips = picked.reduce([]) { tree.tips($0, joining: placed[$1]) }
            let line = picked.reduce(into: Set<EntryHash>()) { $0.formUnion(ancestors(entries[$1].hash)) }
            let held = entries.indices.filter { index in tips.contains { tree.isOnLine(placed[index], through: $0) } }
            #expect(Set(held.map { entries[$0].hash }) == line)
            let cutter = RoomClaims.Cutter(subject: alice.identity.id, own: nil, line: tips)
            let tally = RoomClaims.Tally([cutter: 1], in: tree)
            #expect(rendered.allSatisfy { tally.cutting($0) == (line.contains($0.id) ? 0 : 1) })
        }
    }

    @Test("A removal is noted once for each invitation it ends, and waits for one it arrived ahead of")
    func aRemovalIsNotedOncePerInvitation() throws {
        var room = try room()
        let sam = Identity.generate()
        try room.letIn(sam)
        let invited = room.entries.filter { $0.opened(using: room.alice.chain)?.type == .joinRequest }
        let removal = try room.alice(try Payload.removal(of: sam.id, heads: []))

        let toNote = { (held: [Entry], timed: [Entry], arriving: [Entry]) in
            room.toNote(viewer: Self.nobody(), in: held, reading: timed, arriving: arriving)
        }
        let withoutTheInvitation = room.entries.filter { !invited.contains($0) }
        #expect(toNote(withoutTheInvitation, [removal], withoutTheInvitation).isEmpty)
        #expect(toNote(room.entries, [], invited) == [removal.hash])
        #expect(toNote(room.entries, [removal], room.entries) == [removal.hash])

        var renamed = room
        var samWriting = Author(identity: sam, chain: room.alice.chain)
        let rename = try renamed.write(try Payload.roomProfile(name: "Sam's room", kind: .room, founding: nil), by: &samWriting)
        #expect(toNote(withoutTheInvitation + [rename], [], [rename]).isEmpty)
        #expect(toNote(renamed.entries, [], invited) == [removal.hash], "a name for the room hid the removal")

        try room.letIn(sam)
        #expect(toNote(room.entries, [], Array(room.entries.suffix(2))).isEmpty, "an invitation back noted it again")
        let again = try room.alice(try Payload.removal(of: sam.id, heads: []), seeing: room.entries)
        let repeated = try room.alice(try Payload.removal(of: sam.id, heads: []), seeing: room.entries)
        #expect(toNote(room.entries, [removal, again, repeated], []) == [removal.hash, again.hash])
    }

    @Test("The removal a room goes by is noted, even when an earlier one by the same person did not count")
    func theRemovalTheRoomGoesByIsNoted() throws {
        var room = try room()
        let bob = Identity.generate()
        var carol = Author(chain: room.alice.chain)
        try room.letIn(bob)
        try room.letIn(carol.identity)
        let seen = Room.having(room.entries)
        let last = try #require(room.entries.last)
        let first = try room.alice(try Payload.removal(of: bob.id, heads: []))
        let removal = try carol.append(
            try Payload.removal(of: room.alice.identity.id, heads: [last.hash]), clock: seen, at: room.clock, room: room.id)
        room.entries.append(removal)
        try letIn(room.alice.identity, by: &carol, to: &room)
        #expect(room.standing().roster.members.contains(bob.id), "precondition: the first removal did not count")
        let second = try room.alice(try Payload.removal(of: bob.id, heads: []), seeing: room.entries)

        let everything = room.entries.shuffled()
        #expect(room.standing(in: everything).roster.removal(of: bob.id)?.entry == second.hash)
        let noted = room.toNote(viewer: Self.nobody(), in: everything, reading: everything, arriving: everything)
        #expect(noted.contains(second.hash))
        #expect(Set(noted).isSubset(of: [first.hash, removal.hash, second.hash]))
    }

    @Test("Somebody who left twice, seeing their invitation back only the second time, left the second time")
    func leavingAgainOnceTheInvitationIsSeen() throws {
        var room = try room()
        var sam = Author(chain: room.alice.chain)
        try room.letIn(sam.identity)
        _ = try room.write(try Payload.departure(heads: []), by: &sam)
        try room.letIn(sam.identity)
        room.clock += 1
        let unseen = try sam.append(try Payload.departure(heads: []), at: room.clock, room: room.id)
        room.entries.append(unseen)
        let second = try room.write(try Payload.departure(heads: []), by: &sam)

        let opened = Dictionary(uniqueKeysWithValues: room.entries.map { ($0.hash, $0.opened(using: room.alice.chain)) })
        let settling = room.projection(viewer: room.alice.identity.id, room.entries.shuffled())
            .claims(in: room.id) { opened[$0.id] ?? nil }
        let others = settling.claims.indices.filter { settling.claims[$0].entry.id != unseen.hash }
        let walked = settling.walk(cutting: Set(others))
        #expect(Set(walked.took.map { settling.claims[$0].entry.id }).contains(second.hash))
        #expect(walked.took.isDisjoint(with: settling.neverTaking))
        #expect(room.standing().out == [unseen.hash])
    }

    @Test("An answer about one signature is not given for another")
    func signaturesAreRememberedApart() throws {
        let (alice, id, _) = try Author.founding()
        let sam = Identity.generate()
        let invite = try TestInvite.issue(joining: id, joinerKeys: sam.publicKeys, by: alice.identity, at: start)
        var altered = invite
        altered.expiresAt += 1
        let answer = try JoinConfirmedBody.signed(confirming: invite, by: sam)
        let signatures = CheckedSignatures()
        for _ in 0..<2 {
            #expect(signatures.isAuthentic(invite))
            #expect(!signatures.isAuthentic(altered))
            #expect(signatures.confirms(answer, invite))
        }
        let others = try TestInvite.issue(
            joining: id, joinerKeys: Identity.generate().publicKeys, by: alice.identity, at: start)
        #expect(!signatures.confirms(answer, others))
    }

    @Test("Two people who removed each other are settled quickly however often each says it")
    func removingEachOtherManyTimes() throws {
        var room = try room()
        var (sam, carol) = (Author(chain: room.alice.chain), Author(chain: room.alice.chain))
        try room.letIn(sam.identity)
        try room.letIn(carol.identity)
        let seen = Room.having(room.entries)
        for second in 1...600 {
            for (author, other) in [(0, carol.identity.id), (1, sam.identity.id)] {
                let removal = try Payload.removal(of: other, heads: [])
                let at = room.clock + TimeInterval(second)
                room.entries.append(
                    author == 0
                        ? try sam.append(removal, clock: seen, at: at, room: room.id)
                        : try carol.append(removal, clock: seen, at: at, room: room.id))
            }
        }
        var first: Projection.Standing?
        let took = ContinuousClock().measure { first = room.standing() }
        #expect(first?.roster.members.contains(room.alice.identity.id) == true)
        #expect(first?.roster.members.count == 2, "one of the two stays")
        #expect(took < .seconds(2), "it took \(took) to settle")
        for _ in 0..<2 {
            #expect(room.standing(in: room.entries.shuffled()).roster == first?.roster)
        }
    }
}

@MainActor
@Suite("A phone notes a removal once, for somebody the room has known", .serialized, .timeLimit(.minutes(10)), .tags(.membership))
struct WhichRemovalsAreNotedTests {
    private func write(_ people: [ParticipantID], removedBy session: AppSession, in room: RoomID) async throws {
        let removals = try people.map { try Payload.removal(of: $0, heads: []) }
        try await write(removals, by: session, in: room)
    }

    private func write(_ payloads: [Payload], by session: AppSession, in room: RoomID) async throws {
        let me = try #require(session.enrolment)
        let key = try #require(session.writingKey(of: room))
        let chain = try #require(session.chains[room])
        var made: [Entry] = []
        for payload in payloads {
            let entry = try Entry.append(
                after: session.head, author: me.identity.id, device: me.device, clock: session.replica.frontier,
                wallTime: TestSession.now, room: room, payload: payload,
                at: key.epoch, sealedWith: chain.choosing(key.secret, at: key.epoch), alsoFor: nil,
                roomLink: RoomLink(previous: session.roomHeads[room]?.hash))
            session.head = entry.link
            session.roomHeads[room] = entry.link
            _ = try session.replica.integrate(entry)
            made.append(entry)
        }
        try await session.storage.log.append(made)
    }

    private func notes(by person: ParticipantID, on session: AppSession) -> Int {
        session.projection.rendered.count { $0.type == .removalNoted && $0.author == person }
    }

    @Test("What a round has to say about many people is written at once")
    func aRoundWritesItsNotesTogether() async throws {
        let t = try await RoomOfThree.make()
        let sam = try #require(t.sam.enrolment?.identity)
        let guests = (0..<40).map { _ in Identity.generate() }
        let invitations = try guests.flatMap { guest in
            let invite = try TestInvite.issue(
                joining: t.room, joinerKeys: guest.publicKeys, by: sam, at: TestSession.now)
            return [
                try Payload.joinRequest(invite),
                try Payload.joinConfirmed(try JoinConfirmedBody.signed(confirming: invite, by: guest)),
            ]
        }
        func builds(during work: () async throws -> Void) async rethrows -> Int {
            let before = t.carol.projectionBuilds
            try await work()
            return t.carol.projectionBuilds - before
        }
        let carolSyncs = { try await t.carol.sync(through: t.mailbox, media: t.mailbox); return () }

        try await write(invitations, by: t.sam, in: t.room)
        _ = try? await t.sam.sync(through: t.mailbox, media: t.mailbox)
        let meeting = try await builds { for _ in 0..<2 { try await carolSyncs() } }
        try #require(t.carol.roster(of: t.room).members.count == 43, "precondition: Carol knows the guests")
        let told = t.carol.projection.rendered.count { $0.pairLink != nil && $0.author == t.carolID }
        #expect(told >= 40, "Carol sent \(told) links")
        #expect(meeting < 40, "meeting forty people rebuilt the projection \(meeting) times")

        try await write(guests.map(\.id), removedBy: t.sam, in: t.room)
        _ = try? await t.sam.sync(through: t.mailbox, media: t.mailbox)
        let noting = try await builds { try await carolSyncs() }
        #expect(notes(by: t.carolID, on: t.carol) == 40)
        #expect(noting < 40, "noting forty removals rebuilt the projection \(noting) times")
    }

    @Test("A round that brings a thousand removals of people the room never knew writes no notes and stays quick")
    func aThousandRemovalsOfNobody() async throws {
        let t = try await RoomOfThree.make()
        let nobody = (0..<1_000).map { _ in ParticipantID(rawValue: Data((0..<32).map { _ in UInt8.random(in: 0...255) })) }
        try await write(nobody, removedBy: t.sam, in: t.room)
        for _ in 0..<3 { _ = try? await t.sam.sync(through: t.mailbox, media: t.mailbox) }

        let clock = ContinuousClock()
        var longest = Duration.zero
        for _ in 0..<4 {
            longest = max(longest, try await clock.measure { try await t.carol.sync(through: t.mailbox, media: t.mailbox) })
        }
        let held = t.carol.projection.rendered.count { $0.type == .removal }
        try #require(held == 1_000, "precondition: Carol holds every removal, not \(held)")
        #expect(notes(by: t.carolID, on: t.carol) == 0)
        #expect(longest < .seconds(5), "a round took \(longest)")

        var quickest = Duration.seconds(60)
        for _ in 0..<5 {
            quickest = min(quickest, try await clock.measure { try await t.carol.send("hello", to: t.room) })
        }
        #expect(quickest < .milliseconds(500), "a message took \(quickest) to add")
        #expect(t.carol.roster(of: t.room).members == [t.aliceID, t.carolID, t.samID])
    }

    @Test("A removal said over and over by one device is noted once in a round")
    func oneRemovalSaidManyTimes() async throws {
        let t = try await RoomOfThree.make()
        try await write(Array(repeating: t.aliceID, count: 1_000), removedBy: t.sam, in: t.room)
        _ = try? await t.sam.sync(through: t.mailbox, media: t.mailbox)
        try await t.carol.sync(through: t.mailbox, media: t.mailbox)

        #expect(t.carol.roster(of: t.room).members == [t.carolID, t.samID])
        #expect(notes(by: t.carolID, on: t.carol) == 1)
    }

    @Test("Somebody removed, invited back and removed again while a member is away is noted by that member each time it could be timed")
    func removedAgainAfterComingBack() async throws {
        let g = try await Gathering.of("Alice", "Bob", "Carol")
        let room = try await g.room("Lanterns", host: "Alice", guests: ["Bob", "Carol"])
        g.away("Carol")
        try await g["Alice"].remove(g.id("Bob"), from: room)
        for _ in 0..<3 { await g.takeTurns("Alice", "Bob") }
        let invite = try await g["Alice"].invite(
            joinerCode: await g["Bob"].joinerCode(through: g.door("Bob")), joining: room, through: g.door("Alice"))
        try await g["Bob"].redeem(inviteCode: try invite.encoded())
        for _ in 0..<5 { await g.takeTurns("Alice", "Bob") }
        try #require(g["Alice"].roster(of: room).members.contains(g.id("Bob")), "precondition: Bob came back")
        try await g["Alice"].remove(g.id("Bob"), from: room)
        await g.takeTurns("Alice")
        g.back("Carol")
        try await g.settle()

        for name in ["Alice", "Carol"] {
            #expect(!g[name].roster(of: room).members.contains(g.id("Bob")))
        }
        #expect(g["Bob"].roster(of: room).removal(of: g.id("Bob")) != nil, "Bob was never told")
        let carol = g["Carol"]
        let timed = carol.projection.rendered.count { $0.type == .removal && carol.persisted.claimTimes[$0.id] != nil }
        #expect(notes(by: g.id("Carol"), on: carol) == timed)
    }
}
