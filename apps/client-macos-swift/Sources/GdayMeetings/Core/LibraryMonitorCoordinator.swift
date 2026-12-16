import Combine
import Foundation

@MainActor
final class LibraryDataStatus: ObservableObject {
    @Published var meetingCount = 0
    @Published var indexBytes: Int64 = 0
    @Published var isBuilding = false
    @Published var processed = 0
    @Published var isDiscovering = false
    @Published var discoveredFolders = 0
    @Published var error: String?
}

/// Disk work is serialized off the main thread. Acknowledged event IDs are disposable index state.
final class LibraryMonitorCoordinator: @unchecked Sendable {
    private let root: URL
    private let indexDirectory: URL
    private var stopped = false
    private let queue = DispatchQueue(label: "com.gdaymeetings.library-reconcile", qos: .utility)
    private var monitor: LibraryFileMonitor?
    private var wakeObserver: ManagedTaskWakeObserver?
    private let pendingLock = NSLock()
    private var queued: LibraryFileMonitor.Batch?
    private var isScheduled = false
    private var pendingImports = Set<URL>()
    private var importSamples: [URL: [LibraryFolderImport.AudioFingerprint]] = [:]
    private var needsRecoveryScan = false
    private var clonedFiles: [URL: LibraryFileStamp] = [:]
    private var unsettledOverflow = false
    private var importRetryScheduled = false
    private let report: @Sendable (Int?, Int64?, Bool, Int, String?) -> Void
    private let changed: @Sendable (Bool) -> Void
    private let directoryChanged: @Sendable ([URL], Bool) -> Void
    private let filesChanged: @Sendable ([URL], Bool) -> Void
    private let documentsChanged: @Sendable ([URL], Bool) -> Void
    private let discoveryProgress: @Sendable (Int) -> Void
    /// Both spellings of the library root: FSEvents reports the canonical path,
    /// while canonical saves report the store's directory spelling.
    private let rootPaths: [String]
    /// Meetings whose folders an active recording owns, guarded by `pendingLock`.
    /// Their own writes would otherwise re-index the growing transcript about once
    /// a second. Held paths replay as one batch when the recording finalizes.
    private var exempt = Set<UUID>()
    private var held: [UUID: Set<URL>] = [:]
    private var heldEventID: UInt64 = 0
    private var recordingObservation: AnyCancellable?
    /// One index for the coordinator's lifetime, used only on `queue`. It is
    /// dropped after any failure so the next batch reopens and recovers it.
    private var openedIndex: LibraryIndex?
    /// Test seam: runs on the queue just before a batch decides whether to acknowledge its events.
    var beforeAcknowledgement: (@Sendable () -> Void)?
    private var cursor: URL { IndexPaths(indexDirectory).events }
    /// Work counters for regression tests and performance measurement.
    struct Activity: Equatable, Sendable {
        var reconciles = 0
        var indexOpens = 0
    }
    private var counters = Activity()
    var activity: Activity {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        return counters
    }
    private func tally(_ update: (inout Activity) -> Void) {
        pendingLock.lock()
        update(&counters)
        pendingLock.unlock()
    }

    init(
        root: URL, indexDirectory: URL? = nil, forceRebuild: Bool = false,
        report: @escaping @Sendable (Int?, Int64?, Bool, Int, String?) -> Void,
        changed: @escaping @Sendable (Bool) -> Void,
        directoryChanged: @escaping @Sendable ([URL], Bool) -> Void = { _, _ in },
        filesChanged: @escaping @Sendable ([URL], Bool) -> Void = { _, _ in },
        documentsChanged: @escaping @Sendable ([URL], Bool) -> Void = { _, _ in },
        discoveryProgress: @escaping @Sendable (Int) -> Void = { _ in },
        monitorsFiles: Bool = true
    ) {
        self.root = LibraryFileMonitor.canonicalRoot(root)
        rootPaths = Array(Set([self.root.standardized.path, root.standardized.path]))
        self.indexDirectory = indexDirectory ?? LibraryPaths(root).index.directory
        self.report = report
        self.changed = changed
        self.directoryChanged = directoryChanged
        self.filesChanged = filesChanged
        self.documentsChanged = documentsChanged
        self.discoveryProgress = discoveryProgress
        let saved =
            forceRebuild
            ? nil : (try? Data(contentsOf: cursor)).flatMap { try? JSONDecoder().decode(UInt64.self, from: $0) }
        if monitorsFiles {
            monitor = LibraryFileMonitor(root: self.root, since: saved) { [weak self] batch in self?.process(batch) }
        }
        if saved != nil { queue.async { [weak self] in self?.refreshCounts() } }
    }

    @MainActor func watchWake() {
        wakeObserver = ManagedTaskWakeObserver { [weak self] in self?.monitor?.flush() }
    }

    func stop() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                pendingLock.lock()
                stopped = true
                queued = nil
                pendingLock.unlock()
                monitor = nil
                wakeObserver = nil
                recordingObservation = nil
                openedIndex = nil
                continuation.resume()
            }
        }
    }

    func reconcileMissingMeeting(id: UUID) async throws -> Bool {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard !stopped else {
                    continuation.resume(returning: false)
                    return
                }
                do {
                    let removed = try openIndex().reconcileMissingMeeting(id: id)
                    if removed {
                        refreshCounts()
                        changed(false)
                    }
                    continuation.resume(returning: removed)
                }
                catch {
                    openedIndex = nil
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Returns after every batch queued before this call has been reconciled.
    func waitUntilIdle() async {
        await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
    }

    func rebuild() { process(.init(paths: [], requiresScan: true, eventID: 0)) }

    private func openIndex() throws -> LibraryIndex {
        if let openedIndex { return openedIndex }
        tally { $0.indexOpens += 1 }
        let index = try LibraryIndex(directory: root, indexDirectory: indexDirectory)
        openedIndex = index
        return index
    }

    /// The recording meeting is exempt from the moment it records until its
    /// finalization ends. `owner` publishes that meeting's ID, or nil.
    func followRecording<Owner: Publisher>(_ owner: Owner) where Owner.Output == UUID?, Owner.Failure == Never {
        var current: UUID?
        recordingObservation = owner.removeDuplicates().sink { [weak self] id in
            guard let self, id != current else { return }
            let previous = current
            current = id
            if let previous { self.endRecordingExemption(previous) }
            if let id { self.beginRecordingExemption(id) }
        }
    }

    /// Keeps the exemption through finalization: Stop clears the recording ID
    /// before the finalizing flag.
    static func recordingOwner<ID: Publisher, Finalizing: Publisher>(
        recordingID: ID, finalizing: Finalizing
    ) -> AnyPublisher<UUID?, Never>
    where ID.Output == UUID?, ID.Failure == Never, Finalizing.Output == Bool, Finalizing.Failure == Never {
        recordingID.combineLatest(finalizing)
            .scan(UUID?.none) { previous, state in state.0 ?? (state.1 ? previous : nil) }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    func beginRecordingExemption(_ id: UUID) {
        pendingLock.lock()
        exempt.insert(id)
        pendingLock.unlock()
    }

    /// Replays the meeting's held paths once, which indexes the finished
    /// recording and reconciles any outside edit made while it recorded.
    func endRecordingExemption(_ id: UUID) {
        pendingLock.lock()
        exempt.remove(id)
        pendingLock.unlock()
        // Release and replay on the reconciliation queue. Held paths keep the
        // cursor behind them until their own replay reconciles, so a batch already
        // running cannot acknowledge them first.
        queue.async { [weak self] in
            guard let self else { return }
            pendingLock.lock()
            let paths = stopped ? [] : held.removeValue(forKey: id) ?? []
            let eventID = held.isEmpty ? heldEventID : 0
            if held.isEmpty { heldEventID = 0 }
            pendingLock.unlock()
            guard !stopped, !paths.isEmpty || eventID > 0 else { return }
            reconcile(.init(paths: Array(paths), requiresScan: false, eventID: eventID))
        }
    }

    /// Call with `pendingLock` held.
    private func exemptMeeting(_ url: URL) -> (id: UUID, folder: URL)? {
        let path = url.standardized.path
        for rootPath in rootPaths {
            let meetings = rootPath + "/meetings/"
            guard path.hasPrefix(meetings),
                let name = path.dropFirst(meetings.count).split(separator: "/").first,
                let id = MeetingFolderLocation.identity(String(name))
            else { continue }
            return exempt.contains(id) ? (id, URL(fileURLWithPath: meetings + name, isDirectory: true)) : nil
        }
        return nil
    }

    func process(_ incoming: LibraryFileMonitor.Batch) {
        pendingLock.lock()
        guard !stopped else {
            pendingLock.unlock()
            return
        }
        var batch = incoming
        if !exempt.isEmpty && !batch.paths.isEmpty {
            var kept: [URL] = []
            for path in batch.paths {
                guard let owner = exemptMeeting(path) else {
                    kept.append(path)
                    continue
                }
                var paths = held[owner.id, default: []]
                paths.insert(path)
                // A folder event reconciles every document in that folder.
                held[owner.id] = paths.count > 256 ? [owner.folder] : paths
            }
            if kept.count != batch.paths.count {
                heldEventID = max(heldEventID, batch.eventID)
                batch.paths = kept
                if kept.isEmpty && !batch.requiresScan {
                    pendingLock.unlock()
                    return
                }
            }
        }
        if var waiting = queued {
            waiting.eventID = max(waiting.eventID, batch.eventID)
            waiting.requiresScan = waiting.requiresScan || batch.requiresScan
            waiting.clonesOnly = waiting.clonesOnly && batch.clonesOnly
            let paths = Set(waiting.paths + batch.paths)
            waiting.requiresScan = waiting.requiresScan || paths.count > 4096
            waiting.paths = waiting.requiresScan ? [] : Array(paths)
            queued = waiting
        }
        else {
            queued = batch
        }
        let schedule = !isScheduled
        isScheduled = true
        pendingLock.unlock()
        guard schedule else { return }
        queue.async { [weak self] in self?.drain() }
    }

    private func drain() {
        while true {
            pendingLock.lock()
            let next = queued
            queued = nil
            if next == nil { isScheduled = false }
            pendingLock.unlock()
            guard let batch = next else { return }
            reconcile(batch)
        }
    }

    /// APFS reports the source of a clone too. Forward the first occurrence and
    /// every replacement. A mixed event or failed reconciliation invalidates reuse.
    private func filterRepeatedClones(_ batch: inout LibraryFileMonitor.Batch) {
        guard batch.clonesOnly, !batch.requiresScan else {
            clonedFiles.removeAll()
            return
        }
        batch.paths.removeAll { url in
            guard let stamp = try? LibraryFileStamp(url), stamp.modified != nil, stamp.inode != nil else {
                clonedFiles.removeValue(forKey: url)
                return false
            }
            if clonedFiles[url] == stamp { return true }
            if clonedFiles.count >= 4096 { clonedFiles.removeAll() }
            clonedFiles[url] = stamp
            return false
        }
    }

    private func reconcile(_ incoming: LibraryFileMonitor.Batch) {
        var batch = incoming
        let meetingsRoot = LibraryPaths(root).meetings.standardized.path
        let libraryRoot = root.standardized.path
        let hasAncestorEvent = batch.paths.contains {
            let path = $0.standardized.path
            return path == libraryRoot || path == meetingsRoot
        }
        batch.requiresScan = batch.requiresScan || needsRecoveryScan || hasAncestorEvent
        var notifiedFiles = false
        defer {
            // Audio invalidation remains available when the disposable index
            // cannot open; recovery conservatively invalidates known projections.
            if !notifiedFiles { filesChanged(batch.paths, true) }
        }
        tally { $0.reconciles += 1 }
        do {
            let index = try openIndex()
            batch.requiresScan = batch.requiresScan || index.requiresRebuild
            filterRepeatedClones(&batch)
            filesChanged(batch.paths, batch.requiresScan)
            notifiedFiles = true
            let existingCount = try index.count()
            if batch.requiresScan { self.report(existingCount, self.indexSize(), true, 0, nil) }
            var paths = batch.paths
            var importErrors: [String] = []
            var importErrorCount = 0
            let meetings = LibraryPaths(self.root).meetings
            func adopt(_ folder: URL) throws {
                guard FileManager.default.fileExists(atPath: folder.path) else {
                    pendingImports.remove(folder)
                    return
                }
                do {
                    if !FileManager.default.fileExists(atPath: MeetingPaths(folder).metadata.path) {
                        let sample = try LibraryFolderImport.fingerprints(folder)
                        if !sample.isEmpty && importSamples[folder] != sample {
                            if importSamples.count < 4096 { importSamples[folder] = sample }
                            throw LibraryFolderImport.ImportPending()
                        }
                    }
                    if let adopted = try LibraryFolderImport.adopt(folder, root: self.root) {
                        if !batch.requiresScan { paths.append(MeetingPaths(adopted).metadata) }
                        try LibraryFolderImport.updateDuration(adopted)
                    }
                    pendingImports.remove(folder)
                    importSamples.removeValue(forKey: folder)
                }
                catch is LibraryFolderImport.ImportPending {
                    if pendingImports.count < 4096 {
                        pendingImports.insert(folder)
                    }
                    else {
                        unsettledOverflow = true
                    }
                }
                catch {
                    importErrorCount += 1
                    if importErrors.count < 5 {
                        importErrors.append("\(folder.lastPathComponent): \(error.localizedDescription)")
                    }
                }
            }
            if batch.requiresScan {
                self.discoveryProgress(0)
                var discovered = 0
                if let folders = FileManager.default.enumerator(
                    at: meetings, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                    options: [.skipsHiddenFiles])
                {
                    while let folder = folders.nextObject() as? URL {
                        try autoreleasepool {
                            let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                            if values.isSymbolicLink == true {
                                folders.skipDescendants()
                                return
                            }
                            guard values.isDirectory == true else { return }
                            discovered += 1
                            if discovered % 500 == 0 { self.discoveryProgress(discovered) }
                            let isMeeting = FileManager.default.fileExists(
                                atPath: MeetingPaths(folder).metadata.path)
                            if isMeeting { folders.skipDescendants() }
                            try adopt(folder)
                            if !FileManager.default.fileExists(atPath: folder.path) { folders.skipDescendants() }
                        }
                    }
                }
            }
            else {
                let prefix = meetings.standardizedFileURL.path + "/"
                let candidates = paths.compactMap { path -> URL? in
                    let normalized = path.standardizedFileURL.path
                    guard normalized.hasPrefix(prefix),
                        let component = normalized.dropFirst(prefix.count).split(separator: "/").first
                    else { return nil }
                    // Nested provider artifacts belong to their meeting, not a new import folder.
                    let folder = meetings.appendingPathComponent(String(component), isDirectory: true)
                    if FileManager.default.fileExists(atPath: folder.path),
                        (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true
                    {
                        return nil
                    }
                    return folder
                }
                for folder in Set(candidates).union(pendingImports) { try adopt(folder) }
            }
            if (!pendingImports.isEmpty || unsettledOverflow) && !importRetryScheduled {
                importRetryScheduled = true
                queue.asyncAfter(deadline: .now() + 3) { [weak self] in
                    guard let self else { return }
                    self.importRetryScheduled = false
                    let scan = self.unsettledOverflow
                    self.unsettledOverflow = false
                    self.process(.init(paths: Array(self.pendingImports), requiresScan: scan, eventID: batch.eventID))
                }
            }
            var indexChanged = batch.requiresScan
            if batch.requiresScan {
                self.report(nil, self.indexSize(), true, 0, nil)
                indexChanged = try index.rebuild { [weak self] count in
                    guard let self else { return }
                    self.report(index.lastCommittedCount ?? existingCount, self.indexSize(), true, count, nil)
                }
            }
            else if !paths.isEmpty {
                indexChanged = try index.reconcile(paths: paths)
            }
            let documentChanges = ExternalLibraryChanges(paths: paths, root: root, rebuild: batch.requiresScan)
            if indexChanged || !documentChanges.intersection([.people, .tags]).isEmpty {
                directoryChanged(paths, batch.requiresScan)
            }
            beforeAcknowledgement?()
            pendingLock.lock()
            // Held recording paths are not yet reconciled. A crash must replay them on relaunch.
            let holding = !held.isEmpty
            pendingLock.unlock()
            if batch.eventID > 0 && pendingImports.isEmpty && !unsettledOverflow && !holding {
                try JSONEncoder().encode(batch.eventID).write(to: self.cursor, options: .atomic)
            }
            needsRecoveryScan = false
            if batch.requiresScan && index.lastRebuildErrorCount > 0 {
                importErrorCount += index.lastRebuildErrorCount
                importErrors.append("\(index.lastRebuildErrorCount) meeting documents could not be indexed.")
            }
            let importError =
                importErrorCount > 0
                ? "\(importErrorCount) folders need attention. " + importErrors.joined(separator: " ") : nil
            if importErrorCount > 0 || !pendingImports.isEmpty || unsettledOverflow { clonedFiles.removeAll() }
            self.refreshCounts(error: importError)
            if indexChanged { self.changed(batch.requiresScan) }
            if !documentChanges.isEmpty { self.documentsChanged(paths, batch.requiresScan) }
        }
        catch {
            clonedFiles.removeAll()
            openedIndex = nil
            needsRecoveryScan = true
            self.report(nil, nil, false, 0, error.localizedDescription)
        }
    }

    private func indexSize() -> Int64 {
        let database = IndexPaths(indexDirectory).database
        return ["", "-wal", "-shm"].reduce(Int64(0)) { total, suffix in
            let file = URL(fileURLWithPath: database.path + suffix)
            return total + Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }

    private func refreshCounts(error: String? = nil) {
        do {
            let count = try openIndex().count()
            report(count, indexSize(), false, 0, error)
        }
        catch {
            openedIndex = nil
            report(nil, nil, false, 0, error.localizedDescription)
        }
    }
}

extension MeetingStore {
    func startLibraryMonitoring() {
        libraryDataStatus.isBuilding = indexNeedsInitialRebuild
        libraryMonitor = LibraryMonitorCoordinator(
            root: dataDirectory, indexDirectory: indexDirectory, forceRebuild: indexNeedsInitialRebuild,
            report: { [weak self] count, bytes, building, processed, error in
                Task { @MainActor in
                    guard let self else { return }
                    if let count {
                        let previous = self.libraryDataStatus.meetingCount
                        if previous != count { self.libraryDataStatus.meetingCount = count }
                        if building && count > previous { self.refreshMeetingPageAvailabilityAfterIndexCommit() }
                        if !building && error == nil { self.indexNeedsInitialRebuild = false }
                    }
                    if let bytes, self.libraryDataStatus.indexBytes != bytes {
                        self.libraryDataStatus.indexBytes = bytes
                    }
                    if self.libraryDataStatus.isBuilding != building { self.libraryDataStatus.isBuilding = building }
                    if self.libraryDataStatus.isDiscovering != false { self.libraryDataStatus.isDiscovering = false }
                    if self.libraryDataStatus.processed != processed { self.libraryDataStatus.processed = processed }
                    if self.libraryDataStatus.error != error { self.libraryDataStatus.error = error }
                }
            },
            changed: { [weak self] rebuilt in
                Task { @MainActor in
                    guard let self else { return }
                    self.meetingIndexRevision = UUID()
                    self.scheduleSearchIndexing()
                    if rebuilt {
                        do {
                            self.libraryIndex = try LibraryIndex(
                                directory: self.dataDirectory, indexDirectory: self.indexDirectory)
                        }
                        catch {
                            self.libraryDataStatus.error =
                                "Couldn’t open the rebuilt index. \(error.localizedDescription)"
                            return
                        }
                    }
                }
            },
            directoryChanged: { [weak self] paths, rebuild in
                Task { @MainActor in self?.refreshDirectoryIndex(paths: paths, rebuild: rebuild) }
            },
            filesChanged: { [weak self, root = dataDirectory] paths, rebuild in
                Task { @MainActor in
                    guard let self, self.dataDirectory == root else { return }
                    let affected = self.voiceLibrary.invalidateDecisionProjections(
                        paths: paths, root: root, rebuild: rebuild)
                    let loaded = Set(self.meetings.map(\.id)).intersection(affected)
                    if !loaded.isEmpty {
                        self.scheduleVoiceAssignmentRefresh(meetingIDs: loaded, recomputeSuggestions: false)
                    }
                }
            },
            documentsChanged: { [weak self] paths, rebuild in
                Task { @MainActor in
                    self?.requestExternalLibraryReload(paths: paths, rebuild: rebuild)
                    // Search ranks from its index alone, so every committed source change must reach
                    // the indexing scan, including files the catalog ignores (content.json speakers).
                    // The scan compares content fingerprints and reindexes only changed meetings.
                    self?.scheduleSearchIndexing()
                }
            },
            discoveryProgress: { [weak self] count in
                Task { @MainActor in
                    self?.libraryDataStatus.isDiscovering = true
                    self?.libraryDataStatus.discoveredFolders = count
                }
            })
        libraryMonitor?.watchWake()
        libraryMonitor?.followRecording(
            LibraryMonitorCoordinator.recordingOwner(recordingID: $recordingID, finalizing: $isFinalizingRecording))
    }
}
