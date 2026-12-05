import Combine
import Foundation
import Observation

/// Background jobs and managed-task presentation, observed apart from MeetingStore.
///
/// Publishing this state through the store invalidated every view observing it (window
/// root, meeting list, transcript, notes, menus) on each progress tick and task transition;
/// RecordingMeterState records the same problem for meters. Observation tracks each property
/// separately, so a view re-evaluates only for the task state its body reads.
///
/// Live progress has its own channel. A progress flush updates the stored jobs and records
/// in place and advances `progressRevision` only, so views that read the lists to decide
/// whether work is running are not invalidated by percentages they don't show. Views that
/// show progress read `liveBackgroundJobs`, `liveManagedTasks`, or `progressRevision`.
@MainActor @Observable
final class TaskActivity {
    /// One flush covers every job's pending progress, so concurrent jobs share one update.
    static let progressInterval: Duration = .milliseconds(500)

    @ObservationIgnored private var jobStorage: [BackgroundJob] = []
    @ObservationIgnored private var recordStorage: [ManagedTaskRecord] = []
    @ObservationIgnored private(set) var pendingProgress: [BackgroundJob.Key: BackgroundJob] = [:]
    @ObservationIgnored private var lastProgressFlush: ContinuousClock.Instant?
    @ObservationIgnored private(set) var scheduledProgressFlush: Task<Void, Never>?

    /// Changes when a job begins or ends. Values include the latest flushed progress.
    var backgroundJobs: [BackgroundJob] {
        get {
            access(keyPath: \.backgroundJobs)
            return jobStorage
        }
        set { withMutation(keyPath: \.backgroundJobs) { jobStorage = newValue } }
    }

    /// Cached records. Changes on durable transitions, cache insertion, and eviction.
    var managedTasks: [ManagedTaskRecord] {
        get {
            access(keyPath: \.managedTasks)
            return recordStorage
        }
        set {
            withMutation(keyPath: \.managedTasks) { recordStorage = newValue }
            managedTaskUpdates.send(recordStorage)
        }
    }

    /// Advances once for each progress flush that changed a job or record.
    private(set) var progressRevision = 0
    var liveBackgroundJobs: [BackgroundJob] {
        _ = progressRevision
        return backgroundJobs
    }
    var liveManagedTasks: [ManagedTaskRecord] {
        _ = progressRevision
        return managedTasks
    }
    /// Sends the cached records after every structural change or progress flush.
    @ObservationIgnored let managedTaskUpdates = PassthroughSubject<[ManagedTaskRecord], Never>()

    var managedTaskRevision = 0
    var managedTaskScopeRevisions: [TaskHistoryScope: Int] = [:]
    var managedTaskDisplayRevisions: [TaskHistoryQuery: Int] = [:]
    var managedTaskFilterCountRevision = 0
    var searchMaintenanceBatchActive = false
    var managedTasksLoading = false
    var managedTaskAttentionCount = 0
    var managedMaintenanceStateCounts: [ManagedTaskState: Int] = [:]
    var managedTaskScopeCounts: [TaskHistoryScope: Int] = [:]
    var managedTaskStateCounts: [ManagedTaskState: Int] = [:]
    var managedTaskJournalError: String?
    var managedTaskReservations = Set<BackgroundJob.Key>()
    /// Advances when a meeting's diarization records change in the journal, including records
    /// outside the cached window, so that meeting's labeling history reloads and no other does.
    private(set) var diarizationHistoryRevisions: [UUID: Int] = [:]
    /// Advances on whole-journal reloads, whose changes can't be attributed to one meeting.
    private(set) var journalReloads = 0

    func noteDiarizationHistoryChange(previous: ManagedTaskRecord?, current: ManagedTaskRecord?) {
        let meetings = Set([previous, current].compactMap { $0?.kind == .diarization ? $0?.meetingID : nil })
        guard !meetings.isEmpty else { return }
        var revisions = diarizationHistoryRevisions
        for meeting in meetings { revisions[meeting, default: 0] += 1 }
        diarizationHistoryRevisions = revisions
    }
    func noteJournalReload() { journalReloads += 1 }
    /// Changes whenever this meeting's labeling history may differ in the journal.
    func diarizationHistoryRevision(for meetingID: UUID) -> String {
        "\(journalReloads).\(diarizationHistoryRevisions[meetingID, default: 0])"
    }

    func attemptID(for key: BackgroundJob.Key) -> UUID? {
        jobStorage.first { $0.key == key }?.attemptID
    }

    /// Stores progress for the next flush. Phase changes and the first update after a quiet
    /// interval flush at once; other updates wait for the shared interval to elapse.
    func submitProgress(
        _ key: BackgroundJob.Key, progress: String, details: TaskProgress, attemptID: UUID?,
        publishesPhaseChanges: Bool
    ) {
        guard let index = jobStorage.firstIndex(where: { $0.key == key }),
            attemptID == nil || jobStorage[index].attemptID == attemptID
        else { return }
        let published = jobStorage[index]
        let latest = pendingProgress[key] ?? published
        var update = latest
        update.progress = progress
        update.progressDetails = details
        if details.phase == latest.progressDetails?.phase, let startedAt = latest.progressDetails?.startedAt {
            update.progressDetails?.startedAt = startedAt
        }
        pendingProgress[key] = update
        let phaseChanged = publishesPhaseChanges && published.progressDetails?.phase != details.phase
        if phaseChanged || lastProgressFlush.map({ $0.duration(to: .now) >= Self.progressInterval }) ?? true {
            flushProgress()
        }
        else if scheduledProgressFlush == nil {
            let deadline = (lastProgressFlush ?? .now).advanced(by: Self.progressInterval)
            scheduledProgressFlush = Task { @MainActor [weak self] in
                try? await Task.sleep(until: deadline, clock: .continuous)
                guard let self, !Task.isCancelled else { return }
                self.scheduledProgressFlush = nil
                self.flushProgress()
            }
        }
    }

    /// Applies all pending progress in one update.
    func flushProgress() {
        scheduledProgressFlush?.cancel()
        scheduledProgressFlush = nil
        guard !pendingProgress.isEmpty else { return }
        lastProgressFlush = .now
        let pending = pendingProgress
        pendingProgress.removeAll()
        var jobsChanged = false
        var recordsChanged = false
        for (key, update) in pending {
            guard let index = jobStorage.firstIndex(where: { $0.key == key }),
                jobStorage[index].attemptID == update.attemptID, jobStorage[index] != update
            else { continue }
            jobStorage[index] = update
            jobsChanged = true
            if applyRecordProgress(key, progress: update.progress, details: update.progressDetails) {
                recordsChanged = true
            }
        }
        publishProgress(jobsChanged: jobsChanged, recordsChanged: recordsChanged)
    }

    /// Progress for a running record outside the job coalescer, such as a job's first phase.
    func recordProgress(_ key: BackgroundJob.Key, progress: String, details: TaskProgress?) {
        guard applyRecordProgress(key, progress: progress, details: details) else { return }
        publishProgress(jobsChanged: false, recordsChanged: true)
    }

    func discardPendingProgress(_ key: BackgroundJob.Key) {
        pendingProgress.removeValue(forKey: key)
    }

    /// Progress is presentation, not recovery state. The next durable transition captures it.
    private func applyRecordProgress(_ key: BackgroundJob.Key, progress: String, details: TaskProgress?) -> Bool {
        guard let index = recordStorage.firstIndex(where: { $0.key == key && $0.state == .running }),
            recordStorage[index].progress != progress || recordStorage[index].progressDetails != details
        else { return false }
        recordStorage[index].progress = progress
        recordStorage[index].progressDetails = details
        return true
    }

    private func publishProgress(jobsChanged: Bool, recordsChanged: Bool) {
        guard jobsChanged || recordsChanged else { return }
        progressRevision &+= 1
        if recordsChanged { managedTaskUpdates.send(recordStorage) }
    }
}

/// Existing store call sites read and write task presentation through these forwards.
/// Reads in view bodies are tracked by Observation on `taskActivity`, not by the store.
extension MeetingStore {
    var backgroundJobs: [BackgroundJob] {
        get { taskActivity.backgroundJobs }
        set { taskActivity.backgroundJobs = newValue }
    }
    var managedTasks: [ManagedTaskRecord] {
        get { taskActivity.managedTasks }
        set { taskActivity.managedTasks = newValue }
    }
    var managedTaskUpdates: PassthroughSubject<[ManagedTaskRecord], Never> { taskActivity.managedTaskUpdates }
    var managedTaskRevision: Int {
        get { taskActivity.managedTaskRevision }
        set { taskActivity.managedTaskRevision = newValue }
    }
    var managedTaskScopeRevisions: [TaskHistoryScope: Int] {
        get { taskActivity.managedTaskScopeRevisions }
        set { taskActivity.managedTaskScopeRevisions = newValue }
    }
    var managedTaskDisplayRevisions: [TaskHistoryQuery: Int] {
        get { taskActivity.managedTaskDisplayRevisions }
        set { taskActivity.managedTaskDisplayRevisions = newValue }
    }
    var managedTaskFilterCountRevision: Int {
        get { taskActivity.managedTaskFilterCountRevision }
        set { taskActivity.managedTaskFilterCountRevision = newValue }
    }
    var searchMaintenanceBatchActive: Bool {
        get { taskActivity.searchMaintenanceBatchActive }
        set {
            if taskActivity.searchMaintenanceBatchActive != newValue {
                taskActivity.searchMaintenanceBatchActive = newValue
            }
        }
    }
    var managedTasksLoading: Bool {
        get { taskActivity.managedTasksLoading }
        set { if taskActivity.managedTasksLoading != newValue { taskActivity.managedTasksLoading = newValue } }
    }
    var managedTaskAttentionCount: Int {
        get { taskActivity.managedTaskAttentionCount }
        set { taskActivity.managedTaskAttentionCount = newValue }
    }
    var managedMaintenanceStateCounts: [ManagedTaskState: Int] {
        get { taskActivity.managedMaintenanceStateCounts }
        set { taskActivity.managedMaintenanceStateCounts = newValue }
    }
    var managedTaskScopeCounts: [TaskHistoryScope: Int] {
        get { taskActivity.managedTaskScopeCounts }
        set { taskActivity.managedTaskScopeCounts = newValue }
    }
    var managedTaskStateCounts: [ManagedTaskState: Int] {
        get { taskActivity.managedTaskStateCounts }
        set { taskActivity.managedTaskStateCounts = newValue }
    }
    var managedTaskJournalError: String? {
        get { taskActivity.managedTaskJournalError }
        set { if taskActivity.managedTaskJournalError != newValue { taskActivity.managedTaskJournalError = newValue } }
    }
    var managedTaskReservations: Set<BackgroundJob.Key> {
        get { taskActivity.managedTaskReservations }
        set { taskActivity.managedTaskReservations = newValue }
    }
}
