import AppKit
import Foundation
import Testing

@testable import GdayMeetings

private actor DeletionTestEncoder: SemanticEmbedding {
    nonisolated let modelID: SemanticModelID = .granite97M
    func prepare() {}
    func unload() {}
    func passageParts(_ text: String) -> [String] { [text] }
    func embed(_ text: String, isQuery: Bool) -> [Double] {
        var vector = Array(repeating: 0.0, count: modelID.dimensions)
        vector[0] = 1
        return vector
    }
}

/// Holds a canonical write open until the test releases it.
private final class DeletionWriteGate: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var entered = false
    var started: Bool { lock.withLock { entered } }
    func enter() {
        let first = lock.withLock {
            defer { entered = true }
            return !entered
        }
        if first { semaphore.wait() }
    }
    func release() { semaphore.signal() }
}

private final class DeletionFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var isSet = false
    var value: Bool { lock.withLock { isSet } }
    func set() { lock.withLock { isSet = true } }
}

@MainActor struct MeetingDeletionProgressTests {
    private func makeStore(titles: [String]) async throws -> (MeetingStore, [UUID], URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var ids: [UUID] = []
        for title in titles {
            var meeting = Meeting(title: title)
            meeting.notes = "Synthetic notes for \(title)."
            try MeetingFolderStorage.write(meeting, directory: root)
            ids.append(meeting.id)
        }
        try LibraryIndex(directory: root).rebuild()
        let store = MeetingStore(dataDirectory: root)
        await store.libraryMonitor?.stop()
        store.libraryMonitor = nil
        #expect(
            try await waitForMainActorTestCondition(timeout: .seconds(5)) {
                !store.managedTasksLoading && !store.libraryDataStatus.isBuilding
                    && Set(ids).isSubset(of: store.visibleMeetingIDs)
            })
        return (store, ids, root)
    }

    private func semanticRows(_ id: UUID, store: MeetingStore) async throws -> Int64 {
        let index = try SemanticSearchIndex(
            directory: store.dataDirectory, indexDirectory: store.indexDirectory, providerKey: ProviderKey.quickSearch)
        return try await index.keys(
            "SELECT count(*) FROM provider_semantic_meetings WHERE meeting=?", strings: [id.uuidString]
        ).first ?? 0
    }

    private func makeIndexedStore() async throws -> (MeetingStore, [UUID], URL, SemanticSearchProvider) {
        let (store, ids, root) = try await makeStore(titles: ["Indexed one", "Indexed two"])
        let encoder = DeletionTestEncoder()
        store.quickSearch = QuickSearchController(
            directory: root, indexDirectory: store.indexDirectory,
            makeEncoder: { _, _ in encoder }, modelReady: { _ in true })
        var provider = ServiceProvider(kind: .quickSearch)
        provider.enabledCapabilities = [.search]
        store.settings.providers = [ThisMacProvider.record(), provider]
        store.settings.defaultProviders.search = provider.id
        let search = try await store.quickSearch.prepare(provider)
        store.scheduleSearchIndexing()
        #expect(
            try await waitForMainActorTestCondition(timeout: .seconds(12)) {
                store.managedTasks.filter { $0.kind == .searchIndex && $0.state == .completed }.count == 2
                    && store.backgroundJobs.isEmpty
            })
        #expect(try await semanticRows(ids[0], store: store) == 1)
        return (store, ids, root, search)
    }

    /// Search index cleanup can wait behind other index work. The meeting must still leave the
    /// list without waiting for it, and its rows must be gone once that work finishes.
    @Test func deletionDoesNotWaitForBusySearchIndex() async throws {
        let (store, ids, root, search) = try await makeIndexedStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let busyDone = DeletionFlag()
        // A long statement occupies the search index actor, as a graph load or search does.
        let busy = Task.detached {
            _ = try await search.index.keys(
                "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM c WHERE x<CAST(? AS INTEGER)) "
                    + "SELECT count(*) FROM c",
                strings: ["20000000"])
            busyDone.set()
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await store.deleteMeeting(id: ids[0]))
        #expect(!busyDone.value)
        #expect(!store.visibleMeetingIDs.contains(ids[0]))
        #expect(store.deletingMeetingIDs.isEmpty)
        try await busy.value
        await store.quickSearch.awaitRemovals()
        #expect(try await semanticRows(ids[0], store: store) == 0)
        #expect(try await semanticRows(ids[1], store: store) == 1)
        #expect(store.quickSearch.error == nil)
        #expect(await store.finalizeForQuit())
    }

    /// Another connection's write used to make the library index removal fail at once, and the
    /// page refresh then listed the trashed meeting again. The removal now waits its turn while
    /// the row shows progress.
    @Test func deletionWaitsForIndexWriterWhileShowingProgress() async throws {
        let (store, ids, root, _) = try await makeIndexedStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = IndexPaths(store.indexDirectory).database
        let locked = DeletionWriteGate()
        let release = DeletionWriteGate()
        let writer = Task.detached {
            let connection = try IndexDatabase.open(at: url)
            try connection.execute("BEGIN IMMEDIATE")
            locked.release()
            release.enter()
            try connection.execute("COMMIT")
        }
        locked.enter()
        let deletion = Task { await store.deleteMeeting(id: ids[0]) }
        #expect(
            try await waitForMainActorTestCondition(timeout: .seconds(3)) {
                store.deletingMeetingIDs.contains(ids[0])
            })
        try await Task.sleep(for: .milliseconds(300))
        #expect(store.visibleMeetingIDs.contains(ids[0]))
        release.release()
        try await writer.value
        #expect(await deletion.value)
        #expect(store.libraryDataStatus.error == nil)
        #expect(!store.visibleMeetingIDs.contains(ids[0]))
        #expect(store.deletingMeetingIDs.isEmpty)
        #expect(try store.libraryIndex?.entry(id: ids[0]) == nil)
        await store.quickSearch.awaitRemovals()
        #expect(try await semanticRows(ids[0], store: store) == 0)
        #expect(await store.finalizeForQuit())
    }

    /// Quitting shuts Quick Search down before it flushes queued writes, so a deletion waiting
    /// behind a save schedules its cleanup after that shutdown. Quit must still finish it.
    @Test func quitFinishesCleanupForADeletionQueuedBehindASave() async throws {
        let (store, ids, root, _) = try await makeIndexedStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = DeletionWriteGate()
        defer { gate.release() }
        store.canonicalWriteHook = { gate.enter() }
        #expect(await store.ensureMeetingLoaded(id: ids[1]))
        var edited = try #require(store.meeting(id: ids[1]))
        edited.title = "Indexed two, edited"
        let save = Task { await store.updateMeeting(edited) }
        #expect(try await waitForMainActorTestCondition(timeout: .seconds(3)) { gate.started })
        let deletion = Task { await store.deleteMeeting(id: ids[0]) }
        #expect(
            try await waitForMainActorTestCondition(timeout: .seconds(3)) {
                store.deletingMeetingIDs.contains(ids[0])
            })
        let quit = Task { await store.finalizeForQuit() }
        try await Task.sleep(for: .milliseconds(200))
        gate.release()
        _ = await save.value
        #expect(await deletion.value)
        _ = await quit.value
        #expect(try await semanticRows(ids[0], store: store) == 0)
    }

    @Test func pendingDeletionShowsProgressUntilItFinishes() async throws {
        let (store, ids, root) = try await makeStore(titles: ["Edited", "Deleted"])
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = DeletionWriteGate()
        defer { gate.release() }
        store.canonicalWriteHook = { gate.enter() }
        #expect(await store.ensureMeetingLoaded(id: ids[0]))
        var edited = try #require(store.meeting(id: ids[0]))
        edited.title = "Edited again"
        let save = Task { await store.updateMeeting(edited) }
        #expect(try await waitForMainActorTestCondition(timeout: .seconds(3)) { gate.started })

        let deletion = Task { await store.deleteMeeting(id: ids[1]) }
        #expect(
            try await waitForMainActorTestCondition(timeout: .seconds(3)) {
                store.deletingMeetingIDs.contains(ids[1])
            })
        #expect(store.visibleMeetingIDs.contains(ids[1]))

        gate.release()
        #expect(await save.value)
        #expect(await deletion.value)
        #expect(store.deletingMeetingIDs.isEmpty)
        #expect(!store.visibleMeetingIDs.contains(ids[1]))
    }

    @Test func failedMoveToTrashReturnsRowToNormal() async throws {
        let (store, ids, root) = try await makeStore(titles: ["Locked folder"])
        defer { try? FileManager.default.removeItem(at: root) }
        let id = ids[0]
        let folder = try MeetingFolderLocation.resolve(id: id, directory: root)
        let parent = folder.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: parent.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path) }

        #expect(!(await store.deleteMeeting(id: id)))
        #expect(store.errorMessage != nil)
        #expect(store.deletingMeetingIDs.isEmpty)
        #expect(store.visibleMeetingIDs.contains(id))
        #expect(FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func deletingRowShowsOnlyAnIndicatorWithAnAccessibleLabel() throws {
        let cell = MeetingNativeCell(frame: NSRect(x: 0, y: 0, width: 260, height: 48))
        let entry = MeetingListEntry(Meeting(title: "Weekly planning"))
        cell.configure(entry, symbol: nil, status: "", color: .controlAccentColor, archive: nil, isDeleting: true)
        cell.layoutSubtreeIfNeeded()
        let indicator = try #require(cell.subviews.compactMap { $0 as? NSProgressIndicator }.first)
        #expect(!indicator.isHidden)
        #expect(indicator.style == .spinning)
        #expect(indicator.accessibilityLabel() == "Moving to Trash")
        let texts = cell.subviews.compactMap { $0 as? NSTextField }.filter { !$0.isHidden }.map(\.stringValue)
        #expect(!texts.contains { $0.localizedCaseInsensitiveContains("trash") })

        cell.configure(
            entry, symbol: "speaker.wave.2.fill", status: "Playing", color: .controlAccentColor, archive: nil)
        #expect(indicator.isHidden)
        #expect(cell.subviews.contains { ($0 as? NSImageView)?.isHidden == false })
    }

    /// Saves rows at rest and while moving to the Trash for visual review.
    @Test(arguments: ["light", "dark"]) func renderDeletingRow(appearance: String) throws {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-delete")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let look = try #require(NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua))
        let entry = MeetingListEntry(Meeting(title: "Weekly planning"))
        for deleting in [false, true] {
            let cell = MeetingNativeCell(frame: NSRect(x: 0, y: 0, width: 260, height: 48))
            cell.appearance = look
            cell.wantsLayer = true
            look.performAsCurrentDrawingAppearance {
                cell.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            }
            cell.configure(
                entry, symbol: nil, status: "", color: .controlAccentColor, archive: nil, isDeleting: deleting)
            cell.layoutSubtreeIfNeeded()
            let image = try #require(cell.bitmapImageRepForCachingDisplay(in: cell.bounds))
            cell.cacheDisplay(in: cell.bounds, to: image)
            let name = "after-\(deleting ? "deleting" : "rest")-\(appearance).png"
            try #require(image.representation(using: .png, properties: [:]))
                .write(to: output.appendingPathComponent(name))
        }
    }
}
