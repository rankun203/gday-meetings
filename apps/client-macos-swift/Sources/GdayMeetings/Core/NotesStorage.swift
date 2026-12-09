import Combine
import Foundation

/// Serial filesystem work stays off the main actor, including preview cleanup and receipts.
actor NotesFileWorker {
    struct WriteResult: Sendable {
        var receiptWarning: (any Error)?
        var cleanupError: (any Error)?
    }
    let directory: URL
    private let beforeWrite: (@Sendable (UUID, String) throws -> Void)?
    private let beforeRead: (@Sendable (UUID) throws -> Void)?

    init(
        directory: URL, beforeWrite: (@Sendable (UUID, String) throws -> Void)? = nil,
        beforeRead: (@Sendable (UUID) throws -> Void)? = nil
    ) {
        self.directory = directory
        self.beforeWrite = beforeWrite
        self.beforeRead = beforeRead
    }
    func folder(_ id: UUID) throws -> URL {
        try MeetingFolderLocation.resolve(id: id, directory: directory)
    }
    func read(_ id: UUID) throws -> String? {
        try beforeRead?(id)
        let file = try MeetingPaths(folder(id)).notes
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try String(contentsOf: file, encoding: .utf8)
    }
    func export(_ meeting: Meeting, to destination: URL) async throws {
        let directory = try folder(meeting.id)
        if destination.pathExtension.lowercased() == "zip" {
            // Audio archives can be large. Let notes saves continue while packaging.
            try await Task.detached(priority: .utility) {
                try MeetingExport.write(meeting, directory: directory, to: destination)
            }.value
        }
        else {
            try MeetingExport.write(meeting, directory: directory, to: destination)
        }
    }
    func write(_ id: UUID, text: String, previous: String?) async throws -> WriteResult {
        try beforeWrite?(id, text)
        let file = try MeetingPaths(folder(id)).notes
        let previousBytes = try? Data(contentsOf: file)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        if FileManager.default.fileExists(atPath: file.path) {
            let external = try String(contentsOf: file, encoding: .utf8)
            if let previous, external != previous, external != text {
                // Keep every conflicting external copy, including repeated edits.
                let paths = MeetingPaths(file.deletingLastPathComponent())
                var number = 1
                while FileManager.default.fileExists(atPath: paths.notesConflictCopy(number).path) { number += 1 }
                let backup = paths.notesConflictCopy(number)
                try Data(external.utf8).write(to: backup, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
                DataEventJournal.recordCreatedFile(backup, directory: file.deletingLastPathComponent())
            }
        }
        try await NotesImagePreparation.shared.ensurePreviews(text, directory: file.deletingLastPathComponent())
        try Data(text.utf8).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        var result = WriteResult()
        do { try DataEventJournal.fileChanged(file, previous: previousBytes) }
        catch { result.receiptWarning = error }
        do { try await NotesImagePreparation.shared.cleanupPreviews(text, directory: file.deletingLastPathComponent()) }
        catch { result.cleanupError = error }
        return result
    }
}

/// Only views displaying this meeting's notes observe character-by-character changes.
@MainActor final class NotesDraft: ObservableObject {
    @Published private(set) var text: String
    private(set) var hasLocalChanges = false
    var prepareForSave: (@MainActor () async -> Void)?
    /// Publishes the editor's unpublished keystrokes through `edit`. Typing only marks the draft,
    /// so a keystroke never serializes the whole document.
    var commitEdits: (@MainActor () -> Void)?
    init(_ text: String) { self.text = text }
    func markEdited() { hasLocalChanges = true }
    func edit(_ value: String) {
        guard text != value else { return }
        hasLocalChanges = true
        text = value
    }
    func reload(_ value: String) {
        hasLocalChanges = false
        if text != value { text = value }
    }
}

/// Drafts are immediate; explicit flushes wait for the latest durable revision.
@MainActor
final class NotesStorage {
    let directory: URL
    private var drafts: [UUID: NotesDraft] = [:]
    var saved: [UUID: String] = [:]
    private(set) var pending: [UUID: String] = [:]
    /// Drafts with keystrokes their editor has not yet published. Every reader of the latest
    /// notes commits them first, so they count as pending.
    private var uncommitted = Set<UUID>()
    private var revisions: [UUID: UInt64] = [:]
    private var readRequests: [UUID: UUID] = [:]
    private var deletions = Set<UUID>()
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var writes: [UUID: Task<Void, Error>] = [:]
    var onError: ((Error) -> Void)?
    private let worker: NotesFileWorker
    private var watcher: NotesFileWatcher?
    private var watchedID: UUID?
    private var watchGeneration = UUID()
    private var editingSessions: [UUID: Set<UUID>] = [:]

    init(directory: URL, worker: NotesFileWorker? = nil) {
        self.directory = directory
        self.worker = worker ?? NotesFileWorker(directory: directory)
    }
    func draft(_ id: UUID, fallback: String) -> NotesDraft {
        if let draft = drafts[id] { return draft }
        let draft = NotesDraft(pending[id] ?? saved[id] ?? fallback)
        drafts[id] = draft
        return draft
    }
    func applyingDraft(to meeting: Meeting) -> Meeting {
        commitEdits(meeting.id)
        guard let draft = drafts[meeting.id], draft.hasLocalChanges else { return meeting }
        var value = meeting
        value.notes = draft.text
        return value
    }
    func prepareDraftsForSave() async {
        for draft in Array(drafts.values) { await draft.prepareForSave?() }
    }
    func reloadDraft(_ id: UUID, text: String) {
        drafts[id]?.reload(text)
    }

    func url(_ id: UUID) -> URL {
        MeetingPaths(MeetingFolderStorage.folder(id: id, directory: directory)).notes
    }
    func revision(_ id: UUID) -> UInt64 { revisions[id, default: 0] }
    func isEditing(_ id: UUID) -> Bool { !(editingSessions[id]?.isEmpty ?? true) }
    func beginEditing(_ id: UUID, session: UUID? = nil) {
        editingSessions[id, default: []].insert(session ?? id)
    }
    func endEditing(_ id: UUID, session: UUID? = nil) {
        editingSessions[id]?.remove(session ?? id)
        if editingSessions[id]?.isEmpty == true { editingSessions.removeValue(forKey: id) }
    }
    func isDeleting(_ id: UUID) -> Bool { deletions.contains(id) }
    func reserveDeletion(_ id: UUID) -> Bool { deletions.insert(id).inserted }
    func releaseDeletion(_ id: UUID) { deletions.remove(id) }

    func load(_ id: UUID, fallback: String) async throws -> String {
        let request = UUID()
        readRequests[id] = request
        commitEdits(id)
        if pending[id] != nil { try await flush(id) }
        let revision = revision(id)
        let value = try await worker.read(id) ?? fallback
        guard readRequests[id] == request, revision == self.revision(id), pending[id] == nil else {
            return pending[id] ?? saved[id] ?? fallback
        }
        if saved[id] != value { revisions[id, default: 0] &+= 1 }
        saved[id] = value
        return value
    }
    func schedule(_ id: UUID, text: String) {
        guard !isDeleting(id) else { return }
        pending[id] = text
        startSave(id)
    }
    /// Records an unpublished edit; the delayed save asks the editor for its Markdown once.
    func scheduleEdited(_ id: UUID) {
        guard !isDeleting(id), let draft = drafts[id] else { return }
        draft.markEdited()
        uncommitted.insert(id)
        startSave(id)
    }
    /// Meetings whose latest notes are not yet on disk, including unpublished keystrokes.
    var unsavedIDs: Set<UUID> { uncommitted.union(pending.keys) }
    func hasUnsavedEdits(_ id: UUID) -> Bool { pending[id] != nil || uncommitted.contains(id) }
    func commitEdits(_ id: UUID) {
        guard uncommitted.remove(id) != nil else { return }
        drafts[id]?.commitEdits?()
    }
    private func startSave(_ id: UUID) {
        revisions[id, default: 0] &+= 1
        tasks.removeValue(forKey: id)?.cancel()
        tasks[id] = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) }
            catch { return }
            guard let self else { return }
            self.tasks.removeValue(forKey: id)
            do { try await self.flush(id) }
            catch { self.onError?(error) }
        }
    }
    func flush(_ id: UUID) async throws {
        commitEdits(id)
        tasks.removeValue(forKey: id)?.cancel()
        while let value = pending[id] {
            tasks.removeValue(forKey: id)?.cancel()
            if let write = writes[id] {
                try await write.value
                continue
            }
            let revision = revision(id)
            let previous = saved[id]
            let worker = worker
            // Install the in-flight operation before yielding so concurrent flushes join it.
            let write = Task { @MainActor in
                defer { self.writes.removeValue(forKey: id) }
                let result = try await worker.write(id, text: value, previous: previous)
                self.saved[id] = value
                if let warning = result.receiptWarning { self.onError?(warning) }
                if let failure = result.cleanupError { throw failure }
                if self.revision(id) == revision { self.pending.removeValue(forKey: id) }
            }
            writes[id] = write
            try await write.value
        }
    }
    func flushAll() async throws {
        for id in uncommitted { commitEdits(id) }
        while let id = pending.keys.first { try await flush(id) }
    }
    func write(_ id: UUID, text: String) async throws {
        guard !isDeleting(id) else { throw ServiceError("This meeting is being moved to the Trash.") }
        if saved[id] == text, pending[id] == nil { return }
        schedule(id, text: text)
        try await flush(id)
    }
    func export(_ meeting: Meeting, to destination: URL) async throws {
        try await worker.export(meeting, to: destination)
    }
    func discard(_ id: UUID) async throws {
        commitEdits(id)
        stopWatching(id)
        tasks.removeValue(forKey: id)?.cancel()
        if let write = writes[id] { try await write.value }
        guard pending[id] == nil else {
            throw ServiceError("Save the latest meeting notes before discarding their draft.")
        }
        saved.removeValue(forKey: id)
        drafts.removeValue(forKey: id)
        readRequests.removeValue(forKey: id)
        revisions[id, default: 0] &+= 1
    }
    func watch(_ id: UUID, reloaded: @escaping (String) -> Void) async throws {
        watcher?.stop()
        watchedID = id
        watchGeneration = UUID()
        let generation = watchGeneration
        let folder = try await worker.folder(id)
        guard watchedID == id, watchGeneration == generation else { return }
        let watcher = NotesFileWatcher()
        self.watcher = watcher
        try await watcher.start(directory: folder) { [weak self] in
            Task { @MainActor in
                guard let self, self.watchedID == id, self.watchGeneration == generation else { return }
                do {
                    let text = try await self.reloadExternal(id)
                    guard self.watchedID == id, self.watchGeneration == generation else { return }
                    if let text { reloaded(text) }
                }
                catch { self.onError?(error) }
            }
        }
    }
    func stopWatching(_ id: UUID) {
        guard watchedID == id else { return }
        watcher?.stop()
        watcher = nil
        watchedID = nil
        watchGeneration = UUID()
    }
    /// Pending app drafts win; the serialized writer retains external conflicts.
    func reloadExternal(_ id: UUID) async throws -> String? {
        let request = UUID()
        readRequests[id] = request
        commitEdits(id)
        if pending[id] != nil {
            try await flush(id)
            return nil
        }
        let revision = revision(id)
        guard let external = try await worker.read(id) else { return nil }
        guard readRequests[id] == request, revision == self.revision(id), pending[id] == nil else { return nil }
        guard external != saved[id] else { return nil }
        revisions[id, default: 0] &+= 1
        saved[id] = external
        return external
    }
}

extension MeetingStore {
    func editNotes(id: UUID, text: String) {
        guard libraryWritable, !notesStorage.isDeleting(id), let index = meetings.firstIndex(where: { $0.id == id })
        else { return }
        notesStorage.draft(id, fallback: meetings[index].notes).edit(text)
        notesStorage.schedule(id, text: text)
    }
    func notesEdited(id: UUID) {
        guard libraryWritable, !notesStorage.isDeleting(id), meetings.contains(where: { $0.id == id }) else { return }
        notesStorage.scheduleEdited(id)
    }
    @discardableResult func flushNotes() async -> Bool {
        guard libraryWritable else { return true }
        do {
            await notesStorage.prepareDraftsForSave()
            try await notesStorage.flushAll()
            for index in meetings.indices {
                let latest = notesStorage.applyingDraft(to: meetings[index])
                if latest.notes != meetings[index].notes { meetings[index].notes = latest.notes }
                notesStorage.reloadDraft(latest.id, text: latest.notes)
            }
            return true
        }
        catch {
            errorMessage = "Couldn’t save meeting notes. \(error.localizedDescription)"
            return false
        }
    }
    func openNotes(id: UUID, session: UUID? = nil, editing: Bool = true) async {
        guard !Task.isCancelled, let value = meetings.first(where: { $0.id == id }) else { return }
        let storage = notesStorage
        if editing { storage.beginEditing(id, session: session) }
        var opened = false
        defer {
            if !opened {
                if editing { storage.endEditing(id, session: session) }
                if !storage.isEditing(id) { storage.stopWatching(id) }
            }
        }
        if editing { await suspendSearchIndexForEditing(id: id) }
        do {
            let text = try await storage.load(id, fallback: value.notes)
            guard !Task.isCancelled, notesStorage === storage,
                let index = meetings.firstIndex(where: { $0.id == id })
            else { return }
            storage.reloadDraft(id, text: text)
            if meetings[index].notes != text { meetings[index].notes = text }
            try await storage.watch(id) { [weak self, weak storage] text in
                guard let self, let storage, self.notesStorage === storage,
                    let index = self.meetings.firstIndex(where: { $0.id == id })
                else { return }
                storage.reloadDraft(id, text: text)
                if self.meetings[index].notes != text { self.meetings[index].notes = text }
            }
            opened = !Task.isCancelled
        }
        catch { errorMessage = "Couldn’t open meeting notes. \(error.localizedDescription)" }
    }
    func closeNotes(id: UUID, session: UUID? = nil) async {
        await finishNotesEditing(id: id, session: session)
        if !notesStorage.isEditing(id) { notesStorage.stopWatching(id) }
    }
    @discardableResult func finishNotesEditing(id: UUID, session: UUID? = nil) async -> Bool {
        // Autosave remains independent of semantic maintenance. Release the
        // editing boundary only after its latest source is durable.
        guard await flushNotes() else { return false }
        notesStorage.endEditing(id, session: session)
        scheduleSearchIndexing()
        return true
    }
}
