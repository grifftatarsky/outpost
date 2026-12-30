@testable import CarpenterApp
@testable import CarpenterKit
import CarpenterKitTesting
import Foundation
import Testing

@Suite("Two processes over one set of files take turns", .tags(.membership))
@MainActor
struct OnePenForTwoProcessesTests {
    let folder = TestScratch.root.appending(path: "carpenter-pen-\(UUID().uuidString)")
    let keychain = InMemoryKeychainStore()

    private func process() -> (session: AppSession, pen: StoragePen) {
        let pen = StoragePen(inDirectory: folder)
        let storage = SessionStorage(
            keychain: keychain, log: FileLogStore(url: folder.appending(path: "log.carpenter")),
            documents: FileDocumentStore(url: folder.appending(path: "state.json"))
        ).written(with: pen)
        return (AppSession(storage: storage, clock: TestClock(now: TestSession.now)), pen)
    }

    private func reload(_ process: (session: AppSession, pen: StoragePen)) async {
        process.pen.readsAfresh()
        await process.session.load()
    }

    @Test("Only one holds the pen, and it is free the moment it is put down")
    func onlyOne() {
        let (app, other) = (StoragePen(inDirectory: folder), StoragePen(inDirectory: folder))
        #expect(app.take())
        #expect(!other.take())
        app.putDown()
        #expect(other.take())
    }

    @Test("What one wrote makes the other's copy stale, and a stale copy writes nothing until it reads again")
    func aStaleCopyWritesNothing() async throws {
        let app = process()
        #expect(app.pen.take())
        await reload(app)
        try await app.session.createIdentity(displayName: "Griff")
        let room = try await app.session.createRoom(named: "Kitchen")
        try await app.session.send("milk", to: room)
        app.pen.putDown()

        let other = process()
        #expect(other.pen.take())
        #expect(other.pen.isStale)
        await reload(other)
        try await other.session.send("eggs", to: room)
        other.pen.putDown()

        await #expect(throws: StorageError.heldElsewhere) { try await app.session.send("lost", to: room) }
        #expect(app.pen.take())
        #expect(app.pen.isStale)
        await #expect(throws: StorageError.heldElsewhere) { try await app.session.send("lost", to: room) }

        await reload(app)
        #expect(!app.pen.isStale)
        try await app.session.send("bread", to: room)
        #expect(app.session.messages(in: room).map(\.body) == ["milk", "eggs", "bread"])
        #expect(app.session.forks.isEmpty, "two processes wrote the same position")
    }

    @Test("A holder whose own writes are the newest is not stale when it takes the pen back")
    func ownWritesAreNotNews() async throws {
        let app = process()
        #expect(app.pen.take())
        await reload(app)
        try await app.session.createIdentity(displayName: "Griff")
        app.pen.putDown()
        #expect(app.pen.take())
        #expect(!app.pen.isStale)
        _ = try await app.session.createRoom(named: "Kitchen")
    }

    @Test("A write asks first, so it goes in after what the other process wrote")
    func aWriteAsksFirst() async throws {
        let app = process()
        #expect(app.pen.take())
        await reload(app)
        try await app.session.createIdentity(displayName: "Griff")
        let room = try await app.session.createRoom(named: "Kitchen")
        app.pen.putDown()

        let other = process()
        #expect(other.pen.take())
        await reload(other)
        try await other.session.send("eggs", to: room)
        other.pen.putDown()

        app.session.whenItMayWrite = {
            guard app.pen.take(), app.pen.isStale else { return }
            await reload(app)
        }
        try await app.session.send("bread", to: room)
        #expect(app.session.messages(in: room).map(\.body) == ["eggs", "bread"])
        #expect(app.session.forks.isEmpty)
    }

    @Test("Putting the pen down during a write lets go after the write")
    func aWriteUnderWayIsFinished() async throws {
        let (app, other) = (StoragePen(inDirectory: folder), StoragePen(inDirectory: folder))
        #expect(app.take())
        app.readsAfresh()
        try await app.write {
            app.putDown()
            #expect(!other.take())
        }
        #expect(other.take())
    }
}
