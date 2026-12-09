import AVFoundation
import AppKit
import Combine
import Foundation
import Synchronization

@MainActor
final class MeetingStore: ObservableObject {
    deinit {
        let owner = processingRecordingOwner
        Task { await ProcessingCoordinator.shared.releaseOwner(owner) }
    }
    @Published var meetings: [Meeting] = [] {
        didSet {
            let previous = Dictionary(uniqueKeysWithValues: oldValue.map { ($0.id, $0) })
            let current = Dictionary(uniqueKeysWithValues: meetings.map { ($0.id, $0) })
            invalidateExternalMeetingReloads(
                ids: Set(previous.keys).union(current.keys).filter { previous[$0] != current[$0] })
        }
    }
    /// The list window and paging status; observed apart from the store. See MeetingListState.
    let meetingList = MeetingListState()
    @Published var latestCreatedMeetingID: UUID?
    var previewPreparation: Task<Void, Never>?
    let summaryDrafts = SummaryDraftState()
    var summaryDraftGenerationIDs: [UUID: UUID] = [:]
    @Published var summaryHistoryRevisions: [UUID: Int] = [:]
    let meetingPrefetch = MeetingPrefetchState()
    let taskVisibilityCache = TaskVisibilityCache()
    var libraryIndex: LibraryIndex?
    @Published var meetingIndexRevision = UUID()
    var directoryIndex: DirectoryIndex?
    @Published var directoryRevision = UUID()
    @Published var directoryIndexError: String?
    var indexNeedsInitialRebuild = false
    let libraryDataStatus = LibraryDataStatus()
    var libraryMonitor: LibraryMonitorCoordinator?
    private var pendingExternalChanges: ExternalLibraryChangeBatch?
    private var externalReloadTask: Task<Void, Never>?
    private var externalMeetingRevisions: [UUID: UUID] = [:]
    private var externalEventRevisions: [UUID: UUID] = [:]
    private var externalAncestorRevision = UUID()
    var externalReloadGeneration = UUID()
    var meetingLoadRequests: [UUID: UUID] = [:]
    var meetingLoadOperations: [UUID: MeetingLoadOperation] = [:]
    let meetingLoadQueue = MeetingLoadQueue()
    let liveSourceRecovery = LiveSourcePlaceholderRecovery()
    var meetingLoadReader: @Sendable (UUID, URL) throws -> Meeting = { id, directory in
        try MeetingFolderStorage.read(id: id, directory: directory)
    }
    var externalMeetingReader: @Sendable (UUID, URL) throws -> Meeting = {
        try MeetingFolderStorage.read(id: $0, directory: $1)
    }
    var meetingSearch = ""
    var meetingSearchGeneration = UUID()
    @Published var people: [Person] = [] {
        didSet {
            if oldValue != people {
                peopleMutationRevision = UUID()
            }
        }
    }
    @Published var tags: [MeetingTag] = [] { didSet { if oldValue != tags { tagsMutationRevision = UUID() } } }
    @Published var settings = AppSettings() {
        didSet {
            // Queued automatic diarization runs, is skipped on battery, or is cancelled under the new rule.
            if settings.autoDiarizeOnPowerAdapter != oldValue.autoDiarizeOnPowerAdapter
                || settings.autoDiarizeOnBattery != oldValue.autoDiarizeOnBattery
            {
                Task { [weak self] in await self?.startManagedTasks() }
            }
        }
    }
    private var savedVoiceMatchingPolicy = VoiceMatchingPolicy.default
    @Published var providerLanguageStates: [ProviderLanguageIdentity: ProviderLanguageState] = [:]
    /// Saved language lists. providerLanguageStates holds only loading and failure.
    lazy var providerLanguageCache = ProviderMetadataCache<ProviderLanguageCatalog>(
        directory: dataDirectory, file: { .providerLanguages(providerKey: $0) },
        providerKeys: { [unowned self] in self.providerKeys }, canWrite: { [unowned self] in self.canSave })
    /// Model lists, keyed by connection (or by a provider with its own endpoint). Connections own no
    /// library folders, so lists stay in memory and are listed again after launch.
    lazy var providerModelCache = ProviderMetadataCache<[ProviderModel]>(directory: dataDirectory)
    /// Retrieved only with a model list; see `retrieveModelList`.
    lazy var modelPriceSource = ModelPriceSource()
    var providerKeys: [UUID: String] {
        Dictionary(settings.providers.map { ($0.id, $0.key) }, uniquingKeysWith: { first, _ in first })
    }
    var providerLanguageTasks: [ProviderLanguageIdentity: Task<ProviderResult<ProviderLanguageCatalog>, Error>] = [:]
    var providerLanguageLoader: @MainActor (ServiceProvider) async throws -> ProviderResult<ProviderLanguageCatalog> = {
        try await ProviderLanguageService.catalog(for: $0)
    }
    @Published var recordingID: UUID?
    private var lastStartedRecordingID: UUID?
    @Published var presentsRecordingSetup = false
    /// Transcription, summaries, archiving, and imports in progress, plus managed-task
    /// records and counts; observed apart from the store. See TaskActivity and BackgroundJobs.swift.
    /// Change jobs only through beginJob and endJob. Jobs never block recording. Progress is
    /// transient: outcomes appear in the content itself, and failures use errorMessage.
    let taskActivity = TaskActivity()
    lazy var taskPerformanceCache = TaskPerformanceCache(
        url: LibraryPaths(dataDirectory).taskPerformance)
    var managedTaskIO = ManagedTaskIO()
    let managedTaskCommands = ManagedTaskCommands()
    var managedTaskPreparation: Task<Void, Never>?
    var managedTaskActiveCounts: [BackgroundJob.Key: Int] = [:]
    var managedTaskStopRequests = Set<UUID>()
    var managedMaintenancePauseRequests = Set<UUID>()
    @Published var isPreparingToQuit = false
    var managedTaskShutdownError: String?
    lazy var managedTaskJournal = ManagedTaskJournal(
        url: LibraryPaths(dataDirectory).tasks,
        indexURL: IndexPaths(indexDirectory).database)
    private var managedTaskWakeObserver: ManagedTaskWakeObserver?
    private var recordingAutoStopObserver: RecordingAutoStopObserver?
    /// Set while an automatic stop runs, so a lock and a sleep together stop once.
    private var recordingAutoStop: RecordingAutoStopReason?
    /// A lock or sleep during a start, honored when that start ends with a recording.
    private var pendingRecordingAutoStop: RecordingAutoStopReason?
    /// Runs after a start suspends indexing, before capture begins. Tests replace it.
    var recordingStartHook: (@MainActor () async -> Void)?
    /// Increments when the Mac begins to sleep. A run that sees a different value overlapped a sleep.
    private(set) var systemSleepGeneration: UInt64 = 0
    /// Set from sleep until a full wake. Dark wakes post no wake notification, so it stays set.
    private(set) var isSystemAsleep = false
    let powerSource: PowerSourceMonitor
    /// Waits for the network after a full wake, up to the given time. Tests replace it.
    var waitForNetworkAfterWake: @MainActor (Duration) async -> Void = {
        await NetworkReadiness.waitUntilSatisfied(timeout: $0)
    }
    private var wakeRecovery: Task<Void, Never>?
    let managedTaskAwakeTime = ManagedTaskAwakeTime()
    var processingRecordingGeneration: UInt64 = 0
    let processingRecordingOwner = UUID()
    var isSchedulingManagedTasks = false
    /// Coalesced requests that arrived while a scheduling or recovery pass was running.
    var managedTaskStartRequested = false
    var managedTaskRecoveryRequested = false
    var managedTaskOperations: [UUID: Task<Void, Never>] = [:]
    var managedTaskWaiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    var transcriptionPollDelay: Duration = .seconds(2)
    /// Automatic completions coalesce to the newest saved transcript while a summary is running.
    var pendingAutomaticSummaries = Set<UUID>()
    var scheduledAutomaticSummaries = Set<UUID>()
    @Published var errorMessage: String?
    private var dataEventWarnings: AnyCancellable?
    @Published var recordingPermissionNeeded: RecordingPermission?
    /// Capture diagnostics text. Not shown in the interface, so it is not published:
    /// a change must not re-render every view observing the store.
    var captureHealth = ""
    @Published var recordingStartedAt: Date?
    @Published var isFinalizingRecording = false
    @Published private(set) var isStartingRecording = false
    /// 10 Hz meter state lives outside the store's publisher; only the meters observe it.
    let recordingMeter = RecordingMeterState()
    let liveTranscript = LiveTranscriptController()
    /// Created by the app scene; tests and previews without commands never subscribe it.
    lazy var commandState = AppCommandState(store: self)
    var recordingLevels: RecordingLevels { recordingMeter.levels }
    let dataDirectory: URL
    let indexDirectory: URL
    lazy var quickSearch = QuickSearchController(
        directory: dataDirectory, indexDirectory: indexDirectory,
        scanActivityChanged: { [weak self] active in self?.updateSearchMaintenanceBatch(scanActive: active) })

    @Published var isCopyingLibrary = false
    @Published var copiedLibraryFiles = 0
    @Published var pendingLibraryFolder: URL?
    @Published var libraryFolderError: String?
    var libraryCopyTask: Task<Void, Never>?
    let folderPreferences: LibraryFolderPreferences
    private var previousFolderPreference: Data?
    private var writableBeforeFolderChange = true
    var isChangingLibrary: Bool { isCopyingLibrary || pendingLibraryFolder != nil }
    var canChangeLibraryFolder: Bool {
        !isPreparingToQuit && voiceLibrary.isLoaded && voiceAssignmentRefreshCount == 0
            && !LocalModelManager.shared.isBusyExceptSearch && !quickSearch.isLoading
            && !isChangingLibrary
            && recordingID == nil && !isStartingRecording
            && !isFinalizingRecording
            && !captureTransition && backgroundJobs.isEmpty && managedTaskOperations.isEmpty
            && !managedTasksLoading && managedTaskCommands.isIdle && managedTaskReservations.isEmpty
            && managedTaskStateCounts[.queued, default: 0] + managedTaskStateCounts[.running, default: 0] == 0
            && !managedTasks.contains(where: { $0.state.isActive })
    }
    lazy var notesStorage = NotesStorage(directory: dataDirectory)
    var profileNotesSaveTask: Task<Void, Never>?
    var profileNotesSavePending = false
    private var voiceAssignmentRefresh: Task<Void, Never>?
    private var voiceAssignmentRefreshRequested = 0
    private var voiceAssignmentRefreshCompleted = 0
    private var voiceAssignmentRefreshWaiters: [UUID: (Int, CheckedContinuation<Void, Never>)] = [:]
    private var pendingVoiceAssignmentMeetingIDs: Set<UUID> = []
    private var pendingVoiceSuggestionRefresh = false
    private var pendingVoiceProjectionRepair = false
    @Published private var voiceAssignmentRefreshCount = 0
    lazy var voiceLibrary: VoiceLibraryStore = {
        let library = VoiceLibraryStore(
            loading: voiceLibraryLoading, directory: dataDirectory,
            canWrite: { [weak self] in self?.libraryWritable == true })
        let policy =
            settings.providers.first { $0.id == settings.defaultProviders.diarization }?.voiceMatchingPolicy ?? .default
        library.invalidateMatchingPolicy(policy)
        library.didChange = { [weak self] ids in
            self?.scheduleVoiceAssignmentRefresh(meetingIDs: ids)
        }
        library.didChangeProjection = { [weak self] ids in
            self?.scheduleVoiceAssignmentRefresh(meetingIDs: ids, recomputeSuggestions: false)
        }
        voiceReadinessObservation = library.$isLoaded.dropFirst().sink { [weak self, weak library] ready in
            self?.objectWillChange.send()
            guard ready, let self, library != nil else { return }
            self.scheduleVoiceAssignmentRefresh(
                meetingIDs: [], recomputeSuggestions: false, repairMissingAssociations: true)
            Task { [weak self] in
                guard let self else { return }
                self.voicePreparation.resumePendingReferences(directory: self.directory(for:))
            }
        }
        if library.isLoaded {
            scheduleVoiceAssignmentRefresh(
                meetingIDs: [], recomputeSuggestions: false, repairMissingAssociations: true)
            Task { [weak self] in
                guard let self else { return }
                self.voicePreparation.resumePendingReferences(directory: self.directory(for:))
            }
        }
        // Views that list voice jobs observe the library directly; forwarding each jobs
        // publication through the store re-evaluated the whole window.
        voiceJobObservation = library.$jobs.dropFirst().sink { [weak self] jobs in
            guard let self else { return }
            let kind = BackgroundJob.Kind(rawValue: "voiceLibrary")
            if let job = jobs.first(where: { $0.state == .running || $0.state == .queued }) {
                if self.isJobRunning(kind, .library) {
                    self.setJobProgress(kind, .library, job.progress)
                }
                else {
                    _ = self.beginJob(kind, .library, progress: job.progress)
                }
            }
            else {
                self.endJob(kind, .library)
            }
        }
        return library
    }()
    private var voiceJobObservation: AnyCancellable?
    private var voiceReadinessObservation: AnyCancellable?

    private let voiceLibraryLoading: VoiceLibraryStore.Loading
    lazy var voicePreparation = VoiceLibraryPreparation(
        library: voiceLibrary, performanceCache: taskPerformanceCache, people: { [weak self] in self?.people ?? [] },
        alternativePreparationAllowed: { [weak self] in
            guard let self else { return false }
            return !self.isPreparingToQuit && self.recordingID == nil && !self.isStartingRecording
                && !self.isFinalizingRecording
        },
        currentProvider: { [weak self] in
            guard let self else { return nil }
            return self.settings.providers.first { $0.id == self.settings.defaultProviders.diarization }
        },
        referenceWriteReady: { [weak self] in
            guard let self else { return false }
            return await self.flushCanonicalWrites()
        })
    private var recorder: AudioCapture?
    // Recording and writability commands read these through canStartRecording and
    // libraryWritable. Publish their changes so command snapshots never wait for an
    // unrelated publication.
    private var captureTransition = false {
        didSet { if oldValue != captureTransition { objectWillChange.send() } }
    }
    private var activeRecordingFormat: RecordingFormat = .opus
    private var peopleMutationRevision = UUID()
    private var tagsMutationRevision = UUID()
    private var canSave = true {
        didSet { if oldValue != canSave { objectWillChange.send() } }
    }
    private var lastSavedLibrary = LibrarySnapshot()
    var libraryWritable: Bool { canSave }
    /// Derived from each meeting's server-archive.json; see ServerArchive.swift.
    @Published var archiveStatuses: [UUID: MeetingArchiveStatus] = [:]
    private let usesKeychain: Bool
    private var savedProviderKeys: [String: String] = [:]
    private var unreadableProviderKeys = Set<String>()
    var recordingDuration: TimeInterval { recordingStartedAt.map { Date().timeIntervalSince($0) } ?? 0 }
    /// Only the recording lifecycle and a read-only library prevent a new
    /// recording; background jobs for other meetings never do.
    var canStartRecording: Bool {
        !isPreparingToQuit && recordingID == nil && !isStartingRecording && !isFinalizingRecording
            && !captureTransition && canSave
    }

    init(
        voiceLibraryLoading: VoiceLibraryStore.Loading = .deferred, dataDirectory: URL? = nil,
        workspaceNotifications: NotificationCenter = NSWorkspace.shared.notificationCenter,
        sessionNotifications: NotificationCenter = DistributedNotificationCenter.default(),
        powerSource: PowerSourceMonitor? = nil
    ) {
        self.voiceLibraryLoading = voiceLibraryLoading
        self.powerSource = powerSource ?? PowerSourceMonitor()
        let dataDirectory =
            dataDirectory
            ?? ProcessInfo.processInfo.environment["GDAY_SWIFT_DATA_DIR"].map {
                URL(fileURLWithPath: $0, isDirectory: true)
            }
        usesKeychain = dataDirectory == nil
        let folderPreferences = LibraryFolderPreferences(defaults: dataDirectory == nil ? .standard : nil)
        self.folderPreferences = folderPreferences
        let preferenceData = folderPreferences.data
        let preference = preferenceData.flatMap { try? JSONDecoder().decode(LibraryFolderPreference.self, from: $0) }
        self.dataDirectory =
            dataDirectory ?? (try? preference?.resolve())
            ?? preference.map { URL(fileURLWithPath: $0.path, isDirectory: true) } ?? LibraryLocation.directory()
        self.indexDirectory =
            preference == nil
            ? LibraryPaths(self.dataDirectory).index.directory
            : LibraryFolderChoice.indexDirectory(for: self.dataDirectory)
        dataEventWarnings = NotificationCenter.default.publisher(for: DataEventJournal.writeFailure)
            .receive(on: DispatchQueue.main).sink { [weak self] notification in
                guard let self, let folder = notification.object as? URL,
                    folder.path.hasPrefix(self.dataDirectory.path + "/")
                else { return }
                self.errorMessage =
                    "The file was saved, but its data event couldn’t be saved. Check the meeting folder’s permissions and available storage."
            }
        do {
            if preferenceData != nil && preference == nil {
                throw MeetingError.message(
                    "The saved data folder setting could not be read. Choose a folder in Settings → Data.")
            }
            if let preference { _ = try preference.resolve() }
            try FileManager.default.createDirectory(
                at: self.dataDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try LibraryFileTransaction.recover(root: self.dataDirectory)
            indexNeedsInitialRebuild = !FileManager.default.fileExists(
                atPath: IndexPaths(self.indexDirectory).database.path)
            libraryIndex = try LibraryIndex(directory: self.dataDirectory, indexDirectory: self.indexDirectory)
            do {
                directoryIndex = try DirectoryIndex(root: self.dataDirectory, indexDirectory: self.indexDirectory)
            }
            catch {
                directoryIndexError = "Couldn’t open the directory index. \(error.localizedDescription)"
            }
            indexNeedsInitialRebuild = indexNeedsInitialRebuild || libraryIndex?.requiresRebuild == true
            let meetingFolders = FileManager.default.enumerator(
                at: LibraryPaths(self.dataDirectory).meetings, includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles])
            let hasMeetingFolders = meetingFolders?.nextObject() != nil
            indexNeedsInitialRebuild = indexNeedsInitialRebuild && hasMeetingFolders
            if !hasMeetingFolders { try libraryIndex?.markEmptyLibraryComplete() }
            people = try FileEntityStorage.load(Person.self, kind: .people, directory: self.dataDirectory)
            tags = try FileEntityStorage.load(MeetingTag.self, kind: .tags, directory: self.dataDirectory)
            let settingsURL = LibraryPaths(self.dataDirectory).settings
            if FileManager.default.fileExists(atPath: settingsURL.path) {
                settings = try JSONDecoder().decode(AppSettings.self, from: Data(contentsOf: settingsURL))
            }
            savedVoiceMatchingPolicy =
                settings.provider(settings.defaultProviders.diarization)?.voiceMatchingPolicy ?? .default
            for index in meetings.indices {
                // Keep existing speaker snapshots unchanged for resumable transcription jobs.
                for personID in meetings[index].speakers.compactMap(\.attendancePersonID)
                where !meetings[index].personIDs.contains(personID) {
                    meetings[index].personIDs.append(personID)
                }
                notesStorage.saved[meetings[index].id] = meetings[index].notes
                // No editor undo session exists during startup. Keep conflict-copy assets too.
                let folder = directory(for: meetings[index].id)
                if FileManager.default.fileExists(atPath: MeetingPaths(folder).notes.path) {
                    try? NotesImageClipboard.cleanupSaved(directory: folder, markdown: meetings[index].notes)
                }
            }
            notesStorage.onError = { [weak self] error in
                self?.errorMessage = "Couldn’t save meeting notes. \(error.localizedDescription)"
            }
            lastSavedLibrary = LibrarySnapshot(meetings: meetings, people: people, tags: tags)
            resetMeetingPages()
            refreshDirectoryIndex(rebuild: true)
            startLibraryMonitoring()
            refreshArchiveStatuses()
            if voiceLibraryLoading == .immediate {
                _ = voicePreparation
                Task { [weak self] in await self?.recoverUnadoptedLiveTranscripts() }
            }
            if usesKeychain { loadCredentials() }
            followDetectedModelAPIs()
            if FileManager.default.fileExists(atPath: LibraryPaths(self.dataDirectory).tasks.path) {
                managedTasksLoading = true
                managedTaskPreparation = Task { [weak self] in await self?.prepareManagedTasks() }
            }
            managedTaskWakeObserver = ManagedTaskWakeObserver(
                center: workspaceNotifications,
                onSleep: { [weak self] in self?.systemWillSleep() },
                onWake: { [weak self] in self?.systemDidWake() })
            recordingAutoStopObserver = RecordingAutoStopObserver(
                workspaceCenter: workspaceNotifications, sessionCenter: sessionNotifications,
                onEvent: { [weak self] reason in
                    guard let self else { return }
                    Task { await self.stopRecordingAutomatically(reason) }
                })
            do { try AgentGuides.ensure(directory: self.dataDirectory) }
            catch { errorMessage = "Couldn’t prepare the library’s AGENTS.md. \(error.localizedDescription)" }
        }
        catch {
            canSave = false
            errorMessage =
                "Could not open the local library. Existing files have been preserved. \(error.localizedDescription)"
        }
    }
    private func systemWillSleep() {
        systemSleepGeneration &+= 1
        isSystemAsleep = true
        wakeRecovery?.cancel()
        wakeRecovery = nil
        Task { await saveManagedTaskAwakeTime() }
    }

    private func systemDidWake() {
        isSystemAsleep = false
        wakeRecovery?.cancel()
        wakeRecovery = nil
        recoverAfterWake()
    }

    /// Resumes tasks offered automatic recovery, including runs interrupted by sleep, once
    /// the network is ready or 30 seconds pass. A later sleep or wake supersedes the wait.
    func recoverAfterWake() {
        guard wakeRecovery == nil else { return }
        wakeRecovery = Task { [weak self] in
            await self?.waitForNetworkAfterWake(.seconds(30))
            guard let self, !Task.isCancelled, !self.isSystemAsleep else { return }
            self.wakeRecovery = nil
            await self.recoverUnfinishedManagedTasks()
        }
    }

    /// Called after the main window's initial update. Loading publishes saved
    /// jobs and decisions together without constructing a processing provider.
    func prepareVoiceLibraryAfterLaunch() async {
        await voiceLibrary.awaitLoaded()
        guard !isChangingLibrary, !isPreparingToQuit else { return }
        let library = voiceLibrary
        for id in meetings.map(\.id) where id != recordingID {
            let result = await refreshLoadedVoiceAssignment(id: id, library: library)
            if result == .stopped || result == .failed { break }
        }
        await recoverUnadoptedLiveTranscripts()
    }
    func changeLibraryFolder(to target: URL, copyCurrent: Bool) async {
        guard canChangeLibraryFolder else { return }
        libraryFolderError = nil
        writableBeforeFolderChange = canSave
        let copy: Task<Void, Error>?
        do {
            let kind = try LibraryFolderChoice.inspect(target, current: dataDirectory)
            guard copyCurrent ? kind == .empty : kind == .library else {
                throw MeetingError.message(
                    "Choose an empty folder to copy your library, or an existing library to open it.")
            }
            guard !copyCurrent || libraryWritable else {
                throw MeetingError.message("The current data folder is unavailable. Choose an existing library.")
            }
            if voiceLibrary.isLoaded { await voicePreparation.shutdown() }
            await quickSearch.shutdown()
            try LocalModelManager.shared.suspendForLibraryChange()
            writableBeforeFolderChange = canSave
            previousFolderPreference = folderPreferences.data
            guard await flushProfileNotes() else {
                throw MeetingError.message("Save profile notes before changing the data folder.")
            }
            canSave = false
            externalReloadGeneration = UUID()
            isCopyingLibrary = true
            guard await flushCanonicalWrites() else {
                throw MeetingError.message("Save changes before changing the data folder.")
            }
            try await notesStorage.flushAll()
            copiedLibraryFiles = 0
            await libraryMonitor?.stop()
            libraryMonitor = nil
            let source = dataDirectory
            if copyCurrent {
                let report: @Sendable (Int) -> Void = { [weak self] count in
                    guard let self else { return }
                    Task { @MainActor in self.copiedLibraryFiles = count }
                }
                copy = Task.detached(priority: .utility) {
                    try LibraryFolderChoice.copyLibrary(from: source, to: target, progress: report)
                }
            }
            else {
                copy = nil
            }
            try await withTaskCancellationHandler {
                try await copy?.value
                try Task.checkCancellation()
            } onCancel: {
                copy?.cancel()
            }
            folderPreferences.data = try JSONEncoder().encode(LibraryFolderPreference(url: target))
            pendingLibraryFolder = target
            isCopyingLibrary = false
        }
        catch {
            LocalModelManager.shared.resumeAfterLibraryChange()
            voicePreparation.reopenAfterShutdown()
            isCopyingLibrary = false
            canSave = writableBeforeFolderChange && !canonicalRecoveryRequired
            if libraryMonitor == nil && canSave { startLibraryMonitoring() }
            if !(error is CancellationError) { libraryFolderError = error.localizedDescription }
        }
    }

    func cancelLibraryFolderChange() {
        if isCopyingLibrary {
            libraryCopyTask?.cancel()
            return
        }
        guard pendingLibraryFolder != nil else { return }
        folderPreferences.data = previousFolderPreference
        pendingLibraryFolder = nil
        LocalModelManager.shared.resumeAfterLibraryChange()
        voicePreparation.reopenAfterShutdown()
        canSave = writableBeforeFolderChange && !canonicalRecoveryRequired
        if canSave { startLibraryMonitoring() }
    }

    private var canonicalTail: Task<Bool, Never>?
    private var canonicalPending = 0
    private var canonicalRecoveryRequired = false
    /// Meetings waiting to move to the Trash. Their list rows show progress.
    @Published var deletingMeetingIDs = Set<UUID>()
    var canonicalWriteHook: (@Sendable () throws -> Void)?

    func enqueueCanonical(_ operation: @escaping @MainActor () async -> Bool) async -> Bool {
        let previous = canonicalTail
        canonicalPending += 1
        let task = Task { @MainActor in
            _ = await previous?.value
            let result = canonicalRecoveryRequired ? false : await operation()
            canonicalPending -= 1
            return result
        }
        canonicalTail = task
        return await task.value
    }
    /// Canonical disk writes underway, with the meetings each one may rewrite. `nil` also covers
    /// stored meetings outside memory, which a person merge rewrites on disk.
    private var canonicalDiskWrites: [UUID: (meetings: Set<UUID>?, done: Task<Void, Never>)] = [:]
    /// Counts writes that can rewrite stored meetings, so a cold read can detect one that began under it.
    private(set) var storedMeetingRewriteSequence = 0

    func hasCanonicalDiskWrite(affecting id: UUID) -> Bool {
        canonicalDiskWrites.values.contains { $0.meetings?.contains(id) ?? true }
    }

    /// A cold read waits only for disk writes that can touch its meeting. Other meetings' writes
    /// cannot: a meeting stays in memory until its write commits.
    func awaitCanonicalDiskWrites(affecting id: UUID) async {
        var waited = Set<UUID>()
        while let (token, write) = canonicalDiskWrites.first(where: {
            !waited.contains($0.key) && ($0.value.meetings?.contains(id) ?? true)
        }) {
            waited.insert(token)
            await write.done.value
        }
    }

    func flushCanonicalWrites() async -> Bool {
        var succeeded = true
        while canonicalPending > 0 {
            let result = await canonicalTail?.value ?? true
            succeeded = result && succeeded
        }
        return succeeded
    }

    /// `save()` for an operation already inside `enqueueVoiceCanonical`, which
    /// must not enter the meeting queue again. Withdraws its staged voice change
    /// if the save does not complete.
    private func saveStagedVoiceChange(personMerge: PersonMerge? = nil) async -> Bool {
        guard canSave else {
            errorMessage = "Library is read-only because loading failed. Check the data folder before saving changes."
            voiceLibrary.cancelStagedChanges()
            return false
        }
        invalidateExternalMeetingReloads(
            ids: Set(meetings.filter { !lastSavedLibrary.meetings.contains($0) }.map(\.id)))
        let committed = await performCanonicalSave(personMerge: personMerge)
        if !committed { voiceLibrary.cancelStagedChanges() }
        return committed
    }

    @discardableResult private func save(personMerge: PersonMerge? = nil, meetingID: UUID? = nil) async -> Bool {
        guard canSave else {
            errorMessage = "Library is read-only because loading failed. Check the data folder before saving changes."
            return false
        }
        invalidateExternalMeetingReloads(
            ids: Set(meetings.filter { !lastSavedLibrary.meetings.contains($0) }.map(\.id)))
        return await enqueueCanonical {
            await self.performCanonicalSave(personMerge: personMerge, meetingID: meetingID)
        }
    }

    func performCanonicalSave(
        personMerge: PersonMerge? = nil, artifacts: [CanonicalMeetingArtifact] = [], meetingID: UUID? = nil,
        commitVoice: Bool = false,
        validateInputs: (@Sendable () throws -> Void)? = nil,
        audioReplacements: [CanonicalAudioReplacement] = []
    ) async -> Bool {
        guard !canonicalRecoveryRequired else { return false }
        for index in meetings.indices where meetingID == nil || meetings[index].id == meetingID {
            let previous = lastSavedLibrary.meetings.first { $0.id == meetings[index].id }
            if previous != meetings[index] {
                meetings[index] = MeetingSpeakerColors.assigning(meetings[index], previous: previous)
            }
        }
        let captured = LibrarySnapshot(
            meetings: meetings.filter { meetingID == nil || $0.id == meetingID }.map {
                notesStorage.applyingDraft(to: $0)
            },
            people: meetingID == nil ? people : lastSavedLibrary.people,
            tags: meetingID == nil ? tags : lastSavedLibrary.tags)
        var baseline = lastSavedLibrary
        if let meetingID { baseline.meetings = baseline.meetings.filter { $0.id == meetingID } }
        // Registered from the moment the snapshot is taken: a meeting read after this point but
        // before the write could miss a person merge that rewrites stored meetings.
        let diskWrite = UUID()
        let (diskWriteDone, finishDiskWrite) = AsyncStream<Void>.makeStream()
        let scope: Set<UUID>? =
            personMerge == nil
            ? Set(
                captured.meetings.map(\.id) + baseline.meetings.map(\.id) + artifacts.map(\.meetingID)
                    + audioReplacements.map(\.meetingID)) : nil
        if scope == nil { storedMeetingRewriteSequence += 1 }
        canonicalDiskWrites[diskWrite] = (scope, Task { for await _ in diskWriteDone {} })
        defer {
            canonicalDiskWrites.removeValue(forKey: diskWrite)
            finishDiskWrite.finish()
        }
        let revisions = externalMeetingRevisions
        let peopleRevision = peopleMutationRevision
        let tagsRevision = tagsMutationRevision
        let noteRevisions = Dictionary(
            uniqueKeysWithValues: captured.meetings.map { ($0.id, notesStorage.revision($0.id)) })
        let changed = captured.meetings.filter { !baseline.meetings.contains($0) }
        var voice: VoiceLibraryStore.CanonicalCommit?
        var result: CanonicalLibraryResult
        do {
            if meetingID == nil || commitVoice { voice = try voiceLibrary.beginCanonicalCommit() }
            if let meetingID {
                try await notesStorage.flush(meetingID)
            }
            else {
                try await notesStorage.flushAll()
            }
            for meeting in changed where notesStorage.saved[meeting.id] != meeting.notes {
                guard notesStorage.revision(meeting.id) == noteRevisions[meeting.id] else { continue }
                try await notesStorage.write(meeting.id, text: meeting.notes)
            }
            let command = CanonicalLibraryWrite(
                current: captured, previous: baseline, directory: dataDirectory,
                recordingID: recordingID, personMerge: personMerge, index: libraryIndex,
                indexIsBuilding: libraryDataStatus.isBuilding, voice: voice,
                artifacts: artifacts, reconcileMeetingID: meetingID, validateInputs: validateInputs,
                audioReplacements: audioReplacements)
            let hook = canonicalWriteHook
            result = await Task.detached(priority: .utility) {
                do { try hook?() }
                catch { return CanonicalLibraryResult(committed: false, error: error.localizedDescription) }
                return CanonicalLibraryWriter.write(command)
            }.value
        }
        catch { result = CanonicalLibraryResult(committed: false, error: error.localizedDescription) }
        voiceLibrary.finishCanonicalCommit(
            voice, state: result.voiceState, committed: result.committed,
            refreshFailed: result.voiceStateRefreshFailed || result.requiresRecovery)
        if result.requiresRecovery {
            canonicalRecoveryRequired = true
            canSave = false
            errorMessage = result.error
            return false
        }
        if result.committed {
            if !audioReplacements.isEmpty {
                voiceLibrary.invalidateReviewAudio()
                voiceLibrary.invalidateDecisionProjections(meetingIDs: Set(audioReplacements.map(\.meetingID)))
            }
            let committedMeetings = result.meetings
            for committed in committedMeetings {
                if let position = meetings.firstIndex(where: { $0.id == committed.id }),
                    let proposed = captured.meetings.first(where: { $0.id == committed.id })
                {
                    guard committed != proposed else { continue }
                    // Carry edits made while the worker ran into the committed snapshot.
                    if let merged = try? RecordingMeetingMerge.merge(
                        baseline: proposed, proposed: meetings[position], disk: committed,
                        preferProposedOnConflict: true)
                    {
                        meetings[position] = merged
                    }
                }
            }
            let loaded = Set(meetings.map(\.id))
            let changedIDs = Set(committedMeetings.filter { !baseline.meetings.contains($0) }.map(\.id))
            lastSavedLibrary.meetings =
                lastSavedLibrary.meetings.filter {
                    loaded.contains($0.id) && !changedIDs.contains($0.id)
                } + committedMeetings.filter { changedIDs.contains($0.id) && loaded.contains($0.id) }
            if captured.people != baseline.people { lastSavedLibrary.people = captured.people }
            if captured.tags != baseline.tags { lastSavedLibrary.tags = captured.tags }
            if let warning = result.warning { errorMessage = warning }
            if let error = result.indexError { libraryDataStatus.error = error }
            if !result.changedPaths.isEmpty {
                meetingIndexRevision = UUID()
                libraryMonitor?.process(.init(paths: result.changedPaths, requiresScan: false, eventID: 0))
            }
            refreshDirectoryIndex(previousPeople: baseline.people, previousTags: baseline.tags)
            if Set(baseline.tags.filter(\.isExcluded).map(\.id)) != excludedTagIDs {
                resetMeetingPages()
            }
            else {
                await refreshMeetingPagesAfterSave(previousIDs: [])
            }
            return true
        }
        if meetingID != nil {
            errorMessage = "Couldn’t save changes. " + (result.error ?? "Try again.")
            return false
        }
        // Roll back only values still owned by this command. Later edits remain dirty.
        let proposed = Dictionary(uniqueKeysWithValues: captured.meetings.map { ($0.id, $0) })
        let previous = Dictionary(uniqueKeysWithValues: baseline.meetings.map { ($0.id, $0) })
        meetings = meetings.compactMap { current in
            guard proposed[current.id] == current, revisions[current.id] == externalMeetingRevisions[current.id] else {
                return current
            }
            guard var old = previous[current.id] else { return nil }
            old.notes = notesStorage.pending[old.id] ?? notesStorage.saved[old.id] ?? old.notes
            return old
        }
        if peopleMutationRevision == peopleRevision { people = baseline.people }
        if tagsMutationRevision == tagsRevision { tags = baseline.tags }
        errorMessage = "Couldn’t save changes. " + (result.error ?? "Try again.")
        return false
    }
    /// Call when a persistence command is admitted, before it yields to its worker.
    func invalidateExternalMeetingReloads(ids: Set<UUID>) {
        let loaded = Set(meetings.map(\.id))
        for id in ids where loaded.contains(id) { externalMeetingRevisions[id] = UUID() }
        externalMeetingRevisions = externalMeetingRevisions.filter { loaded.contains($0.key) }
        externalEventRevisions = externalEventRevisions.filter { loaded.contains($0.key) }
    }

    func requestExternalLibraryReload(paths: [URL], rebuild: Bool) {
        let incoming = ExternalLibraryChangeBatch(paths: paths, root: dataDirectory, rebuild: rebuild)
        guard !incoming.changes.isEmpty else { return }
        if let ids = incoming.meetingIDs {
            for id in ids { meetingLoadRequests.removeValue(forKey: id) }
            for id in ids where meetings.contains(where: { $0.id == id }) { externalEventRevisions[id] = UUID() }
        }
        else {
            externalAncestorRevision = UUID()
            meetingLoadRequests.removeAll()
        }
        if pendingExternalChanges == nil {
            pendingExternalChanges = incoming
        }
        else {
            pendingExternalChanges?.formUnion(incoming)
        }
        guard externalReloadTask == nil else { return }
        externalReloadTask = Task { [weak self] in
            guard let self else { return }
            defer { externalReloadTask = nil }
            while let changes = pendingExternalChanges {
                pendingExternalChanges = nil
                guard !isChangingLibrary else { continue }
                let generation = externalReloadGeneration
                let completed = await reloadExternalLibraryDocuments(batch: changes)
                if !completed, !isChangingLibrary {
                    if pendingExternalChanges == nil {
                        pendingExternalChanges = changes
                    }
                    else {
                        pendingExternalChanges?.formUnion(changes)
                    }
                    do { try await Task.sleep(for: .milliseconds(100)) }
                    catch { return }
                }
                if completed, generation == externalReloadGeneration, !isChangingLibrary,
                    changes.changes.contains(.tasks)
                {
                    await reloadExternalManagedTasks()
                }
            }
        }
    }

    @discardableResult
    func reloadExternalLibraryDocuments(reloadCatalogs: Bool = true) async -> Bool {
        var batch = ExternalLibraryChangeBatch(root: dataDirectory, rebuild: true)
        batch.changes = reloadCatalogs ? [.meetings, .people, .tags] : [.meetings]
        return await reloadExternalLibraryDocuments(batch: batch)
    }

    private func canReloadExternalMeeting(_ meeting: Meeting) -> Bool {
        guard !notesStorage.hasUnsavedEdits(meeting.id),
            !backgroundJobs.contains(where: { $0.meetingID == meeting.id }), recordingID != meeting.id,
            let baseline = lastSavedLibrary.meetings.first(where: { $0.id == meeting.id })
        else { return false }
        var comparable = notesStorage.applyingDraft(to: meeting)
        if notesStorage.saved[meeting.id] == comparable.notes { comparable.notes = baseline.notes }
        return comparable == baseline
    }

    private func reloadExternalLibraryDocuments(batch: ExternalLibraryChangeBatch) async -> Bool {
        guard !isChangingLibrary else { return true }
        let root = dataDirectory
        let generation = externalReloadGeneration
        let ancestorRevision = externalAncestorRevision
        let eventRevisions = externalEventRevisions
        let originals = meetings.filter {
            batch.changes.contains(.meetings) && (batch.meetingIDs?.contains($0.id) ?? true)
                && canReloadExternalMeeting($0)
        }
        let revisions = externalMeetingRevisions
        let originalPeople = people
        let originalTags = tags
        let originalPeopleRevision = peopleMutationRevision
        let originalTagsRevision = tagsMutationRevision
        let originalNotes = notesStorage.saved
        let noteRevisions = Dictionary(uniqueKeysWithValues: originals.map { ($0.id, notesStorage.revision($0.id)) })
        let reader = externalMeetingReader
        let result = await Task.detached(priority: .utility) {
            let catalog: ExternalCatalogSnapshot?
            var catalogError: String?
            do { catalog = try ExternalCatalogSnapshot.read(changes: batch.changes, directory: root) }
            catch {
                catalogError = error.localizedDescription
                catalog = ExternalCatalogSnapshot(people: nil, tags: nil)
            }
            let snapshot = ExternalMeetingSnapshot.read(ids: Set(originals.map(\.id)), directory: root, reader: reader)
            return (catalog, snapshot, catalogError)
        }.value
        guard !Task.isCancelled, generation == externalReloadGeneration, root == dataDirectory, !isChangingLibrary
        else { return true }
        guard let catalogs = result.0, let snapshot = result.1 else { return false }
        if let error = result.2 ?? snapshot.errors.first, libraryDataStatus.error != error {
            libraryDataStatus.error = error
        }
        if let fresh = catalogs.people, peopleMutationRevision == originalPeopleRevision,
            people == originalPeople, lastSavedLibrary.people == originalPeople
        {
            if people != fresh { people = fresh }
            lastSavedLibrary.people = fresh
        }
        let previousExcluded = excludedTagIDs
        if let fresh = catalogs.tags, tagsMutationRevision == originalTagsRevision,
            tags == originalTags, lastSavedLibrary.tags == originalTags
        {
            if tags != fresh { tags = fresh }
            lastSavedLibrary.tags = fresh
        }
        for original in originals {
            let id = original.id
            guard ancestorRevision == externalAncestorRevision, eventRevisions[id] == externalEventRevisions[id],
                revisions[id] == externalMeetingRevisions[id],
                let position = meetings.firstIndex(where: { $0.id == id }), meetings[position] == original,
                canReloadExternalMeeting(original), notesStorage.saved[id] == originalNotes[id],
                notesStorage.revision(id) == noteRevisions[id]
            else { continue }
            if snapshot.removed.contains(id) {
                meetings.remove(at: position)
                lastSavedLibrary.meetings.removeAll { $0.id == id }
                notesStorage.saved.removeValue(forKey: id)
                archiveStatuses.removeValue(forKey: id)
            }
            else if let fresh = snapshot.meetings[id] {
                if meetings[position] != fresh { meetings[position] = fresh }
                if let saved = lastSavedLibrary.meetings.firstIndex(where: { $0.id == id }) {
                    lastSavedLibrary.meetings[saved] = fresh
                }
            }
        }
        if previousExcluded != excludedTagIDs {
            resetMeetingPages()
        }
        else {
            await refreshMeetingPagesAfterSave(previousIDs: [], quiet: true)
        }
        refreshMeetingPageAvailabilityAfterIndexCommit()
        return true
    }
    func evictLoadedMeetings(keeping id: UUID) {
        guard meetings.count > 24 else { return }
        let protected = Set(
            backgroundJobs.compactMap(\.meetingID) + [recordingID, id].compactMap { $0 }
                + Array(notesStorage.unsavedIDs))
        let candidates = meetings.filter { !protected.contains($0.id) && lastSavedLibrary.meetings.contains($0) }
        let ids = Set(candidates.prefix(meetings.count - 24).map(\.id))
        meetings.removeAll { ids.contains($0.id) }
        lastSavedLibrary.meetings.removeAll { ids.contains($0.id) }
        for id in ids { notesStorage.saved.removeValue(forKey: id) }
    }
    func rememberLoadedMeeting(_ meeting: Meeting) {
        lastSavedLibrary.meetings.append(meeting)
    }
    /// Preview uses this only after saving its synthetic fixtures.
    func clearLoadedMeetingCache() {
        guard recordingID == nil, backgroundJobs.isEmpty else { return }
        externalReloadGeneration = UUID()
        meetings = []
        lastSavedLibrary.meetings = []
    }
    /// Reads API keys at launch, after finishing Keychain moves left by the settings migration.
    /// Items this app created open without a prompt, as on every launch.
    private func loadCredentials() {
        if !settings.pendingCredentialMoves.isEmpty {
            do {
                try ProviderCredentialPersistence.move(
                    settings.pendingCredentialMoves, read: { try KeychainStore.get($0) },
                    write: { try KeychainStore.set($1, for: $0) }, remove: { try KeychainStore.delete($0) })
                var cleared = settings
                cleared.pendingCredentialMoves = []
                try ProviderCredentialPersistence.writeSettings(
                    JSONEncoder().encode(cleared), to: LibraryPaths(dataDirectory).settings)
                settings.pendingCredentialMoves = []
            }
            catch {
                errorMessage = "Couldn’t move saved API keys to their connections. \(error.localizedDescription)"
            }
        }
        var keys: [String: String] = [:]
        for account in ProviderCredentialPersistence.keys(in: settings).keys {
            do {
                let key = try KeychainStore.get(account) ?? ""
                keys[account] = key
                savedProviderKeys[account] = key
            }
            catch {
                unreadableProviderKeys.insert(account)
                errorMessage = error.localizedDescription
            }
        }
        ProviderCredentialPersistence.apply(keys, to: &settings)
    }

    @discardableResult func saveSettings() -> Bool {
        guard canSave else {
            errorMessage = "Restore the local library before changing settings."
            return false
        }
        do {
            let settingsData = try JSONEncoder().encode(settings)
            let persist = {
                try ProviderCredentialPersistence.writeSettings(
                    settingsData, to: LibraryPaths(self.dataDirectory).settings)
            }
            if usesKeychain {
                // Read failed credentials before changing any item, including keys
                // belonging to connections removed from the draft settings.
                var previous = savedProviderKeys
                for account in unreadableProviderKeys {
                    previous[account] = try KeychainStore.get(account) ?? ""
                }
                var next = ProviderCredentialPersistence.keys(in: settings)
                for (account, value) in next where unreadableProviderKeys.contains(account) && value.isEmpty {
                    next[account] = previous[account]
                }
                try ProviderCredentialPersistence.save(
                    previous: previous, next: next,
                    write: { try KeychainStore.set($1, for: $0) },
                    remove: { try KeychainStore.delete($0) }, persistSettings: persist)
                savedProviderKeys = next
                unreadableProviderKeys.removeAll()
                ProviderCredentialPersistence.apply(next, to: &settings)
            }
            else {
                try persist()
            }
        }
        catch {
            errorMessage = error.localizedDescription
            return false
        }
        ProviderHealthStore.shared.invalidateChangedConfiguration(settings: settings)
        AgentAPIMemory.shared.seed(settings.detectedModelAPIs)
        searchConfigurationChanged()
        let policy =
            settings.providers.first { $0.id == settings.defaultProviders.diarization }?.voiceMatchingPolicy ?? .default
        if policy != savedVoiceMatchingPolicy {
            savedVoiceMatchingPolicy = policy
            // Reuse captured embeddings. Reject an old-policy result before the
            // coalesced suggestion refresh gets its next main-actor turn.
            voiceLibrary.invalidateMatchingPolicy(policy)
            scheduleVoiceAssignmentRefresh(meetingIDs: [], recomputeSuggestions: true)
        }
        return true
    }
    func insertImportedMeeting(_ meeting: Meeting) async throws {
        guard canSave else { throw MeetingError.message("The library is read-only because loading failed.") }
        meetings.insert(meeting, at: 0)
        guard await save() else { throw MeetingError.message(errorMessage ?? "Could not save imported meeting.") }
        latestCreatedMeetingID = meeting.id
    }
    @discardableResult func createMeeting(title: String = "Untitled Meeting", language: String? = nil) async -> UUID {
        guard canSave else { return UUID() }
        let meeting = Meeting(title: title, language: language ?? settings.effectiveDefaultLanguage)
        do {
            _ = try MeetingFolderLocation.newFolder(id: meeting.id, date: meeting.createdAt, directory: dataDirectory)
        }
        catch {
            errorMessage = error.localizedDescription
            return meeting.id
        }
        meetings.insert(meeting, at: 0)
        if await save() { latestCreatedMeetingID = meeting.id }
        return meeting.id
    }
    @discardableResult
    func assignTranscriptPassage(meetingID: UUID, rowID: UUID, personID: UUID?, restore: Bool = false) async -> Bool {
        guard await ensureMeetingLoaded(id: meetingID) else { return false }
        let library = voiceLibrary
        return await enqueueCanonical { [self] in
            guard libraryWritable, voiceLibrary === library, !deletingMeetingIDs.contains(meetingID),
                let index = meetings.firstIndex(where: { $0.id == meetingID }),
                let updated = TranscriptPassageAssignment.applying(
                    to: meetings[index], rowID: rowID, personID: personID,
                    people: Set(people.map(\.id)), restore: restore)
            else { return false }
            meetings[index] = updated
            invalidateExternalMeetingReloads(ids: [meetingID])
            return await performCanonicalSave()
        }
    }

    @discardableResult func updateMeeting(_ meeting: Meeting) async -> Bool {
        _ = await ensureMeetingLoaded(id: meeting.id)
        guard canSave, !deletingMeetingIDs.contains(meeting.id),
            let index = meetings.firstIndex(where: { $0.id == meeting.id })
        else { return false }
        let languageChanged = meetings[index].language != meeting.language
        let editedDuringRecording = recordingID == meeting.id
        let recordingSession = lastStartedRecordingID
        meetings[index] = meeting
        guard await save() else { return false }
        if languageChanged, editedDuringRecording, lastStartedRecordingID == recordingSession,
            self.meeting(id: meeting.id)?.language == meeting.language
        {
            rememberRecordingLanguage(meeting.language)
        }
        return true
    }
    func commitSourcePlaceholderRecovery(
        _ sources: [UUID: LiveAudioSource], expected snapshot: Meeting, generation: UUID
    ) async -> Bool {
        await enqueueCanonical { [self] in
            guard libraryWritable, generation == externalReloadGeneration, !isChangingLibrary,
                recordingID != snapshot.id, !deletingMeetingIDs.contains(snapshot.id),
                let index = meetings.firstIndex(where: { $0.id == snapshot.id }),
                meetings[index].liveTranscriptAdopted,
                meetings[index].transcriptSource == snapshot.transcriptSource,
                meetings[index].transcript == snapshot.transcript,
                LiveSourcePlaceholderRecovery.matchingSpeakerMetadata(meetings[index].speakers, snapshot.speakers)
            else { return false }
            // Merge into the current meeting to preserve unrelated edits made while waiting.
            var updated = meetings[index]
            for speakerIndex in updated.speakers.indices {
                let speaker = updated.speakers[speakerIndex]
                if speaker.sourcePlaceholder == nil, let source = sources[speaker.id] {
                    updated.speakers[speakerIndex].sourcePlaceholder = source
                }
            }
            guard updated.speakers != meetings[index].speakers else { return true }
            meetings[index] = updated
            invalidateExternalMeetingReloads(ids: [snapshot.id])
            return await performCanonicalSave()
        }
    }

    func hasCommittedTaskReceipt(_ task: ManagedTaskRecord) -> Bool {
        if task.kind == .summary,
            (try? hasCompletedSummary(taskID: task.id, meetingID: task.meetingID)) == true
        {
            return true
        }
        return lastSavedLibrary.meetings.first { $0.id == task.meetingID }?
            .completedTaskIDs[task.kind.rawValue] == task.id
    }

    @discardableResult func deleteMeeting(id: UUID) async -> Bool {
        await voiceLibrary.awaitLoaded()
        guard canSave else { return false }
        guard
            !voiceLibrary.jobs.contains(where: { job in
                (job.state == .running || job.state == .queued)
                    && (job.discoveryInputs.contains { $0.meetingID == id }
                        || job.exampleIDs.contains(where: { sampleID in
                            voiceLibrary.examples.contains { $0.id == sampleID && $0.meetingID == id }
                        }))
            })
        else {
            errorMessage = "Pause voice preparation before deleting this meeting."
            return false
        }
        guard recordingID != id else {
            errorMessage = "Stop recording before deleting this meeting."
            return false
        }
        guard !backgroundJobs.contains(where: { $0.meetingID == id }) else {
            errorMessage = "Wait for this meeting’s background tasks to finish before deleting it."
            return false
        }
        guard deletingMeetingIDs.insert(id).inserted else { return false }
        meetingLoadRequests.removeValue(forKey: id)
        invalidateExternalMeetingReloads(ids: [id])
        defer { deletingMeetingIDs.remove(id) }
        let deleted = await enqueueCanonical {
            guard self.notesStorage.reserveDeletion(id) else { return false }
            defer { self.notesStorage.releaseDeletion(id) }
            do {
                try await self.notesStorage.flush(id)
                let root = self.dataDirectory
                let index = self.libraryIndex
                let indexError = try await Task.detached(priority: .utility) {
                    let folder = try MeetingFolderLocation.resolve(id: id, directory: root)
                    if FileManager.default.fileExists(atPath: folder.path) {
                        _ = try FileManager.default.trashItem(at: folder, resultingItemURL: nil)
                    }
                    do {
                        try index?.remove(id: id)
                        return Optional<String>.none
                    }
                    catch { return error.localizedDescription }
                }.value
                self.voiceLibrary.invalidateReviewAudio()
                self.meetings.removeAll { $0.id == id }
                self.lastSavedLibrary.meetings.removeAll { $0.id == id }
                self.meetingCatalog.removeAll { $0.id == id }
                self.visibleMeetingIDs.removeAll { $0 == id }
                self.quickSearch.scheduleRemoval(id)
                do { try await self.notesStorage.discard(id) }
                catch {
                    self.errorMessage =
                        "The meeting was moved to Trash, but its notes state couldn’t be cleared. "
                        + error.localizedDescription
                }
                if let indexError {
                    self.libraryDataStatus.error =
                        "The meeting was moved to Trash, but its index couldn’t be updated. " + indexError
                }
                self.meetingIndexRevision = UUID()
                await self.refreshMeetingPagesAfterSave(previousIDs: [])
                return true
            }
            catch {
                self.errorMessage = error.localizedDescription
                return false
            }
        }
        if deleted { await cancelTasksForDeletedMeeting(id) }
        deletingMeetingIDs.remove(id)
        await managedTaskCommands.run { await self.startManagedTasks() }
        return deleted
    }
    @discardableResult func addPerson(name: String) async -> UUID {
        guard canSave else { return UUID() }
        let person = Person(name: name)
        people.append(person)
        await save()
        return person.id
    }
    func updatePerson(_ person: Person) async {
        guard canSave else { return }
        if let i = people.firstIndex(where: { $0.id == person.id }) {
            people[i] = person
            await save()
        }
    }
    var canMergePeople: Bool {
        canSave && canonicalPending == 0 && canChangeLibraryFolder && !libraryDataStatus.isBuilding
            && !indexNeedsInitialRebuild
            && libraryIndex != nil
    }

    @discardableResult
    func mergePerson(id: UUID, into targetID: UUID) async -> Bool {
        await mergePeople(ids: [id, targetID], into: targetID)
    }

    @discardableResult
    func mergePeople(ids: Set<UUID>, into targetID: UUID) async -> Bool {
        guard await voiceLibrary.awaitReady() else {
            errorMessage = voiceLibrary.errorMessage
            return false
        }
        guard canMergePeople else {
            errorMessage = "Wait for recording, processing, and indexing to finish before merging people."
            return false
        }
        guard ids.count > 1, ids.contains(targetID), ids.isSubset(of: Set(people.map(\.id))) else {
            errorMessage = "Select at least two people and choose one to keep."
            return false
        }
        let sourceIDs = ids.subtracting([targetID])
        let merge = PersonMerge(sourceIDs: sourceIDs, targetID: targetID)
        // Staged voice changes are saved by this command's own canonical save.
        return await enqueueVoiceCanonical { [self] in
            guard ids.isSubset(of: Set(people.map(\.id))),
                let targetIndex = people.firstIndex(where: { $0.id == targetID })
            else { return false }
            let sources = people.filter { sourceIDs.contains($0.id) }.sorted { $0.id.uuidString < $1.id.uuidString }
            guard voiceLibrary.mergePeople(ids: sourceIDs, into: targetID, staged: true) else {
                errorMessage = voiceLibrary.errorMessage ?? "Couldn’t update voice samples."
                return false
            }
            for source in sources { people[targetIndex] = PersonMerge.combining(source, into: people[targetIndex]) }
            people.removeAll { sourceIDs.contains($0.id) }
            for index in meetings.indices { merge.apply(to: &meetings[index]) }
            return await saveStagedVoiceChange(personMerge: merge)
        }
    }

    func deletePerson(id: UUID) async {
        guard await voiceLibrary.awaitReady() else {
            errorMessage = voiceLibrary.errorMessage
            return
        }
        guard await flushCanonicalWrites() else { return }
        guard canSave, await removeRelationships(personID: id) else { return }
        _ = await enqueueVoiceCanonical { [self] in
            guard voiceLibrary.removePerson(id: id, staged: true) else {
                errorMessage = voiceLibrary.errorMessage
                return false
            }
            people.removeAll { $0.id == id }
            return await saveStagedVoiceChange()
        }
    }
    private func removeRelationships(personID: UUID? = nil, tagID: UUID? = nil) async -> Bool {
        guard !indexNeedsInitialRebuild else {
            errorMessage = "Wait for the initial index build before deleting people or tags."
            return false
        }
        do {
            var cursor: MeetingListEntry?
            while true {
                let indexed = try libraryIndex?.page(after: cursor, limit: 20, personID: personID, tagID: tagID) ?? []
                var candidates = Dictionary(uniqueKeysWithValues: indexed.map { ($0.id, $0) })
                for meeting in meetings {
                    let entry = MeetingListEntry(meeting)
                    guard cursor.map({ MeetingListEntry.newestFirst($0, entry) }) ?? true else { continue }
                    let matches =
                        personID.map { entry.effectiveAssociatedPersonIDs.contains($0) } ?? tagID.map {
                            entry.tagIDs.contains($0)
                        }
                        ?? false
                    if matches {
                        candidates[entry.id] = entry
                    }
                    else {
                        candidates.removeValue(forKey: entry.id)
                    }
                }
                let page = Array(candidates.values.sorted(by: MeetingListEntry.newestFirst).prefix(20))
                if page.isEmpty {
                    if let last = indexed.last {
                        cursor = last
                        continue
                    }
                    return true
                }
                for entry in page {
                    guard await ensureMeetingLoaded(id: entry.id),
                        let position = meetings.firstIndex(where: { $0.id == entry.id })
                    else { return false }
                    if let personID {
                        meetings[position].personIDs.removeAll { $0 == personID }
                        for speaker in meetings[position].speakers.indices
                        where meetings[position].speakers[speaker].personID == personID {
                            meetings[position].speakers[speaker].personID = nil
                            meetings[position].speakers[speaker].confidence = nil
                            meetings[position].speakers[speaker].confirmed = false
                        }
                    }
                    if let tagID { meetings[position].tagIDs.removeAll { $0 == tagID } }
                }
                guard await save() else { return false }
                cursor = page.last
            }
        }
        catch {
            errorMessage = error.localizedDescription
            return false
        }
    }
    @discardableResult func addTag(name: String, color: String = "blue") async -> UUID {
        guard canSave else { return UUID() }
        let tag = MeetingTag(name: name, color: color)
        tags.append(tag)
        await save()
        return tag.id
    }
    var excludedTagIDs: Set<UUID> { Set(tags.filter(\.isExcluded).map(\.id)) }
    var listedPeople: [Person] {
        let excluded = excludedTagIDs
        return people.filter { excluded.isDisjoint(with: $0.tagIDs) }
    }
    func updateTag(_ tag: MeetingTag) async {
        guard canSave else { return }
        if let i = tags.firstIndex(where: { $0.id == tag.id }) {
            tags[i] = tag
            await save()
        }
    }
    func deleteTag(id: UUID) async {
        guard canSave, await removeRelationships(tagID: id) else { return }
        tags.removeAll { $0.id == id }
        for index in people.indices { people[index].tagIDs.removeAll { $0 == id } }
        await save()
    }
    func directory(for id: UUID) -> URL { MeetingFolderStorage.folder(id: id, directory: dataDirectory) }
    func audioURLs(for meeting: Meeting) -> [URL] {
        meeting.audioFiles.filter { URL(fileURLWithPath: $0).lastPathComponent == $0 && $0 != "." && $0 != ".." }.map {
            directory(for: meeting.id).appendingPathComponent($0)
        }.filter { FileManager.default.fileExists(atPath: $0.path) }
    }
    func audioURL(for meeting: Meeting) -> URL? { audioURLs(for: meeting).first }

    func startRecording(
        title: String? = nil, language: String? = nil, microphoneEnabled: Bool? = nil, systemEnabled: Bool? = nil,
        format: RecordingFormat? = nil
    ) async {
        guard !UIPreview.enabled else {
            errorMessage = "Recording is disabled in UI Preview."
            return
        }
        guard canStartRecording else { return }
        let microphone = microphoneEnabled ?? settings.captureMicrophone
        let systemAudio = systemEnabled ?? settings.captureSystemAudio
        isStartingRecording = true
        defer {
            isStartingRecording = false
            if let reason = pendingRecordingAutoStop {
                pendingRecordingAutoStop = nil
                if recordingID != nil { Task { await self.performAutomaticStop(reason) } }
            }
            if recordingID == nil {
                resumeSearchIndexingAfterRecording()
                if voiceLibrary.isLoaded, !isPreparingToQuit, !isChangingLibrary {
                    voicePreparation.resumeAfterRecording(directory: directory(for:))
                }
            }
        }
        await suspendSearchIndexingForRecording()
        await recordingStartHook?()
        if voiceLibrary.isLoaded { voicePreparation.suspendForRecording() }
        recordingMeter.reset(
            RecordingLevels(
                microphone: RecordingSourceLevel(enabled: microphone),
                system: RecordingSourceLevel(enabled: systemAudio)))
        recordingPermissionNeeded = nil
        captureTransition = true
        activeRecordingFormat = format ?? settings.recordingFormat
        let suppliedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let meeting = Meeting(
            title: suppliedTitle.isEmpty ? Date().formatted(date: .abbreviated, time: .shortened) : suppliedTitle,
            language: language ?? settings.effectiveDefaultLanguage)
        do {
            let folder = try MeetingFolderLocation.newFolder(
                id: meeting.id, date: meeting.createdAt, directory: dataDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let capture = AudioCapture()
            let liveSink = LiveAudioSink()
            let liveSources: [LiveAudioSource] = [microphone ? .microphone : nil, systemAudio ? .system : nil]
                .compactMap { $0 }
            let liveEnabled = settings.liveTranscriptionEnabled
            let liveQueues =
                liveEnabled
                ? Dictionary(
                    uniqueKeysWithValues: liveSources.map { ($0, LiveAudioQueue(bufferDuringPreparation: true)) })
                : [:]
            liveSink.replace(liveQueues)
            var transferredLiveQueues = false
            defer {
                if !transferredLiveQueues {
                    for queue in liveQueues.values { queue.discard() }
                }
            }
            capture.liveAudioSink = liveSink
            capture.onLevels = { [weak self] levels, delivered in
                Task { @MainActor in
                    defer { delivered() }
                    if let self, self.recordingID == meeting.id && !self.isFinalizingRecording {
                        // A meter snapshot queued before a click must not undo
                        // the source state already applied to the writer.
                        var current = levels
                        current.microphone.muted = self.recordingMeter.levels.microphone.muted
                        current.system.muted = self.recordingMeter.levels.system.muted
                        self.recordingMeter.deliver(current)
                    }
                }
            }
            capture.onHealth = { [weak self] message in
                Task { @MainActor in if self?.recordingID == meeting.id { self?.captureHealth = message } }
            }
            capture.onFailure = { [weak self] error in
                Task { @MainActor in
                    guard let self else { return }
                    while self.captureTransition { try? await Task.sleep(nanoseconds: 100_000_000) }
                    guard self.recordingID == meeting.id else { return }
                    self.errorMessage = error.localizedDescription
                    await self.stopRecording(transcribeAfter: false)
                }
            }
            let files = try await capture.start(
                directory: directory(for: meeting.id), microphoneEnabled: microphone,
                systemEnabled: systemAudio,
                voiceProcessing: settings.automaticVoiceProcessing ? .automatic : .off,
                microphoneDevice: settings.microphoneDevice, format: activeRecordingFormat)
            var recorded = meeting
            recorded.audioFiles = files
            recorded.recordingProfile = capture.profile
            meetings.insert(recorded, at: 0)
            guard await save(meetingID: meeting.id) else {
                meetings.removeAll { $0.id == meeting.id }
                try? await capture.stop()
                throw MeetingError.message(errorMessage ?? "Could not save recording metadata.")
            }
            latestCreatedMeetingID = meeting.id
            recorder = capture
            recordingID = meeting.id
            lastStartedRecordingID = meeting.id
            recordingStartedAt = Date()
            rememberRecordingLanguage(meeting.language)
            liveTranscript.begin(
                meetingID: meeting.id, language: meeting.language, directory: directory(for: meeting.id),
                sources: liveSources,
                sink: liveSink, enabled: liveEnabled,
                people: { [weak self] in self?.people ?? [] },
                favorAccuracy: { [weak self] in self?.settings.thisMac.favorAccuracy ?? false },
                preparedQueues: liveQueues.isEmpty ? nil : liveQueues)
            transferredLiveQueues = true
            captureHealth = [
                microphone
                    ? (capture.profile.microphoneVoiceProcessing
                        ? "Microphone: Apple voice processing" : "Microphone: unprocessed") : nil,
                systemAudio ? "System audio: separate track" : nil,
            ].compactMap { $0 }.joined(separator: " · ")
        }
        catch {
            if error is CancellationError {
                // Cancelling is deliberate, so it needs no notice.
            }
            else if let permission = RecordingPermissions.permission(for: error) {
                recordingPermissionNeeded = permission
            }
            else {
                errorMessage = error.localizedDescription
            }
        }
        captureTransition = false
    }
    func rememberRecordingLanguage(_ language: String) {
        guard settings.lastRecordingLanguage != language else { return }
        settings.lastRecordingLanguage = language
        if !saveSettings() {
            errorMessage = "Couldn’t save the recording language preference. " + (errorMessage ?? "")
        }
    }

    /// The live Voice Processing switch; explicit for the rest of the recording.
    func setRecordingVoiceProcessing(_ enabled: Bool) { recorder?.setVoiceProcessing(enabled) }
    func toggleRecordingMute(microphone: Bool) {
        guard recordingID != nil, !isFinalizingRecording, recorder != nil || UIPreview.enabled else { return }
        var levels = recordingMeter.levels
        let source = microphone ? levels.microphone : levels.system
        guard source.enabled else { return }
        recorder?.setMuted(!source.muted, microphone: microphone)
        if microphone {
            levels.microphone.muted.toggle()
        }
        else {
            levels.system.muted.toggle()
        }
        recordingMeter.deliver(levels)
    }
    func stopRecording(transcribeAfter: Bool = true) async {
        guard let id = recordingID else { return }
        do { try await notesStorage.flush(id) }
        catch { errorMessage = "Couldn’t save meeting notes. " + error.localizedDescription }
        guard !captureTransition else { return }
        captureTransition = true
        isFinalizingRecording = true
        let pipelineTaskID = await admitRecordingPipeline(id: id, transcribeAfter: transcribeAfter)
        let reportsFinalization = beginJob(.recordingFinalization, .meeting(id), progress: "Finishing audio capture…")
        defer { if reportsFinalization { endJob(.recordingFinalization, .meeting(id)) } }
        let duration = recordingDuration
        var stopFailed = false
        do { try await recorder?.stop() }
        catch {
            // An empty source is not a failed recording; its message names the
            // source and says which track was saved.
            errorMessage =
                (error as? CaptureSourceError)?.isNoAudio == true
                ? error.localizedDescription
                : "Couldn’t finish the recording. Audio captured before the problem is kept in this meeting. \(error.localizedDescription)"
            stopFailed = true
        }
        if !stopFailed, let meeting = meeting(id: id) {
            for name in meeting.audioFiles {
                do {
                    let folder = directory(for: id)
                    try DataEventJournal.fileSaved(
                        folder.appendingPathComponent(name), action: .modified, directory: folder)
                }
                catch {
                    errorMessage =
                        "Audio was saved, but its data event couldn’t be saved. \(error.localizedDescription)"
                }
            }
        }
        setJobProgress(.recordingFinalization, .meeting(id), "Finishing live transcription…")
        await liveTranscript.finish()
        let profile = recorder?.profile
        recorder = nil
        captureHealth = ""
        if let index = meetings.firstIndex(where: { $0.id == id }) {
            meetings[index].duration = duration
            meetings[index].recordingProfile = profile
            setJobProgress(.recordingFinalization, .meeting(id), "Saving recording…")
            if !(await saveRecordingFinalization(id: id)) { stopFailed = true }
        }
        if !stopFailed && activeRecordingFormat == .m4a {
            setJobProgress(.recordingFinalization, .meeting(id), "Converting recorded audio…")
            do { try await finalizeRecordingAudio(id: id, format: activeRecordingFormat) }
            catch {
                errorMessage =
                    "Couldn’t convert the recording to \(activeRecordingFormat.rawValue.uppercased()). The original WAV audio is kept in this meeting. \(error.localizedDescription)"
                stopFailed = true
            }
        }
        let finalizedLive = liveTranscript.draft.flatMap { $0.meetingID == id ? $0 : nil }
        if let finalizedLive, finalizedLive.hasUsableText {
            // Existing edited text may legitimately prevent live adoption. Audio
            // processing can still use the saved recording in that case.
            _ = await adoptLiveTranscript(finalizedLive)
        }
        recordingID = nil
        recordingStartedAt = nil
        recordingMeter.reset()
        if let pipelineTaskID {
            await finishRecordingPipelineAdmission(taskID: pipelineTaskID, meetingID: id, saved: !stopFailed)
        }
        captureTransition = false
        isFinalizingRecording = false
        quickSearch.deferredRecordingChanges = false
        scheduleSearchIndexing()
        resumeSearchIndexingAfterRecording()
        if voiceLibrary.isLoaded, !isPreparingToQuit, !isChangingLibrary {
            voicePreparation.resumeAfterRecording(directory: directory(for:))
        }
    }
    /// Stop & Save for a screen lock or sleep, when its setting is on. A recording that is
    /// still starting stops once it starts; one already finishing is left alone. Sleep
    /// suspends the app mid-stop at worst: written audio stays in its files, and the stop
    /// continues on wake.
    func stopRecordingAutomatically(_ reason: RecordingAutoStopReason) async {
        let enabled =
            switch reason {
            case .screenLocked: settings.stopRecordingOnScreenLock
            case .systemSleep: settings.stopRecordingOnSleep
            }
        guard enabled, !isPreparingToQuit else { return }
        if isStartingRecording {
            // The start owns the outcome: it stops a recording it creates, or drops this.
            // A start waiting on a permission prompt ends without a recording.
            if pendingRecordingAutoStop == nil { pendingRecordingAutoStop = reason }
            RecordingPermissions.cancelPendingStart()
            return
        }
        await performAutomaticStop(reason)
    }
    private func performAutomaticStop(_ reason: RecordingAutoStopReason) async {
        guard recordingAutoStop == nil, recordingID != nil, !isFinalizingRecording, !captureTransition else { return }
        recordingAutoStop = reason
        defer { recordingAutoStop = nil }
        await stopRecording()
        // The notice leads; a problem saving the recording follows as the alert's detail.
        errorMessage = [reason.message, errorMessage].compactMap { $0 }.joined(separator: " ")
    }
    func finalizeRecordingAudio(id: UUID, format: RecordingFormat) async throws {
        guard canSave, format != .wav else { return }
        guard await ensureMeetingLoaded(id: id) else {
            throw MeetingError.message("Couldn’t load the recording to finish its audio files.")
        }
        guard let meeting = self.meeting(id: id) else { return }
        let originals = audioURLs(for: meeting)
        guard !originals.isEmpty, originals.count == meeting.audioFiles.count else {
            throw MeetingError.message("A recorded audio file is missing.")
        }
        if originals.allSatisfy({ $0.pathExtension.lowercased() == format.rawValue }) { return }
        guard originals.allSatisfy({ $0.pathExtension.lowercased() == "wav" }) else {
            throw MeetingError.message("Recording conversion requires WAV source tracks.")
        }
        var encoded: [URL] = []
        do {
            for source in originals {
                let destination = source.deletingPathExtension().appendingPathExtension(format.rawValue)
                try await RecordingEncoder.encode(source: source, destination: destination, format: format)
                encoded.append(destination)
            }
            guard let index = meetings.firstIndex(where: { $0.id == id }) else {
                throw MeetingError.message("The recording no longer exists.")
            }
            meetings[index].audioFiles = encoded.map(\.lastPathComponent)
            if var profile = meetings[index].recordingProfile {
                for i in profile.tracks.indices {
                    if let sourceIndex = originals.firstIndex(where: {
                        $0.lastPathComponent == profile.tracks[i].filename
                    }) {
                        profile.tracks[i].filename = encoded[sourceIndex].lastPathComponent
                    }
                }
                meetings[index].recordingProfile = profile
            }
            guard await save(meetingID: id) else {
                throw MeetingError.message(errorMessage ?? "Could not save compressed recording metadata.")
            }
        }
        catch {
            if let index = meetings.firstIndex(where: { $0.id == id }) {
                meetings[index].audioFiles = meeting.audioFiles
                meetings[index].recordingProfile = meeting.recordingProfile
            }
            for file in encoded { try? FileManager.default.removeItem(at: file) }
            throw error
        }
        // Remove only this capture's PCM spools, after durable metadata points to
        // every finalized compressed track. Failed conversion leaves WAV recoverable.
        for file in originals { try? FileManager.default.removeItem(at: file) }
    }
    @discardableResult func finalizeForQuit() async -> Bool {
        isPreparingToQuit = true
        if voiceLibrary.isLoaded { await voicePreparation.shutdown() }
        await quickSearch.shutdown()
        libraryCopyTask?.cancel()
        await libraryCopyTask?.value
        RecordingPermissions.cancelPendingStart()
        while captureTransition { try? await Task.sleep(nanoseconds: 100_000_000) }
        await stopRecording(transcribeAfter: false)
        guard await prepareManagedTasksForQuit() else {
            isPreparingToQuit = false
            voicePreparation.reopenAfterShutdown()
            errorMessage = managedTaskShutdownError ?? "Couldn’t save task progress before quitting. Try again."
            await recoverUnfinishedManagedTasks()
            return false
        }
        await flushVoiceAssignmentRefresh()
        let profileNotesSaved = await flushProfileNotes()
        let wasWritable = canSave
        canSave = false
        let saved = await flushCanonicalWrites()
        // A deletion that waited behind those writes schedules its search-index cleanup only
        // now, after Quick Search shut down; wait for it so quitting leaves no stale rows.
        await quickSearch.awaitRemovals()
        let notesSaved: Bool
        do {
            try await notesStorage.flushAll()
            notesSaved = true
        }
        catch {
            errorMessage = "Couldn’t save meeting notes before quitting. \(error.localizedDescription)"
            notesSaved = false
        }
        if !saved || !notesSaved || !profileNotesSaved {
            canSave = wasWritable && !canonicalRecoveryRequired
            isPreparingToQuit = false
            voicePreparation.reopenAfterShutdown()
            await recoverUnfinishedManagedTasks()
        }
        return notesSaved && saved && profileNotesSaved
    }
    /// A list drop creates one meeting per file; a detail drop appends aligned
    /// tracks to one meeting. Commit metadata once, or remove all new copies.
    @discardableResult func importAudioFiles(_ urls: [URL], into target: UUID? = nil) async throws -> [UUID] {
        guard canSave else { throw MeetingError.message("The library is read-only because loading failed.") }
        guard !isStartingRecording, !isFinalizingRecording, recordingID == nil else {
            throw MeetingError.message("Stop the recording before importing audio.")
        }
        guard !isImportingAudio else {
            throw MeetingError.message("Wait for the current import to finish before importing more audio.")
        }
        guard !urls.isEmpty else { return [] }
        if let target {
            guard await ensureMeetingLoaded(id: target) else {
                throw MeetingError.message("Couldn’t load the meeting to import audio.")
            }
            guard let meeting = self.meeting(id: target) else {
                throw MeetingError.message("This meeting no longer exists.")
            }
            guard meeting.transcriptionAttempt == nil, !isJobRunning(.transcription, .meeting(target)) else {
                throw MeetingError.message(
                    "Resume and finish this meeting’s pending transcription before adding tracks.")
            }
            guard !isJobRunning(.archive, .meeting(target)) else {
                throw MeetingError.message("Wait for this meeting’s archive to finish before adding tracks.")
            }
        }
        let scope: BackgroundJob.Scope = target.map { .meeting($0) } ?? .library
        guard beginJob(.importAudio, scope, progress: "Importing audio…") else { return [] }
        defer { endJob(.importAudio, scope) }
        var copied: [URL] = []
        var importMarkers: [URL] = []
        defer { for marker in importMarkers { try? FileManager.default.removeItem(at: marker) } }
        var newFolders: [URL] = []
        var additions: [(id: UUID, title: String, file: String, duration: Double, createdAt: Date)] = []
        do {
            for (position, source) in urls.enumerated() {
                setJobProgress(
                    .importAudio, scope, "Importing audio \(position + 1) of \(urls.count)…",
                    details: TaskProgress(
                        phase: "Importing audio", completed: Double(position),
                        total: Double(urls.count), unit: "files"))
                try Task.checkCancellation()
                let ext = source.pathExtension.lowercased()
                guard source.isFileURL,
                    ["opus", "ogg", "wav", "m4a", "mp3", "mp4", "aiff", "aif", "caf", "flac", "aac", "mov"].contains(
                        ext)
                else {
                    throw MeetingError.message("Choose a supported audio or video file: \(source.lastPathComponent).")
                }
                let access = source.startAccessingSecurityScopedResource()
                defer { if access { source.stopAccessingSecurityScopedResource() } }
                guard try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    throw MeetingError.message("Choose a file, not a folder: \(source.lastPathComponent).")
                }
                let id = target ?? MeetingIdentity.newID()
                let createdAt = Date()
                let folder =
                    target != nil
                    ? directory(for: id)
                    : try MeetingFolderLocation.newFolder(id: id, date: createdAt, directory: dataDirectory)
                if !FileManager.default.fileExists(atPath: folder.path) {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    newFolders.append(folder)
                }
                let marker = folder.appendingPathComponent(".app-import")
                if !importMarkers.contains(marker) {
                    try Data().write(to: marker, options: .atomic)
                    importMarkers.append(marker)
                }
                let base = source.deletingPathExtension().lastPathComponent
                let filenameBase = base.replacingOccurrences(of: "..", with: "_")
                var destination = folder.appendingPathComponent(filenameBase).appendingPathExtension(ext)
                var suffix = 2
                while FileManager.default.fileExists(atPath: destination.path) {
                    destination = folder.appendingPathComponent("\(filenameBase)-\(suffix)").appendingPathExtension(ext)
                    suffix += 1
                }
                let copyTo = destination
                copied.append(destination)
                try await Task.detached(priority: .userInitiated) {
                    try FileManager.default.copyItem(at: source, to: copyTo)
                }.value
                let duration: Double
                if ["opus", "ogg"].contains(ext) {
                    duration = try await AudioPlaybackPreparation.opusMetadata(destination).duration
                }
                else {
                    let asset = AVURLAsset(url: destination)
                    guard !(try await asset.loadTracks(withMediaType: .audio)).isEmpty else {
                        throw MeetingError.message("No audio track found in \(source.lastPathComponent).")
                    }
                    duration = try await asset.load(.duration).seconds
                }
                guard duration.isFinite, duration > 0 else {
                    throw MeetingError.message("No playable audio in \(source.lastPathComponent).")
                }
                additions.append((id, base, destination.lastPathComponent, duration, createdAt))
            }
            try Task.checkCancellation()
            if let target {
                guard let index = meetings.firstIndex(where: { $0.id == target }) else {
                    throw MeetingError.message("This meeting was deleted during import.")
                }
                meetings[index].audioFiles += additions.map(\.file)
                meetings[index].duration = max(meetings[index].duration, additions.map(\.duration).max() ?? 0)
            }
            else {
                let imported = additions.map {
                    Meeting(
                        id: $0.id, title: $0.title, language: settings.effectiveDefaultLanguage,
                        createdAt: $0.createdAt,
                        duration: $0.duration,
                        audioFiles: [$0.file])
                }
                meetings.insert(contentsOf: imported, at: 0)
            }
            setJobProgress(.importAudio, scope, "Saving imported audio…")
            guard await save() else { throw MeetingError.message(errorMessage ?? "Could not save imported audio.") }
        }
        catch {
            for file in copied { try? FileManager.default.removeItem(at: file) }
            for folder in newFolders {
                if (try? FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty) == true {
                    try? FileManager.default.removeItem(at: folder)
                }
            }
            throw error
        }
        return target.map { [$0] } ?? additions.map(\.id)
    }
    func importArchive(url: URL) async throws {
        guard canSave else { throw MeetingError.message("The library is read-only because loading failed.") }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let archiveData = try Data(contentsOf: url)
        var meeting = try JSONDecoder().decode(Meeting.self, from: archiveData)
        meeting.id = MeetingIdentity.newID()
        meeting.audioFiles = []
        meeting.personIDs = []
        meeting.tagIDs = []
        meeting.transcriptionAttempt = nil
        for index in meeting.speakers.indices {
            meeting.speakers[index].personID = nil
            meeting.speakers[index].confidence = nil
            meeting.speakers[index].confirmed = false
            meeting.speakers[index].embedding = nil
            meeting.speakers[index].voiceEmbedding = nil
            meeting.speakers[index].voiceScope = nil
            meeting.speakers[index].voiceSampleRange = nil
            meeting.speakers[index].voiceSampleRevision = nil
            meeting.speakers[index].manuallyAssigned = nil
            meeting.speakers[index].manualReviewThrough = nil
            meeting.speakers[index].voiceReviewOrigin = nil
            meeting.speakers[index].voiceReviewExampleID = nil
        }
        meeting.restoreSpeakerIdentities()
        let importedDirectory = try MeetingFolderLocation.newFolder(
            id: meeting.id, date: meeting.createdAt, directory: dataDirectory)
        do {
            // The location cache can evict a reservation while this import awaits an earlier save.
            // Establish the dated folder before notes persistence resolves its path independently.
            try FileManager.default.createDirectory(
                at: importedDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try MeetingExport.importAssets(
                from: archiveData, source: url, notes: meeting.notes, directory: importedDirectory)
            meeting.notes = try NotesImageStore.canonicalizedNotes(in: meeting.notes, directory: importedDirectory)
        }
        catch {
            try? FileManager.default.removeItem(at: importedDirectory)
            throw error
        }
        meetings.insert(meeting, at: 0)
        guard await save() else {
            meetings.removeAll { $0.id == meeting.id }
            try? FileManager.default.removeItem(at: importedDirectory)
            throw MeetingError.message(errorMessage ?? "Could not save imported meeting.")
        }
        if !NotesAssets.tokens(in: meeting.notes + "\n" + meeting.summary).isEmpty,
            (try JSONSerialization.jsonObject(with: archiveData) as? [String: Any])?["notesAssets"] == nil
        {
            errorMessage =
                "Meeting text was imported. Its JSON file did not include an image manifest, so images linked from Notes or Summary were not imported."
        }
    }
}
extension MeetingStore {
    enum VoiceProjectionCommitResult: Equatable { case committed, stale, skipped, stopped, failed }

    func refreshVoiceAssignments(meetingIDs: Set<UUID>, recomputeSuggestions: Bool = true) async {
        let library = voiceLibrary
        guard await library.awaitReady() else { return }
        for id in meetingIDs.sorted(by: { $0.uuidString < $1.uuidString }) where id != recordingID {
            guard await ensureMeetingLoaded(id: id) else { continue }
            let result = await refreshLoadedVoiceAssignment(id: id, library: library)
            if result == .stopped || result == .failed { return }
        }
        guard !Task.isCancelled, library === voiceLibrary, library.canProjectDecisions, !isChangingLibrary else {
            return
        }
        if recomputeSuggestions {
            let policy =
                settings.providers.first { $0.id == settings.defaultProviders.diarization }?.voiceMatchingPolicy
                ?? .default
            await library.suggestReviewedPeople(from: people, policy: policy)
        }
    }

    func refreshLoadedVoiceAssignment(id: UUID, library: VoiceLibraryStore) async -> VoiceProjectionCommitResult {
        while !Task.isCancelled, library === voiceLibrary, library.canProjectDecisions, !isChangingLibrary {
            guard id != recordingID, !deletingMeetingIDs.contains(id), let input = meeting(id: id) else {
                return .skipped
            }
            guard let projection = await library.decisionProjection(to: input) else {
                await Task.yield()
                continue
            }
            if projection.meeting == input { return .committed }
            let result = await commitVoiceProjection(projection, expected: input, library: library)
            if result != .stale { return result }
            await Task.yield()
        }
        return .stopped
    }

    func commitVoiceProjection(
        _ projection: VoiceLibraryStore.DecisionProjection, expected input: Meeting, library: VoiceLibraryStore
    ) async -> VoiceProjectionCommitResult {
        let generation = externalReloadGeneration
        var outcome = VoiceProjectionCommitResult.stopped
        let cancelled = Mutex(Task.isCancelled)
        _ = await withTaskCancellationHandler {
            await enqueueCanonical { [self] in
                guard !cancelled.withLock({ $0 }), canSave, library === voiceLibrary, library.canProjectDecisions,
                    generation == externalReloadGeneration, !isChangingLibrary
                else { return false }
                guard input.id != recordingID, !deletingMeetingIDs.contains(input.id),
                    let index = meetings.firstIndex(where: { $0.id == input.id })
                else {
                    outcome = .skipped
                    return false
                }
                guard meetings[index] == input, library.isCurrentDecisionProjection(projection.token) else {
                    outcome = .stale
                    return false
                }
                let saved = lastSavedLibrary.meetings.first { $0.id == input.id }
                let updated = MeetingSpeakerColors.assigning(projection.meeting, previous: saved)
                meetings[index] = updated
                invalidateExternalMeetingReloads(ids: [input.id])
                let committed = await performCanonicalSave(meetingID: input.id)
                if !committed, let current = meetings.firstIndex(where: { $0.id == input.id }),
                    meetings[current] == updated
                {
                    meetings[current] = input
                }
                outcome = committed ? .committed : .failed
                if committed { library.adoptCommittedProjection(projection, canonical: updated) }
                return committed
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
        return outcome
    }

    private func missingReviewedVoiceAssociations() async -> Set<UUID> {
        let library = voiceLibrary
        let examples = library.examples
        let decisions = library.decisions
        let deletedPeople = library.deletedPersonIDs
        let revision = library.reviewEvidenceRevision
        let policy =
            settings.providers.first { $0.id == settings.defaultProviders.diarization }?.voiceMatchingPolicy ?? .default
        let index = libraryIndex
        let root = dataDirectory
        let generation = externalReloadGeneration
        // Already-correct association membership uses lightweight metadata. Missing machine
        // candidates need an off-main placement probe before loading UI state.
        let repair = Task.detached(priority: .utility) { () -> Set<UUID> in
            let conflicts = VoiceReviewConflicts.confirmedExampleIDs(in: examples)
            let deleted = Set(deletedPeople)
            let examplesByMeeting = Dictionary(grouping: examples, by: \.meetingID)
            let decisionsByMeeting = Dictionary(grouping: decisions, by: \.meetingID)
            var expected: [UUID: Set<UUID>] = [:]
            var expectedCertain: [UUID: Set<UUID>] = [:]
            for example in examples
            where !example.excluded && !example.manuallyCleared
                && !conflicts.contains(example.id) && example.range != nil
            {
                guard !Task.isCancelled else { return [] }
                let machine = example.transcriptAssociation.flatMap { value in
                    value.isValid && value.policy.normalized == policy.normalized
                        && !example.rejectedPersonIDs.contains(value.personID) ? value.personID : nil
                }
                if let person = (example.review == .confirmed ? example.personID : machine), !deleted.contains(person) {
                    expected[example.meetingID, default: []].insert(person)
                    if example.review == .confirmed || example.transcriptAssociation?.tier == .automatic {
                        expectedCertain[example.meetingID, default: []].insert(person)
                    }
                }
            }
            for decision in decisions {
                if let person = decision.personID, !deleted.contains(person) {
                    expected[decision.meetingID, default: []].insert(person)
                    expectedCertain[decision.meetingID, default: []].insert(person)
                }
            }
            var result = Set<UUID>()
            // Machine labels are disposable. A policy changed while this
            // library was closed can leave a persisted attribution to remove,
            // even though no new person is missing from the attendance index.
            for (id, values) in examplesByMeeting {
                guard !Task.isCancelled else { return [] }
                let obsolete = Set(
                    values.filter {
                        guard let association = $0.transcriptAssociation else { return false }
                        return !association.isValid || association.policy.normalized != policy.normalized
                            || $0.excluded || $0.manuallyCleared || $0.rejectedPersonIDs.contains(association.personID)
                            || deleted.contains(association.personID)
                    }.map(\.id))
                guard !obsolete.isEmpty else { continue }
                struct AttributedSpeakers: Decodable { var speakers: [MeetingSpeaker]? }
                guard let folder = try? MeetingFolderLocation.resolve(id: id, directory: root),
                    let data = try? Data(contentsOf: MeetingPaths(folder).content),
                    let content = try? JSONDecoder().decode(AttributedSpeakers.self, from: data)
                else { continue }
                if content.speakers?.contains(where: {
                    $0.voiceReviewOrigin?.transcriptAssociationTier != nil
                        && $0.voiceReviewExampleID.map(obsolete.contains) == true
                }) == true {
                    result.insert(id)
                }
            }
            for (id, people) in expected {
                guard !Task.isCancelled else { return [] }
                do {
                    let entry: MeetingListEntry
                    if let indexed = try index?.entry(id: id) {
                        entry = indexed
                    }
                    else {
                        let folder = try MeetingFolderLocation.resolve(id: id, directory: root)
                        entry = try JSONDecoder().decode(
                            MeetingListEntry.self,
                            from: Data(contentsOf: MeetingPaths(folder).metadata))
                    }
                    let missingAssociations = people.subtracting(entry.effectiveAssociatedPersonIDs)
                    let missingAttendance = (expectedCertain[id] ?? []).subtracting(entry.personIDs)
                    let missingPeople = missingAssociations.union(missingAttendance)
                    guard !missingPeople.isEmpty else { continue }
                    let current = VoiceDecisionProjection.currentEvidence(
                        (examplesByMeeting[id] ?? []).filter {
                            !$0.excluded && !$0.manuallyCleared && !conflicts.contains($0.id)
                                && (($0.review == .confirmed && $0.personID.map(missingPeople.contains) == true)
                                    || $0.transcriptAssociation.map {
                                        $0.isValid && $0.policy.normalized == policy.normalized
                                            && missingPeople.contains($0.personID)
                                    } == true)
                        }, directory: root)
                    let confirmed = current.filter { $0.review == .confirmed && $0.personID != nil }
                    if !confirmed.isEmpty {
                        result.insert(id)
                        continue
                    }
                    if !current.isEmpty {
                        // Reuse production placement rules. Unresolved source
                        // rows, manual assignments and conflicting candidates
                        // must not schedule futile UI loads on every launch.
                        let canonical = try MeetingFolderStorage.read(id: id, directory: root)
                        let allCurrent = VoiceDecisionProjection.currentEvidence(
                            examplesByMeeting[id] ?? [], directory: root)
                        let projected = VoiceDecisionProjection.apply(
                            to: canonical, evidence: allCurrent, decisions: decisionsByMeeting[id] ?? [],
                            deletedPeople: deleted, policy: policy)
                        if !missingAssociations.intersection(projected.associatedPersonIDs).isEmpty
                            || !missingAttendance.intersection(projected.personIDs).isEmpty
                        {
                            result.insert(id)
                        }
                    }
                    let missingDecisions = (decisionsByMeeting[id] ?? []).filter {
                        $0.personID.map(missingPeople.contains) == true
                    }
                    guard !missingDecisions.isEmpty else { continue }
                    // content.json contains speaker metadata; transcript.jsonl
                    // is separate. A removed local label cannot be repaired by
                    // repeatedly loading a transcript at every launch.
                    struct SpeakerMetadata: Decodable { var speakers: [MeetingSpeaker]? }
                    let folder = try MeetingFolderLocation.resolve(id: id, directory: root)
                    let metadata = try JSONDecoder().decode(
                        SpeakerMetadata.self, from: Data(contentsOf: MeetingPaths(folder).content))
                    let restoredIDs = Set(
                        (metadata.speakers ?? []).compactMap { speaker -> UUID? in
                            if let origin = speaker.voiceReviewOrigin {
                                return origin.evidenceOnly == true ? nil : origin.speakerID
                            }
                            return speaker.id
                        })
                    if missingDecisions.contains(where: { restoredIDs.contains($0.speakerID) }) { result.insert(id) }
                }
                // Missing/unreadable metadata cannot establish a valid repair
                // target. Normal loading/reconciliation owns its recovery.
                catch { continue }
            }
            return result
        }
        let missing = await withTaskCancellationHandler {
            await repair.value
        } onCancel: {
            repair.cancel()
        }
        guard !Task.isCancelled, library === voiceLibrary, generation == externalReloadGeneration,
            revision == library.reviewEvidenceRevision, decisions == library.decisions
        else { return [] }
        return missing
    }

    func scheduleVoiceAssignmentRefresh(
        meetingIDs: Set<UUID>, recomputeSuggestions: Bool = true, repairMissingAssociations: Bool = false
    ) {
        pendingVoiceAssignmentMeetingIDs.formUnion(meetingIDs)
        pendingVoiceProjectionRepair = pendingVoiceProjectionRepair || repairMissingAssociations
        // A filesystem refresh only rebuilds projections. A human decision in
        // the same batch still requests matching against the reviewed profiles.
        pendingVoiceSuggestionRefresh = pendingVoiceSuggestionRefresh || recomputeSuggestions
        guard !pendingVoiceAssignmentMeetingIDs.isEmpty || pendingVoiceSuggestionRefresh || pendingVoiceProjectionRepair
        else { return }
        voiceAssignmentRefreshRequested += 1
        guard voiceAssignmentRefresh == nil else { return }
        voiceAssignmentRefreshCount = 1
        voiceAssignmentRefresh = Task { [weak self] in
            guard let self else { return }
            while !self.pendingVoiceAssignmentMeetingIDs.isEmpty || self.pendingVoiceSuggestionRefresh
                || self.pendingVoiceProjectionRepair
            {
                var ids = self.pendingVoiceAssignmentMeetingIDs
                let suggestions = self.pendingVoiceSuggestionRefresh
                let repair = self.pendingVoiceProjectionRepair
                let sequence = self.voiceAssignmentRefreshRequested
                self.pendingVoiceAssignmentMeetingIDs.removeAll()
                self.pendingVoiceSuggestionRefresh = false
                self.pendingVoiceProjectionRepair = false
                if repair { ids.formUnion(await self.missingReviewedVoiceAssociations()) }
                await self.refreshVoiceAssignments(meetingIDs: ids, recomputeSuggestions: suggestions)
                self.completeVoiceAssignmentRefresh(through: sequence)
            }
            self.voiceAssignmentRefreshCount = 0
            self.voiceAssignmentRefresh = nil
        }
    }

    func flushVoiceAssignmentRefresh() async {
        let requested = voiceAssignmentRefreshRequested
        guard requested > voiceAssignmentRefreshCompleted, !Task.isCancelled else { return }
        let token = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if requested <= voiceAssignmentRefreshCompleted || Task.isCancelled {
                    continuation.resume()
                }
                else {
                    voiceAssignmentRefreshWaiters[token] = (requested, continuation)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.voiceAssignmentRefreshWaiters.removeValue(forKey: token)?.1.resume()
            }
        }
    }

    private func completeVoiceAssignmentRefresh(through sequence: Int) {
        voiceAssignmentRefreshCompleted = max(voiceAssignmentRefreshCompleted, sequence)
        for token in Array(voiceAssignmentRefreshWaiters.keys) {
            guard let waiter = voiceAssignmentRefreshWaiters[token], waiter.0 <= voiceAssignmentRefreshCompleted else {
                continue
            }
            voiceAssignmentRefreshWaiters.removeValue(forKey: token)
            waiter.1.resume()
        }
    }
}

extension MeetingStore {
    /// Preserve the draft immediately while coalescing canonical file writes.
    func editPersonNotes(id: UUID, text: String) {
        guard canSave, let index = people.firstIndex(where: { $0.id == id }), people[index].notes != text else {
            return
        }
        people[index].notes = text
        profileNotesSavePending = true
        profileNotesSaveTask?.cancel()
        profileNotesSaveTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) }
            catch { return }
            _ = await self?.flushProfileNotes()
        }
    }

    @discardableResult func flushProfileNotes() async -> Bool {
        profileNotesSaveTask?.cancel()
        profileNotesSaveTask = nil
        guard profileNotesSavePending else { return true }
        profileNotesSavePending = false
        let saved = await save()
        if !saved { profileNotesSavePending = true }
        return saved
    }
}

extension MeetingStore {
    func saveRecordingFinalization(id: UUID) async -> Bool {
        guard libraryWritable else { return false }
        return await enqueueCanonical {
            guard self.libraryWritable else { return false }
            guard let proposed = self.meeting(id: id),
                let baseline = self.lastSavedLibrary.meetings.first(where: { $0.id == id })
            else { return false }
            let folder = self.directory(for: id)
            do {
                try await Task.detached(priority: .utility) {
                    try RecordingFinalizationRecovery(baseline: baseline, proposed: proposed).write(at: folder)
                }.value
            }
            catch {
                self.errorMessage = "Couldn’t save the recording’s recovery information. " + error.localizedDescription
                return false
            }
            guard await self.performCanonicalSave(meetingID: id) else { return false }
            do {
                try await Task.detached(priority: .utility) {
                    try RecordingFinalizationRecovery.remove(at: folder)
                }.value
            }
            catch {
                self.errorMessage =
                    "The recording was saved, but its recovery information couldn’t be removed. "
                    + error.localizedDescription
            }
            return true
        }
    }

}
