import Foundation

/// Bounds how long a task may stay unfinished, so every task eventually settles. One library-wide
/// ledger counts awake seconds; each task records the ledger value when its budget starts, so a
/// tick writes no task rows. Time counts only while the Mac is awake, the app is running, and no
/// recording, startup, quit, or library change holds processing.
@MainActor final class ManagedTaskAwakeTime {
    /// One limit for every task that can time out.
    static let limit: Duration = .seconds(24 * 60 * 60)
    static let timeoutMessage = "Timed out after 24 hours without finishing."
    /// How often the ledger advances and unfinished tasks are checked.
    var tickInterval: Duration = .seconds(60)
    /// The ledger is saved once this much awake time is unsaved, and at sleep and quit.
    var persistInterval: Duration = .seconds(10 * 60)
    /// Elapsed awake time since an arbitrary origin. A suspending clock stops while the Mac sleeps.
    var now: @MainActor () -> Duration = {
        let origin = SuspendingClock.now
        return { origin.duration(to: SuspendingClock.now) }
    }()
    /// Awake seconds counted in this library.
    private(set) var ledger: Double = 0
    /// Running tasks cancelled because they ran out of time; their worker records the failure.
    var timedOut: Set<UUID> = []
    fileprivate var loadedLibrary: URL?
    fileprivate var savedLedger: Double = 0
    fileprivate var lastReading: Duration?
    fileprivate var loop: Task<Void, Never>?
    /// Loads and saves run one at a time, so a slow write cannot land after a newer one and a
    /// second load cannot replace a ledger that has already advanced.
    private var loading: (library: URL, task: Task<Void, Never>)?
    private var saving: Task<Void, Never>?

    fileprivate struct Saved: Codable { var awakeSeconds: Double }

    /// Loads the library's ledger once. A missing file starts at the newest saved budget start,
    /// so a lost ledger cannot time a task out early.
    fileprivate func load(library: URL, journal: ManagedTaskJournal, io: ManagedTaskIO) async {
        while loadedLibrary != library {
            if let loading, loading.library == library {
                await loading.task.value
                continue
            }
            let task = Task { await self.read(library: library, journal: journal, io: io) }
            loading = (library, task)
            await task.value
            if loading?.library == library { loading = nil }
        }
    }

    private func read(library: URL, journal: ManagedTaskJournal, io: ManagedTaskIO) async {
        let url = LibraryPaths(library).taskAwakeTime
        let saved = await Task.detached(priority: .utility) {
            (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
        }.value
        var value = saved?.awakeSeconds ?? 0
        if saved == nil {
            let starts = try? await io.perform {
                try journal.query(where: "state IN ('queued','running','paused','failed')", limit: Int.max)
                    .compactMap(\.awakeBudgetStart)
            }
            value = starts?.max() ?? 0
        }
        loadedLibrary = library
        ledger = value
        savedLedger = value
        timedOut = []
    }

    /// Takes a reading and, when `counts`, adds the awake time since the last one, in one step with
    /// no suspension, so overlapping callers never charge the same interval twice.
    fileprivate func takeReading(counts: Bool) {
        let reading = now()
        guard let last = lastReading else {
            lastReading = reading
            return
        }
        guard reading > last else { return }
        if counts { ledger += Self.seconds(reading - last) }
        lastReading = reading
    }

    fileprivate func save(force: Bool) async {
        guard let library = loadedLibrary, ledger != savedLedger,
            force || ledger - savedLedger >= Self.seconds(persistInterval)
        else { return }
        let url = LibraryPaths(library).taskAwakeTime
        let value = ledger
        savedLedger = value
        let previous = saving
        // App state: losing a write costs at most one interval of counted time.
        let write = Task {
            await previous?.value
            await Task.detached(priority: .utility) {
                guard let data = try? JSONEncoder().encode(Saved(awakeSeconds: value)) else { return }
                try? data.write(to: url, options: .atomic)
            }.value
        }
        saving = write
        await write.value
    }

    static func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}

extension ManagedTaskRecord {
    /// Search indexing is exempt: it blocks nothing, the scan re-derives it, and the index gate
    /// holds it legitimately. Recording finalization is owned by the recording.
    var countsAwakeTime: Bool {
        !isPreview && kind != .searchIndex && kind != .recordingFinalization && !RecordingPipeline.isSettled(self)
    }

    /// The ledger value at which this task's budget starts. A new task, a settled task requeued
    /// (Retry, Resume, a dependent released again), and a pipeline step leaving its dependency wait
    /// start a new budget; every other write keeps the saved start.
    static func awakeBudgetStart(previous: ManagedTaskRecord?, next: ManagedTaskRecord, ledger: Double) -> Double? {
        guard let previous else { return ledger }
        if RecordingPipeline.isSettled(previous), !RecordingPipeline.isSettled(next) { return ledger }
        if previous.state == .queued, next.state == .running, !(next.dependencyIDs ?? []).isEmpty { return ledger }
        return previous.awakeBudgetStart
    }
}

extension MeetingStore {
    var managedTaskAwakeLedger: Double { managedTaskAwakeTime.ledger }

    /// Recording and library transitions hold processing, so their time is not charged.
    private var managedTaskAwakeTimeCounts: Bool {
        recordingID == nil && !isStartingRecording && !isFinalizingRecording && !isChangingLibrary
            && !isPreparingToQuit
    }

    func loadManagedTaskAwakeTime() async {
        await managedTaskAwakeTime.load(library: dataDirectory, journal: managedTaskJournal, io: managedTaskIO)
    }

    func startManagedTaskAwakeTime() {
        guard managedTaskAwakeTime.loop == nil else { return }
        let interval = managedTaskAwakeTime.tickInterval
        managedTaskAwakeTime.loop = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) }
                catch { return }
                guard let self, !self.isPreparingToQuit else { return }
                await self.chargeManagedTaskAwakeTime()
            }
        }
    }

    /// Advances the ledger by the awake time since the last reading and times out tasks that reach
    /// the limit. It reads tasks but writes none unless one times out.
    func chargeManagedTaskAwakeTime() async {
        let clock = managedTaskAwakeTime
        await loadManagedTaskAwakeTime()
        let counts = managedTaskAwakeTimeCounts && !managedTasksLoading && libraryWritable
        let before = clock.ledger
        clock.takeReading(counts: counts)
        guard counts, clock.ledger > before else { return }
        await clock.save(force: false)
        let ledger = clock.ledger
        let limit = ManagedTaskAwakeTime.seconds(ManagedTaskAwakeTime.limit)
        let journal = managedTaskJournal
        let expired: [UUID]
        do {
            expired = try await managedTaskIO.perform {
                try journal.query(
                    where: "state IN ('queued','running','paused','failed') AND kind NOT IN ('searchIndex')",
                    limit: Int.max
                )
                .filter {
                    // A queued pipeline step waits for its dependencies or a slot; its budget
                    // starts when it runs, so a long upstream step cannot expire it.
                    $0.countsAwakeTime && !($0.state == .queued && !($0.dependencyIDs ?? []).isEmpty)
                        && ledger - ($0.awakeBudgetStart ?? 0) >= limit
                }
                .map(\.id)
            }
        }
        catch {
            managedTaskJournalError = "Couldn’t read tasks. \(error.localizedDescription)"
            return
        }
        await timeOutManagedTasks(expired)
    }

    /// Takes a final reading and saves the ledger, before sleep or quit.
    func saveManagedTaskAwakeTime() async {
        guard managedTaskAwakeTime.loadedLibrary == dataDirectory else { return }
        // Quit itself still counts up to this reading; recording and library changes do not.
        managedTaskAwakeTime.takeReading(
            counts: recordingID == nil && !isStartingRecording && !isFinalizingRecording && !isChangingLibrary)
        await managedTaskAwakeTime.save(force: true)
    }

    /// A running task stops cooperatively and its worker records the failure. Every other expired
    /// task fails in one journal batch and one scheduling pass. Either way it needs a decision,
    /// which releases dependents and indexing.
    func timeOutManagedTasks(_ ids: [UUID]) async {
        var waiting: [UUID] = []
        for id in ids {
            if let operation = managedTaskOperations[id] {
                managedTaskAwakeTime.timedOut.insert(id)
                operation.cancel()
            }
            else {
                waiting.append(id)
            }
        }
        guard !waiting.isEmpty else { return }
        // Immutable copies cross into the journal queue.
        let expired = waiting
        let message = ManagedTaskAwakeTime.timeoutMessage
        await managedTaskCommands.run {
            let journal = self.managedTaskJournal
            let running = Set(self.managedTaskOperations.keys)
            let now = Date()
            do {
                let (changes, snapshot) = try await self.managedTaskIO.perform {
                    let predicate = expired.map { ManagedTaskIndex.literal($0.uuidString) }.joined(separator: ",")
                    // Read and write in one journal operation, so no transition lands in between.
                    let changes = try journal.query(where: "id IN (\(predicate))", limit: expired.count)
                        .filter { $0.countsAwakeTime && !running.contains($0.id) }
                        .map { previous -> (ManagedTaskRecord, ManagedTaskRecord) in
                            var failed = previous
                            failed.state = .failed
                            failed.recovery = .manual
                            failed.errorMessage = message
                            failed.progress = "Failed"
                            failed.progressDetails = nil
                            failed.finishedAt = now
                            failed.attentionAcknowledged = false
                            failed.recordTransition(from: previous, now: now)
                            return (previous, failed)
                        }
                    guard !changes.isEmpty else { return (changes, nil as ManagedTaskSnapshot?) }
                    try journal.upsertBatch(changes.map(\.1))
                    return (changes, try ManagedTaskSnapshot.read(journal))
                }
                guard let snapshot else { return }
                self.applyManagedTaskSnapshot(snapshot)
                for (previous, failed) in changes {
                    self.cacheManagedTask(failed)
                    self.noteContentTaskTransition(previous: previous, current: failed)
                    for waiter in self.managedTaskWaiters.removeValue(forKey: failed.id) ?? [] { waiter.resume() }
                }
                await self.startManagedTasks()
                for meetingID in Set(changes.filter { $0.1.kind == .summary }.map(\.1.meetingID)) {
                    self.startPendingAutomaticSummary(id: meetingID)
                }
            }
            catch { self.managedTaskJournalError = "Couldn’t save tasks. \(error.localizedDescription)" }
        }
    }
}
