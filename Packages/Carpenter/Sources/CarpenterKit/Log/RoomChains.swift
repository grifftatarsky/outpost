import Foundation

public struct RoomChains: Sendable {
    struct Link: Sendable {
        let feed: FeedKey
        let room: RoomID
        let previous: EntryHash?
    }

    private var links: [EntryHash: Link] = [:]

    public init(_ entries: [Entry] = []) {
        for entry in entries {
            guard let room = entry.room, let link = entry.roomLink else { continue }
            links[entry.hash] = Link(feed: entry.feedKey, room: room, previous: link.previous)
        }
    }

    func author(of entry: EntryHash) -> ParticipantID? { links[entry]?.feed.author }

    func previous(to entry: EntryHash) -> EntryHash? {
        guard let link = links[entry], let previous = link.previous, let before = links[previous],
            before.feed == link.feed, before.room == link.room
        else { return nil }
        return previous
    }
}
