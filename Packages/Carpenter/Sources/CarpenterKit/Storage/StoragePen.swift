import Foundation
import Synchronization

#if canImport(Darwin)
    import Darwin
#endif

public final class StoragePen: Sendable {
    private struct Hold {
        var descriptor: Int32?
        var lastRead: String?
        var hasSigned = false
        var writing = 0
        var isWanted = false
    }

    private let url: URL
    private let hold = Mutex(Hold())

    public init(inDirectory directory: URL) {
        url = directory.appending(path: ".pen")
    }

    deinit {
        hold.withLock { Self.release(&$0) }
    }

    @discardableResult
    public func take() -> Bool {
        hold.withLock { hold in
            hold.isWanted = true
            guard hold.descriptor == nil else { return true }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let descriptor = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
            guard descriptor >= 0 else { return false }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                close(descriptor)
                return false
            }
            hold.descriptor = descriptor
            hold.hasSigned = false
            return true
        }
    }

    public func putDown() {
        hold.withLock { hold in
            hold.isWanted = false
            if hold.writing == 0 { Self.release(&hold) }
        }
    }

    public var isHeld: Bool { hold.withLock { $0.descriptor != nil } }

    public var isStale: Bool {
        hold.withLock { hold in hold.descriptor.map { Self.mark(in: $0) != hold.lastRead } ?? true }
    }

    public func readsAfresh() {
        hold.withLock { hold in
            if let descriptor = hold.descriptor { hold.lastRead = Self.mark(in: descriptor) }
        }
    }

    func write<Result: Sendable>(_ work: @Sendable () async throws -> Result) async throws -> Result {
        try begin()
        defer { end() }
        return try await work()
    }

    private func begin() throws {
        try hold.withLock { hold in
            guard hold.isWanted, let descriptor = hold.descriptor, Self.mark(in: descriptor) == hold.lastRead else {
                throw StorageError.heldElsewhere
            }
            if !hold.hasSigned {
                let mark = UUID().uuidString
                guard pwrite(descriptor, mark, mark.utf8.count, 0) == mark.utf8.count else { throw StorageError.heldElsewhere }
                hold.lastRead = mark
                hold.hasSigned = true
            }
            hold.writing += 1
        }
    }

    private func end() {
        hold.withLock { hold in
            hold.writing -= 1
            if hold.writing == 0, !hold.isWanted { Self.release(&hold) }
        }
    }

    private static func release(_ hold: inout Hold) {
        guard let descriptor = hold.descriptor else { return }
        flock(descriptor, LOCK_UN)
        close(descriptor)
        hold.descriptor = nil
    }

    private static func mark(in descriptor: Int32) -> String? {
        var bytes = [UInt8](repeating: 0, count: 36)
        guard pread(descriptor, &bytes, bytes.count, 0) == bytes.count else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }
}

public struct PennedLogStore: LogStore {
    private let inner: any LogStore
    private let pen: StoragePen

    public init(_ inner: any LogStore, pen: StoragePen) {
        self.inner = inner
        self.pen = pen
    }

    public func append(_ entries: [Entry]) async throws {
        try await pen.write { try await inner.append(entries) }
    }

    public func loadAll() async throws -> LoadedLog { try await inner.loadAll() }

    public func removeAll() async throws { try await pen.write { try await inner.removeAll() } }

    @discardableResult
    public func removeEntries(where shouldRemove: @escaping @Sendable (Entry) -> Bool) async throws -> Int {
        try await pen.write { try await inner.removeEntries(where: shouldRemove) }
    }
}

public struct PennedDocumentStore: DocumentStore {
    private let inner: any DocumentStore
    private let pen: StoragePen

    public init(_ inner: any DocumentStore, pen: StoragePen) {
        self.inner = inner
        self.pen = pen
    }

    public func load<Value: Decodable & Sendable>(_ type: Value.Type) async throws -> Value? { try await inner.load(type) }

    public func save(_ value: some Encodable & Sendable) async throws {
        try await pen.write { try await inner.save(value) }
    }

    public func clear() async throws { try await pen.write { try await inner.clear() } }
}
