import CSQLite
import Foundation
import Testing

@testable import GdayMeetings

@MainActor struct DirectoryPagingTests {
    private func fixture(count: Int) throws -> (URL, DirectoryIndex, [Person]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("directory-tests-\(UUID())")
        let people = (0..<count).map { Person(name: "Person \($0)") }
        try FileEntityStorage.save(people, previous: [], kind: .people, directory: root)
        let index = try DirectoryIndex(root: root, indexDirectory: root)
        try index.reconcile(paths: [], rebuild: true)
        return (root, index, people)
    }
    private func persistedDirectoryRevision(at root: URL) throws -> Int64 {
        let connection = try IndexDatabase.open(at: root.appendingPathComponent("index.db"))
        let query = try connection.prepare("SELECT revision FROM index_modules WHERE namespace='core_directory'")
        defer { sqlite3_finalize(query) }
        #expect(sqlite3_step(query) == SQLITE_ROW)
        return sqlite3_column_int64(query, 0)
    }

    @Test func repeatedEventsAndScansDoNotChangeDirectoryProjection() throws {
        let (root, index, people) = try fixture(count: 1)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("people/\(people[0].id.uuidString).json")
        let originalRevision = try persistedDirectoryRevision(at: root)
        #expect(try !index.reconcile(paths: [file]))
        #expect(try !index.reconcile(paths: [], rebuild: true))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(people[0]).write(to: file)
        #expect(try !index.reconcile(paths: [file]))
        #expect(try persistedDirectoryRevision(at: root) == originalRevision)
        var renamed = people[0]
        renamed.name = "Updated person"
        try encoder.encode(renamed).write(to: file)
        #expect(try index.reconcile(paths: [file]))
        #expect(try !index.reconcile(paths: [file]))
        try FileManager.default.removeItem(at: file)
        #expect(try index.reconcile(paths: [], rebuild: true))
        #expect(try !index.reconcile(paths: [file]))
    }

    @Test func tagRelationshipsAndExclusionChangesPublishOnce() throws {
        let (root, index, people) = try fixture(count: 1)
        defer { try? FileManager.default.removeItem(at: root) }
        var tag = MeetingTag(name: "Example tag")
        let tagFile = root.appendingPathComponent("tags/\(tag.id.uuidString).json")
        try FileEntityStorage.save([tag], previous: [], kind: .tags, directory: root)
        #expect(try index.reconcile(paths: [tagFile]))
        var person = people[0]
        person.tagIDs = [tag.id]
        let personFile = root.appendingPathComponent("people/\(person.id.uuidString).json")
        try JSONEncoder().encode(person).write(to: personFile)
        #expect(try index.reconcile(paths: [personFile]))
        #expect(try !index.reconcile(paths: [personFile, tagFile]))
        tag.isExcluded = true
        try JSONEncoder().encode(tag).write(to: tagFile)
        #expect(try index.reconcile(paths: [tagFile]))
        #expect(try index.page(kind: .people).total == 0)
        #expect(try !index.reconcile(paths: [], rebuild: true))
    }

    @Test func meetingRelationshipCountsDetectCommittedWritesWithoutEntityChanges() throws {
        let (root, index, people) = try fixture(count: 1)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try LibraryIndex(directory: root, indexDirectory: root)
        var meeting = Meeting(title: "Example meeting")
        meeting.personIDs = [people[0].id]
        try MeetingFolderStorage.write(meeting, directory: root)
        try library.rebuild()
        #expect(try index.reconcile(paths: []))
        #expect(try index.page(kind: .people).entries.first?.meetingCount == 1)
        #expect(try !index.reconcile(paths: []))
        meeting.title = "Updated meeting"
        try MeetingFolderStorage.write(meeting, directory: root)
        try library.rebuild()
        #expect(try !index.reconcile(paths: []))
        try library.remove(id: meeting.id)
        #expect(try index.reconcile(paths: []))
        #expect(try index.page(kind: .people).entries.first?.meetingCount == 0)
        #expect(try !index.reconcile(paths: []))
    }

    @Test(arguments: [DirectoryKind.people, .tags])
    func unavailableIndexCancelsLoadingAndCanRecover(kind: DirectoryKind) async throws {
        let (root, index, _) = try fixture(count: 125)
        defer { try? FileManager.default.removeItem(at: root) }
        if kind == .tags {
            try FileEntityStorage.save(
                (0..<125).map { MeetingTag(name: "Tag \($0)") }, previous: [], kind: .tags, directory: root)
            try index.reconcile(paths: [], rebuild: true)
        }
        let page = DirectoryPaging()
        page.configure(index: index, kind: kind, query: "", showExcluded: false)
        #expect(page.loading)
        page.configure(index: nil, kind: kind, query: "", showExcluded: false)
        #expect(!page.loading)
        #expect(page.error != nil)
        #expect(page.entries.isEmpty)
        page.configure(index: index, kind: kind, query: "", showExcluded: false)
        let loaded = try await waitForMainActorTestCondition(timeout: .seconds(5)) { !page.loading }
        #expect(loaded)
        for _ in 0..<4 where page.footerTotal == nil {
            page.viewport(
                first: try #require(page.entries.suffix(8).first?.id), last: try #require(page.entries.last?.id))
            let advanced = try await waitForMainActorTestCondition(timeout: .seconds(5)) { !page.loading }
            #expect(advanced)
        }
        #expect(page.entries.count == 125)
        #expect(page.footerTotal == 125)
        #expect(page.error == nil)
    }

    @Test func cursorPagesAreNaturalOrderedAndDoNotReadFiles() throws {
        let (root, index, people) = try fixture(count: 125)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.removeItem(at: root.appendingPathComponent("people"))
        let first = try index.page(kind: .people)
        #expect(first.total == 125)
        #expect(first.entries.map(\.name) == (0..<50).map { "Person \($0)" })
        let second = try index.page(kind: .people, after: first.entries.last)
        let third = try index.page(kind: .people, after: second.entries.last)
        #expect(third.entries.count == 25)
        #expect(Set((first.entries + second.entries + third.entries).map(\.id)).count == 125)
        let previous = try index.page(kind: .people, before: second.entries.first)
        #expect(previous.entries == first.entries)
        #expect(try index.exactPerson(name: "person 124") == people[124].id)
    }
    @Test func targetedReconciliationExcludesBeforePagingAndPreservesUnrelatedRows() throws {
        let (root, index, people) = try fixture(count: 80)
        defer { try? FileManager.default.removeItem(at: root) }
        let excluded = MeetingTag(name: "Hidden", isExcluded: true)
        try FileEntityStorage.save([excluded], previous: [], kind: .tags, directory: root)
        var changed = people[0]
        changed.tagIDs = [excluded.id]
        let changedPath = root.appendingPathComponent("people/\(changed.id.uuidString).json")
        try JSONEncoder().encode(changed).write(to: changedPath)
        let unrelatedPath = root.appendingPathComponent("people/\(people[79].id.uuidString).json")
        try Data("invalid".utf8).write(to: unrelatedPath)
        try index.reconcile(paths: [changedPath, root.appendingPathComponent("tags/\(excluded.id.uuidString).json")])
        #expect(try index.exactTag(name: "HIDDEN") == excluded.id)
        let page = try index.page(kind: .people)
        #expect(page.total == 79)
        #expect(page.entries.first?.name == "Person 1")
        #expect(page.entries.count == 50)
        #expect(try index.page(kind: .people, showExcluded: true).entries.first?.isExcluded == true)
        #expect(try index.exactPerson(name: "Person 79") == people[79].id)
        #expect(throws: (any Error).self) { try index.reconcile(paths: [unrelatedPath]) }
        #expect(try index.exactPerson(name: "Person 79") == people[79].id)
        try FileManager.default.removeItem(at: changedPath)
        try index.reconcile(paths: [changedPath])
        #expect(try index.page(kind: .people, showExcluded: true).total == 79)
    }
    @Test func filteringMatchesAccentsAndCountsComeFromRelationshipIndex() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("directory-tests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let person = Person(name: "Renée")
        try FileEntityStorage.save([person], previous: [], kind: .people, directory: root)
        var meeting = Meeting(title: "Association fixture")
        meeting.personIDs = [person.id]
        try MeetingFolderStorage.write(meeting, directory: root)
        try LibraryIndex(directory: root, indexDirectory: root).rebuild()
        let index = try DirectoryIndex(root: root, indexDirectory: root)
        try index.reconcile(paths: [], rebuild: true)
        let page = try index.page(kind: .people, query: "renee")
        #expect(page.total == 1)
        #expect(page.entries.first?.meetingCount == 1)
        #expect(try index.exactPerson(name: "RENEE") == person.id)
    }
    @Test func disposableCorruptionAndSchemaResetPreserveDocuments() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("directory-tests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let person = Person(name: "Recovery fixture")
        try FileEntityStorage.save([person], previous: [], kind: .people, directory: root)
        let file = root.appendingPathComponent("people/\(person.id.uuidString).json")
        let original = try Data(contentsOf: file)
        let databaseURL = root.appendingPathComponent("index.db")
        try Data("not a database".utf8).write(to: databaseURL)
        do {
            let index = try DirectoryIndex(root: root, indexDirectory: root)
            try index.reconcile(paths: [])
            #expect(try index.exactPerson(name: "Recovery fixture") == person.id)
        }
        let preserved = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(preserved.contains { $0.hasPrefix("index.db.corrupt-") })
        var database: OpaquePointer?
        #expect(sqlite3_open(databaseURL.path, &database) == SQLITE_OK)
        #expect(
            sqlite3_exec(database, "UPDATE index_modules SET version=0 WHERE namespace='core_directory'", nil, nil, nil)
                == SQLITE_OK)
        sqlite3_close(database)
        let rebuilt = try DirectoryIndex(root: root, indexDirectory: root)
        try rebuilt.reconcile(paths: [])
        #expect(try rebuilt.exactPerson(name: "Recovery fixture") == person.id)
        #expect(try Data(contentsOf: file) == original)
    }

    @Test func revealsRenamedKeptPersonAfterIndexCommitWithoutFollowingScrollSelection() async throws {
        let (root, index, people) = try fixture(count: 125)
        defer { try? FileManager.default.removeItem(at: root) }
        let page = DirectoryPaging()
        page.configure(index: index, kind: .people, query: "", showExcluded: true)
        let loaded = try await waitForMainActorTestCondition(timeout: .seconds(5)) { !page.loading }
        #expect(loaded)
        var kept = people[0]
        kept.name = "Zulu kept person"
        let file = root.appendingPathComponent("people/\(kept.id.uuidString).json")
        try JSONEncoder().encode(kept).write(to: file)
        // Merge/add UI requests a reveal before its background index commit.
        page.reveal(kept.id, query: "", expectedName: kept.name)
        let oldIndexRead = try await waitForMainActorTestCondition(timeout: .seconds(5)) { !page.loading }
        #expect(oldIndexRead)
        #expect(page.revealRequest == nil)
        try index.reconcile(paths: [file])
        page.configure(index: index, kind: .people, query: "", showExcluded: true)
        let revealed = try await waitForMainActorTestCondition(timeout: .seconds(5)) { !page.loading }
        #expect(revealed)
        #expect(page.entries.last?.id == kept.id)
        #expect(page.entries.last?.name == kept.name)
        #expect(page.revealRequest?.targetID == kept.id)
        let token = page.revealRequest?.id
        page.viewport(first: try #require(page.entries.first?.id), last: try #require(page.entries.prefix(10).last?.id))
        let scrolled = try await waitForMainActorTestCondition(timeout: .seconds(5)) { !page.loading }
        #expect(scrolled)
        #expect(page.revealRequest?.id == token)
        #expect(page.entries.count <= DirectoryPaging.windowLimit)
    }

    @Test func refreshRecoversWhenEveryRowMovesBeforeItsAnchor() async throws {
        let (root, index, people) = try fixture(count: 1)
        defer { try? FileManager.default.removeItem(at: root) }
        let page = DirectoryPaging()
        page.configure(index: index, kind: .people, query: "", showExcluded: true)
        let loaded = try await waitForMainActorTestCondition(timeout: .seconds(5)) { !page.loading }
        #expect(loaded)
        var changed = people[0]
        changed.name = "Alpha"
        let file = root.appendingPathComponent("people/\(changed.id.uuidString).json")
        try JSONEncoder().encode(changed).write(to: file)
        try index.reconcile(paths: [file])
        page.configure(index: index, kind: .people, query: "", showExcluded: true)
        let refreshed = try await waitForMainActorTestCondition(timeout: .seconds(5)) { !page.loading }
        #expect(refreshed)
        #expect(page.total == 1)
        #expect(page.entries.first?.name == "Alpha")
    }

    @Test func modelRotatesBoundedWindowForwardAndBackward() async throws {
        let (root, index, _) = try fixture(count: 1200)
        defer { try? FileManager.default.removeItem(at: root) }
        let page = DirectoryPaging()
        page.configure(index: index, kind: .people, query: "", showExcluded: false)
        func settled() async throws {
            let finished = try await waitForMainActorTestCondition(timeout: .seconds(5)) { !page.loading }
            #expect(finished)
            #expect(page.error == nil)
            #expect(page.entries.count <= DirectoryPaging.windowLimit)
        }
        try await settled()
        for _ in 0..<13 {
            page.viewport(
                first: try #require(page.entries.suffix(10).first?.id), last: try #require(page.entries.last?.id))
            try await settled()
        }
        #expect(page.entries.first?.name != "Person 0")
        #expect(page.entries.count == DirectoryPaging.windowLimit)
        for _ in 0..<13 {
            page.viewport(
                first: try #require(page.entries.first?.id), last: try #require(page.entries.prefix(10).last?.id))
            try await settled()
        }
        #expect(page.entries.first?.name == "Person 0")
        #expect(page.total == 1200)
    }
    @Test func footerAppearsOnlyAtEndAndKeepsFilteredTotal() async throws {
        let (root, index, _) = try fixture(count: 75)
        defer { try? FileManager.default.removeItem(at: root) }
        let page = DirectoryPaging()
        page.configure(index: index, kind: .people, query: "", showExcluded: false)
        #expect(try await waitForMainActorTestCondition(timeout: .seconds(5)) { !page.loading })
        #expect(page.footerTotal == nil)
        page.viewport(first: try #require(page.entries.suffix(5).first?.id), last: try #require(page.entries.last?.id))
        #expect(try await waitForMainActorTestCondition(timeout: .seconds(5)) { !page.loading })
        #expect(page.footerTotal == 75)
        page.configure(index: index, kind: .people, query: "Person 74", showExcluded: false)
        #expect(page.footerTotal == nil)
        #expect(try await waitForMainActorTestCondition(timeout: .seconds(5)) { !page.loading })
        #expect(page.footerTotal == 1)
    }
}
