import Foundation

public struct OpenDropNote: Hashable, Sendable {
    public let name: String
    public let kind: String
    public let sealed: Data
    public let storedAt: Date
    public let storedBytes: Int

    public init(name: String, kind: String, sealed: Data, storedAt: Date = .distantPast) {
        self.init(name: name, kind: kind, sealed: sealed, storedAt: storedAt, storedBytes: kind.utf8.count + sealed.count)
    }

    public init(record name: String, fields: [String: PacketField], storedAt: Date) {
        let bytes = OpenDropWire.weigh(fields)
        guard fields.count == 2, case .string(let kind)? = fields[OpenDropWire.kind],
            case .data(let sealed)? = fields[OpenDropWire.sealed]
        else {
            self.init(name: name, kind: OpenDropWire.malformed, sealed: Data(), storedAt: storedAt, storedBytes: bytes)
            return
        }
        self.init(name: name, kind: kind, sealed: sealed, storedAt: storedAt, storedBytes: bytes)
    }

    private init(name: String, kind: String, sealed: Data, storedAt: Date, storedBytes: Int) {
        self.name = name
        self.kind = kind
        self.sealed = sealed
        self.storedAt = storedAt
        self.storedBytes = storedBytes
    }
}

public struct OpenDropSummary: Hashable, Sendable {
    public let invite: UUID
    public let openedAt: Date

    public init(invite: UUID, openedAt: Date) {
        self.invite = invite
        self.openedAt = openedAt
    }
}

public enum OpenDropRules {
    public static let noteByteCeiling = 4_096

    public static let claimByteCeiling = 16_384

    public static let lifetime: TimeInterval = 24 * 60 * 60

    public static let expiryGrace: TimeInterval = 10 * 60

    public static let tripNotes = 20

    public static let tripBytes = 262_144

    public static let liveLinksPerPerson = 20

    public static func weigh(_ note: OpenDropNote) -> Int {
        note.storedBytes
    }

    public static func ceiling(for kind: String) -> Int {
        kind == OpenDropWire.claim ? claimByteCeiling : noteByteCeiling
    }

    public static func refuseOverweight(_ note: OpenDropNote) throws {
        let weight = weigh(note)
        let ceiling = ceiling(for: note.kind)
        guard weight <= ceiling else { throw OpenInviteError.tooLarge(bytes: weight, ceiling: ceiling) }
    }
}

public enum OpenDropWire {
    public static let zonePrefix = "Open-"
    public static let recordType = "OpenDrop"
    public static let kind = "kind"
    public static let sealed = "sealed"

    public static let claim = "claim"
    public static let answer = "answer"
    public static let reply = "reply"

    public static let malformed = ""

    static func weigh(_ fields: [String: PacketField]) -> Int {
        fields.reduce(0) { total, field in
            let named = field.key == kind || field.key == sealed ? 0 : field.key.utf8.count
            return total + named + bytes(of: field.value)
        }
    }

    private static func bytes(of field: PacketField) -> Int {
        switch field {
        case .string(let text): text.utf8.count
        case .data(let data): data.count
        case .dataList(let list): list.reduce(0) { $0 + $1.count }
        }
    }
}

public protocol OpenDropMailbox: Sendable {
    func makeOpenDrop(for invite: UUID, in pairs: Pairs) async throws -> PairLink

    func ownOpenDrops(in pairs: Pairs) async throws -> [OpenDropSummary]

    func readOwnOpenDrop(_ invite: UUID, in pairs: Pairs) async throws -> [OpenDropNote]

    func writeOwnOpenDrop(_ note: OpenDropNote, to invite: UUID, in pairs: Pairs) async throws

    func sweepOwnOpenDrop(_ invite: UUID, removing names: Set<String>, in pairs: Pairs) async throws

    func deleteOwnOpenDrop(_ invite: UUID, in pairs: Pairs) async throws

    func readTheirOpenDrop(_ drop: PairLink, in pairs: Pairs) async throws -> [OpenDropNote]

    func writeTheirOpenDrop(_ note: OpenDropNote, to drop: PairLink, in pairs: Pairs) async throws

    func leaveTheirOpenDrop(_ drop: PairLink, in pairs: Pairs) async throws
}
