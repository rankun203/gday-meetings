import AppKit
import Combine
import Foundation
import Observation
import SwiftUI
import Testing

@testable import GdayMeetings

/// Counts Observation invalidations of a read set, re-registering on the next turn as SwiftUI does.
@MainActor private final class ObservationCounter {
    private(set) var count = 0
    private let read: () -> Void
    init(_ read: @escaping () -> Void) {
        self.read = read
        track()
    }
    private func track() {
        withObservationTracking {
            read()
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.count += 1
                self?.track()
            }
        }
    }
}

/// Routine background activity must not invalidate every view observing the library store.
@MainActor @Suite(.serialized)
struct StoreObservationScopeTests {
    private struct Fixture {
        let root: URL
        let store: MeetingStore
        let entries: [MeetingListEntry]
        let meetings: [UUID]
    }

    private func makeFixture() async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let index = try LibraryIndex(directory: root)
        let entries = (0..<400).map { number in
            MeetingListEntry(
                Meeting(
                    title: "Synthetic meeting \(number)", createdAt: Date(timeIntervalSince1970: Double(400 - number))))
        }
        for entry in entries { try index.upsert(entry) }
        try JSONEncoder().encode(UInt64.max).write(to: root.appendingPathComponent(".index-events.json"))
        let store = MeetingStore(dataDirectory: root)
        // The startup directory rebuild publishes once; let it settle before counting.
        var rebuilt = false
        let rebuild = store.$directoryRevision.dropFirst().sink { _ in rebuilt = true }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !rebuilt && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        rebuild.cancel()
        store.libraryMonitor = nil
        store.libraryIndex = index
        store.resetMeetingPages()
        let meetings = (0..<3).map { _ in UUID() }
        for id in meetings {
            #expect(store.beginJob(.transcription, .meeting(id), progress: "Preparing"))
            #expect(
                await store.saveManagedTask(
                    ManagedTaskRecord(
                        kind: .transcription, meetingID: id, meetingTitle: "Synthetic recording", state: .running,
                        isPreview: true)))
        }
        return Fixture(root: root, store: store, entries: entries, meetings: meetings)
    }

    /// Three jobs report progress every 50 ms for two seconds while the list fetches a page.
    private func runSyntheticActivity(_ fixture: Fixture) async throws {
        let store = fixture.store
        for round in 1...40 {
            for id in fixture.meetings {
                store.setJobProgress(
                    .transcription, .meeting(id), "Transcribing",
                    details: TaskProgress(phase: "Transcribing", completed: Double(round), total: 40))
            }
            if round == 20 {
                let rows = store.meetingCatalog
                store.prefetchMeetings(
                    .init(firstID: rows[8].id, lastID: rows[16].id, visibleCount: 9, rowsPerSecond: 120))
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while store.isLoadingMeetingPage && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(600))
    }

    @Test func progressAndPagingDoNotInvalidateTheStore() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = fixture.store
        let meeting = fixture.meetings[0]
        var storeChanges = 0
        let subscription = store.objectWillChange.sink { storeChanges += 1 }
        defer { subscription.cancel() }
        // Each counter repeats the task and list reads one surface's body performs.
        let root = ObservationCounter {
            _ = store.meetingList.isEmpty
            _ = store.isImportingAudio
            _ = store.canStartRecording
        }
        let list = ObservationCounter {
            let entries = store.visibleMeetingEntries
            _ = store.visibleMeetingIDs
            _ = store.isSearchingMeetings || (entries.isEmpty && store.isLoadingMeetingPage)
            _ = !store.hasMoreMeetings && !store.isLoadingMeetingPage && store.meetingPageError == nil
        }
        let transcript = ObservationCounter {
            _ = store.isJobRunning(.transcription, .meeting(meeting))
            _ = store.isJobRunning(.diarization, .meeting(meeting))
            _ = store.isJobRunning(.importAudio, .meeting(meeting))
            _ = store.managedTasks.filter { $0.meetingID == meeting && $0.kind == .diarization }
            _ = store.managedTasks.first { $0.meetingID == meeting && $0.kind == .transcription }
        }
        let status = ObservationCounter {
            _ = store.showsTaskQueueStatus
            _ = store.taskAttentionCount
            _ = store.taskQueueSummary
        }
        let taskDetail = ObservationCounter {
            _ = store.taskActivity.liveManagedTasks
            _ = store.taskActivity.liveBackgroundJobs
        }
        let initialCount = store.meetingCatalog.count
        try await runSyntheticActivity(fixture)
        print(
            "[measure] during synthetic run: store objectWillChange=\(storeChanges) root=\(root.count) "
                + "list=\(list.count) transcript=\(transcript.count) status=\(status.count) "
                + "taskDetail=\(taskDetail.count)")
        #expect(storeChanges == 0)
        #expect(root.count == 0)
        #expect(transcript.count == 0)
        #expect(status.count == 0)
        #expect(list.count >= 1 && list.count <= 3)
        // Progress still reaches the views that show it: at most one flush per interval, plus the first.
        #expect(taskDetail.count >= 3 && taskDetail.count <= 6)
        #expect(store.meetingCatalog.count > initialCount)
        #expect(store.backgroundJobs.allSatisfy { $0.progressDetails?.completed == 40 })
        #expect(
            store.managedTasks.filter { $0.state == .running }.allSatisfy { $0.progressDetails?.completed == 40 })
    }

    @Test func taskTransitionsReachTaskObserversOnly() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = fixture.store
        let meeting = fixture.meetings[0]
        var storeChanges = 0
        let subscription = store.objectWillChange.sink { storeChanges += 1 }
        defer { subscription.cancel() }
        let transcript = ObservationCounter { _ = store.isJobRunning(.transcription, .meeting(meeting)) }
        let list = ObservationCounter { _ = store.visibleMeetingEntries }
        store.endJob(.transcription, .meeting(meeting))
        var record = try #require(store.managedTasks.first { $0.meetingID == meeting })
        record.state = .completed
        #expect(await store.saveManagedTask(record))
        await drainMainQueue()
        #expect(!store.isJobRunning(.transcription, .meeting(meeting)))
        #expect(transcript.count >= 1)
        #expect(list.count == 0)
        #expect(storeChanges == 0)
    }

    /// The labeling history reads the whole journal for its meeting, so its reload key must
    /// change for records outside the cached window and for metadata-only edits, and stay put
    /// for other meetings' work.
    @Test func diarizationHistoryRevisionTracksUncachedRecordsForItsMeetingOnly() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(dataDirectory: root)
        let open = UUID()
        let other = UUID()
        let activity = store.taskActivity
        var historical = ManagedTaskRecord(
            kind: .diarization, meetingID: open, meetingTitle: "Synthetic meeting", state: .completed)
        #expect(await store.saveManagedTask(historical))
        // The record falls out of the cached window, as older tasks do after the latest 100.
        store.managedTasks.removeAll { $0.id == historical.id }
        var revision = activity.diarizationHistoryRevision(for: open)
        let otherRevision = activity.diarizationHistoryRevision(for: other)

        historical.errorMessage = "Synthetic provider note"
        #expect(await store.saveManagedTask(historical))
        #expect(activity.diarizationHistoryRevision(for: open) != revision)
        revision = activity.diarizationHistoryRevision(for: open)

        #expect(
            await store.saveManagedTask(
                ManagedTaskRecord(kind: .diarization, meetingID: other, meetingTitle: "Other", state: .completed)))
        #expect(
            await store.saveManagedTask(
                ManagedTaskRecord(kind: .summary, meetingID: open, meetingTitle: "Synthetic meeting", state: .completed)
            ))
        #expect(activity.diarizationHistoryRevision(for: open) == revision)
        #expect(activity.diarizationHistoryRevision(for: other) != otherRevision)

        // Another process removes the uncached record; the external reload can't attribute it.
        store.managedTasks.removeAll { $0.id == historical.id }
        let external = ManagedTaskJournal(
            url: store.managedTaskJournal.url, indexURL: root.appendingPathComponent("external.sqlite"))
        try external.delete(historical.id)
        await store.reloadExternalManagedTasks()
        #expect(activity.diarizationHistoryRevision(for: open) != revision)
    }

    @Test func progressFlushesOncePerIntervalAcrossJobs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(dataDirectory: root)
        let ids = (0..<4).map { _ in UUID() }
        for id in ids { #expect(store.beginJob(.transcription, .meeting(id), progress: "Transcribing")) }
        let before = store.taskActivity.progressRevision
        for round in 1...10 {
            for id in ids {
                store.setJobProgress(
                    .transcription, .meeting(id), "Transcribing",
                    details: TaskProgress(phase: "Transcribing", completed: Double(round), total: 10))
            }
        }
        // The first update after a quiet interval flushes at once; the rest share one scheduled flush.
        #expect(store.taskActivity.progressRevision == before + 1)
        await store.taskActivity.scheduledProgressFlush?.value
        #expect(store.taskActivity.progressRevision == before + 2)
        #expect(store.backgroundJobs.allSatisfy { $0.progressDetails?.completed == 10 })
        // A phase change flushes immediately, carrying the other jobs' pending progress with it.
        store.setJobProgress(
            .transcription, .meeting(ids[0]), "Transcribing",
            details: TaskProgress(phase: "Transcribing", completed: 11, total: 12))
        store.setJobProgress(.transcription, .meeting(ids[1]), "Saving", details: TaskProgress(phase: "Saving"))
        #expect(store.taskActivity.progressRevision == before + 3)
        #expect(store.backgroundJobs.first { $0.key.scope == .meeting(ids[0]) }?.progressDetails?.completed == 11)
        #expect(store.taskActivity.pendingProgress.isEmpty)
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    /// Unrelated publishes re-run the transcript adapter with the same rows and generation.
    @Test func savedTranscriptUpdatesWithSameGenerationSkipRowWork() throws {
        _ = NSApplication.shared
        let meeting = Meeting(title: "Synthetic long transcript")
        let rows = (0..<10_000).map {
            TranscriptDisplayRow(
                id: UUID(), start: Double($0), end: Double($0) + 1, speaker: "Speaker", speakerID: nil,
                text: "Synthetic transcript passage \($0).")
        }
        let view = NativeTranscriptView(
            rows: rows, generation: 1, showsSpeakers: true, editable: true, canPlay: true,
            meetingID: meeting.id, play: { _ in }, save: { _, _ in },
            speakerPicker: { _, _, _ in AnyView(EmptyView()) })
        let coordinator = NativeTranscriptView.Coordinator(view)
        let scroll = TranscriptNativeScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        let table = TranscriptNativeTable(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        table.usesAutomaticRowHeights = false
        table.addTableColumn(NSTableColumn(identifier: .init("transcript")))
        table.dataSource = coordinator
        table.delegate = coordinator
        scroll.documentView = table
        coordinator.table = table
        coordinator.update(view)
        let started = ContinuousClock.now
        for _ in 0..<200 { coordinator.update(view) }
        let elapsed = started.duration(to: .now)
        print("[measure] 200 same-generation transcript updates, 10k rows: \(elapsed)")
        #expect(coordinator.rows.count == rows.count)
        #expect(coordinator.rowPasses == 0)
        // A new generation with equal rows compares once, then same-generation updates skip again.
        var next = view
        next.generation = 2
        coordinator.update(next)
        coordinator.update(next)
        #expect(coordinator.rowPasses == 1)
        // Replaced rows under a new generation still reach the table.
        next.generation = 3
        next.rows = Array(rows.prefix(10))
        coordinator.update(next)
        #expect(coordinator.rows.count == 10)
        coordinator.tearDown()
    }

    /// A save that changes one visible entry keeps the same IDs in the list window.
    @Test func meetingListEntryChangeTiming() throws {
        _ = NSApplication.shared
        let values = (0..<800).map { number in
            MeetingListEntry(
                Meeting(title: "Synthetic \(number)", createdAt: Date(timeIntervalSince1970: Double(800 - number))))
        }
        var list = NativeMeetingList(
            entries: values, selection: .constant(nil), recordingID: nil, isFinalizing: false,
            playingID: nil, isPlaying: false, canPlay: true, archiveStatuses: [:], viewportChanged: { _ in },
            play: { _ in }, reveal: { _ in }, export: { _ in }, delete: { _ in })
        let coordinator = list.makeCoordinator()
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 450))
        let table = MeetingNativeTable(frame: scroll.bounds)
        table.headerView = nil
        table.addTableColumn(NSTableColumn(identifier: .init("meeting")))
        table.delegate = coordinator
        table.dataSource = coordinator
        scroll.documentView = table
        coordinator.table = table
        coordinator.scroll = scroll
        let window = NSWindow(contentRect: scroll.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        defer { window.close() }
        coordinator.update(list)
        table.layoutSubtreeIfNeeded()
        var edited = values
        let started = ContinuousClock.now
        for round in 0..<100 {
            edited[3].title = "Synthetic renamed \(round)"
            list.entries = edited
            coordinator.update(list)
        }
        let elapsed = started.duration(to: .now)
        print("[measure] 100 one-entry list updates, 800 rows: \(elapsed)")
        #expect(coordinator.rows[3].title == "Synthetic renamed 99")
        #expect(coordinator.lastReloadedRows == IndexSet(integer: 3))
        // A changed ID sequence still reloads the whole table.
        list.entries = Array(edited.dropFirst())
        coordinator.update(list)
        #expect(coordinator.lastReloadedRows == nil)
        #expect(coordinator.rows.count == 799)
    }
}
