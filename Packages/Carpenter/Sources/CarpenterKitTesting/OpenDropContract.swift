import CarpenterKit
import Foundation

public struct OpenDropContractBreach: Error, CustomStringConvertible, Sendable {
    public let rule: OpenDropContract.Rule
    public let saw: String

    public init(_ rule: OpenDropContract.Rule, _ saw: String) {
        self.rule = rule
        self.saw = saw
    }

    public var description: String { "\(rule.rawValue) broken (\(rule.promise)): \(saw)" }
}

public protocol OpenDropForger: Sendable {
    func forgeOpenDropRecord(named name: String, fields: [String: PacketField], into drop: PairLink, in pairs: Pairs)
        async throws
}

public enum OpenDropContract {
    public typealias Store = any Mailbox & OpenDropMailbox

    public enum Rule: String, CaseIterable, Sendable {
        case d1 = "D1"
        case d2 = "D2"
        case d3 = "D3"
        case d4 = "D4"
        case d5 = "D5"
        case d6 = "D6"
        case d7 = "D7"
        case d8 = "D8"
        case d9 = "D9"
        case d10 = "D10"
        case d11 = "D11"

        public var promise: String {
            switch self {
            case .d1: "a drop made is listed by ownOpenDrops with a store time, and only by its owner's account"
            case .d2: "a participant holding the link reads the drop and writes a note; the owner reads it with the same bytes"
            case .d3: "the owner's note is read by the participant with the same bytes"
            case .d4: "a claim over 16,384 bytes is refused before anything is stored, from either side; one at 16,384 goes"
            case .d5: "once the owner deletes the drop, the participant's read and write throw gone, and it is not listed"
            case .d6: "the owner removing named notes removes only those"
            case .d7: "a participant writing over its own note replaces it, keeping its name"
            case .d8: "nothing in a drop is listed by sentPackets, fetched by fetch, or counted as a space"
            case .d9: "what the owner learns of a participant is an account name and nothing else"
            case .d10: "whether a participant can delete another participant's note is recorded, not promised"
            case .d11:
                "the owner reads every record in the drop: one with a field missing, of another type or extra comes back with no kind and its whole stored size"
            }
        }

        public var needsAParticipant: Bool {
            steps.contains { $0.role == .participant }
        }

        var steps: [DropStep] {
            switch self {
            case .d1:
                [.owner { try await $0.makeAndFindItListed() }, .participant { try await $0.joinAndFindNothingListed() }]
            case .d2:
                [
                    .owner { try await $0.makeAndPassTheLink() },
                    .participant { try await $0.joinAndWriteANote() },
                    .owner { try await $0.readTheirNoteAsItWent() },
                ]
            case .d3:
                [
                    .owner { try await $0.makeWriteAndPassTheLink() },
                    .participant { try await $0.readTheOwnersNoteAsItWent() },
                ]
            case .d4:
                [
                    .owner { try await $0.makeAndHoldTheCeiling() },
                    .participant { try await $0.holdTheCeilingFromOutside() },
                    .owner { try await $0.findOnlyTheNotesAtTheCeiling() },
                ]
            case .d5:
                [
                    .owner { try await $0.makeAndPassTheLink() },
                    .participant { try await $0.joinAndWriteANote() },
                    .owner { try await $0.deleteAndFindItGone() },
                    .participant { try await $0.findTheDropGone() },
                ]
            case .d6:
                [.owner { try await $0.sweepTwoOfThree() }]
            case .d7:
                [
                    .owner { try await $0.makeAndPassTheLink() },
                    .participant { try await $0.writeANoteTwice() },
                    .owner { try await $0.readTheNoteWrittenTwice() },
                ]
            case .d8:
                [.owner { try await $0.makeAndFindNoPacketOrSpace() }]
            case .d9:
                [
                    .owner { try await $0.makeAndPassTheLink() },
                    .participant { try await $0.joinWriteAndSayWhoIAm() },
                ]
            case .d10:
                [
                    .owner { try await $0.makeWriteAndPassTheLink() },
                    .participant { try await $0.joinWriteAndSayWhoIAm() },
                ]
            case .d11:
                [
                    .owner { try await $0.makeAndPassTheLink() },
                    .participant { try await $0.forgeMalformedRecords() },
                    .owner { try await $0.readEveryForgedRecordWhole() },
                ]
            }
        }
    }

    public enum Role: String, Sendable {
        case owner, participant
    }

    public static func run(
        _ rule: Rule, as role: Role, on store: Store, board: any ContractBoard,
        afterWrite: @escaping MailboxContract.AfterWrite
    ) async throws {
        let side = DropSide(role, of: rule, on: store, board: board, afterWrite: afterWrite)
        for step in rule.steps where step.role == role { try await step.run(side) }
    }

    @discardableResult
    public static func runBothRoles(
        _ rule: Rule, owner: Store, participant: Store, afterWrite: @escaping MailboxContract.AfterWrite
    ) async throws -> MemoryBoard {
        let board = MemoryBoard()
        let sides = [
            Role.owner: DropSide(.owner, of: rule, on: owner, board: board, afterWrite: afterWrite),
            Role.participant: DropSide(.participant, of: rule, on: participant, board: board, afterWrite: afterWrite),
        ]
        for step in rule.steps { try await step.run(sides[step.role]!) }
        return board
    }

    @discardableResult
    public static func runBothRoles(_ rule: Rule, on store: Store, afterWrite: @escaping MailboxContract.AfterWrite)
        async throws -> MemoryBoard
    {
        try await runBothRoles(rule, owner: store, participant: store, afterWrite: afterWrite)
    }

    public static func boardName(_ rule: Rule, _ role: Role, _ name: String) -> String {
        "\(rule.rawValue)-\(role.rawValue)-\(name)"
    }

    public static func link(from text: String) -> PairLink? {
        let parts = text.split(separator: "\n", maxSplits: 1).map(String.init)
        guard parts.count == 2, let url = URL(string: parts[1]) else { return nil }
        return PairLink(account: parts[0], url: url)
    }

    static func text(of link: PairLink) -> String { link.account + "\n" + link.url.absoluteString }
}

struct DropStep: Sendable {
    let role: OpenDropContract.Role
    let run: @Sendable (DropSide) async throws -> Void

    static func owner(_ run: @escaping @Sendable (DropSide) async throws -> Void) -> DropStep {
        DropStep(role: .owner, run: run)
    }

    static func participant(_ run: @escaping @Sendable (DropSide) async throws -> Void) -> DropStep {
        DropStep(role: .participant, run: run)
    }
}

actor DropSide {
    private let role: OpenDropContract.Role
    private let rule: OpenDropContract.Rule
    private let store: OpenDropContract.Store
    private let board: any ContractBoard
    private let afterWrite: MailboxContract.AfterWrite
    private let identity = Identity.generate()
    private let invite = UUID()
    private let pairs: Pairs

    init(
        _ role: OpenDropContract.Role, of rule: OpenDropContract.Rule, on store: OpenDropContract.Store,
        board: any ContractBoard, afterWrite: @escaping MailboxContract.AfterWrite
    ) {
        self.role = role
        self.rule = rule
        self.store = store
        self.board = board
        self.afterWrite = afterWrite
        pairs = Pairs(me: identity.id, hints: [:])
    }

    private func breach(_ saw: String) -> OpenDropContractBreach {
        OpenDropContractBreach(rule, "\(role.rawValue) \(saw)")
    }

    private func post(_ value: String, as name: String) async throws {
        try await board.leave(value, as: OpenDropContract.boardName(rule, role, name))
    }

    private func theirs(_ name: String) async throws -> String {
        let other: OpenDropContract.Role = role == .owner ? .participant : .owner
        let value = try await board.read(OpenDropContract.boardName(rule, other, name))
        try await afterWrite()
        return value
    }

    private func theirLink() async throws -> PairLink {
        guard let link = OpenDropContract.link(from: try await theirs("link")) else {
            throw breach("read a link that is not a drop link off the board")
        }
        return link
    }

    private func theirNote() async throws -> (name: String, kind: String, sealed: Data) {
        let parts = try await theirs("note").split(separator: "\n").map(String.init)
        guard parts.count == 3, let sealed = Data(base64Encoded: parts[2]) else {
            throw breach("read a note that is not a note off the board")
        }
        return (parts[0], parts[1], sealed)
    }

    private func postNote(_ note: OpenDropNote) async throws {
        try await post([note.name, note.kind, note.sealed.base64EncodedString()].joined(separator: "\n"), as: "note")
    }

    private func note(_ kind: String, weighing weight: Int? = nil) -> OpenDropNote {
        let name = kind + "-" + Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }).lowercaseHex
        let bytes = (weight ?? (512 + kind.utf8.count)) - kind.utf8.count
        return OpenDropNote(name: name, kind: kind, sealed: Data((0..<bytes).map { _ in UInt8.random(in: .min ... .max) }))
    }

    private func make() async throws -> PairLink {
        let link = try await store.makeOpenDrop(for: invite, in: pairs)
        try await afterWrite()
        return link
    }

    private func refusal(of write: @Sendable () async throws -> Void) async -> (any Error)? {
        do {
            try await write()
            return nil
        } catch {
            return error
        }
    }

    // MARK: The owner

    func makeAndFindItListed() async throws {
        let link = try await make()
        let listed = try await store.ownOpenDrops(in: pairs).filter { $0.invite == invite }
        guard listed.count == 1, let drop = listed.first else {
            throw breach("found the drop it made listed \(listed.count) time(s)")
        }
        guard drop.openedAt > .distantPast, drop.openedAt < .distantFuture else {
            throw breach("found its drop listed with no store time")
        }
        try await post(OpenDropContract.text(of: link), as: "link")
        try await post(invite.uuidString, as: "invite")
    }

    func makeAndPassTheLink() async throws {
        try await post(OpenDropContract.text(of: try await make()), as: "link")
        try await post(invite.uuidString, as: "invite")
    }

    func makeWriteAndPassTheLink() async throws {
        let link = try await make()
        let mine = note(OpenDropWire.answer)
        try await store.writeOwnOpenDrop(mine, to: invite, in: pairs)
        try await afterWrite()
        try await postNote(mine)
        try await post(OpenDropContract.text(of: link), as: "link")
        try await post(invite.uuidString, as: "invite")
    }

    func readTheirNoteAsItWent() async throws {
        let written = try await theirNote()
        let found = try await store.readOwnOpenDrop(invite, in: pairs).filter { $0.name == written.name }
        guard found.count == 1, let read = found.first else {
            throw breach("found the participant's note \(found.count) time(s)")
        }
        guard read.kind == written.kind, read.sealed == written.sealed else {
            throw breach("read the participant's note with other bytes than were written")
        }
        guard read.storedAt > .distantPast else { throw breach("read a note with no store time") }
    }

    func makeAndHoldTheCeiling() async throws {
        let link = try await make()
        try await holdTheCeiling(writing: { note in try await self.store.writeOwnOpenDrop(note, to: self.invite, in: self.pairs) })
        try await post(OpenDropContract.text(of: link), as: "link")
    }

    func findOnlyTheNotesAtTheCeiling() async throws {
        let wanted = Set([try await board.read(OpenDropContract.boardName(rule, .owner, "at")), try await theirs("at")])
        let found = Set(try await store.readOwnOpenDrop(invite, in: pairs).map(\.name))
        guard found == wanted else {
            throw breach("found \(found.count) note(s) where the two at the ceiling should be all there is")
        }
    }

    func deleteAndFindItGone() async throws {
        _ = try await theirs("joined")
        try await store.deleteOwnOpenDrop(invite, in: pairs)
        try await afterWrite()
        guard try await !store.ownOpenDrops(in: pairs).contains(where: { $0.invite == invite }) else {
            throw breach("still lists a drop it deleted")
        }
        guard case .gone? = await refusal(of: { _ = try await self.store.readOwnOpenDrop(self.invite, in: self.pairs) }) as? OpenInviteError
        else { throw breach("read a drop it deleted without hearing it was gone") }
        try await post("deleted", as: "deleted")
    }

    func sweepTwoOfThree() async throws {
        _ = try await make()
        let written = [note(OpenDropWire.claim), note(OpenDropWire.claim), note(OpenDropWire.answer)]
        for note in written { try await store.writeOwnOpenDrop(note, to: invite, in: pairs) }
        try await afterWrite()
        try await store.sweepOwnOpenDrop(
            invite, removing: [written[0].name, written[2].name, "claim-never-written"], in: pairs)
        try await afterWrite()
        let left = try await store.readOwnOpenDrop(invite, in: pairs)
        guard left.map(\.name) == [written[1].name], left.first?.sealed == written[1].sealed else {
            throw breach("removing two of three notes left \(left.count)")
        }
    }

    func readTheNoteWrittenTwice() async throws {
        let written = try await theirNote()
        let found = try await store.readOwnOpenDrop(invite, in: pairs)
        guard found.count == 1, let read = found.first, read.name == written.name else {
            throw breach("found \(found.count) note(s) after one note was written twice")
        }
        guard read.kind == written.kind, read.sealed == written.sealed else {
            throw breach("read the first writing of a note that was written over")
        }
    }

    func readEveryForgedRecordWhole() async throws {
        let forged = Dictionary(
            uniqueKeysWithValues: try await theirs("forged").split(separator: "\n").compactMap { line -> (String, Int)? in
                let parts = line.split(separator: " ").map(String.init)
                guard parts.count == 2, let bytes = Int(parts[1]) else { return nil }
                return (parts[0], bytes)
            })
        let read = try await store.readOwnOpenDrop(invite, in: pairs)
        for (name, bytes) in forged {
            guard let note = read.first(where: { $0.name == name }) else { throw breach("did not read the forged record \(name)") }
            guard note.kind == OpenDropWire.malformed, note.sealed.isEmpty else {
                throw breach("read the forged record \(name) as a note of kind \(note.kind)")
            }
            guard OpenDropRules.weigh(note) >= bytes else {
                throw breach("weighed the forged record \(name) at \(OpenDropRules.weigh(note)) bytes, under the \(bytes) it holds")
            }
        }
    }

    func makeAndFindNoPacketOrSpace() async throws {
        let them = try MailboxContract.someone(for: identity)
        let pairs = Pairs.of(them)
        let sentBefore = Set(try await store.sentPackets(in: pairs).keys)
        _ = try await store.makeOpenDrop(for: invite, in: pairs)
        try await store.writeOwnOpenDrop(note(OpenDropWire.claim), to: invite, in: pairs)
        try await afterWrite()
        guard Set(try await store.sentPackets(in: pairs).keys) == sentBefore else {
            throw breach("found a note in a drop listed as a sent packet")
        }
        guard try await store.fetch(from: them.them, for: [them.incomingTag(window: 1)], in: pairs).isEmpty else {
            throw breach("fetched something from a drop as a packet")
        }
        guard try await !store.reads(them.them, in: pairs) else { throw breach("counted a drop as a space it reads") }
    }

    // MARK: The participant

    func joinAndFindNothingListed() async throws {
        let link = try await theirLink()
        guard try await store.readTheirOpenDrop(link, in: pairs).isEmpty else {
            throw breach("read notes in a drop nobody had written into")
        }
        guard let invite = UUID(uuidString: try await theirs("invite")) else { throw breach("read no invite id") }
        guard try await !store.ownOpenDrops(in: pairs).contains(where: { $0.invite == invite }) else {
            throw breach("found somebody else's drop listed as its own")
        }
    }

    func joinAndWriteANote() async throws {
        let link = try await theirLink()
        _ = try await store.readTheirOpenDrop(link, in: pairs)
        let mine = note(OpenDropWire.claim)
        try await store.writeTheirOpenDrop(mine, to: link, in: pairs)
        try await afterWrite()
        try await postNote(mine)
        try await post("joined", as: "joined")
    }

    func readTheOwnersNoteAsItWent() async throws {
        let link = try await theirLink()
        let written = try await theirNote()
        let found = try await store.readTheirOpenDrop(link, in: pairs).filter { $0.name == written.name }
        guard found.count == 1, let read = found.first, read.kind == written.kind, read.sealed == written.sealed else {
            throw breach("did not read the owner's note with the bytes it was written with")
        }
    }

    func holdTheCeilingFromOutside() async throws {
        let link = try await theirLink()
        try await holdTheCeiling(writing: { note in try await self.store.writeTheirOpenDrop(note, to: link, in: self.pairs) })
    }

    func findTheDropGone() async throws {
        let link = try await theirLink()
        _ = try await theirs("deleted")
        guard case .gone? = await refusal(of: { _ = try await self.store.readTheirOpenDrop(link, in: self.pairs) }) as? OpenInviteError
        else { throw breach("read a deleted drop without hearing it was gone") }
        let late = note(OpenDropWire.claim)
        guard case .gone? = await refusal(of: { try await self.store.writeTheirOpenDrop(late, to: link, in: self.pairs) }) as? OpenInviteError
        else { throw breach("wrote into a deleted drop without hearing it was gone") }
    }

    func writeANoteTwice() async throws {
        let link = try await theirLink()
        let first = note(OpenDropWire.claim)
        try await store.writeTheirOpenDrop(first, to: link, in: pairs)
        try await afterWrite()
        let again = OpenDropNote(name: first.name, kind: OpenDropWire.reply, sealed: note(OpenDropWire.reply).sealed)
        try await store.writeTheirOpenDrop(again, to: link, in: pairs)
        try await afterWrite()
        let found = try await store.readTheirOpenDrop(link, in: pairs).filter { $0.name == first.name }
        guard found.count == 1, found.first?.sealed == again.sealed, found.first?.kind == again.kind else {
            throw breach("writing over its own note did not replace it")
        }
        try await postNote(again)
    }

    func joinWriteAndSayWhoIAm() async throws {
        let link = try await theirLink()
        _ = try await store.readTheirOpenDrop(link, in: pairs)
        let mine = note(OpenDropWire.claim)
        try await store.writeTheirOpenDrop(mine, to: link, in: pairs)
        try await afterWrite()
        try await postNote(mine)
        try await post(try await store.account(in: pairs), as: "account")
    }

    func forgeMalformedRecords() async throws {
        guard let forger = store as? any OpenDropForger else { throw breach("cannot write a record of its own making") }
        let link = try await theirLink()
        _ = try await store.readTheirOpenDrop(link, in: pairs)
        let blob = Data(repeating: 5, count: 2_000)
        let records: [(name: String, fields: [String: PacketField], bytes: Int)] = [
            ("claim-nokind", [OpenDropWire.sealed: .data(blob)], 2_000),
            ("claim-datakind", [OpenDropWire.kind: .data(Data(OpenDropWire.claim.utf8)), OpenDropWire.sealed: .data(blob)], 2_005),
            ("claim-textsealed", [OpenDropWire.kind: .string(OpenDropWire.claim), OpenDropWire.sealed: .string("x")], 6),
            (
                "claim-extra",
                [
                    OpenDropWire.kind: .string(OpenDropWire.claim), OpenDropWire.sealed: .data(Data(count: 8)),
                    "padding": .data(Data(repeating: 6, count: 20_000)),
                ], 20_020
            ),
        ]
        for record in records {
            try await forger.forgeOpenDropRecord(named: record.name, fields: record.fields, into: link, in: pairs)
        }
        try await afterWrite()
        try await post(records.map { "\($0.name) \($0.bytes)" }.joined(separator: "\n"), as: "forged")
    }

    // MARK: Either side

    private func holdTheCeiling(writing write: @escaping @Sendable (OpenDropNote) async throws -> Void) async throws {
        let ceiling = OpenDropRules.ceiling(for: OpenDropWire.claim)
        let over = note(OpenDropWire.claim, weighing: ceiling + 1)
        let refused = await refusal(of: { try await write(over) })
        guard case .tooLarge(let bytes, let limit)? = refused as? OpenInviteError, bytes == ceiling + 1, limit == ceiling
        else { throw breach("wrote a note over the ceiling, or was refused for something else: \(String(describing: refused))") }
        let at = note(OpenDropWire.claim, weighing: ceiling)
        try await write(at)
        try await afterWrite()
        try await post(at.name, as: "at")
        try await post(over.name, as: "over")
    }
}
