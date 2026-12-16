import Foundation
import Testing

@testable import GdayMeetings

struct SemanticFingerprintCacheTests {
    @Test func unchangedSourcesReuseProjectionAndChangedSourcesReadOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var meeting = Meeting(title: "Synthetic discussion")
        meeting.summary = "- [ ] Send report"
        try MeetingFolderStorage.write(meeting, directory: root)
        let folder = MeetingFolderStorage.folder(id: meeting.id, directory: root)
        let cache = SemanticFingerprintCache()
        let original = try await cache.fingerprint(folder: folder)
        #expect(try await cache.fingerprint(folder: folder) == original)
        #expect(await cache.canonicalReads == 1)
        meeting.summary = "- [x] Send report"
        meeting.todos.append(.init(title: "Separate to-do"))
        try MeetingFolderStorage.write(meeting, directory: root)
        #expect(try await cache.fingerprint(folder: folder) == original)
        #expect(await cache.canonicalReads == 2)
        #expect(try await cache.fingerprint(folder: folder) == original)
        #expect(await cache.canonicalReads == 2)
        meeting.title = "Changed discussion"
        try MeetingFolderStorage.write(meeting, directory: root)
        #expect(try await cache.fingerprint(folder: folder) != original)
        #expect(await cache.canonicalReads == 3)
    }

    @Test func atomicReplacementInvalidatesEvenWithPreservedSizeAndDate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = Meeting(title: "Synthetic discussion")
        try MeetingFolderStorage.write(meeting, directory: root)
        let folder = MeetingFolderStorage.folder(id: meeting.id, directory: root)
        let notes = folder.appendingPathComponent("notes.md")
        try Data("First note".utf8).write(to: notes, options: .atomic)
        let modified = try FileManager.default.attributesOfItem(atPath: notes.path)[.modificationDate]
        let cache = SemanticFingerprintCache()
        let first = try await cache.fingerprint(folder: folder)
        try Data("Other note".utf8).write(to: notes, options: .atomic)
        if let modified {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: notes.path)
        }
        #expect(try await cache.fingerprint(folder: folder) != first)
        #expect(await cache.canonicalReads == 2)
    }

    @Test func orderedScansKeepTheWorkingSetAndRereadOnlyAnEditedTranscript() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let index = try LibraryIndex(directory: root)
        for i in 0..<513 {
            var meeting = Meeting(title: "Synthetic meeting \(i)")
            meeting.transcript = [.init(start: 0, end: 1, text: "Initial text")]
            _ = try MeetingFolderLocation.newFolder(id: meeting.id, date: meeting.createdAt, directory: root)
            try MeetingFolderStorage.write(meeting, directory: root)
        }
        try index.rebuild()
        let cache = SemanticFingerprintCache()
        func scan() async throws -> [String] {
            try await cache.prepareForScan(in: index)
            var result: [String] = []
            var cursor: MeetingListEntry?
            while true {
                let page = try index.page(after: cursor, limit: 20)
                guard let last = page.last else { break }
                for entry in page {
                    let folder = try MeetingFolderLocation.resolve(id: entry.id, directory: root)
                    result.append(try await cache.fingerprint(folder: folder))
                }
                cursor = last
            }
            return result
        }
        let first = try await scan()
        #expect(first.count == 513)
        #expect(try await scan() == first)
        #expect(await cache.canonicalReads == 513)
        let entry = try #require(index.page(limit: 1).first)
        let folder = try MeetingFolderLocation.resolve(id: entry.id, directory: root)
        try TranscriptStorage.write([.init(start: 0, end: 1, text: "Edited text")], at: folder)
        let edited = try await scan()
        #expect(edited.first != first.first)
        #expect(edited.dropFirst() == first.dropFirst())
        #expect(await cache.canonicalReads == 514)
    }

    @Test func interruptedPassRetainsActiveMeetingsAndPrunesCatalogRemovals() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = Meeting(title: "First synthetic meeting")
        let second = Meeting(title: "Second synthetic meeting")
        try MeetingFolderStorage.write(first, directory: root)
        try MeetingFolderStorage.write(second, directory: root)
        let index = try LibraryIndex(directory: root)
        try index.rebuild()
        let cache = SemanticFingerprintCache()
        let firstFolder = MeetingFolderStorage.folder(id: first.id, directory: root)
        let secondFolder = MeetingFolderStorage.folder(id: second.id, directory: root)
        _ = try await cache.fingerprint(folder: firstFolder)
        _ = try await cache.fingerprint(folder: secondFolder)
        try await cache.prepareForScan(in: index)
        _ = try await cache.fingerprint(folder: secondFolder)
        // The pass stopped before visiting the first folder. Only the second
        // meeting has since left the catalog, even though both files remain.
        try index.remove(id: second.id)
        try await cache.prepareForScan(in: index)
        _ = try await cache.fingerprint(folder: firstFolder)
        #expect(await cache.canonicalReads == 2)
        _ = try await cache.fingerprint(folder: secondFolder)
        #expect(await cache.canonicalReads == 3)
        await cache.removeAll()
        _ = try await cache.fingerprint(folder: firstFolder)
        #expect(await cache.canonicalReads == 4)
    }
}
