import Foundation
import Testing

@testable import GdayMeetings

/// Counts embedded passages and can hold indexing mid-attempt so a test can supersede it.
private actor GateEncoder: SemanticEmbedding {
    nonisolated let modelID: SemanticModelID = .granite97M
    private(set) var passages: [String] = []
    private var holding = false
    func hold(_ value: Bool) { holding = value }
    func prepare() {}
    func unload() {}
    func passageParts(_ text: String) -> [String] { [text] }
    func embed(_ text: String, isQuery: Bool) async throws -> [Double] {
        while holding { try await Task.sleep(for: .milliseconds(20)) }
        if !isQuery { passages.append(text) }
        var vector = Array(repeating: 0.0, count: modelID.dimensions)
        vector[0] = 1
        return vector
    }
}

private final class SummaryGate: @unchecked Sendable {
    private let released = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var requests = 0
    var count: Int { lock.withLock { requests } }
    func release() { released.signal() }
    func respond() -> HTTPFixture.Response {
        lock.withLock { requests += 1 }
        _ = released.wait(timeout: .now() + 20)
        return .init(body: #"{"choices":[{"message":{"content":"- [ ] Send the synthetic report"}}]}"#)
    }
}

@MainActor struct SearchIndexGateTests {
    private struct Fixture {
        let root: URL
        let store: MeetingStore
        let meetingID: UUID
        let encoder: GateEncoder
    }

    /// A library with one changed, unindexed meeting. Search is configured only after the
    /// caller has admitted any processing, so no scan runs before the scenario begins.
    private func makeFixture(_ configure: (inout Meeting) -> Void = { _ in }) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var meeting = Meeting(title: "Synthetic planning meeting")
        meeting.notes = "Synthetic agenda for the indexing gate."
        configure(&meeting)
        try MeetingFolderStorage.write(meeting, directory: root)
        try LibraryIndex(directory: root).rebuild()
        let store = MeetingStore(dataDirectory: root)
        let encoder = GateEncoder()
        store.quickSearch = QuickSearchController(
            directory: root, indexDirectory: store.indexDirectory,
            makeEncoder: { _, _ in encoder }, modelReady: { _ in true })
        let loaded = try await waitForMainActorTestCondition(timeout: .seconds(5)) {
            !store.managedTasksLoading && !store.libraryDataStatus.isBuilding
        }
        #expect(loaded)
        #expect(await store.ensureMeetingLoaded(id: meeting.id))
        return Fixture(root: root, store: store, meetingID: meeting.id, encoder: encoder)
    }

    private func enableSearch(_ store: MeetingStore) {
        var provider = ServiceProvider(kind: .quickSearch)
        provider.enabledCapabilities = [.search]
        store.settings.providers.append(provider)
        store.settings.defaultProviders.search = provider.id
    }

    private func journalRows(_ store: MeetingStore, kind: BackgroundJob.Kind) async throws -> [ManagedTaskRecord] {
        let journal = store.managedTaskJournal
        return try await store.managedTaskIO.perform {
            try journal.query(where: "kind=" + ManagedTaskIndex.literal(kind.rawValue), limit: 100)
        }
    }

    /// Every start of a search-index row, including restarts of a reused row.
    private func indexAttempts(_ store: MeetingStore) async throws -> Int {
        try await journalRows(store, kind: .searchIndex).reduce(0) { total, task in
            total + (task.timeline ?? []).filter { $0.kind == .started || $0.kind == .resumed }.count
        }
    }

    private func completedIndexes(_ store: MeetingStore) async throws -> Int {
        try await journalRows(store, kind: .searchIndex).filter { $0.state == .completed }.count
    }

    /// Requests a scan and waits for it to finish.
    private func scan(_ store: MeetingStore) async throws {
        store.scheduleSearchIndexing()
        let finished = try await waitForMainActorTestCondition(timeout: .seconds(8)) {
            store.quickSearch.scanTask == nil
        }
        #expect(finished)
    }

    private func insert(_ store: MeetingStore, _ tasks: [ManagedTaskRecord]) async throws {
        let journal = store.managedTaskJournal
        try await store.managedTaskIO.perform { try journal.upsertBatch(tasks) }
        let snapshot = try await store.managedTaskIO.perform { try ManagedTaskSnapshot.read(journal) }
        store.applyManagedTaskSnapshot(snapshot)
    }

    private func producer(
        _ kind: BackgroundJob.Kind, meetingID: UUID, state: ManagedTaskState,
        recovery: ManagedTaskRecovery = .manual
    ) -> ManagedTaskRecord {
        var task = ManagedTaskRecord(kind: kind, meetingID: meetingID, meetingTitle: "Synthetic planning meeting")
        task.state = state
        task.recovery = recovery
        task.progress = state.rawValue.capitalized
        if state == .failed || state == .paused { task.errorMessage = "Synthetic interruption." }
        return task
    }

    // MARK: - Ordinary pipeline

    /// Live text satisfies transcription, diarization fails, association is off, and the summary is
    /// held while scans run. Indexing waits for to-do extraction, then runs exactly once.
    @Test func ordinaryPipelineIndexesOnceAfterEveryStepSettles() async throws {
        let gate = SummaryGate()
        let server = try HTTPFixture { _ in gate.respond() }
        try await server.start()
        defer {
            gate.release()
            server.stop()
        }
        let fixture = try await makeFixture { meeting in
            meeting.audioFiles = ["synthetic.opus"]
            meeting.liveTranscriptAdopted = true
            meeting.transcript = [TranscriptSegment(start: 0, end: 2, speaker: "", text: "Synthetic spoken words.")]
        }
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = fixture.store
        var summaryProvider = ServiceProvider(kind: .summarization)
        summaryProvider.endpoint = server.origin + "/v1"
        summaryProvider.model = "fixture-model"
        summaryProvider.enabledCapabilities = [.summarization]
        store.settings.providers = [ThisMacProvider.record(), summaryProvider]
        store.settings.defaultProviders.summarization = summaryProvider.id
        store.settings.autoTranscribe = true
        store.settings.autoTranscribeEvenWithLiveTranscript = false
        store.settings.autoDiarizeOnPowerAdapter = true
        store.settings.autoDiarizeOnBattery = true
        store.settings.recognizeSpeakers = false
        store.settings.autoSummarize = true
        store.settings.autoExtractTodos = true
        let saved = try #require(await store.admitRecordingPipeline(id: fixture.meetingID, transcribeAfter: true))
        enableSearch(store)
        await store.finishRecordingPipelineAdmission(taskID: saved, meetingID: fixture.meetingID, saved: true)
        let summarizing = try await waitForMainActorTestCondition(timeout: .seconds(8)) { gate.count == 1 }
        #expect(summarizing)
        // Each step's save requests a scan in the app; none may admit indexing yet.
        try await scan(store)
        #expect(try await journalRows(store, kind: .searchIndex).isEmpty)
        #expect(store.quickSearch.status == "1 meeting will be indexed after its processing finishes.")

        gate.release()
        let indexed = try await waitForMainActorTestCondition(timeout: .seconds(15)) {
            store.managedTasks.contains { $0.kind == .searchIndex && $0.state == .completed }
        }
        #expect(indexed)
        let pipeline = store.managedTasks.filter { $0.pipelineID != nil }
        #expect(pipeline.first { $0.kind == .transcription }?.progress == "Using the finalized live transcript.")
        #expect(pipeline.first { $0.kind == .diarization }?.state == .failed)
        #expect(pipeline.first { $0.kind == .speakerAssociation }?.pipelineOutcome == .disabled)
        #expect(pipeline.first { $0.kind == .todoExtraction }?.pipelineOutcome == .completed)
        #expect(store.meeting(id: fixture.meetingID)?.todos.map(\.title) == ["Send the synthetic report"])
        try await scan(store)
        #expect(try await indexAttempts(store) == 1)
        #expect(try await journalRows(store, kind: .searchIndex).allSatisfy { $0.state == .completed })
        #expect(await fixture.encoder.passages.contains { $0.contains("Send the synthetic report") })
        #expect(store.quickSearch.status == "Search index is up to date.")
        #expect(await store.finalizeForQuit())
    }

    // MARK: - Holding and releasing the gate

    @Test func uncachedJournalRowBlocksAndItsSettlementWakesIndexing() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = fixture.store
        let paused = producer(.diarization, meetingID: fixture.meetingID, state: .paused)
        try await insert(store, [paused])
        store.managedTasks = []
        enableSearch(store)
        #expect(await store.queueSearchIndex(id: fixture.meetingID, revision: "synthetic") == nil)
        try await scan(store)
        #expect(try await journalRows(store, kind: .searchIndex).isEmpty)
        #expect(store.quickSearch.status.contains("after its processing finishes"))

        // No explicit scan: settling the last content writer requests one.
        await store.cancelManagedTask(id: paused.id)
        let indexed = try await waitForMainActorTestCondition(timeout: .seconds(10)) {
            store.managedTasks.contains { $0.kind == .searchIndex && $0.state == .completed }
        }
        #expect(indexed)
        #expect(try await indexAttempts(store) == 1)
        #expect(await store.finalizeForQuit())
    }

    @Test func wakeUpWaitsForTheLastContentWriter() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = fixture.store
        let first = producer(.summary, meetingID: fixture.meetingID, state: .paused)
        let second = producer(.transcription, meetingID: fixture.meetingID, state: .failed, recovery: .automatic)
        try await insert(store, [first, second])
        enableSearch(store)
        try await scan(store)
        let requestedAt = store.quickSearch.scanRequestedAt

        await store.cancelManagedTask(id: first.id)
        try await Task.sleep(for: .milliseconds(500))
        #expect(store.quickSearch.scanRequestedAt == requestedAt)
        #expect(store.quickSearch.scanTask == nil)

        // Automatic recovery is still pending work; giving up on it settles the meeting.
        var gaveUp = try #require(store.managedTask(id: second.id))
        gaveUp.recovery = .manual
        #expect(await store.saveManagedTask(gaveUp))
        let woke = try await waitForMainActorTestCondition { store.quickSearch.scanRequestedAt != requestedAt }
        #expect(woke)
        let indexed = try await waitForMainActorTestCondition(timeout: .seconds(10)) {
            store.managedTasks.contains { $0.kind == .searchIndex && $0.state == .completed }
        }
        #expect(indexed)
        #expect(try await indexAttempts(store) == 1)
        #expect(await store.finalizeForQuit())
    }

    @Test func automaticRetryFailureHoldsTheGate() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = fixture.store
        let failed = producer(.transcription, meetingID: fixture.meetingID, state: .failed, recovery: .automatic)
        try await insert(store, [failed])
        enableSearch(store)
        #expect(await store.queueSearchIndex(id: fixture.meetingID, revision: "synthetic") == nil)
        try await scan(store)
        #expect(try await journalRows(store, kind: .searchIndex).isEmpty)

        var manual = failed
        manual.recovery = .manual
        try await insert(store, [manual])
        try await scan(store)
        let indexed = try await waitForMainActorTestCondition(timeout: .seconds(10)) {
            store.managedTasks.contains { $0.kind == .searchIndex && $0.state == .completed }
        }
        #expect(indexed)
        #expect(await store.finalizeForQuit())
    }

    @Test func pausedStepHoldsAndDiscardReleasesTheGate() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = fixture.store
        var pipelineStep = producer(.speakerAssociation, meetingID: fixture.meetingID, state: .paused)
        pipelineStep.pipelineID = UUID()
        let standalone = producer(.summary, meetingID: fixture.meetingID, state: .paused)
        try await insert(store, [pipelineStep, standalone])
        enableSearch(store)
        try await scan(store)
        #expect(try await journalRows(store, kind: .searchIndex).isEmpty)

        // A discarded pipeline step stays as a settled dependency record.
        await store.removeManagedTask(id: pipelineStep.id)
        #expect(store.managedTask(id: pipelineStep.id)?.state == .cancelled)
        try await scan(store)
        #expect(try await journalRows(store, kind: .searchIndex).isEmpty)

        // A discarded standalone task leaves the journal; its removal releases the gate.
        await store.removeManagedTask(id: standalone.id)
        let indexed = try await waitForMainActorTestCondition(timeout: .seconds(10)) {
            store.managedTasks.contains { $0.kind == .searchIndex && $0.state == .completed }
        }
        #expect(indexed)
        #expect(try await indexAttempts(store) == 1)
        #expect(await store.finalizeForQuit())
    }

    /// Rerun Diarization creates a standalone task; indexing waits until it settles.
    @Test func manualDiarizationDelaysIndexing() async throws {
        let fixture = try await makeFixture { meeting in
            meeting.audioFiles = ["missing.opus"]
            meeting.transcript = [TranscriptSegment(start: 0, end: 2, speaker: "", text: "Synthetic spoken words.")]
        }
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = fixture.store
        var labeler = ServiceProvider(kind: .speakerLabeling)
        labeler.enabledCapabilities = [.diarization]
        store.settings.providers = [ThisMacProvider.record(), labeler]
        store.settings.defaultProviders.diarization = labeler.id
        // Another meeting's diarization holds the single slot, so this request stays queued.
        var occupying = producer(.diarization, meetingID: UUID(), state: .running)
        occupying.providerID = labeler.id
        store.cacheManagedTask(occupying)
        let rerun = try #require(await store.queueSpeakerLabeling(id: fixture.meetingID, providerID: labeler.id))
        #expect(store.managedTask(id: rerun)?.state == .queued)
        #expect(store.managedTask(id: rerun)?.pipelineID == nil)
        enableSearch(store)
        try await scan(store)
        #expect(try await journalRows(store, kind: .searchIndex).isEmpty)

        store.managedTasks.removeAll { $0.id == occupying.id }
        await store.startManagedTasks()
        let settled = try await waitForMainActorTestCondition(timeout: .seconds(5)) {
            store.managedTask(id: rerun).map(RecordingPipeline.isSettled) == true
        }
        #expect(settled)
        let indexed = try await waitForMainActorTestCondition(timeout: .seconds(10)) {
            store.managedTasks.contains { $0.kind == .searchIndex && $0.state == .completed }
        }
        #expect(indexed)
        #expect(try await indexAttempts(store) == 1)
        #expect(await store.finalizeForQuit())
    }

    /// A content writer admitted after search queued holds the queued attempt in the scheduler.
    @Test func schedulerHoldsQueuedIndexWhileContentIsProduced() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = fixture.store
        enableSearch(store)
        let index = try #require(
            await store.queueSearchIndex(id: fixture.meetingID, revision: "synthetic", startsTasks: false))
        let paused = producer(.summary, meetingID: fixture.meetingID, state: .paused)
        try await insert(store, [paused])
        await store.startManagedTasks()
        #expect(store.managedTask(id: index)?.state == .queued)
        await store.cancelManagedTask(id: paused.id)
        let indexed = try await waitForMainActorTestCondition(timeout: .seconds(10)) {
            store.managedTasks.contains { $0.kind == .searchIndex && $0.state == .completed }
        }
        #expect(indexed)
        #expect(await store.finalizeForQuit())
    }

    // MARK: - After settlement

    @Test func editAfterSettlementTriggersOneReindex() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = fixture.store
        enableSearch(store)
        try await scan(store)
        let first = try await waitForMainActorTestCondition(timeout: .seconds(10)) {
            store.managedTasks.contains { $0.kind == .searchIndex && $0.state == .completed }
        }
        #expect(first)
        var meeting = try #require(store.meeting(id: fixture.meetingID))
        meeting.notes = "Synthetic agenda, revised after processing."
        #expect(await store.updateMeeting(meeting))
        try await scan(store)
        let second = try await waitForMainActorTestCondition(timeout: .seconds(10)) {
            store.quickSearch.scanTask == nil
                && !store.managedTasks.contains { $0.kind == .searchIndex && $0.state.isActive }
        }
        #expect(second)
        try await scan(store)
        #expect(try await indexAttempts(store) == 2)
        #expect(try await journalRows(store, kind: .searchIndex).allSatisfy { $0.state == .completed })
        #expect(await fixture.encoder.passages.contains { $0.contains("revised after processing") })
        #expect(await store.finalizeForQuit())
    }

    @Test func recordingAndNotesEditingStillGateIndexing() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = fixture.store
        enableSearch(store)
        store.recordingID = UUID()
        #expect(await store.queueSearchIndex(id: fixture.meetingID, revision: "synthetic") == nil)
        #expect(store.quickSearch.deferredRecordingChanges)
        store.recordingID = nil
        store.notesStorage.beginEditing(fixture.meetingID)
        #expect(await store.queueSearchIndex(id: fixture.meetingID, revision: "synthetic") == nil)
        try await scan(store)
        #expect(try await journalRows(store, kind: .searchIndex).isEmpty)
        store.notesStorage.endEditing(fixture.meetingID)
        #expect(await store.queueSearchIndex(id: fixture.meetingID, revision: "synthetic", startsTasks: false) != nil)
        #expect(await store.finalizeForQuit())
    }

    // MARK: - Wording

    @Test func supersededAttemptsSayTheMeetingChanged() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = fixture.store
        enableSearch(store)
        // Hold the scan slot so only this test admits revisions; requests made meanwhile are kept.
        let placeholder = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
        store.quickSearch.scanTask = placeholder
        defer { placeholder.cancel() }
        // Queued attempt replaced by a newer revision.
        let queued = try #require(
            await store.queueSearchIndex(id: fixture.meetingID, revision: "first", startsTasks: false))
        #expect(await store.queueSearchIndex(id: fixture.meetingID, revision: "second", startsTasks: false) == nil)
        let replaced = try #require(store.managedTask(id: queued))
        #expect(replaced.state == .cancelled)
        #expect(replaced.errorMessage == ManagedTaskRecord.searchIndexRestartedMessage)
        // The replacement reuses the row; its queued event is not a user retry.
        await fixture.encoder.hold(true)
        let requeued = try #require(await store.queueSearchIndex(id: fixture.meetingID, revision: "second"))
        #expect(requeued == queued)
        let queuedEvent = try #require(store.managedTask(id: requeued)?.timeline?.last { $0.kind == .queued })
        #expect(queuedEvent.reason == nil)

        // Running attempt replaced by a newer revision.
        let running = try await waitForMainActorTestCondition(timeout: .seconds(5)) {
            store.managedTask(id: requeued)?.state == .running
        }
        #expect(running)
        #expect(await store.queueSearchIndex(id: fixture.meetingID, revision: "third", startsTasks: false) == nil)
        let stopped = try await waitForMainActorTestCondition(timeout: .seconds(5)) {
            store.managedTask(id: requeued)?.state == .cancelled
        }
        #expect(stopped)
        #expect(store.managedTask(id: requeued)?.errorMessage == ManagedTaskRecord.searchIndexRestartedMessage)
        #expect(store.managedTask(id: requeued)?.timeline?.contains { $0.reason == "Retry requested" } == false)
        await fixture.encoder.hold(false)
        store.quickSearch.scanTask = nil
        #expect(await store.finalizeForQuit())
    }

    @Test func statusDoesNotClaimUpToDateWhileMeetingsWait() {
        #expect(MeetingStore.searchIndexStatus(pending: 0, awaitingContent: 0) == "Search index is up to date.")
        #expect(
            MeetingStore.searchIndexStatus(pending: 0, awaitingContent: 2)
                == "2 meetings will be indexed after their processing finishes.")
        #expect(
            MeetingStore.searchIndexStatus(pending: 1, awaitingContent: 2)
                == "3 meetings need indexing. See Tasks for progress.")
    }

    /// A writer admitted after the scheduler selected an index task, but before it saved the task as
    /// running, keeps the task queued: the gate check and the running write are one journal operation.
    @Test func writerAdmittedAfterSelectionKeepsIndexQueued() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = fixture.store
        enableSearch(store)
        let placeholder = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
        store.quickSearch.scanTask = placeholder
        defer { placeholder.cancel() }
        let indexID = try #require(
            await store.queueSearchIndex(id: fixture.meetingID, revision: "synthetic", startsTasks: false))
        let selected = try #require(
            try await store.runnableManagedTasks(kind: .searchIndex, limit: 1, excluding: "").first)
        #expect(selected.id == indexID)
        // The writer lands in the gap, written to the journal only.
        let writer = producer(.summary, meetingID: fixture.meetingID, state: .paused)
        let journal = store.managedTaskJournal
        try await store.managedTaskIO.perform { try journal.upsert(writer) }
        var running = selected
        running.state = .running
        #expect(await store.saveManagedTask(running, requiringSettledContent: true) == .heldByContentWriters)
        #expect(try await journalRows(store, kind: .searchIndex).first?.state == .queued)
        #expect(try await store.runnableManagedTasks(kind: .searchIndex, limit: 1, excluding: "").isEmpty)
        try await store.managedTaskIO.perform {
            var settled = writer
            settled.state = .cancelled
            settled.recovery = .none
            try journal.upsert(settled)
        }
        #expect(await store.saveManagedTask(running, requiringSettledContent: true) == .saved)
        store.quickSearch.scanTask = nil
        #expect(await store.finalizeForQuit())
    }
}
