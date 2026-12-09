import Foundation
import Testing

@testable import GdayMeetings

private final class NotesWriteGate: @unchecked Sendable {
    private let lock = NSLock()
    private let releaseGate = DispatchSemaphore(value: 0)
    private var started = false
    private var calls = 0
    var hasStarted: Bool { lock.withLock { started } }
    func pauseFirst() throws {
        let first = lock.withLock {
            calls += 1
            if calls == 1 { started = true }
            return calls == 1
        }
        guard first else { return }
        guard !Thread.isMainThread else { throw ServiceError("Notes I/O ran on the main thread.") }
        // The test owns the bounded admission wait and always releases in defer.
        // An independent worker deadline would expire while unrelated UI tests
        // occupy MainActor, before the test can perform its queued edit.
        releaseGate.wait()
    }
    func release() { releaseGate.signal() }
}

@MainActor struct NotesAsyncPersistenceTests {
    @Test func deletionReservationDrainsExistingDraftAndRejectsNewEdits() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = NotesStorage(directory: root)
        let id = UUID()
        storage.schedule(id, text: "Admitted draft")
        #expect(storage.reserveDeletion(id))
        defer { storage.releaseDeletion(id) }
        storage.schedule(id, text: "Late edit")
        #expect(storage.pending[id] == "Admitted draft")
        await #expect(throws: (any Error).self) { try await storage.discard(id) }
        #expect(storage.pending[id] == "Admitted draft")
        try await storage.flush(id)
        #expect(try String(contentsOf: storage.url(id), encoding: .utf8) == "Admitted draft")
        try await storage.discard(id)
        #expect(storage.saved[id] == nil)
    }

    @Test func delayedWritePreservesAndFlushesNewestEdit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = NotesWriteGate()
        defer { gate.release() }
        let worker = NotesFileWorker(directory: root, beforeWrite: { _, _ in try gate.pauseFirst() })
        let storage = NotesStorage(directory: root, worker: worker)
        let id = UUID()
        storage.schedule(id, text: "First edit")
        let flush = Task { try await storage.flush(id) }
        try #require(try await waitForMainActorTestCondition(timeout: .seconds(2)) { gate.hasStarted })
        // This executes on the main actor while the worker is blocked on disk work.
        storage.schedule(id, text: "Last character!")
        #expect(storage.pending[id] == "Last character!")
        gate.release()
        try await flush.value
        #expect(storage.pending[id] == nil)
        #expect(storage.saved[id] == "Last character!")
        #expect(try String(contentsOf: storage.url(id), encoding: .utf8) == "Last character!")
        #expect(
            !FileManager.default.fileExists(
                atPath: storage.url(id).deletingLastPathComponent()
                    .appendingPathComponent("notes (changed on disk).md").path))
    }

    @Test func delayedReadCannotReplaceAnEdit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let gate = NotesWriteGate()
        defer { gate.release() }
        let storage = NotesStorage(
            directory: root,
            worker: NotesFileWorker(directory: root, beforeRead: { _ in try gate.pauseFirst() }))
        let load = Task { try await storage.load(id, fallback: "Old notes") }
        try #require(try await waitForMainActorTestCondition(timeout: .seconds(2)) { gate.hasStarted })
        storage.schedule(id, text: "New draft")
        gate.release()
        #expect(try await load.value == "New draft")
        #expect(storage.pending[id] == "New draft")
        try await storage.flushAll()
        #expect(storage.saved[id] == "New draft")
    }

    @Test func failedWriteRetainsDraftUntilRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = NotesStorage(directory: root)
        let id = UUID()
        let folder = storage.url(id).deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("Blocked".utf8).write(to: folder)
        storage.schedule(id, text: "Keep this draft")
        await #expect(throws: (any Error).self) { try await storage.flushAll() }
        #expect(storage.pending[id] == "Keep this draft")
        try FileManager.default.removeItem(at: folder)
        try await storage.flushAll()
        #expect(storage.pending[id] == nil)
        #expect(try String(contentsOf: storage.url(id), encoding: .utf8) == "Keep this draft")
    }

    /// Stands in for the editor: typing marks the draft, and the save asks for the Markdown once.
    @MainActor private final class DeferredEditor {
        var text: String
        var commits = 0
        init(_ text: String, storage: NotesStorage, id: UUID) {
            self.text = text
            let draft = storage.draft(id, fallback: text)
            draft.commitEdits = { [unowned self, unowned storage] in
                commits += 1
                draft.edit(self.text)
                storage.schedule(id, text: self.text)
            }
        }
    }

    @Test func unpublishedEditsCommitOnceAndWinOverAnExternalChange() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = NotesStorage(directory: root)
        let id = UUID()
        try await storage.write(id, text: "Saved line")
        let editor = DeferredEditor("Saved line", storage: storage, id: id)
        editor.text = "Saved line, typed"
        storage.scheduleEdited(id)
        editor.text = "Saved line, typed more"
        storage.scheduleEdited(id)
        #expect(editor.commits == 0)
        #expect(storage.draft(id, fallback: "").hasLocalChanges)
        // Unpublished keystrokes keep the meeting loaded and block external reloads.
        #expect(storage.hasUnsavedEdits(id))
        #expect(storage.unsavedIDs == [id])

        try Data("External line".utf8).write(to: storage.url(id))
        #expect(try await storage.reloadExternal(id) == nil)
        #expect(editor.commits == 1)
        #expect(try String(contentsOf: storage.url(id), encoding: .utf8) == "Saved line, typed more")
        let copy = MeetingPaths(storage.url(id).deletingLastPathComponent()).notesConflictCopy()
        #expect(try String(contentsOf: copy, encoding: .utf8) == "External line")
        try await storage.flushAll()
        #expect(editor.commits == 1)
        #expect(!storage.hasUnsavedEdits(id))
    }

    @Test func delayedSaveAndCanonicalSnapshotCommitUnpublishedEdits() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = NotesStorage(directory: root)
        var meeting = Meeting(title: "Synthetic notes")
        meeting.notes = "First line"
        let editor = DeferredEditor("First line", storage: storage, id: meeting.id)
        editor.text = "First line, edited"
        storage.scheduleEdited(meeting.id)
        #expect(storage.applyingDraft(to: meeting).notes == "First line, edited")
        #expect(editor.commits == 1)

        editor.text = "First line, edited twice"
        storage.scheduleEdited(meeting.id)
        #expect(
            try await waitForMainActorTestCondition { storage.saved[meeting.id] == "First line, edited twice" })
        #expect(editor.commits == 2)
        #expect(storage.pending[meeting.id] == nil)
    }

    @Test func unpublishedNotesKeepTheirMeetingLoaded() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(dataDirectory: root)
        var ids: [UUID] = []
        for index in 0..<30 { ids.append(await store.createMeeting(title: "Synthetic meeting \(index)")) }
        #expect(store.meetings.count == 30)
        // New meetings come first, so the newest after the kept one is the first eviction candidate.
        let edited = ids[28]
        _ = store.notesStorage.draft(edited, fallback: "")
        store.notesEdited(id: edited)
        store.evictLoadedMeetings(keeping: ids[29])
        #expect(store.meetings.count < 30)
        #expect(store.meetings.contains { $0.id == edited })
    }
}
