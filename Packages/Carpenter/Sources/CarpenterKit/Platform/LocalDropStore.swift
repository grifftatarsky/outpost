import Foundation

public struct LocalDropStore: Codable, Sendable {
    public struct Note: Codable, Sendable {
        public var fields: [String: PacketField]
        public var storedAt: Date
    }

    public struct Drop: Codable, Sendable {
        public let owner: String
        public let invite: UUID
        public let url: URL
        public let openedAt: Date
        public var participants: Set<String> = []
        public var notes: [String: Note] = [:]
        public var order: [String] = []

        var summary: OpenDropSummary { OpenDropSummary(invite: invite, openedAt: openedAt) }

        var readable: [OpenDropNote] {
            order.compactMap { name in notes[name].flatMap { LocalDropStore.note(named: name, from: $0) } }
        }
    }

    public private(set) var drops: [URL: Drop] = [:]
    private var serverNow = Date.distantPast

    public init() {}

    private mutating func stamp(_ now: Date) -> Date {
        serverNow = max(serverNow.addingTimeInterval(0.001), now)
        return serverNow
    }

    // MARK: The owner's side

    public mutating func make(for invite: UUID, as owner: String, at now: Date) -> URL {
        if let made = own(invite, as: owner) { return made.url }
        let url = URL(string: "https://icloud.invalid/open/\(UUID().uuidString)")!
        drops[url] = Drop(owner: owner, invite: invite, url: url, openedAt: stamp(now))
        return url
    }

    public func owned(by account: String) -> [OpenDropSummary] {
        drops.values.filter { $0.owner == account }.map(\.summary).sorted { $0.openedAt < $1.openedAt }
    }

    public func notes(ofOwn invite: UUID, as account: String) throws -> [OpenDropNote] {
        drops[try ownURL(invite, as: account)]?.readable ?? []
    }

    public mutating func write(_ note: OpenDropNote, intoOwn invite: UUID, as account: String, at now: Date) throws {
        try OpenDropRules.refuseOverweight(note)
        store(note.name, fields: Self.fields(of: note), in: try ownURL(invite, as: account), at: now)
    }

    public mutating func sweep(_ invite: UUID, removing names: Set<String>, as account: String) throws {
        let url = try ownURL(invite, as: account)
        for name in names { remove(name, from: url) }
    }

    public mutating func delete(_ invite: UUID, as account: String) throws {
        drops[try ownURL(invite, as: account)] = nil
    }

    // MARK: A participant's side

    public mutating func notes(in drop: PairLink, as account: String) throws -> [OpenDropNote] {
        try join(drop, as: account)
        return drops[drop.url]?.readable ?? []
    }

    public mutating func write(_ note: OpenDropNote, into drop: PairLink, as account: String, at now: Date) throws {
        try OpenDropRules.refuseOverweight(note)
        try join(drop, as: account)
        store(note.name, fields: Self.fields(of: note), in: drop.url, at: now)
    }

    public mutating func leave(_ drop: PairLink, as account: String) throws {
        guard drops[drop.url]?.owner == drop.account else { throw OpenInviteError.gone }
        drops[drop.url]?.participants.remove(account)
    }

    public func hasJoined(_ drop: PairLink, as account: String) -> Bool {
        drops[drop.url]?.participants.contains(account) == true
    }

    // MARK: What a modified app can do

    public mutating func writeAnything(
        named name: String, fields: [String: PacketField], into drop: PairLink, as account: String, at now: Date
    ) throws {
        try join(drop, as: account)
        store(name, fields: fields, in: drop.url, at: now)
    }

    public mutating func deleteAnything(named name: String, from drop: PairLink, as account: String) throws {
        try join(drop, as: account)
        remove(name, from: drop.url)
    }

    // MARK: Records

    static func fields(of note: OpenDropNote) -> [String: PacketField] {
        [OpenDropWire.kind: .string(note.kind), OpenDropWire.sealed: .data(note.sealed)]
    }

    static func note(named name: String, from record: Note) -> OpenDropNote? {
        guard case .string(let kind)? = record.fields[OpenDropWire.kind],
            case .data(let sealed)? = record.fields[OpenDropWire.sealed]
        else { return nil }
        return OpenDropNote(name: name, kind: kind, sealed: sealed, storedAt: record.storedAt)
    }

    private func own(_ invite: UUID, as account: String) -> Drop? {
        drops.values.first { $0.owner == account && $0.invite == invite }
    }

    private func ownURL(_ invite: UUID, as account: String) throws -> URL {
        guard let drop = own(invite, as: account) else { throw OpenInviteError.gone }
        return drop.url
    }

    private mutating func join(_ drop: PairLink, as account: String) throws {
        guard let found = drops[drop.url], found.owner == drop.account else { throw OpenInviteError.gone }
        guard found.owner != account else { throw OpenInviteError.yourOwnLink }
        drops[drop.url]?.participants.insert(account)
    }

    private mutating func store(_ name: String, fields: [String: PacketField], in url: URL, at now: Date) {
        let instant = stamp(now)
        let first = drops[url]?.notes[name]?.storedAt
        if first == nil { drops[url]?.order.append(name) }
        drops[url]?.notes[name] = Note(fields: fields, storedAt: first ?? instant)
    }

    private mutating func remove(_ name: String, from url: URL) {
        drops[url]?.notes[name] = nil
        drops[url]?.order.removeAll { $0 == name }
    }
}
