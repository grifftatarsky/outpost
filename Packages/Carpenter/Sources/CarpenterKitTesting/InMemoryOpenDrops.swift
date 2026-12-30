import CarpenterKit
import Foundation

extension InMemoryMailbox: OpenDropMailbox {
    public func makeOpenDrop(for invite: UUID, in pairs: Pairs) throws -> PairLink {
        guard !refusesOpenDrops else { throw OpenInviteError.unavailable }
        let account = seat(pairs)
        return PairLink(account: account, url: openDrops.make(for: invite, as: account, at: clock.now))
    }

    public func ownOpenDrops(in pairs: Pairs) -> [OpenDropSummary] {
        openDrops.owned(by: seat(pairs))
    }

    public func readOwnOpenDrop(_ invite: UUID, in pairs: Pairs) throws -> [OpenDropNote] {
        try openDrops.notes(ofOwn: invite, as: seat(pairs))
    }

    public func writeOwnOpenDrop(_ note: OpenDropNote, to invite: UUID, in pairs: Pairs) throws {
        try failIfAskedToOnThisOpenDropWrite()
        try openDrops.write(note, intoOwn: invite, as: seat(pairs), at: clock.now)
    }

    public func sweepOwnOpenDrop(_ invite: UUID, removing names: Set<String>, in pairs: Pairs) throws {
        try openDrops.sweep(invite, removing: names, as: seat(pairs))
    }

    public func deleteOwnOpenDrop(_ invite: UUID, in pairs: Pairs) throws {
        if failsNextOpenDropDelete {
            failsNextOpenDropDelete = false
            throw MailboxError.unavailable
        }
        try openDrops.delete(invite, as: seat(pairs))
    }

    public func readTheirOpenDrop(_ drop: PairLink, in pairs: Pairs) throws -> [OpenDropNote] {
        let account = seat(pairs)
        try refuseJoiningIfAsked(drop, as: account)
        return try openDrops.notes(in: drop, as: account)
    }

    public func writeTheirOpenDrop(_ note: OpenDropNote, to drop: PairLink, in pairs: Pairs) throws {
        let account = seat(pairs)
        try failIfAskedToOnThisOpenDropWrite()
        try refuseJoiningIfAsked(drop, as: account)
        try openDrops.write(note, into: drop, as: account, at: clock.now)
        guard losesNextOpenDropWriteAnswer else { return }
        losesNextOpenDropWriteAnswer = false
        throw MailboxError.unavailable
    }

    public func leaveTheirOpenDrop(_ drop: PairLink, in pairs: Pairs) throws {
        try openDrops.leave(drop, as: seat(pairs))
    }

    private func refuseJoiningIfAsked(_ drop: PairLink, as account: String) throws {
        guard refusesOpenDrops, !openDrops.hasJoined(drop, as: account) else { return }
        throw OpenInviteError.unavailable
    }

    private func failIfAskedToOnThisOpenDropWrite() throws {
        if let code = refusesOpenDropWritesWith { throw OpenInviteError.refusedByICloud(code: code) }
        guard failsNextOpenDropWrite else { return }
        failsNextOpenDropWrite = false
        throw MailboxError.unavailable
    }

    // MARK: What a test can reach in and do

    public func refuseOpenDrops() { refusesOpenDrops = true }

    public func refuseOpenDropWrites(code: Int?) { refusesOpenDropWritesWith = code }

    public func failNextOpenDropWrite() { failsNextOpenDropWrite = true }

    public func loseNextOpenDropWriteAnswer() { losesNextOpenDropWriteAnswer = true }

    public func failNextSpace() { failsNextSpace = true }

    public func failNextOpenDropDelete() { failsNextOpenDropDelete = true }

    public func writeAnything(named name: String, kind: String, sealed: Data, into drop: PairLink, as account: String)
        throws
    {
        try openDrops.writeAnything(
            named: name, fields: [OpenDropWire.kind: .string(kind), OpenDropWire.sealed: .data(sealed)], into: drop,
            as: account, at: clock.now)
    }

    public func writeAnything(named name: String, fields: [String: PacketField], into drop: PairLink, as account: String)
        throws
    {
        try openDrops.writeAnything(named: name, fields: fields, into: drop, as: account, at: clock.now)
    }

    public func deleteAnything(named name: String, from drop: PairLink, as account: String) throws {
        try openDrops.deleteAnything(named: name, from: drop, as: account)
    }

    public func openDropNoteCount(of invite: UUID) -> Int {
        openDrops.drops.values.filter { $0.invite == invite }.reduce(0) { $0 + $1.notes.count }
    }

    public func openDropParticipants(of invite: UUID) -> Set<String> {
        openDrops.drops.values.filter { $0.invite == invite }.reduce(into: Set<String>()) { $0.formUnion($1.participants) }
    }

    public func storedOpenDrop(of invite: UUID) -> LocalDropStore.Drop? {
        openDrops.drops.values.first { $0.invite == invite }
    }

    public var everyOpenDrop: [OpenDropSummary] {
        openDrops.drops.values.map { OpenDropSummary(invite: $0.invite, openedAt: $0.openedAt) }
            .sorted { $0.openedAt < $1.openedAt }
    }
}

extension InMemoryMailbox: OpenDropForger {
    public func forgeOpenDropRecord(named name: String, fields: [String: PacketField], into drop: PairLink, in pairs: Pairs)
        throws
    {
        try writeAnything(named: name, fields: fields, into: drop, as: seat(pairs))
    }
}

extension SignedInMailbox: OpenDropForger {
    public func forgeOpenDropRecord(named name: String, fields: [String: PacketField], into drop: PairLink, in pairs: Pairs)
        async throws
    {
        try await base.acting(as: account) { try $0.forgeOpenDropRecord(named: name, fields: fields, into: drop, in: pairs) }
    }
}

extension SignedInMailbox: OpenDropMailbox {
    public func makeOpenDrop(for invite: UUID, in pairs: Pairs) async throws -> PairLink {
        try await base.acting(as: account) { try $0.makeOpenDrop(for: invite, in: pairs) }
    }

    public func ownOpenDrops(in pairs: Pairs) async throws -> [OpenDropSummary] {
        await base.acting(as: account) { $0.ownOpenDrops(in: pairs) }
    }

    public func readOwnOpenDrop(_ invite: UUID, in pairs: Pairs) async throws -> [OpenDropNote] {
        try await base.acting(as: account) { try $0.readOwnOpenDrop(invite, in: pairs) }
    }

    public func writeOwnOpenDrop(_ note: OpenDropNote, to invite: UUID, in pairs: Pairs) async throws {
        try await base.acting(as: account) { try $0.writeOwnOpenDrop(note, to: invite, in: pairs) }
    }

    public func sweepOwnOpenDrop(_ invite: UUID, removing names: Set<String>, in pairs: Pairs) async throws {
        try await base.acting(as: account) { try $0.sweepOwnOpenDrop(invite, removing: names, in: pairs) }
    }

    public func deleteOwnOpenDrop(_ invite: UUID, in pairs: Pairs) async throws {
        try await base.acting(as: account) { try $0.deleteOwnOpenDrop(invite, in: pairs) }
    }

    public func readTheirOpenDrop(_ drop: PairLink, in pairs: Pairs) async throws -> [OpenDropNote] {
        try await base.acting(as: account) { try $0.readTheirOpenDrop(drop, in: pairs) }
    }

    public func writeTheirOpenDrop(_ note: OpenDropNote, to drop: PairLink, in pairs: Pairs) async throws {
        try await base.acting(as: account) { try $0.writeTheirOpenDrop(note, to: drop, in: pairs) }
    }

    public func leaveTheirOpenDrop(_ drop: PairLink, in pairs: Pairs) async throws {
        try await base.acting(as: account) { try $0.leaveTheirOpenDrop(drop, in: pairs) }
    }
}
