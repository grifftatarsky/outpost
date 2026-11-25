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
}
