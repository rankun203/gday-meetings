import Combine
import Foundation
import Testing

@testable import GdayMeetings

private final class WrittenStates: @unchecked Sendable {
    private let lock = NSLock()
    private var states: [SearchIndexRebuild.State] = []
    func append(_ state: SearchIndexRebuild.State) { lock.withLock { states.append(state) } }
    var snapshot: [SearchIndexRebuild.State] { lock.withLock { states } }
}

@MainActor private final class Opened { var value = false }

@MainActor struct SearchIndexRebuildTests {
    @Test func requestAndCancellationSurviveControllerReload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = QuickSearchController(directory: root, indexDirectory: root)
        var request = SearchIndexRebuild()
        let meeting = UUID()
        request.meetings = [meeting]
        request.children[meeting] = UUID()
        request.state = .running
        try await controller.saveRebuild(request)
        // Children are restored from the task journal, so the written request leaves them out.
        let written = try String(contentsOf: controller.rebuildURL, encoding: .utf8)
        #expect(!written.contains("children"))
        let resumed = QuickSearchController(directory: root, indexDirectory: root)
        #expect(resumed.rebuildRequest?.children.isEmpty == true)
        request.children = [:]
        #expect(resumed.rebuildRequest == request)
        request.state = .cancelled
        try await resumed.saveRebuild(request)
        let cancelled = QuickSearchController(directory: root, indexDirectory: root)
        #expect(cancelled.rebuildRequest?.id == request.id)
        #expect(cancelled.rebuildRequest?.isActive == false)
        #expect(cancelled.rebuildRequest == request)
        var early = SearchIndexRebuild()
        early.state = .cancelled
        #expect(early.progress == "Rebuild cancelled.")
    }

    /// A running snapshot whose write is still waiting cannot land after a later cancellation:
    /// each save queues its write in the same main-actor step that changes memory.
    @Test func cancellationIsTheDurableStateAfterABlockedRunningSave() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = QuickSearchController(directory: root, indexDirectory: root)
        let gate = DispatchSemaphore(value: 0)
        let written = WrittenStates()
        controller.rebuildWriter.setBeforeWrite { request in
            if request.state == .running { gate.wait() }
            written.append(request.state)
        }
        var running = SearchIndexRebuild()
        running.meetings = Set((0..<2000).map { _ in UUID() })
        running.state = .running
        var cancelled = running
        cancelled.state = .cancelled
        let runningSave = Task { try await controller.saveRebuild(running) }
        #expect(try await waitForMainActorTestCondition { controller.rebuildRequest?.state == .running })
        let cancelSave = Task { try await controller.saveRebuild(cancelled) }
        #expect(try await waitForMainActorTestCondition { controller.rebuildRequest?.state == .cancelled })
        gate.signal()
        try await runningSave.value
        try await cancelSave.value
        #expect(written.snapshot == [.running, .cancelled])
        #expect(controller.rebuildRequest?.state == .cancelled)
        let reloaded = QuickSearchController(directory: root, indexDirectory: root)
        #expect(reloaded.rebuildRequest?.state == .cancelled)
        #expect(reloaded.rebuildRequest?.meetings == running.meetings)

        // The rebuild request lives in the index folder; a file in its place makes it unwritable.
        let blocked = root.appendingPathComponent("blocked-index")
        try Data().write(to: blocked)
        let unwritable = QuickSearchController(directory: root, indexDirectory: blocked)
        await #expect(throws: (any Error).self) { try await unwritable.saveRebuild(running) }
        #expect(unwritable.rebuildRequest == nil)
    }

    /// Creating a rebuild returns at once even behind a slow manifest write; the scan's
    /// admission gate opens only after the creation write succeeds, and a failure restores memory.
    @Test func rebuildCreationDoesNotBlockAndGatesAdmissionOnItsWrite() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = QuickSearchController(directory: root, indexDirectory: root)
        let gate = DispatchSemaphore(value: 0)
        controller.rebuildWriter.setBeforeWrite { _ in gate.wait() }
        var previous = SearchIndexRebuild()
        previous.state = .completed
        controller.submitRebuild(previous)
        let clock = ContinuousClock()
        let started = clock.now
        controller.beginRebuild()
        #expect(started.duration(to: clock.now) < .milliseconds(100))
        #expect(controller.rebuildRequest?.isActive == true)
        let opened = Opened()
        let admission = Task {
            try await controller.awaitRebuildCreation()
            opened.value = true
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(!opened.value)
        gate.signal()
        gate.signal()
        try await admission.value
        #expect(opened.value)
        #expect(controller.rebuildCreation == nil)
        controller.rebuildWriter.setBeforeWrite(nil)

        // The rebuild request lives in the index folder; a file in its place makes it unwritable.
        let blocked = root.appendingPathComponent("blocked-index")
        try Data().write(to: blocked)
        let unwritable = QuickSearchController(directory: root, indexDirectory: blocked)
        unwritable.beginRebuild()
        await #expect(throws: (any Error).self) { try await unwritable.awaitRebuildCreation() }
        #expect(unwritable.rebuildRequest == nil)
    }

    /// A cancellation waiting on its manifest write suspends admission and holds queued children.
    /// If the write fails, memory restores the active rebuild and its children are untouched;
    /// if it succeeds, the children are cancelled only after the write commits.
    @Test(arguments: [false, true])
    func pendingCancellationHoldsChildrenUntilItsWriteCommits(writeSucceeds: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(dataDirectory: root)
        await store.managedTaskPreparation?.value
        store.isSchedulingManagedTasks = true
        let provider = ServiceProvider(kind: .quickSearch)
        store.settings.providers = [ThisMacProvider.record(), provider]
        store.settings.defaultProviders.search = provider.id
        let first = await store.createMeeting(title: "Synthetic first meeting")
        let second = await store.createMeeting(title: "Synthetic second meeting")
        var request = SearchIndexRebuild()
        request.meetings = [first, second]
        request.state = .running
        try await store.quickSearch.saveRebuild(request)
        let child = try #require(
            await store.queueSearchIndex(id: first, revision: "source", force: true, batchID: request.id))
        let gate = DispatchSemaphore(value: 0)
        store.quickSearch.rebuildWriter.setBeforeWrite { written in
            guard written.state == .cancelled else { return }
            gate.wait()
            if !writeSucceeds { throw CocoaError(.fileWriteNoPermission) }
        }
        let cancellation = Task { await store.cancelSearchIndexRebuild() }
        #expect(try await waitForMainActorTestCondition { store.quickSearch.rebuildRequest?.state == .cancelled })

        // While the write is pending: no new children, and a scheduling pass neither starts nor cancels.
        #expect(!store.isSearchRebuildActive(request.id))
        #expect(!store.isSearchRebuildCancelled(request.id))
        #expect(await store.queueSearchIndex(id: second, revision: "source", force: true, batchID: request.id) == nil)
        store.isSchedulingManagedTasks = false
        await store.startManagedTasks()
        store.isSchedulingManagedTasks = true
        #expect(store.managedTask(id: child)?.state == .queued)
        #expect(store.managedTask(id: child)?.userStopped == false)

        gate.signal()
        await cancellation.value
        if writeSucceeds {
            #expect(store.quickSearch.durableRebuildRequest?.state == .cancelled)
            #expect(store.isSearchRebuildCancelled(request.id))
            #expect(store.managedTask(id: child)?.state == .cancelled)
            #expect(store.managedTask(id: child)?.userStopped == true)
        }
        else {
            #expect(store.quickSearch.rebuildRequest?.state == .running)
            #expect(store.quickSearch.error != nil)
            #expect(store.isSearchRebuildActive(request.id))
            #expect(store.managedTask(id: child)?.state == .queued)
            #expect(store.managedTask(id: child)?.userStopped == false)
            store.quickSearch.rebuildWriter.setBeforeWrite(nil)
            #expect(
                await store.queueSearchIndex(id: second, revision: "source", force: true, batchID: request.id) != nil)
        }
    }

    /// Retry loads the meeting from disk first, so a meeting missing from the index still re-queues.
    @Test func retryRequeuesSearchForMeetingMissingFromIndex() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(dataDirectory: root)
        await store.managedTaskPreparation?.value
        store.isSchedulingManagedTasks = true
        let provider = ServiceProvider(kind: .quickSearch)
        store.settings.providers = [ThisMacProvider.record(), provider]
        store.settings.defaultProviders.search = provider.id
        let id = await store.createMeeting(title: "Synthetic unindexed meeting")
        try store.libraryIndex?.remove(id: id)
        store.meetings = []
        #expect(try store.libraryIndex?.entry(id: id) == nil)
        var failed = ManagedTaskRecord(kind: .searchIndex, meetingID: id, meetingTitle: "Synthetic unindexed meeting")
        failed.providerID = provider.id
        failed.searchIndexRevision = "old source"
        failed.state = .failed
        failed.finishedAt = Date()
        let record = failed
        let journal = store.managedTaskJournal
        try await store.managedTaskIO.perform { try journal.upsert(record) }
        try await store.restoreManagedTasks()
        #expect(store.managedTask(id: failed.id).map(store.canRetryManagedTask) == true)
        await store.retryManagedTaskCommand(id: failed.id)
        let retried = try #require(store.managedTask(id: failed.id))
        #expect(retried.state == .queued)
        #expect(retried.meetingTitle == "Synthetic unindexed meeting")
        #expect(retried.searchIndexRevision != "old source")
    }

    @Test func refreshDropsDeletedMeetingsWithOneIndexQuery() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(dataDirectory: root)
        await store.managedTaskPreparation?.value
        store.isSchedulingManagedTasks = true
        let kept = await store.createMeeting(title: "Synthetic kept meeting")
        let unloaded = await store.createMeeting(title: "Synthetic unloaded meeting")
        store.meetings.removeAll { $0.id == unloaded }
        #expect(try store.libraryIndex?.meetingIDs().isSuperset(of: [kept, unloaded]) == true)
        var request = SearchIndexRebuild()
        request.meetings = [kept, unloaded, UUID()]
        request.state = .running
        try await store.quickSearch.saveRebuild(request)
        try await store.refreshSearchIndexRebuild()
        #expect(store.quickSearch.rebuildRequest?.meetings == [kept, unloaded])
        #expect(!store.meetings.contains { $0.id == unloaded })
    }

    /// A scan enqueues from index entries: no meeting load, no `meetings` publish, and
    /// one scheduling pass for the batch instead of one per meeting.
    @Test func searchEnqueueUsesIndexTitleWithoutLoadingOrScheduling() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(dataDirectory: root)
        await store.managedTaskPreparation?.value
        store.isSchedulingManagedTasks = true
        let provider = ServiceProvider(kind: .quickSearch)
        store.settings.providers = [ThisMacProvider.record(), provider]
        store.settings.defaultProviders.search = provider.id
        var ids: [UUID] = []
        for index in 0..<10 { ids.append(await store.createMeeting(title: "Synthetic meeting \(index)")) }
        store.meetings = []
        var publishes = 0
        let observation = store.$meetings.dropFirst().sink { _ in publishes += 1 }
        defer { observation.cancel() }
        store.managedTaskStartRequested = false
        for (index, id) in ids.enumerated() {
            let title = index == 0 ? nil : "Synthetic meeting \(index)"
            let task = try #require(
                await store.queueSearchIndex(id: id, title: title, revision: "source", startsTasks: false))
            #expect(store.managedTask(id: task)?.meetingTitle == "Synthetic meeting \(index)")
        }
        #expect(publishes == 0)
        #expect(store.meetings.isEmpty)
        #expect(!store.managedTaskStartRequested)
        // A meeting that is neither loaded nor indexed is not enqueued.
        #expect(await store.queueSearchIndex(id: UUID(), revision: "source") == nil)
    }

    @Test func rebuildProgressRecoversCompletedChildrenFromJournal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(dataDirectory: root)
        await store.managedTaskPreparation?.value
        store.isSchedulingManagedTasks = true
        let id = await store.createMeeting(title: "Synthetic rebuild meeting")
        var request = SearchIndexRebuild()
        request.meetings = [id]
        request.state = .running
        try await store.quickSearch.saveRebuild(request)
        var child = ManagedTaskRecord(kind: .searchIndex, meetingID: id, meetingTitle: "Synthetic rebuild meeting")
        child.batchID = request.id
        child.state = .completed
        let completed = child
        let journal = store.managedTaskJournal
        try await store.managedTaskIO.perform { try journal.upsert(completed) }
        try await store.refreshSearchIndexRebuild()
        #expect(store.quickSearch.rebuildRequest?.state == .completed)
        #expect(store.quickSearch.rebuildRequest?.finished == 1)
        #expect(store.quickSearch.rebuildRequest?.children[id] == completed.id)
    }
    @Test func supersededChildWaitsForLatestRevisionInsteadOfCompletingRebuild() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(dataDirectory: root)
        await store.managedTaskPreparation?.value
        store.isSchedulingManagedTasks = true
        let id = await store.createMeeting(title: "Synthetic rebuild meeting")
        var child = ManagedTaskRecord(kind: .searchIndex, meetingID: id, meetingTitle: "Synthetic rebuild meeting")
        var request = SearchIndexRebuild()
        request.meetings = [id]
        request.children[id] = child.id
        request.state = .running
        child.batchID = request.id
        child.state = .cancelled
        child.userStopped = false
        try await store.quickSearch.saveRebuild(request)
        let superseded = child
        let journal = store.managedTaskJournal
        try await store.managedTaskIO.perform { try journal.upsert(superseded) }
        try await store.refreshSearchIndexRebuild()
        #expect(store.quickSearch.rebuildRequest?.state == .running)
        #expect(store.quickSearch.rebuildRequest?.finished == 0)
        #expect(store.quickSearch.rebuildRequest?.children[id] == nil)
    }

}
