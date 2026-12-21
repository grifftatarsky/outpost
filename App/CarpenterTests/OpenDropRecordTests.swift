@testable import CarpenterCloudKit
import CarpenterKit
import CloudKit
import Foundation
import Testing

@Suite("A drop's records become notes the trip wire can count")
struct OpenDropRecordTests {
    private let zone = OpenDropRecord.zone(for: UUID())

    private func record(_ name: String, type: String) -> CKRecord {
        CKRecord(recordType: type, recordID: CKRecord.ID(recordName: name, zoneID: zone))
    }

    @Test("A record of another type is left unread and alone weighs over the trip wire",
        arguments: ["Attachment", "SyncPacket", "PairInfo", OpenDropWire.kind, OpenDropWire.sealed, "OpenDrop2"])
    func aRecordOfAnotherTypeTripsTheDrop(_ type: String) {
        let foreign = record("claim-photo", type: type)
        foreign["blob"] = Data(repeating: 1, count: 64) as NSData
        let note = OpenDropRecord.note(leftUnread: foreign)
        #expect(note.name == "claim-photo")
        #expect(note.kind == OpenDropWire.malformed && note.sealed.isEmpty, "a record of another type was read")
        #expect(OpenDropRules.weigh(note) > OpenDropRules.tripBytes, "a record of type \(type) did not trip the drop")
    }

    @Test("One record of another type beside an honest claim puts the drop over the trip wire")
    func oneForeignRecordBesideAClaimTrips() {
        let honest = OpenDropNote(name: "claim-" + String(repeating: "a", count: 64), kind: OpenDropWire.claim, sealed: Data(count: 300))
        let foreign = OpenDropRecord.note(leftUnread: record("claim-photo", type: "Attachment"))
        let notes = [honest, foreign]
        #expect(notes.count <= OpenDropRules.tripNotes)
        #expect(notes.reduce(0) { $0 + OpenDropRules.weigh($1) } > OpenDropRules.tripBytes)
    }

    @Test("An OpenDrop record left unread past the count weighs nothing, because the count has already tripped")
    func anOpenDropLeftUnreadWeighsNothing() {
        let note = OpenDropRecord.note(leftUnread: record("claim-" + String(repeating: "b", count: 64), type: OpenDropWire.recordType))
        #expect(note.kind == OpenDropWire.malformed && note.sealed.isEmpty)
        #expect(OpenDropRules.weigh(note) == 0)
    }
}
