import CarpenterKit
import CarpenterKitTesting
import Foundation
import Testing

@testable import CarpenterApp

@MainActor
@Suite("A payload of another app's kind rides a room like any entry", .serialized)
struct AppPayloadTests {
    static let kind = PayloadType(rawValue: 0x6275_6C01)

    @Test("it reaches the other member sealed, in the room's order, and reads back whole")
    func crosses() async throws {
        let mailbox = InMemoryMailbox()
        let host = TestSession.make(), guest = TestSession.make()
        for session in [host, guest] { await session.load() }
        try await host.createIdentity(displayName: "Host")
        try await guest.createIdentity(displayName: "Guest")
        let room = try await host.createRoom(named: "Kitchen")
        try await join(guest, into: room, of: host, through: mailbox)

        try await host.write(Payload(type: Self.kind, body: Data([1])), in: room)
        try await guest.write(Payload(type: Self.kind, body: Data([2])), in: room)
        for _ in 0..<5 {
            try await host.sync(through: mailbox)
            try await guest.sync(through: mailbox)
        }

        let seen = guest.payloads(of: Self.kind, in: room)
        #expect(Set(seen.map(\.payload.body)) == [Data([1]), Data([2])])
        #expect(seen.map(\.id) == host.payloads(of: Self.kind, in: room).map(\.id))
        #expect(Set(seen.map(\.author)) == [host.enrolment?.identity.id, guest.enrolment?.identity.id])
    }

    @Test("one of this app's own kinds is refused, so the public call cannot forge a removal or a key change")
    func refusesOwnKinds() async throws {
        let host = TestSession.make()
        await host.load()
        try await host.createIdentity(displayName: "Host")
        let room = try await host.createRoom(named: "Kitchen")

        for kind in PayloadType.allKnown {
            await #expect(throws: AppSessionError.cannotWriteThere) {
                try await host.write(Payload(type: kind, body: Data()), in: room)
            }
        }
    }

    @Test("a member removed from the room is not read after the removal")
    func removedAuthor() async throws {
        let mailbox = InMemoryMailbox()
        let host = TestSession.make(), guest = TestSession.make()
        for session in [host, guest] { await session.load() }
        try await host.createIdentity(displayName: "Host")
        try await guest.createIdentity(displayName: "Guest")
        let room = try await host.createRoom(named: "Kitchen")
        try await join(guest, into: room, of: host, through: mailbox)

        try await host.remove(try #require(guest.enrolment?.identity.id), from: room)
        try await guest.write(Payload(type: Self.kind, body: Data([7])), in: room)
        for _ in 0..<5 {
            try await guest.sync(through: mailbox)
            try await host.sync(through: mailbox)
        }

        #expect(host.payloads(of: Self.kind, in: room).isEmpty)
    }

    @Test("nobody collects it for nine days: it is owed again, where a message is not")
    func owedAgainAfterExpiry() async throws {
        let clock = TestClock(now: TestSession.now)
        let mailbox = InMemoryMailbox(clock: clock)
        let host = TestSession.make(clock: clock), guest = TestSession.make(clock: clock)
        for session in [host, guest] { await session.load() }
        try await host.createIdentity(displayName: "Host")
        try await guest.createIdentity(displayName: "Guest")
        let room = try await host.createRoom(named: "Kitchen")
        try await join(guest, into: room, of: host, through: mailbox)

        try await host.write(Payload(type: Self.kind, body: Data([1])), in: room)
        for _ in 0..<12 {
            clock.advance(by: 86_400)
            try await host.sync(through: mailbox)
        }
        for _ in 0..<6 {
            try await host.sync(through: mailbox)
            try await guest.sync(through: mailbox)
        }

        #expect(guest.payloads(of: Self.kind, in: room).map(\.payload.body) == [Data([1])])
        #expect(PayloadType.post.isOwedAgainWhenAPacketExpires == false)
        #expect(PayloadType.removal.isOwedAgainWhenAPacketExpires)
    }
}
