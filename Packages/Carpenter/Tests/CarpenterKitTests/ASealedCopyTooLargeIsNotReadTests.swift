import CarpenterKit
import Foundation
import Testing

@testable import CarpenterCloudKit

@Suite("A sealed copy larger than any this app sends is not read", .tags(.sync))
struct ASealedCopyTooLargeIsNotReadTests {
    private func file(of bytes: Int) throws -> URL {
        let url = TestScratch.root.appending(path: "sealed-copy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: TestScratch.root, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(bytes))
        try handle.close()
        return url
    }

    @Test("A copy the size of one piece of a clip is read")
    func aPieceIsRead() throws {
        let url = try file(of: 4_096)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(try CloudKitMailbox.sealedCopy(at: url).count == 4_096)
    }

    @Test("A copy past that size is refused before any of it is in memory")
    func anOversizedCopyIsRefused() throws {
        let url = try file(of: CloudKitMailbox.largestSealedCopy + 1)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: AttachmentError.tooLarge) { try CloudKitMailbox.sealedCopy(at: url) }
    }
}
