import CarpenterKit
import Foundation

public struct RoomPayload: Identifiable, Hashable, Sendable {
    public let id: EntryHash
    public let author: ParticipantID
    public let device: DeviceID
    public let wallTime: Date
    public let payload: Payload
}

extension AppSession {
    public func write(_ payload: Payload, in room: RoomID) async throws {
        guard !PayloadType.allKnown.contains(payload.type) else { throw AppSessionError.cannotWriteThere }
        try await append(payload, to: room, isWall: false)
    }

    public func payloads(of type: PayloadType, in room: RoomID) -> [RoomPayload] {
        let projected = projection
        return projected.payloads(
            of: type, in: room, outOfRoom: outOfRoom(in: room, of: projected), opening: payloadOpener()
        ).map {
            RoomPayload(
                id: $0.entry.id, author: $0.entry.author, device: $0.entry.device,
                wallTime: $0.entry.wallTime, payload: $0.payload)
        }
    }
}
