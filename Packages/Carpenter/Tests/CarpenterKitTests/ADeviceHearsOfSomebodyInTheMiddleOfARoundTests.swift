@testable import CarpenterApp
@testable import CarpenterKit
import CarpenterKitTesting
import Foundation
import Testing

@MainActor
@Suite(
    "A device hears of somebody in the middle of a round", .serialized, .timeLimit(.minutes(10)),
    .tags(.membership, .manyDevices))
struct ADeviceHearsOfSomebodyInTheMiddleOfARoundTests {
    @Test("A tablet told of a room while its round is running sends nothing that round, reports nothing, and sends on the next")
    func aTabletToldOfARoomMidRoundSendsOnTheNext() async throws {
        let g = try await Gathering.of("Alice", "Bob")
        try await g.secondDevice("Bob's tablet", of: "Bob")
        g.away("Bob's tablet")
        let room = try await g.room("Lanterns", host: "Alice", guests: ["Bob"])
        g.back("Bob's tablet")
        let tablet = g["Bob's tablet"], phone = g["Bob"]
        try #require(tablet.rooms.isEmpty, "precondition: the tablet has not heard of the room")

        await g.door("Bob's tablet").before(call: 1) { @MainActor in
            for _ in 0..<12 where tablet.rooms.isEmpty {
                await phone.refreshDeviceSync()
                await tablet.refreshDeviceSync()
            }
            try? await tablet.send("from the tablet", to: room)
        }
        let first = try await tablet.sync(through: g.door("Bob's tablet"))
        try #require(!tablet.rooms.isEmpty, "precondition: the tablet heard of the room during its round")
        #expect(first.sendFailure == nil)
        #expect(first.packetsWritten == 0)

        try await g.settle()
        #expect(g.shows("from the tablet", in: room, on: "Alice"))
    }

    @Test("Somebody heard of while others were written to is still owed the message, and is rung when it reaches them")
    func somebodyHeardOfMidRoundIsStillOwedAndStillRung() async throws {
        let g = try await Gathering.of("Alice", "Bob", "Carol")
        let kites = try await g.room("Kites", host: "Carol", guests: ["Bob"])
        try await g.secondDevice("Bob's tablet", of: "Bob")
        g.away("Bob's tablet")
        let room = try await g.room("Lanterns", host: "Alice", guests: ["Bob"])
        g.back("Bob's tablet")
        let tablet = g["Bob's tablet"], phone = g["Bob"]
        let door = g.door("Bob's tablet")
        let alice = g.id("Alice"), carol = g.id("Carol")
        try #require(tablet.rooms.map(\.id) == [kites], "precondition: the tablet knows Carol's room and not Alice's")

        await door.before(call: 1) { @MainActor in
            for _ in 0..<12 where tablet.rooms.count < 2 {
                await phone.refreshDeviceSync()
                await tablet.refreshDeviceSync()
            }
            try? await tablet.send("from the tablet", to: room)
        }
        let first = try await tablet.sync(through: door)
        let firstCalls = await door.calls
        try #require(tablet.rooms.count == 2, "precondition: the tablet heard of the room during its round")
        try #require(
            firstCalls.contains { $0.call == .put && $0.peer == carol },
            "precondition: somebody else was written to in the same round")
        try #require(!firstCalls.contains { $0.peer == alice && ($0.call == .put || $0.call == .ring) })
        #expect(first.sendFailure == nil)
        #expect(first.skipped == [alice], "the round reads as having reached everybody")
        #expect(tablet.roomsWithUnsentMessages.contains(room), "the message reads as sent to everybody in its room")

        _ = try await tablet.sync(through: door)
        let later = await door.calls.dropFirst(firstCalls.count)
        #expect(later.contains { $0.call == .put && $0.peer == alice }, "the message never went to Alice")
        #expect(later.contains { $0.call == .ring && $0.peer == alice }, "Alice was handed the message and never rung")
        #expect(!tablet.roomsWithUnsentMessages.contains(room))

        try await g.settle()
        #expect(g.shows("from the tablet", in: room, on: "Alice"))
    }
}
