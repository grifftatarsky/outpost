@testable import CarpenterApp
@testable import CarpenterKit
import CarpenterKitTesting
import Foundation
import Synchronization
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
        await process.pen.reading { await process.session.load() }
    }

    @Test("Only one holds the pen, and it is free the moment it is put down")
    func onlyOne() {
        let (app, other) = (StoragePen(inDirectory: folder), StoragePen(inDirectory: folder))
        #expect(app.take())
        #expect(!other.take())
        app.putDown()
        #expect(other.take())
    }

    @Test("Putting it down says when: at once with nothing being written, else once the write has landed")
    func saysWhenItIsDown() async throws {
        let (app, other) = (StoragePen(inDirectory: folder), StoragePen(inDirectory: folder))
        let downs = Mutex(0)
        let down: @Sendable () -> Void = { downs.withLock { $0 += 1 } }
        #expect(app.take())
        await app.reading {}
        app.putDown(whenDown: down)
        #expect(downs.withLock { $0 } == 1)

        #expect(app.take())
        try await app.write {
            app.putDown(whenDown: down)
            #expect(downs.withLock { $0 } == 1, "it said it was down in the middle of a write")
            #expect(!other.take())
        }
        #expect(downs.withLock { $0 } == 2)
        #expect(other.take())
        other.putDown()

        #expect(app.take())
        await app.reading {}
        try await app.write {
            app.putDown(whenDown: down)
            #expect(app.take())
            #expect(downs.withLock { $0 } == 3, "taken back up, it left somebody waiting")
        }
        #expect(app.isHeld)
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

    @Test("While one reads again, what it still had to write from before is refused")
    func nothingOldIsWrittenWhileReading() async throws {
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

        #expect(app.pen.take())
        let started = AsyncStream.makeStream(of: Void.self)
        let finish = AsyncStream.makeStream(of: Void.self)
        let rereading = Task {
            await app.pen.reading {
                started.continuation.yield()
                for await _ in finish.stream { break }
                await app.session.load()
            }
        }
        for await _ in started.stream { break }
        app.session.persisted.knownRooms.append(RoomID(rawValue: UUID()))
        await #expect(throws: StorageError.heldElsewhere) { try await app.session.saveState() }
        await #expect(throws: StorageError.heldElsewhere) { try await app.session.send("old", to: room) }
        await #expect(throws: StorageError.heldElsewhere) {
            try await app.session.storage.keychain.set(Data([1]), for: KeychainKey("old"), scope: .device)
        }
        finish.continuation.yield()
        await rereading.value

        #expect(!app.pen.isStale)
        try await app.session.send("bread", to: room)
        #expect(app.session.messages(in: room).map(\.body) == ["eggs", "bread"])
        #expect(app.session.forks.isEmpty)
    }

    @Test("What arrived and was not written yet is still there after reading again")
    func whatIsOwedSurvivesReading() async throws {
        let app = process()
        #expect(app.pen.take())
        await reload(app)
        try await app.session.createIdentity(displayName: "Griff")
        let room = try await app.session.createRoom(named: "Kitchen")
        try await app.session.send("milk", to: room)
        let milk = try #require(app.session.replica.allEntries.last)
        try await app.session.storage.log.removeEntries { $0.hash == milk.hash }
        app.session.entriesNotWrittenDown = [milk]

        await reload(app)
        #expect(app.session.messages(in: room).map(\.body) == ["milk"])
        try await app.session.writeDownWhatIsOwed()
        await reload(app)
        #expect(app.session.messages(in: room).map(\.body) == ["milk"])
    }

    @Test("Putting the pen down during a write lets go after the write")
    func aWriteUnderWayIsFinished() async throws {
        let (app, other) = (StoragePen(inDirectory: folder), StoragePen(inDirectory: folder))
        #expect(app.take())
        await app.reading {}
        try await app.write {
            app.putDown()
            #expect(!other.take())
        }
        #expect(other.take())
    }
}
