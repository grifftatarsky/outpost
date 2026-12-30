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
        var reading: String??
        var whenDown: [@Sendable () -> Void] = []

        mutating func takeWhenDown() -> [@Sendable () -> Void] {
            defer { whenDown = [] }
            return whenDown
        }
    }

    @TaskLocal private static var isReading = false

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
        let (taken, waiting) = hold.withLock { hold in (pick(up: &hold), hold.takeWhenDown()) }
        for done in waiting { done() }
        return taken
    }

    private func pick(up hold: inout Hold) -> Bool {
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

    public func putDown(whenDown: @escaping @Sendable () -> Void = {}) {
        let waiting = hold.withLock { hold in
            hold.isWanted = false
            hold.whenDown.append(whenDown)
            guard hold.writing == 0 else { return [@Sendable () -> Void]() }
            Self.release(&hold)
            return hold.takeWhenDown()
        }
        for done in waiting { done() }
    }

    public var isHeld: Bool { hold.withLock { $0.descriptor != nil } }

    public var isStale: Bool {
        hold.withLock { hold in hold.descriptor.map { Self.mark(in: $0) != hold.lastRead } ?? true }
    }

    public func reading(isolation: isolated (any Actor)? = #isolation, _ load: () async -> Void) async {
        let began = hold.withLock { hold -> Bool in
            guard let descriptor = hold.descriptor else { return false }
            hold.reading = .some(Self.mark(in: descriptor))
            return true
        }
        guard began else { return await load() }

        await Self.$isReading.withValue(true, operation: load, isolation: isolation)
        hold.withLock { hold in
            if let mark = hold.reading { hold.lastRead = mark }
            hold.reading = nil
        }
    }

    func write<Result: Sendable>(_ work: @Sendable () async throws -> Result) async throws -> Result {
        try begin()
        defer { end() }
        return try await work()
    }

    private func begin() throws {
        try hold.withLock { hold in
            let known: String?
            if let reading = hold.reading {
                guard Self.isReading else { throw StorageError.heldElsewhere }
                known = reading
            } else {
                known = hold.lastRead
            }
            guard hold.isWanted, let descriptor = hold.descriptor, Self.mark(in: descriptor) == known else {
                throw StorageError.heldElsewhere
            }
            if !hold.hasSigned {
                let mark = UUID().uuidString
                guard pwrite(descriptor, mark, mark.utf8.count, 0) == mark.utf8.count else { throw StorageError.heldElsewhere }
                if hold.reading != nil { hold.reading = .some(mark) } else { hold.lastRead = mark }
                hold.hasSigned = true
            }
            hold.writing += 1
        }
    }

    private func end() {
        let waiting = hold.withLock { hold in
            hold.writing -= 1
            guard hold.writing == 0, !hold.isWanted else { return [@Sendable () -> Void]() }
            Self.release(&hold)
            return hold.takeWhenDown()
        }
        for done in waiting { done() }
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

public struct PennedKeychainStore: KeychainStore {
    private let inner: any KeychainStore
    private let pen: StoragePen

    public init(_ inner: any KeychainStore, pen: StoragePen) {
        self.inner = inner
        self.pen = pen
    }

    public func data(for key: KeychainKey) async throws -> Data? { try await inner.data(for: key) }

    public func set(_ data: Data, for key: KeychainKey, scope: KeychainScope) async throws {
        try await pen.write { try await inner.set(data, for: key, scope: scope) }
    }

    public func remove(_ key: KeychainKey) async throws { try await pen.write { try await inner.remove(key) } }

    public func removeAll(_ scope: KeychainScope, keeping kept: Set<KeychainKey>) async throws {
        try await pen.write { try await inner.removeAll(scope, keeping: kept) }
    }

    public func protect(as protection: StorageProtection) async throws {
        try await pen.write { try await inner.protect(as: protection) }
    }
}
