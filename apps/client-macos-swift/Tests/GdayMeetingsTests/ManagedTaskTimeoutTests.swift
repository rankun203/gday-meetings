import Foundation
import Testing

@testable import GdayMeetings

/// Stands in for the suspending clock: it advances only when the test says the Mac was awake.
@MainActor private final class AwakeClock {
    var reading: Duration = .zero
    func install(on store: MeetingStore) {
        store.managedTaskAwakeTime.now = { [weak self] in self?.reading ?? .zero }
    }
}

/// Holds a summary request open until the test ends, so the summary task stays running.
private final class HeldResponse: @unchecked Sendable {
    private let released = DispatchSemaphore(value: 0)
    func release() { released.signal() }
    func respond() -> HTTPFixture.Response {
        _ = released.wait(timeout: .now() + 20)
        return .init(body: #"{"choices":[{"message":{"content":"Synthetic summary."}}]}"#)
    }
}

@MainActor struct ManagedTaskTimeoutTests {
    private let hour: Duration = .seconds(3600)

    private func root() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    private func prepared(_ root: URL) async throws -> (MeetingStore, AwakeClock) {
        let store = MeetingStore(dataDirectory: root)
        await store.managedTaskPreparation?.value
        let loaded = try await waitForMainActorTestCondition(timeout: .seconds(5)) { !store.managedTasksLoading }
        #expect(loaded)
        let clock = AwakeClock()
        clock.install(on: store)
        await store.chargeManagedTaskAwakeTime()  // First reading.
        return (store, clock)
    }

    private func insert(_ store: MeetingStore, _ tasks: [ManagedTaskRecord]) async throws {
        let journal = store.managedTaskJournal
        try await store.managedTaskIO.perform { try journal.upsertBatch(tasks) }
        store.applyManagedTaskSnapshot(try await store.managedTaskIO.perform { try ManagedTaskSnapshot.read(journal) })
    }

    private func saved(_ store: MeetingStore, _ id: UUID) async throws -> ManagedTaskRecord? {
        let journal = store.managedTaskJournal
        return try await store.managedTaskIO.perform {
            try journal.query(where: "id=" + ManagedTaskIndex.literal(id.uuidString), limit: 1).first
        }
    }

    /// A paused task is never started by the scheduler, so only the timeout can settle it.
    private func paused(_ kind: BackgroundJob.Kind, meetingID: UUID) -> ManagedTaskRecord {
        var task = ManagedTaskRecord(kind: kind, meetingID: meetingID, meetingTitle: "Synthetic meeting")
        task.state = .paused
        task.recovery = .manual
        task.errorMessage = "Synthetic pause."
        return task
    }

    private func advance(_ store: MeetingStore, _ clock: AwakeClock, by duration: Duration) async {
        clock.reading += duration
        await store.chargeManagedTaskAwakeTime()
    }

    @Test func timesOutAfterAccumulatedAwakeTimeAndNeedsAttention() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, clock) = try await prepared(root)
        let id = await store.createMeeting(title: "Synthetic meeting")
        let task = paused(.summary, meetingID: id)
        let search = paused(.searchIndex, meetingID: id)
        try await insert(store, [task, search])
        await advance(store, clock, by: hour * 23)
        await advance(store, clock, by: .seconds(59 * 60))
        #expect(try await saved(store, task.id)?.state == .paused)
        await advance(store, clock, by: .seconds(120))
        let timedOut = try #require(try await saved(store, task.id))
        #expect(timedOut.state == .failed)
        #expect(timedOut.recovery == .manual)
        #expect(timedOut.errorMessage == ManagedTaskAwakeTime.timeoutMessage)
        #expect(store.managedTask(id: task.id)?.attentionReason == .retry)
        // Search indexing never times out.
        await advance(store, clock, by: hour * 30)
        #expect(try await saved(store, search.id)?.state == .paused)
    }

    /// Only readings of the awake clock count; wall-clock time between readings does not.
    @Test func onlyAwakeClockTimeIsCharged() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, clock) = try await prepared(root)
        store.managedTaskAwakeTime.persistInterval = .seconds(1)
        let id = await store.createMeeting(title: "Synthetic meeting")
        let task = paused(.summary, meetingID: id)
        try await insert(store, [task])
        await advance(store, clock, by: hour * 2)
        // Wall time passes while the suspending clock stands still, as during sleep.
        try await Task.sleep(for: .milliseconds(50))
        await store.chargeManagedTaskAwakeTime()
        #expect(store.managedTaskAwakeLedger == 7200)
        #expect(try await saved(store, task.id)?.state == .paused)
    }

    @Test func chargedTimeSurvivesRestart() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, clock) = try await prepared(root)
        let id = await store.createMeeting(title: "Synthetic meeting")
        let task = paused(.summary, meetingID: id)
        try await insert(store, [task])
        await advance(store, clock, by: hour * 20)
        #expect(store.managedTaskAwakeLedger == 72000)
        #expect(await store.finalizeForQuit())

        let (reopened, laterClock) = try await prepared(root)
        await advance(reopened, laterClock, by: hour * 3)
        #expect(try await saved(reopened, task.id)?.state == .paused)
        await advance(reopened, laterClock, by: hour * 1)
        #expect(try await saved(reopened, task.id)?.state == .failed)
    }

    @Test func recordingTimeIsNotCharged() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, clock) = try await prepared(root)
        let id = await store.createMeeting(title: "Synthetic meeting")
        let task = paused(.summary, meetingID: id)
        try await insert(store, [task])
        store.recordingID = UUID()
        await advance(store, clock, by: hour * 30)
        store.recordingID = nil
        await advance(store, clock, by: hour * 23)
        #expect(try await saved(store, task.id)?.state == .paused)
        await advance(store, clock, by: hour * 1)
        #expect(try await saved(store, task.id)?.state == .failed)
    }

    /// The blocker times out; its dependent was never charged, so it runs and the meeting settles.
    @Test func timeoutReleasesDependentsAndTheIndexGate() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, clock) = try await prepared(root)
        let id = await store.createMeeting(title: "Synthetic meeting")
        var blocker = paused(.summary, meetingID: id)
        let pipeline = UUID()
        blocker.pipelineID = pipeline
        var dependent = ManagedTaskRecord(kind: .todoExtraction, meetingID: id, meetingTitle: "Synthetic meeting")
        dependent.pipelineID = pipeline
        dependent.dependencyIDs = [blocker.id]
        dependent.isAutomatic = true
        try await insert(store, [blocker, dependent])
        #expect(try await !store.meetingsAwaitingContent([id]).isEmpty)
        await advance(store, clock, by: hour * 25)
        #expect(try await saved(store, blocker.id)?.state == .failed)
        let released = try await waitForMainActorTestCondition(timeout: .seconds(5)) {
            store.managedTask(id: dependent.id)?.state == .completed
        }
        #expect(released)
        #expect(store.managedTask(id: dependent.id)?.errorMessage != ManagedTaskAwakeTime.timeoutMessage)
        #expect(try await store.meetingsAwaitingContent([id]).isEmpty)
    }

    @Test func retryStartsANewBudget() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, clock) = try await prepared(root)
        let id = await store.createMeeting(title: "Synthetic meeting")
        var task = paused(.todoExtraction, meetingID: id)
        task.pipelineID = UUID()
        task.isAutomatic = true
        try await insert(store, [task])
        await advance(store, clock, by: hour * 25)
        #expect(try await saved(store, task.id)?.state == .failed)
        await store.retryManagedTask(id: task.id)
        let finished = try await waitForMainActorTestCondition(timeout: .seconds(5)) {
            store.managedTask(id: task.id)?.state == .completed
        }
        #expect(finished)
        #expect(try await saved(store, task.id)?.awakeBudgetStart == store.managedTaskAwakeLedger)

        var failed = task
        failed.state = .failed
        failed.awakeBudgetStart = 10
        var queued = failed
        queued.state = .queued
        #expect(ManagedTaskRecord.awakeBudgetStart(previous: failed, next: queued, ledger: 500) == 500)
        var automatic = failed
        automatic.recovery = .automatic
        #expect(ManagedTaskRecord.awakeBudgetStart(previous: automatic, next: queued, ledger: 500) == 10)
        #expect(ManagedTaskRecord.awakeBudgetStart(previous: nil, next: queued, ledger: 500) == 500)
        var waiting = queued
        waiting.dependencyIDs = [UUID()]
        waiting.awakeBudgetStart = 10
        var released = waiting
        released.state = .running
        #expect(ManagedTaskRecord.awakeBudgetStart(previous: waiting, next: released, ledger: 500) == 500)
    }

    @Test func runningTaskIsCancelledThenFailed() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let held = HeldResponse()
        let server = try HTTPFixture { _ in held.respond() }
        try await server.start()
        defer {
            held.release()
            server.stop()
        }
        let (store, clock) = try await prepared(root)
        var provider = ServiceProvider(kind: .summarization)
        provider.endpoint = server.origin + "/v1"
        provider.model = "fixture-model"
        provider.enabledCapabilities = [.summarization]
        store.settings.providers = [ThisMacProvider.record(), provider]
        store.settings.defaultProviders.summarization = provider.id
        store.settings.autoTranscribe = false
        store.settings.autoDiarizeOnPowerAdapter = false
        store.settings.recognizeSpeakers = false
        store.settings.autoSummarize = true
        store.settings.autoExtractTodos = false
        let id = await store.createMeeting(title: "Synthetic meeting")
        var meeting = try #require(store.meeting(id: id))
        meeting.notes = "Synthetic agenda."
        #expect(await store.updateMeeting(meeting))
        let saved = try #require(await store.admitRecordingPipeline(id: id, transcribeAfter: false))
        await store.finishRecordingPipelineAdmission(taskID: saved, meetingID: id, saved: true)
        let running = try await waitForMainActorTestCondition(timeout: .seconds(5)) {
            store.managedTasks.contains {
                $0.kind == .summary && $0.state == .running && store.managedTaskOperations[$0.id] != nil
            }
        }
        #expect(running)
        let taskID = try #require(store.managedTasks.first { $0.kind == .summary }?.id)
        await advance(store, clock, by: hour * 25)
        let failed = try await waitForMainActorTestCondition(timeout: .seconds(5)) {
            store.managedTask(id: taskID)?.state == .failed
        }
        #expect(failed)
        #expect(store.managedTask(id: taskID)?.errorMessage == ManagedTaskAwakeTime.timeoutMessage)
        #expect(store.managedTask(id: taskID)?.recovery == .manual)
        #expect(store.managedTaskOperations[taskID] == nil)
        #expect(await store.finalizeForQuit())
    }

    /// Periodic work is one small ledger file; a tick with many unfinished tasks writes no task rows.
    @Test func tickWritesNoTaskRows() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, clock) = try await prepared(root)
        store.managedTaskAwakeTime.persistInterval = .seconds(1)
        let id = await store.createMeeting(title: "Synthetic meeting")
        var tasks = (0..<300).map { _ in paused(.summary, meetingID: id) }
        for _ in 0..<100 {
            var search = ManagedTaskRecord(kind: .searchIndex, meetingID: id, meetingTitle: "Synthetic meeting")
            search.state = .paused
            search.recovery = .manual
            tasks.append(search)
        }
        try await insert(store, tasks)
        let journal = LibraryPaths(root).tasks
        let before = try FileManager.default.attributesOfItem(atPath: journal.path)[.size] as? Int
        for _ in 0..<5 { await advance(store, clock, by: hour) }
        let after = try FileManager.default.attributesOfItem(atPath: journal.path)[.size] as? Int
        #expect(before == after)
        #expect(FileManager.default.fileExists(atPath: LibraryPaths(root).taskAwakeTime.path))
        // Expired tasks fail in one batch and one scheduling pass.
        let started = ContinuousClock.now
        await advance(store, clock, by: hour * 30)
        #expect(started.duration(to: .now) < .seconds(20))
        let journalRows = store.managedTaskJournal
        let failed = try await store.managedTaskIO.perform {
            try journalRows.query(where: "kind='summary' AND state='failed'", limit: 1000)
        }
        #expect(failed.count == 300)
        #expect(failed.allSatisfy { $0.errorMessage == ManagedTaskAwakeTime.timeoutMessage && $0.needsAttention })
        #expect(try await saved(store, tasks.last!.id)?.state == .paused)
        #expect(await store.finalizeForQuit())
    }

    /// Sleep accounting that runs while a tick is suspended neither charges the interval again
    /// nor rewinds the reading.
    @Test func sleepAccountingDuringATickChargesEachIntervalOnce() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, clock) = try await prepared(root)
        store.managedTaskAwakeTime.persistInterval = .seconds(1)
        clock.reading += hour
        let tick = Task { await store.chargeManagedTaskAwakeTime() }
        await Task.yield()
        await store.saveManagedTaskAwakeTime()
        await tick.value
        #expect(store.managedTaskAwakeLedger == 3600)
        clock.reading += hour
        await store.chargeManagedTaskAwakeTime()
        #expect(store.managedTaskAwakeLedger == 7200)
        let saved = try JSONDecoder().decode(
            [String: Double].self, from: Data(contentsOf: LibraryPaths(root).taskAwakeTime))
        #expect(saved["awakeSeconds"] == 7200)
    }
}
