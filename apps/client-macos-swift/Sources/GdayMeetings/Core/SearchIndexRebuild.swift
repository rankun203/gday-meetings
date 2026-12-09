import Foundation
import Synchronization

/// A durable user request groups the existing per-meeting scheduler intents.
/// It does not run work independently of the managed task queue.
struct SearchIndexRebuild: Codable, Equatable, Sendable {
    enum State: String, Codable { case requested, running, completed, cancelled }
    var id = UUID()
    var state: State = .requested
    var modelSpace: String?
    // A set keeps membership checks constant-time; it encodes as the same JSON array.
    var meetings: Set<UUID>?
    /// The queued task for each meeting. Memory only: every indexing scan restores it from the task
    /// journal (`refreshSearchIndexRebuild`) before admitting work, so writes stay small.
    var children: [UUID: UUID] = [:]
    var finished = 0
    var failed = 0
    var cancelled = 0
    private enum CodingKeys: String, CodingKey {
        case id, state, modelSpace, meetings, finished, failed, cancelled
    }
    var isActive: Bool { state == .requested || state == .running }
    var progressDetails: TaskProgress {
        TaskProgress(
            phase: "Rebuilding search index", completed: meetings.map { _ in Double(finished) },
            total: meetings.map { Double($0.count) }, unit: "meetings")
    }
    var progress: String {
        if state == .cancelled { return "Rebuild cancelled." }
        guard let meetings else { return "Preparing rebuild…" }
        if state == .completed {
            if failed == 0 && cancelled == 0 { return "Search index rebuilt." }
            return "Rebuild finished with \(failed) failed and \(cancelled) cancelled tasks. See Tasks."
        }
        return "Rebuilding search index: \(finished) of \(meetings.count) meetings"
    }
}

/// The outcome of one submitted rebuild write. Awaiting it never affects write order.
final class SearchIndexRebuildWrite: Sendable {
    private struct State {
        var result: Result<Void, Error>?
        var waiters: [CheckedContinuation<Void, Error>] = []
    }
    private let state = Mutex(State())

    fileprivate func finish(_ result: Result<Void, Error>) {
        let waiters = state.withLock { state in
            state.result = result
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.resume(with: result) }
    }

    func value() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let result = state.withLock { state in
                if state.result == nil { state.waiters.append(continuation) }
                return state.result
            }
            if let result { continuation.resume(with: result) }
        }
    }
}

/// Writes rebuild snapshots on one serial queue, off the main actor. `submit` is synchronous,
/// so queue order is exactly the order in which callers changed the in-memory request.
final class SearchIndexRebuildWriter: Sendable {
    private let queue = DispatchQueue(label: "com.gdaymeetings.search-rebuild", qos: .utility)
    private let writes = Mutex(0)
    private let beforeWrite = Mutex<(@Sendable (SearchIndexRebuild) throws -> Void)?>(nil)
    var writeCount: Int { writes.withLock { $0 } }

    /// Tests hold or observe the queue here to check ordering.
    func setBeforeWrite(_ hook: (@Sendable (SearchIndexRebuild) throws -> Void)?) {
        beforeWrite.withLock { $0 = hook }
    }

    func submit(_ request: SearchIndexRebuild, to url: URL) -> SearchIndexRebuildWrite {
        let write = SearchIndexRebuildWrite()
        queue.async {
            write.finish(
                Result {
                    try self.beforeWrite.withLock { $0 }?(request)
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.sortedKeys]
                    try FileManager.default.createDirectory(
                        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try encoder.encode(request).write(to: url, options: .atomic)
                    self.writes.withLock { $0 += 1 }
                })
        }
        return write
    }
}

extension QuickSearchController {
    /// Memory changes and the write is queued in one main-actor step, so admission checks never
    /// read a state older than one already saved and files land in the same order.
    /// A failed write restores the previous request unless a newer one replaced it.
    @discardableResult func submitRebuild(_ request: SearchIndexRebuild) -> Task<Void, Error> {
        let previous = rebuildRequest
        rebuildRequest = request
        rebuildWriteSequence += 1
        let sequence = rebuildWriteSequence
        let write = rebuildWriter.submit(request, to: rebuildURL)
        return Task { [weak self] in
            do {
                try await write.value()
                // Writes finish in queue order; a later success already covers earlier ones.
                if let self, sequence > self.durableRebuildSequence {
                    self.durableRebuildSequence = sequence
                    self.durableRebuildRequest = request
                }
            }
            catch {
                if let self, self.rebuildRequest == request { self.rebuildRequest = previous }
                throw error
            }
        }
    }

    func saveRebuild(_ request: SearchIndexRebuild) async throws {
        try await submitRebuild(request).value
    }

    /// Creates a request from a synchronous command without waiting for the file.
    /// The scan admits no children until `awaitRebuildCreation()` confirms the write.
    func beginRebuild() {
        rebuildCreation = submitRebuild(.init())
    }

    func awaitRebuildCreation() async throws {
        guard let creation = rebuildCreation else { return }
        defer { if rebuildCreation == creation { rebuildCreation = nil } }
        try await creation.value
    }
}

extension MeetingStore {
    /// True only when neither the in-memory nor the written request keeps this batch active.
    /// A cancellation still being written suspends admission (`isSearchRebuildActive`) but does
    /// not cancel children: if the write fails, the rebuild resumes with its children intact.
    func isSearchRebuildCancelled(_ batchID: UUID) -> Bool {
        !isSearchRebuildActive(batchID)
            && !(quickSearch.durableRebuildRequest?.id == batchID
                && quickSearch.durableRebuildRequest?.isActive == true)
    }

    /// The written, active batch whose in-memory request is no longer active; its children wait.
    var searchRebuildPendingCancellation: UUID? {
        guard let durable = quickSearch.durableRebuildRequest, durable.isActive, !isSearchRebuildActive(durable.id)
        else { return nil }
        return durable.id
    }

    func cancelSearchIndexRebuild() async {
        guard var request = quickSearch.rebuildRequest, request.isActive else { return }
        // Persist cancellation first, so launch recovery cannot admit more children.
        request.state = .cancelled
        do {
            try await quickSearch.saveRebuild(request)
            quickSearch.status = request.progress
            if !((await cancelManagedTaskBatch(request.id))) {
                quickSearch.error = managedTaskJournalError ?? "Couldn't cancel all rebuild tasks. Try again in Tasks."
            }
        }
        catch { quickSearch.error = error.localizedDescription }
    }

    func refreshSearchIndexRebuild() async throws {
        guard let original = quickSearch.rebuildRequest, original.isActive else { return }
        let tasks = try await managedTasksForBatch(original.id)
        let present = await existingMeetings(original.meetings ?? [])
        guard var request = quickSearch.rebuildRequest, request.id == original.id, request.isActive else { return }
        // A set collected during the await came from the index and needs no filtering.
        if let meetings = request.meetings, meetings == original.meetings {
            request.meetings = meetings.intersection(present)
        }
        request.finished = 0
        request.failed = 0
        request.cancelled = 0
        let latest = Dictionary(grouping: tasks, by: \.meetingID).values.compactMap {
            $0.max { $0.createdAt < $1.createdAt }
        }
        for task in latest {
            guard request.meetings?.contains(task.meetingID) == true else { continue }
            if task.state == .cancelled && !task.userStopped {
                if request.children[task.meetingID] == task.id { request.children.removeValue(forKey: task.meetingID) }
                continue
            }
            request.children[task.meetingID] = task.id
            if task.state == .completed || task.state == .failed || task.state == .cancelled {
                request.finished += 1
                if task.state == .failed { request.failed += 1 }
                if task.state == .cancelled { request.cancelled += 1 }
            }
        }
        if let meetings = request.meetings, request.finished == meetings.count {
            request.state = .completed
        }
        if request != quickSearch.rebuildRequest { try await quickSearch.saveRebuild(request) }
    }

    /// Matches `containsMeeting` for many meetings with one index query off the main actor.
    /// Only meetings missing from the index fall back to a file check.
    func existingMeetings(_ ids: Set<UUID>) async -> Set<UUID> {
        guard !ids.isEmpty else { return [] }
        let loaded = ids.intersection(meetings.map(\.id))
        let libraryIndex = libraryIndex
        let directory = dataDirectory
        return await Task.detached(priority: .utility) {
            var present = ids.intersection((try? libraryIndex?.meetingIDs()) ?? []).union(loaded)
            for id in ids.subtracting(present)
            where FileManager.default.fileExists(
                atPath: MeetingPaths(MeetingFolderStorage.folder(id: id, directory: directory)).metadata.path)
            {
                present.insert(id)
            }
            return present
        }.value
    }
}
