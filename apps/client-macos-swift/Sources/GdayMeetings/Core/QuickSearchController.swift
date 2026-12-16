import Combine
import Foundation

@MainActor
final class QuickSearchController: ObservableObject {
    @Published private(set) var isLoading = false
    @Published private(set) var isReady = false
    @Published private(set) var loadingStartedAt: TimeInterval = 0
    @Published private(set) var loadingDuration: TimeInterval = 1
    @Published private(set) var loadingStage = ""
    @Published var status = "Choose a search model in Service Providers."
    @Published var progress: SearchIndexProgress?
    @Published var error: String?
    private var modelObservation: AnyCancellable?
    private var configured: ServiceProvider?
    private var current: SemanticSearchProvider?
    private var generation = UUID()
    private var indexingGeneration = UUID()
    private var loadingRequest = UUID()
    private var preparation: Task<SemanticSearchProvider, Error>?
    private var preparingProvider: ServiceProvider?
    private var indexing: SemanticSearchProvider?
    private var indexingConfiguration: ServiceProvider?
    private var indexingPreparation: Task<SemanticSearchProvider, Error>?
    private var retirements: [UUID: Task<Void, Never>] = [:]
    private var indexingRelease: Task<Void, Never>?
    private var removals: Task<Void, Never>?
    var deferredRecordingChanges = false
    /// Index tasks cancelled because a newer saved revision replaced them.
    var restartedIndexTasks: Set<UUID> = []
    /// Meetings with a pending check for whether their last content writer settled.
    var contentSettlementChecks: Set<UUID> = []
    fileprivate var scanGeneration = UUID()
    var scanTask: Task<Void, Never>? {
        didSet { scanActivityChanged(scanTask != nil) }
    }
    private let scanActivityChanged: @MainActor (Bool) -> Void
    let fingerprintCache = SemanticFingerprintCache()
    var scanRequested = false
    var scanRequestedAt = ContinuousClock.now
    var observedSearchConfiguration: String?
    @Published var rebuildRequest: SearchIndexRebuild?
    let rebuildURL: URL
    let rebuildWriter = SearchIndexRebuildWriter()
    var rebuildCreation: Task<Void, Error>?
    /// The request as last written. `rebuildRequest` runs ahead of it while a write is pending,
    /// so it can suspend admission, but only a committed state may cancel children durably.
    var durableRebuildRequest: SearchIndexRebuild?
    var rebuildWriteSequence = 0
    var durableRebuildSequence = 0
    private let directory: URL
    private let indexDirectory: URL
    private let makeEncoder: @MainActor (SemanticModelID, CoreMLSemanticEmbedding.Usage) -> any SemanticEmbedding
    let modelReady: @MainActor (SemanticModelID) async -> Bool

    init(
        directory: URL, indexDirectory: URL,
        scanActivityChanged: @escaping @MainActor (Bool) -> Void = { _ in },
        makeEncoder: @escaping @MainActor (SemanticModelID, CoreMLSemanticEmbedding.Usage) -> any SemanticEmbedding = {
            CoreMLSemanticEmbedding(modelID: $0, manager: .shared, usage: $1)
        },
        modelReady: @escaping @MainActor (SemanticModelID) async -> Bool = {
            await LocalModelManager.shared.health(for: $0.localID).isReady
        }
    ) {
        self.scanActivityChanged = scanActivityChanged
        self.makeEncoder = makeEncoder
        self.modelReady = modelReady
        self.directory = directory
        self.indexDirectory = indexDirectory
        rebuildURL = IndexPaths(indexDirectory).searchRebuild
        if FileManager.default.fileExists(atPath: rebuildURL.path) {
            do {
                rebuildRequest = try JSONDecoder().decode(SearchIndexRebuild.self, from: Data(contentsOf: rebuildURL))
                durableRebuildRequest = rebuildRequest
            }
            catch { self.error = error.localizedDescription }
        }
    }
    func previewLoading() async {
        guard UIPreview.enabled else { return }
        while !Task.isCancelled {
            loadingStartedAt = ProcessInfo.processInfo.systemUptime
            loadingDuration = 8
            isReady = false
            loadingStage = "Loading search model…"
            isLoading = true
            do { try await Task.sleep(for: .seconds(10)) }
            catch { return }
            isReady = true
            isLoading = false
            loadingStage = "Search ready"
            do { try await Task.sleep(for: .seconds(3)) }
            catch { return }
        }
    }
    func observeModels(_ changed: @escaping @MainActor () -> Void) {
        guard modelObservation == nil else { return }
        modelObservation = LocalModelManager.shared.$states
            .map { states in SemanticModelID.allCases.map { states[$0.localID]?.phase == .ready } }
            .removeDuplicates().dropFirst()
            .sink { ready in if ready.contains(true) { Task { @MainActor in changed() } } }
    }
    func provider(_ provider: ServiceProvider) async throws -> SemanticSearchProvider {
        if configured == provider, let current { return current }
        let request = UUID()
        generation = request
        isReady = false
        let old = current
        current = nil
        configured = provider
        if let old { await old.unload() }
        guard generation == request else { throw CancellationError() }
        let configuration = provider.quickSearch ?? .init()
        let directory = directory
        let indexDirectory = indexDirectory
        let providerKey = provider.key
        let index = try await Task.detached(priority: .utility) {
            try SemanticSearchIndex(directory: directory, indexDirectory: indexDirectory, providerKey: providerKey)
        }.value
        guard generation == request else { throw CancellationError() }
        let result = SemanticSearchProvider(
            id: provider.id, configuration: configuration, directory: directory,
            index: index, encoder: QueryEmbeddingCache(base: makeEncoder(configuration.selectedModel, .query)))
        current = result
        return result
    }
    /// Typing and submission share one operation rather than cancelling each other's loads.
    func prepare(_ provider: ServiceProvider) async throws -> SemanticSearchProvider {
        if preparingProvider == provider, let preparation { return try await preparation.value }
        if configured == provider, isReady, let current { return current }
        preparation?.cancel()
        let request = UUID()
        loadingRequest = request
        preparingProvider = provider
        let task = Task { try await load(provider, loadRequest: request) }
        preparation = task
        do {
            let result = try await task.value
            if loadingRequest == request {
                preparation = nil
                preparingProvider = nil
            }
            try Task.checkCancellation()
            return result
        }
        catch {
            if loadingRequest == request {
                preparation = nil
                preparingProvider = nil
            }
            throw error
        }
    }

    private func load(_ provider: ServiceProvider, loadRequest: UUID) async throws -> SemanticSearchProvider {

        if configured == provider, isReady, let current { return current }
        defer { if loadingRequest == loadRequest { isLoading = false } }
        isReady = false
        loadingStartedAt = ProcessInfo.processInfo.systemUptime
        loadingDuration = 1
        isLoading = true
        loadingStage = "Loading search index…"
        let indexDirectory = indexDirectory
        let observations = try? await Task.detached(priority: .utility) {
            try RuntimeObservations(indexDirectory: indexDirectory)
        }.value
        let key = "search.prepare.seconds." + (provider.quickSearch ?? .init()).selectedModel.space
        let estimate = try? await observations?.value(for: key)
        guard loadingRequest == loadRequest, !Task.isCancelled else { throw CancellationError() }
        loadingDuration = estimate ?? 1
        let startedAt = loadingStartedAt
        let result: SemanticSearchProvider
        do { result = try await self.provider(provider) }
        catch {
            if loadingRequest == loadRequest { isLoading = false }
            throw error
        }
        guard loadingRequest == loadRequest, !Task.isCancelled else { throw CancellationError() }
        let request = generation
        isLoading = true
        loadingStage = "Loading search model…"
        error = nil
        do {
            try await result.prepare()
            guard generation == request, loadingRequest == loadRequest, !Task.isCancelled else {
                throw CancellationError()
            }
            isReady = true
            isLoading = false
            loadingStage = "Search ready"
            if let observations {
                try? await observations.record(ProcessInfo.processInfo.systemUptime - startedAt, for: key)
            }
            return result
        }
        catch {
            if generation == request, loadingRequest == loadRequest, !(error is CancellationError) {
                self.error = error.localizedDescription
            }
            throw error
        }
    }
    /// Focusing or typing in the search field loads the model, index and graph ahead of Enter.
    /// A provider that is ready or already loading is left alone.
    func prewarm(_ provider: ServiceProvider) {
        guard !(configured == provider && isReady), !(preparingProvider == provider && preparation != nil) else {
            return
        }
        Task { _ = try? await prepare(provider) }
    }

    /// Indexing owns separate serial resources; a short query never opens the passage plan.
    func indexingProvider(_ provider: ServiceProvider, retainingResources: Bool = true) async throws
        -> SemanticSearchProvider
    {
        if retainingResources { indexingRelease?.cancel() }
        if indexingConfiguration == provider {
            if let indexing { return indexing }
            if let indexingPreparation { return try await indexingPreparation.value }
        }
        indexingPreparation?.cancel()
        let request = UUID()
        indexingGeneration = request
        let old = indexing
        indexing = nil
        indexingConfiguration = provider
        let root = directory
        let cache = indexDirectory
        let pending = Task {
            await old?.unload()
            let providerKey = provider.key
            let index = try await Task.detached(priority: .utility) {
                try SemanticSearchIndex(directory: root, indexDirectory: cache, providerKey: providerKey)
            }.value
            guard request == indexingGeneration, !Task.isCancelled else { throw CancellationError() }
            let result = SemanticSearchProvider(
                id: provider.id, configuration: provider.quickSearch ?? .init(),
                directory: root, index: index,
                encoder: makeEncoder((provider.quickSearch ?? .init()).selectedModel, .indexing))
            indexing = result
            return result
        }
        indexingPreparation = pending
        defer { if request == indexingGeneration { indexingPreparation = nil } }
        return try await pending.value
    }

    func pauseIndexingForRecording() async {
        indexingGeneration = UUID()
        let pendingIndex = indexingPreparation
        pendingIndex?.cancel()
        indexingPreparation = nil
        let oldScan = scanTask
        scanGeneration = UUID()
        scanTask = nil
        oldScan?.cancel()
        indexingRelease?.cancel()
        let held = indexing
        indexing = nil
        indexingConfiguration = nil
        deferredRecordingChanges = true
        await oldScan?.value
        _ = try? await pendingIndex?.value
        await held?.unload()
    }

    func releaseIndexingResources() async {
        indexingRelease?.cancel()
        let held = indexing
        indexing = nil
        indexingConfiguration = nil
        await held?.unload()
    }

    func indexingFinished() {
        indexingRelease?.cancel()
        indexingRelease = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) }
            catch { return }
            guard let self else { return }
            let held = indexing
            indexing = nil
            indexingConfiguration = nil
            await held?.unload()
        }
    }

    func configurationChanged(_ provider: ServiceProvider?) {
        guard
            (configured != nil && configured != provider)
                || (preparingProvider != nil && preparingProvider != provider)
                || (indexingConfiguration != nil && indexingConfiguration != provider)
        else { return }
        indexingGeneration = UUID()
        let pendingIndex = indexingPreparation
        pendingIndex?.cancel()
        indexingPreparation = nil
        // Clear synchronously before suspension so rapid edits cannot reuse an old generation.
        generation = UUID()
        loadingRequest = UUID()
        let pending = preparation
        pending?.cancel()
        preparation = nil
        preparingProvider = nil
        indexingRelease?.cancel()
        let held = current
        let indexHeld = indexing
        current = nil
        configured = nil
        indexing = nil
        indexingConfiguration = nil
        isReady = false
        isLoading = false
        let token = UUID()
        retirements[token] = Task { [weak self] in
            _ = try? await pending?.value
            _ = try? await pendingIndex?.value
            await held?.unload()
            await indexHeld?.unload()
            self?.retirements.removeValue(forKey: token)
        }
    }

    /// Deleting a meeting does not wait for this cleanup: index writes can queue behind indexing
    /// for seconds. Search already skips and purges meetings whose folder is gone, and indexing
    /// rechecks the folder before it commits, so a trashed meeting cannot return meanwhile.
    func scheduleRemoval(_ id: UUID) {
        let previous = removals
        removals = Task { [weak self] in
            await previous?.value
            await self?.removeMeeting(id)
        }
    }

    /// Waits for scheduled removals, such as before shutdown releases the index.
    func awaitRemovals() async {
        while let pending = removals {
            await pending.value
            if removals == pending { removals = nil }
        }
    }

    private func removeMeeting(_ id: UUID) async {
        do {
            let directory = directory
            let indexDirectory = indexDirectory
            let index: SemanticSearchIndex
            if let current {
                index = current.index
            }
            else {
                // Removal touches only index rows, so any provider key opens the index.
                let providerKey = configured?.key ?? ProviderKey.quickSearch
                index = try await Task.detached(priority: .utility) {
                    try SemanticSearchIndex(
                        directory: directory, indexDirectory: indexDirectory, providerKey: providerKey)
                }.value
            }
            try await index.remove(id)
        }
        catch { self.error = error.localizedDescription }
    }
    func shutdown() async {
        // Finish deletion cleanup while its index is still available.
        await awaitRemovals()
        // Detach this generation before awaiting retirement. New requests may safely
        // acquire their own resources while old cancellation finishes.
        generation = UUID()
        indexingGeneration = UUID()
        loadingRequest = UUID()
        scanGeneration = UUID()
        let pending = preparation
        let pendingIndex = indexingPreparation
        let oldScan = scanTask
        let held = current
        let indexHeld = indexing
        let retiring = Array(retirements.values)
        preparation = nil
        preparingProvider = nil
        indexingPreparation = nil
        scanTask = nil
        current = nil
        configured = nil
        indexing = nil
        indexingConfiguration = nil
        indexingRelease?.cancel()
        indexingRelease = nil
        isReady = false
        isLoading = false
        pending?.cancel()
        pendingIndex?.cancel()
        oldScan?.cancel()
        _ = try? await pending?.value
        _ = try? await pendingIndex?.value
        await oldScan?.value
        await fingerprintCache.removeAll()
        for retirement in retiring { await retirement.value }
        await indexHeld?.unload()
        await held?.unload()
    }
}

extension MeetingStore {
    var selectedSearchProvider: ServiceProvider? {
        settings.selectedSearchProvider
    }
    func searchConfigurationChanged() {
        guard libraryWritable, !isPreparingToQuit, !isChangingLibrary else { return }
        quickSearch.observeModels { [weak self] in self?.searchConfigurationChanged() }
        guard let provider = selectedSearchProvider else {
            quickSearch.configurationChanged(nil)
            quickSearch.observedSearchConfiguration = nil
            return
        }
        quickSearch.configurationChanged(provider)
        let model = (provider.quickSearch ?? .init()).selectedModel
        let ready = LocalModelManager.shared.states[model.localID]?.phase == .ready
        let configuration = "\(provider.id):\(model.space):\(ready)"
        guard quickSearch.observedSearchConfiguration != configuration else { return }
        quickSearch.observedSearchConfiguration = configuration
        scheduleSearchIndexing()
    }
    func scheduleSearchIndexing(rebuild: Bool = false) {
        let controller = quickSearch
        controller.scanRequested = true
        controller.scanRequestedAt = .now
        if rebuild, controller.rebuildRequest?.isActive != true {
            controller.beginRebuild()
            controller.status = "Preparing rebuild…"
        }
        guard recordingID == nil, !isStartingRecording, !isFinalizingRecording else {
            controller.deferredRecordingChanges = true
            if rebuild { controller.status = "Rebuild queued until recording finishes." }
            return
        }
        guard controller.scanTask == nil, libraryWritable, !isPreparingToQuit, !isChangingLibrary,
            let libraryIndex
        else { return }
        let scanGeneration = UUID()
        controller.scanGeneration = scanGeneration
        controller.scanTask = Task { [weak self] in
            defer { if controller.scanGeneration == scanGeneration { controller.scanTask = nil } }
            while controller.scanRequested, !Task.isCancelled {
                // Wait for a quiet interval on every pass, including notifications
                // received during the previous scan. Active editors are gated below.
                do {
                    while controller.scanRequestedAt.duration(to: .now) < .seconds(2) {
                        try await Task.sleep(until: controller.scanRequestedAt.advanced(by: .seconds(2)))
                    }
                }
                catch { return }
                controller.scanRequested = false
                let sourceRequest = controller.scanRequestedAt
                guard let self, !self.isPreparingToQuit, !self.isChangingLibrary,
                    let selected = self.selectedSearchProvider
                else { return }
                // During capture remember the change, without building a task per checkpoint.
                guard self.recordingID == nil, !self.isStartingRecording, !self.isFinalizingRecording else {
                    controller.deferredRecordingChanges = true
                    return
                }
                let model = (selected.quickSearch ?? .init()).selectedModel
                let ready = await controller.modelReady(model)
                guard !Task.isCancelled else { return }
                guard ready else {
                    controller.status = "Waiting for \(model.title). Download or verify it in Service Providers."
                    return
                }
                // Queued tasks are admitted once per page; a failed pass still admits what it queued.
                var unscheduledTasks = false
                do {
                    try await controller.awaitRebuildCreation()
                    let provider = try await controller.indexingProvider(selected, retainingResources: false)
                    try await self.refreshSearchIndexRebuild()
                    if var request = controller.rebuildRequest, request.isActive {
                        if let space = request.modelSpace, space != model.space {
                            await self.cancelSearchIndexRebuild()
                        }
                        else {
                            request.modelSpace = model.space
                            if request.meetings == nil {
                                request.meetings = try await Task.detached(priority: .utility) {
                                    try libraryIndex.meetingIDs()
                                }.value
                            }
                            if controller.rebuildRequest?.id == request.id,
                                controller.rebuildRequest?.isActive == true
                            {
                                request.state = .running
                                try await controller.saveRebuild(request)
                            }
                        }
                    }
                    var cursor: MeetingListEntry?
                    var pending = 0
                    // Meetings that changed but still have processing to finish. The settlement of
                    // their last content writer requests another scan.
                    var awaitingContent = 0
                    // Children are recovered from the task journal (`refreshSearchIndexRebuild`) and are
                    // not written, so the request records them in memory once per page.
                    var queuedChildren: [(batch: UUID, meeting: UUID, task: UUID)] = []
                    @MainActor func recordChildren() {
                        let queued = queuedChildren
                        queuedChildren = []
                        guard var request = controller.rebuildRequest, request.isActive else { return }
                        // A child of a replaced request stays in the journal under its own batch.
                        for child in queued where child.batch == request.id {
                            request.children[child.meeting] = child.task
                        }
                        if request != controller.rebuildRequest { controller.rebuildRequest = request }
                    }
                    // One scheduling pass admits each page of queued tasks.
                    @MainActor func scheduleQueuedTasks() async {
                        guard unscheduledTasks else { return }
                        unscheduledTasks = false
                        await self.startManagedTasks()
                    }
                    try await controller.fingerprintCache.prepareForScan(in: libraryIndex)
                    scan: while !Task.isCancelled {
                        let after = cursor
                        let entries = try await Task.detached(priority: .utility) {
                            try libraryIndex.page(after: after, limit: 20)
                        }.value
                        if entries.isEmpty { break }
                        let producing = try await self.meetingsAwaitingContent(entries.map(\.id))
                        for entry in entries {
                            try Task.checkCancellation()
                            guard self.recordingID == nil, !self.isStartingRecording, !self.isFinalizingRecording else {
                                controller.deferredRecordingChanges = true
                                return
                            }
                            guard self.selectedSearchProvider == selected,
                                controller.scanRequestedAt == sourceRequest
                            else {
                                controller.scanRequested = true
                                break scan
                            }
                            guard !self.notesStorage.isEditing(entry.id) else { continue }
                            let directory = self.dataDirectory
                            let folder = try await Task.detached(priority: .utility) {
                                try MeetingFolderLocation.resolve(id: entry.id, directory: directory)
                            }.value
                            let fingerprint = try await controller.fingerprintCache.fingerprint(folder: folder)
                            guard !self.notesStorage.isEditing(entry.id) else { continue }
                            let batch = controller.rebuildRequest.flatMap {
                                $0.isActive && $0.meetings?.contains(entry.id) == true && $0.children[entry.id] == nil
                                    ? $0.id : nil
                            }
                            if try await !provider.index.isCurrent(
                                entry.id, space: model.space, fingerprint: fingerprint) || batch != nil
                            {
                                if producing[entry.id] != nil {
                                    awaitingContent += 1
                                    continue
                                }
                                pending += 1
                                // The index entry supplies the title, so enqueueing never loads the meeting.
                                let taskID = await self.queueSearchIndex(
                                    id: entry.id, title: entry.title, revision: model.space + ":" + fingerprint,
                                    force: batch != nil, batchID: batch, startsTasks: false)
                                if let taskID {
                                    unscheduledTasks = true
                                    if let batch { queuedChildren.append((batch, entry.id, taskID)) }
                                }
                            }
                        }
                        recordChildren()
                        await scheduleQueuedTasks()
                        cursor = entries.last
                    }
                    recordChildren()
                    await scheduleQueuedTasks()
                    try await self.refreshSearchIndexRebuild()
                    if let request = controller.rebuildRequest, request.isActive {
                        controller.status = request.progress
                    }
                    else {
                        controller.status = Self.searchIndexStatus(pending: pending, awaitingContent: awaitingContent)
                    }
                    controller.error = nil
                }
                catch SearchProviderError.sourceChanged {
                    controller.scanRequested = true
                    controller.scanRequestedAt = .now
                }
                catch {
                    if !Task.isCancelled { controller.error = error.localizedDescription }
                }
                if unscheduledTasks { await self.startManagedTasks() }
            }
        }
    }
    static func searchIndexStatus(pending: Int, awaitingContent: Int) -> String {
        if pending > 0 {
            return "\(pending + awaitingContent) meetings need indexing. See Tasks for progress."
        }
        if awaitingContent == 1 { return "1 meeting will be indexed after its processing finishes." }
        if awaitingContent > 1 { return "\(awaitingContent) meetings will be indexed after their processing finishes." }
        return "Search index is up to date."
    }
    func performSearchIndex(id: UUID, providerID: UUID?) async throws {
        guard let selected = selectedSearchProvider, selected.id == providerID else { throw CancellationError() }
        guard !notesStorage.isEditing(id) else { throw CancellationError() }
        guard recordingID == nil, !isStartingRecording, !isFinalizingRecording else { throw CancellationError() }
        let attemptID = jobProgressAttemptID(.searchIndex, .meeting(id))
        setJobProgress(.searchIndex, .meeting(id), "Preparing search indexing…")
        let provider = try await quickSearch.indexingProvider(selected)
        let startedAt = Date()
        let delivery = SearchTaskProgressDelivery()
        let performanceKey = TaskPerformanceKey(
            operation: "searchEmbedding", provider: selected.id.uuidString,
            model: provider.configuration.selectedModel.space, configuration: "characters-v1")
        defer {
            delivery.persisted = true
            quickSearch.progress = nil
            quickSearch.indexingFinished()
        }
        let progress: @Sendable (SearchIndexProgress) -> Void = { [weak self] progress in
            Task { @MainActor in
                guard let self, self.selectedSearchProvider == selected,
                    self.jobProgressAttemptID(.searchIndex, .meeting(id)) == attemptID,
                    self.isJobRunning(.searchIndex, .meeting(id)),
                    !delivery.persisted, progress.completed >= delivery.completed
                else { return }
                delivery.completed = progress.completed
                delivery.persisted = progress.persisted
                self.quickSearch.progress = progress
                if progress.completed == progress.total {
                    self.setJobProgress(.searchIndex, .meeting(id), "Saving search index…")
                    return
                }
                let estimate =
                    progress.embeddedCharacters > 0 && progress.embeddingSeconds > 0
                    ? Double(progress.remainingCharacters) * progress.embeddingSeconds
                        / Double(progress.embeddedCharacters)
                    : self.taskProgressEstimate(
                        key: performanceKey, remainingUnits: Double(progress.remainingCharacters))
                self.setJobProgress(
                    .searchIndex, .meeting(id), "Indexing passages: \(progress.completed) of \(progress.total)",
                    details: TaskProgress(
                        phase: "Indexing passages", completed: Double(progress.completed),
                        total: Double(progress.total), unit: "passages", startedAt: startedAt,
                        estimatedRemainingSeconds: estimate), attemptID: attemptID)
            }
        }
        let refresh = managedTasks.contains(where: {
            $0.kind == .searchIndex && $0.meetingID == id && $0.state == .running && $0.batchID != nil
        })
        let measurement = try await provider.indexWithMeasurement(meetingID: id, refresh: refresh, progress: progress)
        delivery.persisted = true
        try Task.checkCancellation()
        if let measurement, let attemptID,
            jobProgressAttemptID(.searchIndex, .meeting(id)) == attemptID
        {
            reportTaskPerformance(
                key: performanceKey, completedUnits: Double(measurement.embeddedCharacters),
                elapsedSeconds: measurement.embeddingSeconds)
        }
        setJobProgress(.searchIndex, .meeting(id), "Search index saved.")
    }
}

extension AppSettings {
    /// The Quick Search provider: it owns the semantic index and serves Quick Search and Smart Search's
    /// meaning search, whichever search default General names.
    /// The Quick Search provider that indexes the library: the Search default when it is Quick Search,
    /// otherwise the first enabled one. Smart Search reads the same index, so it never depends on the default.
    var selectedSearchProvider: ServiceProvider? {
        let usable = providers.filter { $0.kind == .quickSearch && $0.supports(.search) }
        return usable.first { $0.id == defaultProviders.search } ?? usable.first
    }
}

extension SemanticSearchProvider {
    func prepareQuery(_ query: String) async { _ = try? await encoder.embed(query, isQuery: true) }
}

/// Keeps the last few query vectors, sharing one embedding between a speculative request made
/// while People names resolve and the search that follows. Passage embedding passes through.
struct QueryEmbeddingCache: SemanticEmbedding {
    static let storedVectors = 8
    static let maximumInFlight = 4

    private actor Vectors {
        private struct Flight {
            let id: UUID
            let task: Task<[Double], Error>
            var consumers: Int
        }
        private var vectors: [String: [Double]] = [:]
        private var order: [String] = []
        private var flights: [String: Flight] = [:]
        private var flightOrder: [String] = []
        /// Cancelled embeddings that may still be running. They count toward the bound and
        /// `close()` waits for them, so no inference outlives unload.
        private var draining: [(id: UUID, task: Task<[Double], Error>)] = []
        /// Queries waiting for capacity; any finished embedding, live or draining, wakes them all.
        private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
        private var closed = false

        func vector(_ text: String, make: @escaping @Sendable () async throws -> [Double]) async throws -> [Double] {
            var flight: Flight
            while true {
                guard !closed else { throw CancellationError() }
                if let vector = vectors[text] { return vector }
                try Task.checkCancellation()
                if var existing = flights[text] {
                    existing.consumers += 1
                    flight = existing
                    break
                }
                guard flights.count + draining.count >= QueryEmbeddingCache.maximumInFlight else {
                    let id = UUID()
                    let task = Task { try await make() }
                    Task {
                        _ = try? await task.value
                        self.ended(id)
                    }
                    flight = Flight(id: id, task: task, consumers: 1)
                    flightOrder.append(text)
                    break
                }
                // Only the newest queries stay in flight; an older one belongs to a superseded search.
                if draining.isEmpty, let oldest = flightOrder.first { cancelFlight(oldest) }
                try await waitForCapacity()
            }
            flights[text] = flight
            let id = flight.id
            let task = flight.task
            do {
                let vector = try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: {
                    Task { await self.release(text, id: id) }
                }
                finish(text, id: id, vector: vector)
                return vector
            }
            catch {
                // A failed or cancelled embedding must not answer later searches.
                finish(text, id: id, vector: nil)
                throw error
            }
        }
        private func waitForCapacity() async throws {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    self.register(id, continuation)
                }
            } onCancel: {
                Task { await self.cancelWaiter(id) }
            }
        }
        private func register(_ id: UUID, _ continuation: CheckedContinuation<Void, Error>) {
            // Cancellation that arrived before registration finds no waiter, so check it here.
            if Task.isCancelled || closed {
                continuation.resume(throwing: CancellationError())
            }
            else {
                waiters[id] = continuation
            }
        }
        private func cancelWaiter(_ id: UUID) {
            waiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
        }
        private func wakeWaiters() {
            let woken = waiters.values
            waiters = [:]
            for waiter in woken { waiter.resume() }
        }
        /// Every embedding task reports here when it stops, whether it finished, failed or was cancelled.
        private func ended(_ id: UUID) {
            draining.removeAll { $0.id == id }
            wakeWaiters()
        }
        private func cancelFlight(_ text: String) {
            guard let flight = flights.removeValue(forKey: text) else { return }
            flightOrder.removeAll { $0 == text }
            flight.task.cancel()
            draining.append((flight.id, flight.task))
        }
        /// The last consumer to cancel cancels the shared embedding.
        private func release(_ text: String, id: UUID) {
            guard var flight = flights[text], flight.id == id else { return }
            flight.consumers -= 1
            if flight.consumers > 0 {
                flights[text] = flight
                return
            }
            cancelFlight(text)
        }
        private func finish(_ text: String, id: UUID, vector: [Double]?) {
            draining.removeAll { $0.id == id }
            guard flights[text]?.id == id else { return }
            flights.removeValue(forKey: text)
            flightOrder.removeAll { $0 == text }
            wakeWaiters()
            guard let vector, !closed else { return }
            vectors[text] = vector
            order.append(text)
            if order.count > QueryEmbeddingCache.storedVectors { vectors.removeValue(forKey: order.removeFirst()) }
        }
        /// Closes admission, then cancels and drains all work so none reaches the encoder after unload.
        func close() async {
            closed = true
            wakeWaiters()
            for text in Array(flights.keys) { cancelFlight(text) }
            vectors = [:]
            order = []
            while let next = draining.first {
                _ = try? await next.task.value
                draining.removeAll { $0.id == next.id }
            }
        }
        func open() { closed = false }
        func stored(_ text: String) -> [Double]? { vectors[text] }
        func store(_ text: String, _ vector: [Double]) {
            guard !closed, vectors[text] == nil else { return }
            vectors[text] = vector
            order.append(text)
            if order.count > QueryEmbeddingCache.storedVectors { vectors.removeValue(forKey: order.removeFirst()) }
        }
        /// Runs a batch embedding tracked like a draining flight, so `close()` waits for it.
        func batch(_ make: @escaping @Sendable () async throws -> [[Double]]) async throws -> [[Double]] {
            guard !closed else { throw CancellationError() }
            let id = UUID()
            let task = Task { try await make() }
            draining.append(
                (
                    id,
                    Task {
                        _ = try await task.value
                        return []
                    }
                ))
            defer {
                draining.removeAll { $0.id == id }
                wakeWaiters()
            }
            return try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        }
        /// Embeddings still running, including cancelled ones that have not finished.
        var outstanding: Int { flights.count + draining.count }
    }
    let base: any SemanticEmbedding
    private let vectors = Vectors()
    init(base: any SemanticEmbedding) { self.base = base }
    var modelID: SemanticModelID { base.modelID }
    func prepare() async throws {
        await vectors.open()
        try await base.prepare()
    }
    func embed(_ text: String, isQuery: Bool) async throws -> [Double] {
        guard isQuery else { return try await base.embed(text, isQuery: false) }
        let base = base
        return try await vectors.vector(text) { try await base.embed(text, isQuery: true) }
    }
    func embedMeasured(_ text: String, isQuery: Bool) async throws -> SemanticEmbeddingMeasurement {
        try await base.embedMeasured(text, isQuery: isQuery)
    }
    func passageParts(_ text: String) async throws -> [String] { try await base.passageParts(text) }
    /// Reuses stored vectors and embeds the rest in one batch, storing them for later searches.
    func embedQueries(_ queries: [String]) async throws -> [[Double]] {
        var found: [String: [Double]] = [:]
        for query in Set(queries) { if let vector = await vectors.stored(query) { found[query] = vector } }
        let missing = Array(Set(queries.filter { found[$0] == nil })).sorted()
        if !missing.isEmpty {
            let base = base
            let embedded = try await vectors.batch { try await base.embedQueries(missing) }
            guard embedded.count == missing.count else { throw SearchProviderError.invalidResponse }
            for (query, vector) in zip(missing, embedded) {
                found[query] = vector
                await vectors.store(query, vector)
            }
        }
        return try queries.map {
            guard let vector = found[$0] else { throw SearchProviderError.invalidResponse }
            return vector
        }
    }
    func unload() async {
        await vectors.close()
        await base.unload()
    }
    /// Embeddings still running, including cancelled ones; for tests.
    var outstanding: Int { get async { await vectors.outstanding } }
}

/// Provider callbacks cross onto the main actor; a delayed callback cannot rewind a later one.
@MainActor private final class SearchTaskProgressDelivery {
    var completed = -1
    var persisted = false
}
