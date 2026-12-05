import Combine
import Foundation

/// Matching needs only whether a conflicting review exists, not every overlapping pair.
/// Library metadata has unique example IDs. A nil person remains a distinct review decision.
enum VoiceReviewConflicts {
    private struct Recording: Hashable {
        var meetingID: UUID
        var audioRevision: String?
        var audioFile: String
    }
    private struct Span {
        var id: UUID
        var personID: UUID?
        var start: Double
        var end: Double
    }
    private struct Extremes {
        struct Value {
            var personID: UUID?
            var boundary: Double
        }
        var first: Value?
        var second: Value?

        func otherBoundary(than personID: UUID?) -> Double {
            guard let first else { return -.infinity }
            return first.personID != personID ? first.boundary : (second?.boundary ?? -.infinity)
        }

        mutating func insert(personID: UUID?, boundary: Double) {
            let value = Value(personID: personID, boundary: boundary)
            if let first, first.personID == personID {
                if boundary > first.boundary { self.first = value }
            }
            else if let second, second.personID == personID {
                if boundary > second.boundary { self.second = value }
                if let first, let second = self.second, second.boundary > first.boundary {
                    self.first = second
                    self.second = first
                }
            }
            else if first == nil {
                first = value
            }
            else if boundary > first!.boundary {
                second = first
                first = value
            }
            else if second == nil || boundary > second!.boundary {
                second = value
            }
        }
    }

    static func confirmedExampleIDs(in examples: [VoiceExample]) -> Set<UUID> {
        var recordings: [Recording: [Span]] = [:]
        for example in examples where example.review == .confirmed && !example.excluded {
            guard let range = example.range else { continue }
            let recording = Recording(
                meetingID: example.meetingID, audioRevision: example.audioRevision, audioFile: range.audioFile)
            for span in range.supportSpans {
                recordings[recording, default: []].append(
                    .init(id: example.id, personID: example.personID, start: span.start, end: span.end))
            }
        }
        var conflicts = Set<UUID>()
        for spans in recordings.values {
            let ordered = spans.sorted { $0.start < $1.start }
            var prior = Extremes()
            for span in ordered {
                if prior.otherBoundary(than: span.personID) > span.start { conflicts.insert(span.id) }
                prior.insert(personID: span.personID, boundary: span.end)
            }
            var following = Extremes()
            for span in ordered.reversed() {
                // Negated starts reuse the same maximum operation to find the
                // earliest later start belonging to a different person.
                if following.otherBoundary(than: span.personID) > -span.end { conflicts.insert(span.id) }
                following.insert(personID: span.personID, boundary: -span.start)
            }
        }
        return conflicts
    }
}

/// A row depends on its person's effective profile, not unrelated library work.
struct VoiceReferenceFeedbackDependency: Equatable {
    var profileRevision: UUID?
    var sample: VoiceExample?
    var representationRevision: String?
    var profileEligible: Bool
}

@MainActor
final class VoiceLibraryStore: ObservableObject {
    @Published private(set) var examples: [VoiceExample] = []
    @Published private(set) var errorMessage: String?
    @Published private(set) var canUndo = false
    @Published private(set) var reviewUndoID: UUID?
    var reviewUndoCreatedPerson: Person? { document.undo.last?.createdPerson }
    var reviewUndoExampleIDs: Set<UUID> { Set(document.undo.last?.examples.map(\.id) ?? []) }
    @Published private(set) var jobs: [VoicePreparationJob] = []
    private var jobTimeEstimates: [UUID: Double] = [:]
    @Published private(set) var isLoaded = false
    @Published private(set) var decisions: [VoiceSpeakerDecision] = []
    @Published private(set) var referenceFeedbackRevision = 0
    private struct SpeakerDecisionKey: Hashable {
        var meetingID: UUID
        var speakerID: UUID
    }
    private var speakerDecisionIndices: [SpeakerDecisionKey: Int] = [:]
    private struct ReferenceFeedbackProfile {
        var examples: [VoiceExample]
        var fileRevisions: [String: String]
        var exampleIDs: Set<UUID>
        var revision: UUID
    }
    private var referenceFeedbackProfiles: [UUID: ReferenceFeedbackProfile] = [:]
    private var referenceFeedbackConfirmedMetadata: [VoiceExample] = []
    private var referenceFeedbackDeletedPeople: Set<UUID> = []
    private var referenceFeedbackFileRevisions: [String: String] = [:]
    private var document = VoiceLibraryDocument()
    private let url: URL
    private let canWrite: () -> Bool
    private var persistence: VoiceLibraryPersistence?
    enum Loading { case deferred, immediate }
    // The worker exclusively owns this backend until it returns. After the
    // handoff, only the main actor accesses it through the existing write gate.
    private struct LoadedState: @unchecked Sendable {
        var persistence: VoiceLibraryPersistence?
        var document = VoiceLibraryDocument()
        var errorMessage: String?
    }
    private var loadingTask: Task<LoadedState, Never>?
    private let writeOverride: (@Sendable (Data, URL) throws -> Void)?
    private let beforeLoad: (@Sendable () throws -> Void)?
    private let matchingWorker = VoiceMatchingWorker()
    private var latestSuggestionPolicy: VoiceMatchingPolicy = .default
    /// Test seam executed on the worker, never while holding a filesystem lock.
    var beforeMatchingRead: (@Sendable () throws -> Void)?
    var beforeMatchingValidation: (@Sendable () throws -> Void)?
    var beforeObservationPreparation: (@Sendable () throws -> Void)?
    var beforeObservationCommit: (@Sendable () throws -> Void)?
    private struct MatchingOperation {
        var id = UUID()
        var input: VoiceMatchingWorker.Input
        var task: Task<VoiceMatchingWorker.Output, Error>
        var waiters: Set<UUID> = []
    }
    private var matchingOperations: [Bool: MatchingOperation] = [:]
    private var hydratedIDs: Set<UUID> = []
    private var exampleIndices: [UUID: Int] = [:]
    private var personExampleIDs: [UUID: Set<UUID>] = [:]
    private var exactExampleIDs: [VoiceExactReviewDecisions.Key: Set<UUID>] = [:]
    @Published private(set) var representationsRevision = 0
    @Published private(set) var reviewEvidenceRevision = 0
    @Published private(set) var reviewMetadataRevision = 0
    private var publishedRepresentationsRevision = 0
    private var reviewRepresentationRefresh: Task<Void, Never>?
    private var reviewRepresentationRefreshStarted: Date?
    private var reviewSnapshotReaders = 0
    /// Read seams run on the worker, outside filesystem locks.
    var beforeReviewRead: (@Sendable () throws -> Void)?
    var beforeReviewValidation: (@Sendable () throws -> Void)?
    private struct ReviewEvidence: Sendable {
        var metadata: [VoiceExample]
        var hydrated: [VoiceExample]
        var playableIDs: Set<UUID>
        var vectors: [UUID: ReviewVector] = [:]
    }
    private struct ReviewRead {
        var id = UUID()
        var revision: Int
        var task: Task<ReviewEvidence, Error>
    }
    private var reviewRead: ReviewRead?
    private var reviewEvidence: ReviewEvidence?
    private struct ReviewSnapshotKey: Hashable {
        var people: Set<UUID>
        var policy: VoiceMatchingPolicy
        var includeUnnamedGroups: Bool
    }
    private var reviewSnapshots: [ReviewSnapshotKey: VoiceReviewSnapshot] = [:]
    private struct ReviewSnapshotOperation {
        var id = UUID()
        var revision: Int
        var task: Task<VoiceReviewSnapshot, Error>
        var readers: Set<UUID> = []
    }
    private struct ReviewGroupOperation {
        var id = UUID()
        var revision: Int
        var task: Task<[VoiceIdentificationGroup], Error>
        var readers: Set<UUID> = []
    }
    private var reviewSnapshotOperations: [ReviewSnapshotKey: ReviewSnapshotOperation] = [:]
    private var reviewGroupOperations: [VoiceMatchingPolicy: ReviewGroupOperation] = [:]
    private var reviewGroups: [VoiceMatchingPolicy: [VoiceIdentificationGroup]] = [:]
    private var previousReviewGroups: [VoiceMatchingPolicy: [VoiceIdentificationGroup]] = [:]
    var beforeReviewGrouping: (@Sendable () -> Void)?
    private(set) var reviewGroupingComputationCount = 0
    private var readable = true
    private var unavailableError: String?
    private var pendingDocument: VoiceLibraryDocument?
    /// Examples a staged canonical write changes, when the stager knows them.
    private var pendingChangedExampleIDs: Set<UUID>?
    /// Set while a canonical or background commit owns the library files.
    private var canonicalCommitInFlight = false
    /// Completion of the most recently queued command; the next command waits on it.
    private var writeTail: Task<Void, Never>?
    /// Commands queued or running.
    private var queuedWriteCommands = 0
    /// The task running the current command. Ownership belongs to that task
    /// only: work it starts, such as a refresh task, is scheduled
    /// independently and must queue like any other caller.
    private var currentWriteCommand: Int?
    /// Decoded review vectors by example, with the representation file revision
    /// they were read at. Decisions change metadata only, so a review refresh
    /// after a decision reuses these instead of decoding every file again.
    private var reviewVectors: [UUID: ReviewVector] = [:]
    private struct ReviewVector: Sendable {
        var revision: String?
        var embeddings: [TypedVoiceEmbedding]
    }
    /// Runs on the worker before each background commit; tests hold it to keep
    /// a real save in progress.
    var beforeBackgroundCommit: (@Sendable () -> Void)?
    /// Background commits started; tests use it to confirm saves left the main actor.
    private(set) var backgroundCommitCount = 0
    private struct ProjectionCacheEntry {
        var input: Meeting
        var output: Meeting
        var revision: Int
        var deletedPeopleRevision: Int
    }
    private var projectionCache: [UUID: ProjectionCacheEntry] = [:]
    private var projectionExamples: [UUID: [VoiceExample]] = [:]
    private struct ProjectionEvidence: Equatable {
        var id: UUID
        var range: VoiceSampleRange?
        var audioRevision: String?
        var confirmed: Bool
        var transcriptAssociation: VoiceTranscriptAssociation?
        var speakerID: UUID
        var detectedSpeakerResultID: UUID?
        var detectedSpeakerConfiguration: VoiceDiscoveryConfiguration?
        var detectedSpeakerSpans: [SpeakerEvidenceSpan]?
        var attributionTurn: SpeakerEvidenceSpan?
        var personID: UUID?
        var rejectedPersonIDs: Set<UUID>
        var manuallyCleared: Bool
        var excluded: Bool
        init(_ value: VoiceExample) {
            id = value.id
            range = value.range
            audioRevision = value.audioRevision
            confirmed = value.review == .confirmed
            transcriptAssociation = value.transcriptAssociation
            speakerID = value.speakerID
            detectedSpeakerResultID = value.detectedSpeakerResultID
            detectedSpeakerConfiguration = value.detectedSpeakerConfiguration
            detectedSpeakerSpans = value.detectedSpeakerSpans
            attributionTurn = value.attributionTurn
            excluded = value.excluded
            personID = value.personID
            rejectedPersonIDs = Set(value.rejectedPersonIDs)
            manuallyCleared = value.manuallyCleared
        }
    }
    private var projectionEvidence: [UUID: [ProjectionEvidence]] = [:]
    private var projectionAudioFiles: [UUID: Set<String>] = [:]
    private var projectionDecisions: [UUID: [VoiceSpeakerDecision]] = [:]
    private var projectionRevisions: [UUID: Int] = [:]
    private var projectionDeletedPeopleRevision = 0
    /// Runs off the main actor before audio validation and projection work.
    var beforeProjectionRead: (@Sendable () -> Void)?
    private(set) var projectionComputationCount = 0
    private var deletedPeople: [UUID] = []
    var deletedPersonIDs: Set<UUID> { Set(deletedPeople) }
    var didChange: ((Set<UUID>) -> Void)?
    var didChangeProjection: ((Set<UUID>) -> Void)?

    init(
        loading: Loading = .deferred, directory: URL, canWrite: @escaping () -> Bool = { true },
        write: (@Sendable (Data, URL) throws -> Void)? = nil,
        beforeLoad: (@Sendable () throws -> Void)? = nil
    ) {
        url = directory.appendingPathComponent("voice-library")
        self.canWrite = canWrite
        writeOverride = write
        self.beforeLoad = beforeLoad
        if loading == .immediate {
            adopt(
                Self.load(
                    directory: directory, writable: canWrite(), write: write, beforeLoad: beforeLoad,
                    recoverInterruptedJobs: false))
        }
    }

    /// Shares one load across concurrent callers. Cancellation of a caller must
    /// not cancel library recovery or publish a partial document.
    @discardableResult
    func awaitReady() async -> Bool {
        if !isLoaded {
            if loadingTask == nil {
                let directory = url.deletingLastPathComponent()
                let writable = canWrite()
                let write = writeOverride
                let beforeLoad = beforeLoad
                loadingTask = Task.detached(priority: .utility) {
                    Self.load(
                        directory: directory, writable: writable, write: write, beforeLoad: beforeLoad,
                        recoverInterruptedJobs: true)
                }
            }
            if let task = loadingTask {
                let state = await task.value
                if !isLoaded { adopt(state) }
            }
        }
        if !readable, errorMessage != unavailableError { errorMessage = unavailableError }
        return readable && isLoaded
    }

    /// Workflows whose saved text does not depend on voice data still wait for
    /// loading to finish, but can continue when voice storage is unavailable.
    func awaitLoaded() async {
        _ = await awaitReady()
    }

    private nonisolated static func load(
        directory: URL, writable: Bool, write: (@Sendable (Data, URL) throws -> Void)?,
        beforeLoad: (@Sendable () throws -> Void)?, recoverInterruptedJobs: Bool
    ) -> LoadedState {
        do {
            try beforeLoad?()
            let persistence = try VoiceLibraryPersistence(directory: directory, writable: writable, write: write)
            var document = try persistence.load() ?? VoiceLibraryDocument()
            if writable, document.undo.contains(where: { $0.sequence == nil }) {
                // Rename positional Undo files to stable sequence names in one
                // transaction; an interrupted rename is redone on the next load.
                var previous = VoiceLibraryDocument()
                previous.undo = document.undo
                for index in document.undo.indices {
                    document.undo[index].sequence = index + 1
                    document.undo[index].legacyPosition = nil
                }
                var next = VoiceLibraryDocument()
                next.undo = document.undo
                try persistence.commit(previous: previous, next: next)
            }
            let previousReferences = document
            document.withdrawInvalidSelectedReferences()
            if writable, document != previousReferences {
                try persistence.commit(previous: previousReferences, next: document)
            }
            if recoverInterruptedJobs {
                let previous = document
                for index in document.jobs.indices
                where document.jobs[index].state == .running || document.jobs[index].state == .queued {
                    document.jobs[index].state = .paused
                }
                if previous.jobs != document.jobs {
                    // Checkpoint only jobs; representations remain unopened.
                    var previousJobs = VoiceLibraryDocument()
                    previousJobs.jobs = previous.jobs
                    var nextJobs = VoiceLibraryDocument()
                    nextJobs.jobs = document.jobs
                    if writable { try persistence.commit(previous: previousJobs, next: nextJobs) }
                }
            }
            return LoadedState(persistence: persistence, document: document)
        }
        catch {
            return LoadedState(errorMessage: "Couldn’t open the voice library. \(error.localizedDescription)")
        }
    }

    private func adopt(_ state: LoadedState) {
        persistence = state.persistence
        document = state.document
        readable = state.errorMessage == nil
        unavailableError = state.errorMessage
        errorMessage = state.errorMessage
        publish()
        isLoaded = true
        loadingTask = nil
    }

    /// Await readiness before voice actions. Representations are read only when a
    /// selected example or an explicit association operation needs them.
    func hydratedExample(id: UUID) -> VoiceExample? {
        guard !canonicalCommitInFlight else { return nil }
        guard let persistence, let index = exampleIndices[id] else { return nil }
        if !hydratedIDs.contains(id) {
            do {
                if let representation = try persistence.loadRepresentations(exampleID: id) {
                    document.examples[index].embeddings = representation.embeddings
                }
                hydratedIDs.insert(id)
            }
            catch {
                errorMessage = "Couldn’t load this voice example. \(error.localizedDescription)"
                return nil
            }
        }
        return document.examples[index]
    }

    func hydratedExamples(ids: Set<UUID>) -> [VoiceExample] {
        ids.sorted { $0.uuidString < $1.uuidString }.compactMap { hydratedExample(id: $0) }
    }

    func releaseRepresentations() {
        for id in hydratedIDs {
            guard let index = exampleIndices[id] else { continue }
            document.examples[index].embeddings = []
        }
        hydratedIDs.removeAll()
    }

    private static func metadata(_ example: VoiceExample) -> VoiceExample {
        var value = example
        value.embeddings = []
        return value
    }

    /// Rebuilds every derived index from the document. Used after loading and
    /// for writes that may touch any example, such as merging people.
    @discardableResult
    private func publish() -> Set<UUID> {
        let metadata = document.examples.map(Self.metadata)
        let affected = updateProjectionEvidence(metadata: metadata)
        let representationsChanged = publishedRepresentationsRevision != representationsRevision
        publishedRepresentationsRevision = representationsRevision
        let referenceMetadataChanged = examples != metadata || deletedPeople != document.deletedPersonIDs
        if referenceMetadataChanged || representationsChanged {
            updateReferenceFeedbackProfiles(
                confirmed: referenceMetadataChanged
                    ? metadata.filter { $0.review == .confirmed && !$0.excluded } : referenceFeedbackConfirmedMetadata)
        }
        if referenceMetadataChanged {
            invalidateReviewAudio()
        }
        else if representationsChanged {
            scheduleReviewRepresentationRefresh()
        }
        deletedPeople = document.deletedPersonIDs
        if examples != metadata {
            referenceFeedbackRevision += 1
            examples = metadata
            exampleIndices = Dictionary(uniqueKeysWithValues: metadata.enumerated().map { ($0.element.id, $0.offset) })
            personExampleIDs = [:]
            exactExampleIDs = [:]
            for example in metadata { index(example) }
            hydratedIDs.formIntersection(exampleIndices.keys)
            reviewVectors = reviewVectors.filter { exampleIndices[$0.key] != nil }
        }
        publishDecisionsAndUndo()
        if representationsChanged { referenceFeedbackRevision += 1 }
        return affected
    }

    private func index(_ example: VoiceExample) {
        if let key = VoiceExactReviewDecisions.Key(example) {
            exactExampleIDs[key, default: []].insert(example.id)
        }
        for personID in [example.personID, example.suggestedPersonID, example.namedPersonID].compactMap({ $0 }) {
            personExampleIDs[personID, default: []].insert(example.id)
        }
    }

    private func unindex(_ example: VoiceExample) {
        if let key = VoiceExactReviewDecisions.Key(example) {
            exactExampleIDs[key]?.remove(example.id)
            if exactExampleIDs[key]?.isEmpty == true { exactExampleIDs[key] = nil }
        }
        for personID in [example.personID, example.suggestedPersonID, example.namedPersonID].compactMap({ $0 }) {
            personExampleIDs[personID]?.remove(example.id)
            if personExampleIDs[personID]?.isEmpty == true { personExampleIDs[personID] = nil }
        }
    }

    private func publishDecisionsAndUndo() {
        if decisions != document.decisions {
            decisions = document.decisions
            speakerDecisionIndices = Dictionary(
                decisions.enumerated().map {
                    (SpeakerDecisionKey(meetingID: $0.element.meetingID, speakerID: $0.element.speakerID), $0.offset)
                },
                uniquingKeysWith: { _, latest in latest })
            referenceFeedbackRevision += 1
        }
        canUndo = !document.undo.isEmpty
        reviewUndoID = document.undo.last?.id
        publishJobs()
    }

    /// Publishes a write that replaced or appended only `changes`. Produces the
    /// same indexes, projection evidence and notifications as `publish()`,
    /// visiting the changed examples and their meetings instead of the library.
    private func publish(changes: [(old: VoiceExample?, new: VoiceExample)], decisionsChanged: Bool) -> Set<UUID> {
        guard deletedPeople == document.deletedPersonIDs else { return publish() }
        var nextExamples = examples
        var changedMetadata: [(old: VoiceExample?, new: VoiceExample)] = []
        for change in changes {
            if let old = change.old, let index = exampleIndices[old.id] {
                guard nextExamples[index] != change.new else { continue }
                nextExamples[index] = change.new
            }
            else {
                exampleIndices[change.new.id] = nextExamples.count
                nextExamples.append(change.new)
            }
            changedMetadata.append(change)
        }
        let affected = updateProjectionEvidence(changes: changedMetadata, decisionsChanged: decisionsChanged)
        let representationsChanged = publishedRepresentationsRevision != representationsRevision
        publishedRepresentationsRevision = representationsRevision
        let metadataChanged = !changedMetadata.isEmpty
        if metadataChanged || representationsChanged {
            let confirmedChanged = changedMetadata.contains { change in
                [change.old, change.new].contains { $0?.review == .confirmed && $0?.excluded == false }
            }
            var confirmed = referenceFeedbackConfirmedMetadata
            if confirmedChanged {
                let ids = Set(changedMetadata.map(\.new.id))
                confirmed.removeAll { ids.contains($0.id) }
                confirmed += changedMetadata.map(\.new).filter { $0.review == .confirmed && !$0.excluded }
                confirmed.sort { exampleIndices[$0.id]! < exampleIndices[$1.id]! }
            }
            updateReferenceFeedbackProfiles(confirmed: confirmed)
        }
        if metadataChanged {
            invalidateReviewAudio()
        }
        else if representationsChanged {
            scheduleReviewRepresentationRefresh()
        }
        if metadataChanged {
            referenceFeedbackRevision += 1
            examples = nextExamples
            for change in changedMetadata {
                if let old = change.old { unindex(old) }
                index(change.new)
            }
        }
        publishDecisionsAndUndo()
        if representationsChanged { referenceFeedbackRevision += 1 }
        return affected
    }

    /// Changed records for one write. Examples are complete replacement or new
    /// values; the other collections stay small and are replaced whole.
    private struct VoiceEdit {
        var examples: [VoiceExample] = []
        var decisions: [VoiceSpeakerDecision]?
        var undo: [VoiceLibraryUndo]?
        var jobs: [VoicePreparationJob]?
        /// Meetings to refresh even when their review evidence looks unchanged.
        var reviewedMeetings: Set<UUID> = []

        var isEmpty: Bool { examples.isEmpty && decisions == nil && undo == nil && jobs == nil }

        mutating func set(_ example: VoiceExample) {
            if let index = examples.firstIndex(where: { $0.id == example.id }) {
                examples[index] = example
            }
            else {
                examples.append(example)
            }
        }
    }

    /// Selected references depend on their speaker decision. Excerpt edits
    /// check their own examples; decision changes check every selected reference.
    private func withdrawInvalidSelectedReferences(_ edit: inout VoiceEdit) {
        let decisions = edit.decisions ?? document.decisions
        let deleted = Set(document.deletedPersonIDs)
        let edited = Set(edit.examples.map(\.id))
        var candidates = edit.examples.filter { $0.selectedReference != nil }
        if edit.decisions != nil {
            candidates += document.examples.filter { $0.selectedReference != nil && !edited.contains($0.id) }
        }
        for var example in candidates {
            guard let origin = example.selectedReference,
                deleted.contains(origin.personID)
                    || !decisions.contains(where: {
                        $0.meetingID == origin.meetingID && $0.speakerID == origin.speakerID
                            && $0.personID == origin.personID
                    })
            else { continue }
            let previous = example
            example.personID = nil
            example.review = .unassigned
            if example != previous || edited.contains(example.id) { edit.set(example) }
        }
    }

    /// Partial documents holding only the records the edit changes. Persistence
    /// diffs them like whole documents and writes only the changed files.
    private func partialDocuments(_ edit: VoiceEdit) -> (previous: VoiceLibraryDocument, next: VoiceLibraryDocument) {
        var previous = VoiceLibraryDocument()
        var next = VoiceLibraryDocument()
        for value in edit.examples {
            if let index = exampleIndices[value.id] { previous.examples.append(document.examples[index]) }
            next.examples.append(value)
        }
        if let decisions = edit.decisions {
            previous.decisions = document.decisions
            next.decisions = decisions
        }
        if let undo = edit.undo {
            previous.undo = document.undo
            next.undo = undo
        }
        if let jobs = edit.jobs {
            previous.jobs = document.jobs
            next.jobs = jobs
        }
        return (previous, next)
    }

    /// Applies a committed edit to the document and publishes it. Returns the
    /// meetings whose projection changed and those whose review changed.
    private func apply(_ edit: VoiceEdit, warning: String?) -> (affected: Set<UUID>, reviewed: Set<UUID>) {
        var changes: [(old: VoiceExample?, new: VoiceExample)] = []
        var reviewed = edit.reviewedMeetings
        var changedRepresentations = false
        for value in edit.examples {
            if let index = exampleIndices[value.id] {
                let prior = document.examples[index]
                if prior.embeddings != value.embeddings { changedRepresentations = true }
                if !prior.hasSameReviewEvidence(as: value) { reviewed.formUnion([prior.meetingID, value.meetingID]) }
                if prior.embeddings != value.embeddings { reviewVectors[value.id] = nil }
                document.examples[index] = value
                changes.append((examples[index], Self.metadata(value)))
            }
            else {
                if !value.embeddings.isEmpty { changedRepresentations = true }
                if value.isReviewed || value.namedPersonID != nil { reviewed.insert(value.meetingID) }
                document.examples.append(value)
                changes.append((nil, Self.metadata(value)))
            }
        }
        var decisionsChanged = false
        if let decisions = edit.decisions, decisions != document.decisions {
            reviewed.formUnion(Set(document.decisions).symmetricDifference(Set(decisions)).map(\.meetingID))
            document.decisions = decisions
            decisionsChanged = true
        }
        if let undo = edit.undo { document.undo = undo }
        if let jobs = edit.jobs { document.jobs = jobs }
        if changedRepresentations { representationsRevision += 1 }
        errorMessage = warning
        let affected = publish(changes: changes, decisionsChanged: decisionsChanged)
        hydratedIDs.formUnion(edit.examples.filter { !$0.embeddings.isEmpty }.map(\.id))
        releaseRepresentations()
        return (affected, reviewed)
    }

    /// Synchronous durable write for callers outside the review flow.
    private func commit(_ change: VoiceEdit) -> Bool {
        var edit = change
        guard admitVoiceWrite() else { return false }
        guard readable, canWrite(), let persistence else {
            errorMessage = "The voice library is read-only. Check the data folder before saving changes."
            return false
        }
        withdrawInvalidSelectedReferences(&edit)
        guard !edit.isEmpty else { return true }
        let documents = partialDocuments(edit)
        do {
            try persistence.commit(previous: documents.previous, next: documents.next)
            let result = apply(edit, warning: persistence.maintenanceWarning)
            notifyProjectionChanges(affected: result.affected, reviewed: result.reviewed)
            return true
        }
        catch {
            errorMessage = "Couldn’t save the voice library. \(error.localizedDescription)"
            return false
        }
    }

    /// Durable write with the file work on a worker. The library stays reserved
    /// until the result is published, so later writes keep their order. A true
    /// result means the change is committed, as with the synchronous path.
    private func commitInBackground(_ change: VoiceEdit) async -> Bool {
        var edit = change
        // The suspension below must not let another writer in.
        guard isInsideWriteCommand else {
            assertionFailure("Background voice commits run inside a write command.")
            return false
        }
        guard admitVoiceWrite() else { return false }
        guard readable, canWrite(), let persistence else {
            errorMessage = "The voice library is read-only. Check the data folder before saving changes."
            return false
        }
        withdrawInvalidSelectedReferences(&edit)
        guard !edit.isEmpty else { return true }
        let documents = partialDocuments(edit)
        let snapshot = persistence.snapshot()
        let directory = url.deletingLastPathComponent()
        canonicalCommitInFlight = true
        backgroundCommitCount += 1
        defer { canonicalCommitInFlight = false }
        let hook = beforeBackgroundCommit
        let outcome = await Task.detached(priority: .userInitiated) {
            () -> Result<(VoiceLibraryPersistence.Snapshot, String?), Error> in
            hook?()
            do {
                let worker = try VoiceLibraryPersistence(directory: directory, write: snapshot.write)
                worker.adopt(snapshot)
                try worker.commit(previous: documents.previous, next: documents.next)
                return .success((worker.snapshot(), worker.maintenanceWarning))
            }
            catch { return .failure(error) }
        }.value
        switch outcome {
        case .success(let (state, warning)):
            persistence.adopt(state)
            let result = apply(edit, warning: warning)
            notifyProjectionChanges(affected: result.affected, reviewed: result.reviewed)
            return true
        case .failure(let error):
            errorMessage = "Couldn’t save the voice library. \(error.localizedDescription)"
            return false
        }
    }

    // MARK: Ordered writes

    /// Runs `command` as the only voice writer, after every command queued
    /// before it. Commands run in call order. A command revalidates its inputs
    /// when it starts, because earlier commands may have changed the library;
    /// cancelling the caller cancels the command. Synchronous writes inside it
    /// and canonical saves it awaits share its ownership. A command must never
    /// wait for the meeting queue (`enqueueCanonical`): meeting operations take
    /// their queue position first and then a voice command, so the two queues
    /// are always entered in that order.
    func perform<T: Sendable>(_ command: @escaping @MainActor () async -> T) async -> T {
        if isInsideWriteCommand { return await command() }
        let task = enqueue(command)
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Reserves the next queue position now, from synchronous code, and returns
    /// the command's task. Cancelling the task cancels the command.
    func enqueue<T: Sendable>(_ command: @escaping @MainActor () async -> T) -> Task<T, Never> {
        let previous = writeTail
        queuedWriteCommands += 1
        let task = Task { @MainActor in
            await previous?.value
            currentWriteCommand = Self.currentTaskIdentity
            defer {
                currentWriteCommand = nil
                queuedWriteCommands -= 1
            }
            return await command()
        }
        writeTail = Task { _ = await task.value }
        return task
    }

    /// Commands queued or running; tests use it to force interleavings.
    var pendingWriteCommandCount: Int { queuedWriteCommands }

    private var isInsideWriteCommand: Bool {
        currentWriteCommand != nil && Self.currentTaskIdentity == currentWriteCommand
    }

    /// Identifies the running task while it is alive; nil outside a task.
    private static var currentTaskIdentity: Int? {
        withUnsafeCurrentTask { $0?.hashValue }
    }

    /// Synchronous writes run inside a command, or immediately when no command
    /// is queued; a caller cannot write past queued commands.
    private var mayWriteNow: Bool { isInsideWriteCommand || queuedWriteCommands == 0 }

    /// Read barrier for synchronous representation reads outside a command:
    /// returns once queued writes have published.
    func awaitPendingWrites() async {
        guard !isInsideWriteCommand else { return }
        while queuedWriteCommands > 0, !Task.isCancelled { await writeTail?.value }
    }

    /// Saves a job change in queue order. The change runs immediately when no
    /// command is queued, otherwise its queue position is reserved now. The
    /// task's value is whether the change was saved.
    @discardableResult
    func changeJobs(_ change: @escaping ([VoicePreparationJob]) -> [VoicePreparationJob]?) -> Task<Bool, Never> {
        guard isLoaded, readable else { return Task { false } }
        if isInsideWriteCommand || (mayWriteNow && !canonicalCommitInFlight && pendingDocument == nil) {
            let saved = changeJobsNow(change)
            return Task { saved }
        }
        return enqueue { [self] in changeJobsNow(change) }
    }

    /// Applies a job change in the running command, or when nothing is queued.
    func changeJobsNow(_ change: ([VoicePreparationJob]) -> [VoicePreparationJob]?) -> Bool {
        change(jobs).map { setJobs($0) } ?? false
    }

    /// Whole-document write for operations that can touch any example.
    private func commit(_ documentToSave: VoiceLibraryDocument, changed: Set<UUID> = []) -> Bool {
        var next = documentToSave
        next.withdrawInvalidSelectedReferences()
        guard admitVoiceWrite() else { return false }
        guard mayWriteNow, !canonicalCommitInFlight, pendingDocument == nil, readable, canWrite(), let persistence
        else {
            errorMessage = "The voice library is read-only. Check the data folder before saving changes."
            return false
        }
        do {
            try persistence.commit(previous: document, next: next)
            let reviewed = Self.reviewChangeMeetingIDs(previous: document, next: next).union(changed)
            let affected = publishCommittedVoiceDocument(next, warning: persistence.maintenanceWarning)
            notifyProjectionChanges(affected: affected, reviewed: reviewed)
            return true
        }
        catch {
            errorMessage = "Couldn’t save the voice library. \(error.localizedDescription)"
            return false
        }
    }

    private func publishCommittedVoiceDocument(_ next: VoiceLibraryDocument, warning: String?) -> Set<UUID> {
        let changedRepresentations = next.examples.contains { value in
            guard let index = exampleIndices[value.id] else {
                return !value.embeddings.isEmpty
            }
            return document.examples[index].embeddings != value.embeddings
        }
        if changedRepresentations { reviewVectors.removeAll() }
        document = next
        if changedRepresentations { representationsRevision += 1 }
        errorMessage = warning
        let affected = publish()
        hydratedIDs.formUnion(
            document.examples.filter { !$0.embeddings.isEmpty }.map(\.id))
        releaseRepresentations()
        return affected
    }

    private func notifyProjectionChanges(affected: Set<UUID>, reviewed: Set<UUID>) {
        if !reviewed.isEmpty { didChange?(reviewed) }
        let projectionOnly = affected.subtracting(reviewed)
        if !projectionOnly.isEmpty { didChangeProjection?(projectionOnly) }
    }

    private static func reviewChangeMeetingIDs(previous: VoiceLibraryDocument, next: VoiceLibraryDocument) -> Set<UUID>
    {
        let before = Dictionary(uniqueKeysWithValues: previous.examples.map { ($0.id, $0) })
        let after = Dictionary(uniqueKeysWithValues: next.examples.map { ($0.id, $0) })
        var changed = Set<UUID>()
        for id in Set(before.keys).union(after.keys) {
            if let lhs = before[id], let rhs = after[id] {
                if !lhs.hasSameReviewEvidence(as: rhs) { changed.formUnion([lhs.meetingID, rhs.meetingID]) }
            }
            else if let value = before[id] ?? after[id], value.isReviewed || value.namedPersonID != nil {
                changed.insert(value.meetingID)
            }
        }
        if previous.decisions != next.decisions {
            let changedDecisions = Set(previous.decisions).symmetricDifference(Set(next.decisions))
            changed.formUnion(changedDecisions.map(\.meetingID))
        }
        return changed
    }

    @discardableResult
    func upsert(_ incoming: [VoiceExample], staged: Bool = false) -> Bool {
        defer { if !staged { releaseRepresentations() } }
        if staged, !admitVoiceWrite() { return false }
        guard let edit = upsertEdit(incoming) else { return false }
        if staged {
            // Even an unchanged retry reserves voice writes until meeting publication finishes.
            stage(edit)
            return true
        }
        guard !edit.isEmpty else { return true }
        return commit(edit)
    }

    /// The examples an upsert adds or changes. Nil when a representation
    /// needed for the merge cannot be read.
    private func upsertEdit(_ incoming: [VoiceExample]) -> VoiceEdit? {
        for value in incoming where !value.embeddings.isEmpty {
            if exampleIndices[value.id] != nil, hydratedExample(id: value.id) == nil {
                return nil
            }
        }
        var edit = VoiceEdit()
        var positions: [UUID: Int] = [:]
        for value in incoming {
            if let position = positions[value.id] ?? exampleIndices[value.id].map({ _ in -1 }) {
                let original = position >= 0 ? edit.examples[position] : document.examples[exampleIndices[value.id]!]
                var current = original
                // Preparation may finish after review. Representations and
                // exact-audio quality can change without replacing decisions.
                guard current.range == value.range else { continue }
                if current.audioRevision == value.audioRevision, let quality = value.currentSampleQuality {
                    current.sampleQuality = quality
                }
                if current.audioRevision == value.audioRevision {
                    current.detectedSpeakerSpans = value.detectedSpeakerSpans
                    current.attributionTurn = value.attributionTurn
                    current.detectedSpeakerID = value.detectedSpeakerID
                    current.detectedSpeakerResultID = value.detectedSpeakerResultID
                    current.detectedSpeakerConfiguration = value.detectedSpeakerConfiguration
                }
                for embedding in value.embeddings where embedding.isValid {
                    if current.embeddings.first(where: { $0.type == embedding.type }) == embedding { continue }
                    current.transcriptAssociation = nil
                    current.embeddings.removeAll { $0.type == embedding.type }
                    current.embeddings.append(embedding)
                }
                guard current != original else { continue }
                if position >= 0 {
                    edit.examples[position] = current
                }
                else {
                    positions[value.id] = edit.examples.count
                    edit.examples.append(current)
                }
            }
            else {
                positions[value.id] = edit.examples.count
                edit.examples.append(value)
            }
        }
        return edit
    }

    @discardableResult
    func addRepresentation(exampleID: UUID, embedding: TypedVoiceEmbedding) -> Bool {
        guard embedding.isValid, var example = referenceExample(id: exampleID), audioIsCurrent(example)
        else { return false }
        example.embeddings = [embedding]
        return upsert([example])
    }

    /// Preparation work since the last checkpoint. Each completion carries the
    /// metadata it was prepared from, so the save can check it is still current.
    /// Why an example finished without a new representation.
    enum PreparationSkip: Sendable, Equatable {
        /// Removed or excluded; it needs no representation while it stays so.
        case excluded
        /// The current scan already found its audio unusable.
        case unusable
    }

    struct PreparationCheckpoint: Sendable {
        var type: EmbeddingType
        /// Examples counted as prepared: each needs a valid representation of
        /// `type`, either incoming here or already saved.
        var completions: [UUID] = []
        var skipped: [UUID: PreparationSkip] = [:]
        var sources: [UUID: VoiceExample] = [:]
        var representations: [UUID: TypedVoiceEmbedding] = [:]
    }

    struct PreparationSaveResult: Sendable {
        var accepted: [UUID]
        /// Completions that no longer hold; they need preparing again.
        var rejected: Set<UUID>
    }

    /// Saves prepared representations and the job receipt in one transaction,
    /// with the file work off the main actor. Each completion is checked once
    /// the command owns the library: a prepared example needs its unchanged
    /// source and a valid representation, and a skipped one needs its reason
    /// to still hold. `updateJobs` receives only the completions that passed,
    /// and returns nil to abandon the save, for example when the job stopped.
    func savePreparation(
        _ checkpoint: PreparationCheckpoint,
        updateJobs:
            @escaping @MainActor (_ jobs: [VoicePreparationJob], _ accepted: [UUID], _ rejected: Set<UUID>)
            -> [VoicePreparationJob]?
    ) async -> PreparationSaveResult? {
        await perform { [self] in
            guard admitVoiceWrite() else { return nil }
            defer { releaseRepresentations() }
            var audioChecks: [String: Bool] = [:]
            @MainActor func audioCurrent(_ example: VoiceExample) -> Bool {
                guard example.audioRevision != nil else { return true }
                let key = "\(example.meetingID)|\(example.audioFile ?? "")|\(example.audioRevision ?? "")"
                if let checked = audioChecks[key] { return checked }
                let checked = audioIsCurrent(example)
                audioChecks[key] = checked
                return checked
            }
            @MainActor func sameSource(_ source: VoiceExample?, _ current: VoiceExample) -> Bool {
                guard let source else { return false }
                return source.range == current.range && source.audioRevision == current.audioRevision
                    && audioCurrent(current)
            }
            var accepted: [UUID] = []
            var rejected = Set<UUID>()
            var incoming: [VoiceExample] = []
            for id in checkpoint.completions {
                let representation = checkpoint.representations[id].flatMap {
                    $0.type == checkpoint.type && $0.isValid ? $0 : nil
                }
                guard let current = referenceExample(id: id) else {
                    // A removed example has nothing left to prepare.
                    accepted.append(id)
                    continue
                }
                if let representation, current.excluded || sameSource(checkpoint.sources[id], current) {
                    var example = current
                    example.embeddings = [representation]
                    incoming.append(example)
                    accepted.append(id)
                }
                else if current.excluded {
                    accepted.append(id)
                }
                else if sameSource(checkpoint.sources[id], current),
                    hydratedExample(id: id)?.voiceEmbeddings.contains(where: {
                        $0.type == checkpoint.type && $0.isValid
                    }) == true
                {
                    accepted.append(id)
                }
                else {
                    rejected.insert(id)
                }
            }
            for (id, reason) in checkpoint.skipped.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
                guard let current = referenceExample(id: id), !current.excluded else {
                    accepted.append(id)
                    continue
                }
                switch reason {
                case .excluded:
                    // Restored since it was skipped, so it needs preparing.
                    rejected.insert(id)
                case .unusable:
                    if let source = checkpoint.sources[id], sameSource(source, current),
                        current.currentSampleQuality == source.currentSampleQuality,
                        current.currentSampleQuality?.issue != nil
                    {
                        accepted.append(id)
                    }
                    else {
                        rejected.insert(id)
                    }
                }
            }
            guard let updated = updateJobs(jobs, accepted, rejected), var edit = upsertEdit(incoming) else {
                return nil
            }
            let nextJobs = updated.map { job in
                var value = job
                value.estimatedRemainingSeconds = nil
                return value
            }
            if nextJobs != document.jobs { edit.jobs = nextJobs }
            if !edit.isEmpty {
                guard await commitInBackground(edit) else { return nil }
            }
            return PreparationSaveResult(accepted: accepted, rejected: rejected)
        }
    }

    func examples(for personID: UUID) -> [VoiceExample] {
        (personExampleIDs[personID] ?? []).compactMap { id in exampleIndices[id].map { examples[$0] } }
            .sorted { $0.createdAt < $1.createdAt }
    }

    /// A captured question also depends on decisions stored on exact aliases.
    func reviewEvidence(for requestedIDs: Set<UUID>) -> [VoiceExample] {
        var ids = requestedIDs
        for id in requestedIDs {
            guard let index = exampleIndices[id], let key = VoiceExactReviewDecisions.Key(examples[index]) else {
                continue
            }
            ids.formUnion(exactExampleIDs[key] ?? [])
        }
        return ids.compactMap { id in exampleIndices[id].map { examples[$0] } }
    }

    /// Reference projection also needs exact aliases with cleared identities or
    /// rejections. Resolve that small evidence set through publication indexes.
    func referenceEvidence(for personID: UUID) -> [VoiceExample] {
        let associated = examples(for: personID)
        var ids = Set(associated.map(\.id))
        for example in associated {
            if let key = VoiceExactReviewDecisions.Key(example) {
                ids.formUnion(exactExampleIDs[key] ?? [])
            }
        }
        return ids.compactMap { id in exampleIndices[id].map { examples[$0] } }
    }

    private func appendingUndo(_ entry: VoiceLibraryUndo) -> [VoiceLibraryUndo] {
        var history = VoiceLibraryDocument()
        history.undo = document.undo
        history.appendUndo(entry)
        return history.undo
    }

    /// Excerpt decisions update selected evidence and compatible exact aliases.
    /// Whole-speaker edits use assign(meetingID:speakerID:personID:) explicitly.
    private func excerptEdit(ids: Set<UUID>, _ change: (inout VoiceExample) -> Void) -> VoiceEdit? {
        let indices = ids.compactMap { exampleIndices[$0] }.sorted()
        guard !indices.isEmpty else { return nil }
        var edit = VoiceEdit()
        // Excerpt decisions leave speaker decisions unchanged, so the entry stores none.
        edit.undo = appendingUndo(
            .init(examples: indices.map { VoiceExampleReviewSnapshot(document.examples[$0]) }, decisions: nil))
        for index in indices {
            var value = document.examples[index]
            value.transcriptAssociation = nil
            change(&value)
            edit.examples.append(value)
            edit.reviewedMeetings.insert(value.meetingID)
        }
        return edit
    }

    /// Equivalent records retain provider provenance, but one excerpt decision
    /// updates compatible aliases in the same transaction and Undo snapshot.
    /// A different explicit identity remains a visible conflict for review.
    private func exactReviewIDs(_ ids: Set<UUID>) -> Set<UUID> {
        var identities: [VoiceExactReviewDecisions.Key: Set<UUID?>] = [:]
        for id in ids {
            guard let index = exampleIndices[id], let key = VoiceExactReviewDecisions.Key(document.examples[index])
            else { continue }
            identities[key, default: []].insert(
                document.examples[index].personID ?? document.examples[index].namedPersonID)
        }
        var result = ids
        for (key, selected) in identities {
            for id in exactExampleIDs[key] ?? [] {
                guard let index = exampleIndices[id] else { continue }
                let identity = document.examples[index].personID ?? document.examples[index].namedPersonID
                if identity == nil || selected.contains(identity) { result.insert(id) }
            }
        }
        return result
    }

    /// The edit an excerpt review action makes against the current document.
    private func reviewEdit(_ action: VoiceReviewAction, expectedUndoID: UUID?) -> VoiceEdit? {
        switch action {
        case .confirm(let ids, let personID):
            guard !document.deletedPersonIDs.contains(personID) else { return nil }
            return excerptEdit(ids: exactReviewIDs(ids)) {
                if let previous = $0.personID ?? $0.namedPersonID ?? $0.suggestedPersonID,
                    previous != personID, !$0.rejectedPersonIDs.contains(previous)
                {
                    $0.rejectedPersonIDs.append(previous)
                }
                $0.personID = personID
                $0.selectedReference = nil
                $0.namedPersonID = nil
                $0.suggestedPersonID = nil
                $0.review = .confirmed
                $0.rejectedPersonIDs.removeAll { $0 == personID }
                $0.excluded = false
                $0.manuallyCleared = false
            }
        case .reject(let ids, let personID, let restoreExcluded):
            return excerptEdit(ids: exactReviewIDs(ids)) {
                // Correcting Ignore to an identity rejection restores the excerpt for
                // other people in the same atomic, reversible decision.
                if restoreExcluded { $0.excluded = false }
                if !$0.rejectedPersonIDs.contains(personID) { $0.rejectedPersonIDs.append(personID) }
                if $0.personID == personID {
                    $0.personID = nil
                    $0.selectedReference = nil
                }
                if $0.namedPersonID == personID { $0.namedPersonID = nil }
                if $0.suggestedPersonID == personID { $0.suggestedPersonID = nil }
                $0.review = $0.personID == nil ? .rejected : .confirmed
            }
        case .clear(let ids):
            // Removing an association applies to compatible records of the same audio,
            // so profile evidence and review presentation retain the same decision.
            return excerptEdit(ids: exactReviewIDs(ids)) {
                $0.personID = nil
                $0.selectedReference = nil
                $0.namedPersonID = nil
                $0.suggestedPersonID = nil
                $0.review = .unassigned
                $0.manuallyCleared = true
            }
        case .exclude(let ids, let excluded):
            return excerptEdit(ids: exactReviewIDs(ids)) { $0.excluded = excluded }
        case .merge(let ids), .split(let ids):
            let group = UUID()
            return excerptEdit(ids: ids) {
                $0.groupID = group
                $0.manuallyGrouped = true
            }
        case .undo:
            // Undoing a created person also removes it; MeetingStore stages that with the directory.
            guard document.undo.last?.createdPerson == nil else { return nil }
            return undoEdit(expectedUndoID: expectedUndoID)
        }
    }

    /// Saves an excerpt review decision with the file work off the main actor.
    /// Callers in the canonical queue keep decision and Undo order.
    func review(_ action: VoiceReviewAction, expectedUndoID: UUID? = nil) async -> Bool {
        await perform { [self] in
            guard !Task.isCancelled, admitVoiceWrite(),
                let edit = reviewEdit(action, expectedUndoID: expectedUndoID)
            else { return false }
            return await commitInBackground(edit)
        }
    }

    @discardableResult
    func confirm(ids: Set<UUID>, personID: UUID) -> Bool {
        reviewEdit(.confirm(ids: ids, personID: personID), expectedUndoID: nil).map { commit($0) } ?? false
    }

    /// Converts an edit to the whole-document form a canonical save expects.
    private func stage(_ edit: VoiceEdit) {
        var next = document
        var indices = exampleIndices
        for value in edit.examples {
            if let index = indices[value.id] {
                next.examples[index] = value
            }
            else {
                indices[value.id] = next.examples.count
                next.examples.append(value)
            }
        }
        if let decisions = edit.decisions { next.decisions = decisions }
        if let undo = edit.undo { next.undo = undo }
        if let jobs = edit.jobs { next.jobs = jobs }
        pendingDocument = next
        pendingChangedExampleIDs = edit.decisions == nil ? Set(edit.examples.map(\.id)) : nil
    }

    /// Naming a proposed group is one reversible action. Only an explicitly
    /// confirmed excerpt contributes identity evidence to automatic matching.
    @discardableResult
    func nameGroup(
        ids: Set<UUID>, confirmedExampleID: UUID?, personID: UUID,
        createdPerson: Person? = nil, staged: Bool = false
    ) -> Bool {
        guard admitVoiceWrite(), !document.deletedPersonIDs.contains(personID), !ids.isEmpty,
            confirmedExampleID.map(ids.contains) ?? true
        else { return false }
        let anchorIDs = confirmedExampleID.map { exactReviewIDs([$0]) } ?? []
        // Explicitly naming one stored sample has the same restorative intent
        // as Confirm. Naming a proposed group still respects other exclusions.
        let namesSingleSample = confirmedExampleID.map { ids == Set([$0]) } ?? false
        let associatedIDs = ids.union(anchorIDs)
        let indices = associatedIDs.compactMap { exampleIndices[$0] }.sorted()
        guard indices.count == associatedIDs.count else { return false }
        let exactDecisions = VoiceExactReviewDecisions(reviewEvidence(for: associatedIDs))
        let eligible = indices.filter {
            let original = document.examples[$0]
            let example = exactDecisions.applying(to: original)
            let anchor = anchorIDs.contains(example.id)
            if namesSingleSample && anchor { return true }
            return !example.excluded && (!example.manuallyCleared || (anchor && !original.manuallyCleared))
                && (!example.rejectedPersonIDs.contains(personID) || anchorIDs.contains(example.id))
                && (example.personID == nil || example.personID == personID || anchorIDs.contains(example.id))
        }
        guard !eligible.isEmpty,
            confirmedExampleID.map({ id in eligible.contains { document.examples[$0].id == id } }) ?? true
        else { return false }
        var edit = VoiceEdit()
        edit.undo = appendingUndo(
            .init(
                createdPerson: createdPerson,
                examples: eligible.map { VoiceExampleReviewSnapshot(document.examples[$0]) }, decisions: nil))
        let groupID = eligible.map { document.examples[$0].groupID }.min { $0.uuidString < $1.uuidString }!
        for index in eligible {
            var value = document.examples[index]
            value.transcriptAssociation = nil
            value.groupID = groupID
            value.manuallyGrouped = true
            if anchorIDs.contains(value.id) {
                let previous = value.personID ?? value.namedPersonID ?? value.suggestedPersonID
                if let previous, previous != personID, !value.rejectedPersonIDs.contains(previous) {
                    value.rejectedPersonIDs.append(previous)
                }
                value.rejectedPersonIDs.removeAll { $0 == personID }
                value.personID = personID
                value.namedPersonID = nil
                value.suggestedPersonID = nil
                value.review = .confirmed
                value.selectedReference = nil
                value.excluded = false
                value.manuallyCleared = false
            }
            else if value.review != .confirmed {
                value.namedPersonID = personID
                value.suggestedPersonID = personID
                value.review = .suggested
            }
            edit.examples.append(value)
            edit.reviewedMeetings.insert(value.meetingID)
        }
        if staged {
            stage(edit)
            return true
        }
        return commit(edit)
    }

    @discardableResult
    func reject(ids: Set<UUID>, personID: UUID, restoreExcluded: Bool = false) -> Bool {
        reviewEdit(.reject(ids: ids, personID: personID, restoreExcluded: restoreExcluded), expectedUndoID: nil)
            .map { commit($0) } ?? false
    }

    @discardableResult
    func clear(ids: Set<UUID>) -> Bool {
        reviewEdit(.clear(ids: ids), expectedUndoID: nil).map { commit($0) } ?? false
    }

    @discardableResult
    func exclude(ids: Set<UUID>, excluded: Bool = true) -> Bool {
        reviewEdit(.exclude(ids: ids, excluded: excluded), expectedUndoID: nil).map { commit($0) } ?? false
    }

    @discardableResult
    func merge(ids: Set<UUID>) -> Bool {
        reviewEdit(.merge(ids: ids), expectedUndoID: nil).map { commit($0) } ?? false
    }

    @discardableResult
    func split(ids: Set<UUID>) -> Bool {
        reviewEdit(.split(ids: ids), expectedUndoID: nil).map { commit($0) } ?? false
    }

    @discardableResult
    func groupSuggestions(ids: Set<UUID>) -> Bool {
        let group = UUID()
        let eligible = ids.compactMap { exampleIndices[$0] }.sorted().filter {
            !document.examples[$0].manuallyGrouped && !document.examples[$0].isReviewed
                && document.examples[$0].rejectedPersonIDs.isEmpty
        }
        guard eligible.count > 1 else { return true }
        var edit = VoiceEdit()
        for index in eligible {
            var value = document.examples[index]
            value.groupID = group
            edit.examples.append(value)
        }
        return commit(edit)
    }

    /// Estimates are presentation state. Updating one must not write a recovery checkpoint.
    func setJobTimeEstimate(_ estimate: Double?, jobID: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }), jobs[index].state == .running else { return }
        jobTimeEstimates[jobID] = estimate
        guard jobs[index].estimatedRemainingSeconds != estimate else { return }
        jobs[index].estimatedRemainingSeconds = estimate
    }

    private func publishJobs() {
        let active = Set(
            document.jobs.filter { $0.state == .running && $0.progressPhase == "Preparing voice examples" }.map(\.id))
        jobTimeEstimates = jobTimeEstimates.filter { active.contains($0.key) }
        let presented = document.jobs.map { job in
            var value = job
            value.estimatedRemainingSeconds = jobTimeEstimates[job.id]
            return value
        }
        if jobs != presented { jobs = presented }
    }

    @discardableResult
    func setJobs(_ jobs: [VoicePreparationJob]) -> Bool {
        let jobs = jobs.map { job in
            var value = job
            value.estimatedRemainingSeconds = nil
            return value
        }
        guard isLoaded else { return false }
        guard jobs != document.jobs else { return true }
        guard admitVoiceWrite() else { return false }
        guard mayWriteNow, !canonicalCommitInFlight, pendingDocument == nil, readable, canWrite(), let persistence
        else {
            errorMessage = "The voice library is read-only. Check the data folder before saving changes."
            return false
        }
        // A progress checkpoint is a jobs-only delta. It neither visits example
        // metadata nor reads or compares any cached voice representations.
        var previous = VoiceLibraryDocument()
        previous.jobs = document.jobs
        var next = VoiceLibraryDocument()
        next.jobs = jobs
        do {
            try persistence.commit(previous: previous, next: next)
            document.jobs = jobs
            publishJobs()
            errorMessage = persistence.maintenanceWarning
            return true
        }
        catch {
            errorMessage = "Couldn’t save voice preparation progress. \(error.localizedDescription)"
            return false
        }
    }

    /// Restores the latest Undo entry. Keeps newly discovered evidence and
    /// embeddings from background work.
    private func undoEdit(expectedUndoID: UUID?) -> VoiceEdit? {
        guard let previous = document.undo.last,
            expectedUndoID == nil || previous.id == expectedUndoID
        else { return nil }
        var edit = VoiceEdit()
        edit.undo = Array(document.undo.dropLast())
        for state in previous.examples {
            guard let index = exampleIndices[state.id] else { continue }
            var value = document.examples[index]
            state.restore(&value)
            edit.set(value)
            edit.reviewedMeetings.insert(value.meetingID)
        }
        if previous.decisions != nil {
            var restored = previous.restoringDecisions(document.decisions)
            // Undo owns human decisions. A later recognition outcome for the same
            // assignment generation survives an unrelated review action's snapshot.
            for index in restored.indices {
                let decision = restored[index]
                guard let personID = decision.personID,
                    let current = referenceDecision(
                        meetingID: decision.meetingID, speakerID: decision.speakerID, personID: personID),
                    current.referenceSelectionID == decision.referenceSelectionID,
                    decision.referenceSelectionID != nil || current.referenceSelectionResult != nil
                else { continue }
                restored[index].referenceSelectionPending = current.referenceSelectionPending
                restored[index].referenceSelectionResult = current.referenceSelectionResult
            }
            edit.decisions = restored
        }
        return edit
    }

    @discardableResult
    func undo(expectedUndoID: UUID? = nil, staged: Bool = false) -> Bool {
        guard let previous = document.undo.last,
            expectedUndoID == nil || previous.id == expectedUndoID
        else { return false }
        if staged, !admitVoiceWrite() { return false }
        guard previous.createdPerson == nil else {
            // Removing a created person touches every example that refers to it.
            return undoPersonCreation(previous, staged: staged)
        }
        guard let edit = undoEdit(expectedUndoID: expectedUndoID) else { return false }
        if staged {
            stage(edit)
            return true
        }
        return commit(edit)
    }

    private func undoPersonCreation(_ previous: VoiceLibraryUndo, staged: Bool) -> Bool {
        guard let created = previous.createdPerson, var edit = undoEdit(expectedUndoID: previous.id) else {
            return false
        }
        var next = document
        for value in edit.examples {
            if let index = exampleIndices[value.id] { next.examples[index] = value }
        }
        if let decisions = edit.decisions { next.decisions = decisions }
        next.undo = edit.undo ?? next.undo
        if !next.deletedPersonIDs.contains(created.id) { next.deletedPersonIDs.append(created.id) }
        for index in next.examples.indices {
            if next.examples[index].transcriptAssociation?.personID == created.id {
                next.examples[index].transcriptAssociation = nil
            }
            if next.examples[index].suggestedPersonID == created.id {
                next.examples[index].suggestedPersonID = nil
            }
        }
        edit.examples = []
        if staged {
            pendingDocument = next
            pendingChangedExampleIDs = nil
            return true
        }
        return commit(next, changed: edit.reviewedMeetings)
    }

    /// Confirmed samples are usable with the model that produced them, even
    /// when their source recording is unavailable for playback.
    func matchingPeople(from people: [Person]) async throws -> [Person] {
        try await matchingResult(from: people, includeSuggestions: false).profiles
    }

    func reviewCandidates(for personID: UUID) async throws -> [VoiceExample] {
        try await reviewSnapshot(for: [personID], includeUnnamedGroups: false).candidates[personID] ?? []
    }

    func reviewCandidates(for personIDs: Set<UUID>) async throws -> [UUID: [VoiceExample]] {
        try await reviewSnapshot(for: personIDs, includeUnnamedGroups: false).candidates
    }

    /// Counts and dialogs use these exact queues. Refresh also checks recording
    /// files changed outside the library, such as a moved or replaced recording.
    func reviewSnapshot(
        for personIDs: Set<UUID>, forceRefresh: Bool = false, policy: VoiceMatchingPolicy = .default,
        includeUnnamedGroups: Bool = true
    )
        async throws -> VoiceReviewSnapshot
    {
        if forceRefresh { invalidateReviewAudio() }
        reviewSnapshotReaders += 1
        defer { reviewSnapshotReaders -= 1 }
        while true {
            let evidence = try await readReviewEvidence()
            try Task.checkCancellation()
            let activePeople = personIDs.subtracting(deletedPeople)
            let key = ReviewSnapshotKey(
                people: activePeople, policy: policy.normalized, includeUnnamedGroups: includeUnnamedGroups)
            if let cached = reviewSnapshots[key] { return cached }
            let revision = reviewEvidenceRevision
            let result: VoiceReviewSnapshot
            do {
                let groups =
                    includeUnnamedGroups
                    ? try await preparedReviewGroups(evidence, policy: key.policy, revision: revision) : []
                guard revision == reviewEvidenceRevision, reviewEvidence != nil else { continue }
                if let cached = reviewSnapshots[key] { return cached }
                if reviewSnapshotOperations[key] == nil {
                    reviewSnapshotOperations[key] = .init(
                        revision: revision,
                        task: Task.detached(priority: .utility) {
                            try Task.checkCancellation()
                            let result = VoiceReviewSnapshot.make(
                                hydrated: evidence.hydrated, metadata: evidence.metadata,
                                playableIDs: evidence.playableIDs, personIDs: activePeople, revision: revision,
                                policy: key.policy, preparedGroups: groups)
                            try Task.checkCancellation()
                            return result
                        })
                }
                let operation = reviewSnapshotOperations[key]!
                let reader = UUID()
                reviewSnapshotOperations[key]?.readers.insert(reader)
                defer { releaseSnapshotReader(reader, key: key, operationID: operation.id) }
                result = try await withTaskCancellationHandler {
                    try await operation.task.value
                } onCancel: {
                    Task { @MainActor [weak self] in
                        self?.releaseSnapshotReader(reader, key: key, operationID: operation.id)
                    }
                }
                try Task.checkCancellation()
            }
            catch {
                try Task.checkCancellation()
                if revision != reviewEvidenceRevision { continue }
                throw error
            }
            guard revision == reviewEvidenceRevision, reviewEvidence != nil else { continue }
            if reviewSnapshots.count >= 8 { reviewSnapshots.removeAll() }
            reviewSnapshots[key] = result
            return result
        }
    }

    /// Compatibility for workflows that inspect all stored groups. Ineligible
    /// members remain linked evidence and never become playback questions.
    func identificationGroups(policy: VoiceMatchingPolicy = .default) async throws -> [VoiceIdentificationGroup] {
        while true {
            let evidence = try await readReviewEvidence()
            let revision = reviewEvidenceRevision
            do {
                return try await preparedReviewGroups(evidence, policy: policy.normalized, revision: revision)
            }
            catch {
                try Task.checkCancellation()
                if revision != reviewEvidenceRevision { continue }
                throw error
            }
        }
    }

    private func releaseSnapshotReader(_ reader: UUID, key: ReviewSnapshotKey, operationID: UUID) {
        guard reviewSnapshotOperations[key]?.id == operationID else { return }
        reviewSnapshotOperations[key]?.readers.remove(reader)
        if reviewSnapshotOperations[key]?.readers.isEmpty == true {
            reviewSnapshotOperations[key]?.task.cancel()
            reviewSnapshotOperations[key] = nil
        }
    }

    private func releaseGroupReader(_ reader: UUID, policy: VoiceMatchingPolicy, operationID: UUID) {
        guard reviewGroupOperations[policy]?.id == operationID else { return }
        reviewGroupOperations[policy]?.readers.remove(reader)
        if reviewGroupOperations[policy]?.readers.isEmpty == true {
            reviewGroupOperations[policy]?.task.cancel()
            reviewGroupOperations[policy] = nil
        }
    }

    private func preparedReviewGroups(_ evidence: ReviewEvidence, policy: VoiceMatchingPolicy, revision: Int)
        async throws -> [VoiceIdentificationGroup]
    {
        try Task.checkCancellation()
        if let groups = reviewGroups[policy] { return groups }
        if reviewGroupOperations[policy] == nil {
            let beforeRead = beforeReviewGrouping
            let previous = previousReviewGroups[policy] ?? []
            reviewGroupingComputationCount += 1
            reviewGroupOperations[policy] = .init(
                revision: revision,
                task: Task.detached(priority: .utility) {
                    try Task.checkCancellation()
                    beforeRead?()
                    let groups = VoiceReviewSnapshot.groups(
                        hydrated: evidence.hydrated, metadata: evidence.metadata,
                        playableIDs: evidence.playableIDs, policy: policy)
                    // Grouping's synchronous cancellation sentinel must never become
                    // a published singleton/empty presentation or enter this cache.
                    try Task.checkCancellation()
                    return VoiceReviewGroupIdentity.preserving(groups, previous: previous)
                })
        }
        let operation = reviewGroupOperations[policy]!
        let reader = UUID()
        reviewGroupOperations[policy]?.readers.insert(reader)
        defer { releaseGroupReader(reader, policy: policy, operationID: operation.id) }
        let groups = try await withTaskCancellationHandler {
            try await operation.task.value
        } onCancel: {
            Task { @MainActor [weak self] in self?.releaseGroupReader(reader, policy: policy, operationID: operation.id)
            }
        }
        try Task.checkCancellation()
        guard revision == reviewEvidenceRevision, reviewEvidence != nil else { throw CancellationError() }
        if reviewGroups.count >= 4 { reviewGroups.removeAll() }
        if previousReviewGroups.count >= 4, previousReviewGroups[policy] == nil { previousReviewGroups.removeAll() }
        previousReviewGroups[policy] = groups
        reviewGroups[policy] = groups
        return groups
    }

    /// Call after a recording is deleted or its audio is replaced. Decision and
    /// audio changes invalidate immediately, including a pending model refresh.
    func invalidateReviewAudio() {
        reviewMetadataRevision += 1
        refreshReviewEvidence()
    }

    private func refreshReviewEvidence() {
        reviewRepresentationRefresh?.cancel()
        reviewRepresentationRefresh = nil
        reviewRepresentationRefreshStarted = nil
        reviewEvidenceRevision += 1
        invalidateReviewCache()
    }

    private func scheduleReviewRepresentationRefresh() {
        let now = Date()
        if reviewRepresentationRefreshStarted == nil { reviewRepresentationRefreshStarted = now }
        // Publish after 300 ms of quiet, bounding continuous batches to two
        // seconds. Let an active read finish before publishing its refresh.
        let elapsed = now.timeIntervalSince(reviewRepresentationRefreshStarted!)
        scheduleReviewRepresentationRefresh(after: max(0, min(0.3, 2 - elapsed)))
    }

    private func scheduleReviewRepresentationRefresh(after delay: Double) {
        reviewRepresentationRefresh?.cancel()
        reviewRepresentationRefresh = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) }
            catch { return }
            guard let self else { return }
            if self.reviewRead != nil || self.reviewSnapshotReaders > 0 {
                self.scheduleReviewRepresentationRefresh(after: 0.1)
                return
            }
            self.refreshReviewEvidence()
        }
    }

    private func invalidateReviewCache() {
        for operation in reviewSnapshotOperations.values { operation.task.cancel() }
        for operation in reviewGroupOperations.values { operation.task.cancel() }
        reviewSnapshotOperations.removeAll()
        reviewGroupOperations.removeAll()
        reviewGroups.removeAll()
        reviewRead?.task.cancel()
        reviewRead = nil
        reviewEvidence = nil
        reviewSnapshots.removeAll()
    }

    private func readReviewEvidence() async throws -> ReviewEvidence {
        while true {
            try Task.checkCancellation()
            guard await awaitReady(), let persistence else {
                throw ServiceError(errorMessage ?? "The voice library is unavailable. Try again.")
            }
            // A save owns its pending document until publication. Waiting keeps
            // an expected write race out of persistent UI errors.
            if canonicalCommitInFlight || pendingDocument != nil {
                if queuedWriteCommands > 0, !isInsideWriteCommand {
                    await awaitPendingWrites()
                }
                else {
                    // A change staged outside a command clears when its save finishes.
                    try await Task.sleep(for: .milliseconds(20))
                }
                continue
            }
            if let reviewEvidence { return reviewEvidence }
            let revision = reviewEvidenceRevision
            let snapshot = persistence.snapshot()
            if reviewRead == nil {
                let metadata = examples
                let directory = url.deletingLastPathComponent()
                let beforeRead = beforeReviewRead
                let beforeValidation = beforeReviewValidation
                let cachedVectors = reviewVectors
                reviewRead = ReviewRead(
                    revision: revision,
                    task: Task.detached(priority: .utility) {
                        let backend = try VoiceLibraryPersistence(directory: directory, writable: false)
                        backend.adopt(snapshot)
                        let reusable = cachedVectors
                        let exactDecisions = VoiceExactReviewDecisions(metadata)
                        let active = metadata.map { exactDecisions.applying(to: $0) }.filter {
                            !$0.excluded && !$0.manuallyCleared
                        }
                        let dependencies = try backend.profileDependencyRevisions(
                            exampleIDs: active.map(\.id), includeRepresentations: false)
                        try beforeRead?()
                        var hydrated: [VoiceExample] = []
                        var playable = Set<UUID>()
                        var vectors: [UUID: ReviewVector] = [:]
                        for original in active {
                            try Task.checkCancellation()
                            var example = original
                            if example.range != nil, example.audioRevision != nil,
                                let folder = try? MeetingFolderLocation.resolve(
                                    id: example.meetingID, directory: directory),
                                let file = example.audioFile,
                                Self.revision(url: folder.appendingPathComponent(file)) == example.audioRevision
                            {
                                playable.insert(example.id)
                            }
                            // Confirmed evidence can still identify other excerpts
                            // when its original recording is unavailable.
                            guard example.review == .confirmed || playable.contains(example.id) else { continue }
                            let fileRevision = try backend.currentRepresentationRevision(exampleID: example.id)
                            if let cached = reusable[example.id], cached.revision == fileRevision {
                                example.embeddings = cached.embeddings
                            }
                            else {
                                example.embeddings =
                                    try backend.loadReviewRepresentations(
                                        exampleID: example.id, dependencies: dependencies)?.embeddings ?? []
                            }
                            vectors[example.id] = .init(revision: fileRevision, embeddings: example.embeddings)
                            hydrated.append(example)
                        }
                        try beforeValidation?()
                        try backend.validateProfileDependencies(dependencies)
                        return ReviewEvidence(
                            metadata: metadata, hydrated: hydrated, playableIDs: playable, vectors: vectors)
                    })
            }
            let operation = reviewRead!
            do {
                let result = try await operation.task.value
                try Task.checkCancellation()
                guard reviewRead?.id == operation.id, revision == reviewEvidenceRevision,
                    !canonicalCommitInFlight, pendingDocument == nil
                else { continue }
                reviewRead = nil
                reviewEvidence = result
                reviewVectors = result.vectors
                return result
            }
            catch {
                try Task.checkCancellation()
                let invalidated = reviewRead?.id != operation.id
                if reviewRead?.id == operation.id { reviewRead = nil }
                if invalidated || revision != reviewEvidenceRevision
                    || persistence.snapshot().revision != snapshot.revision
                    || canonicalCommitInFlight || pendingDocument != nil
                {
                    continue
                }
                throw error
            }
        }
    }

    private func matchingResult(from people: [Person], includeSuggestions: Bool, policy: VoiceMatchingPolicy = .default)
        async throws
        -> VoiceMatchingWorker.Output
    {
        try Task.checkCancellation()
        // Background saves are short; matching reads the state they publish.
        await awaitPendingWrites()
        try Task.checkCancellation()
        guard readable, isLoaded, !canonicalCommitInFlight, pendingDocument == nil, let persistence else {
            throw ServiceError("The voice library is unavailable for matching.")
        }
        let snapshot = persistence.snapshot()
        let input = VoiceMatchingWorker.Input(
            directory: url.deletingLastPathComponent(), persistence: snapshot, examples: examples,
            people: people, deletedPeople: deletedPeople, includeSuggestions: includeSuggestions,
            policy: policy.normalized)
        if includeSuggestions { invalidateMatchingPolicy(input.policy) }
        for mode in Array(matchingOperations.keys) {
            guard let operation = matchingOperations[mode] else { continue }
            if operation.input.persistence.revision != snapshot.revision
                || operation.input.persistence.fileRevisions != snapshot.fileRevisions
                || operation.input.people != people
                || (mode && includeSuggestions && operation.input.policy != input.policy)
            {
                operation.task.cancel()
                matchingOperations[mode] = nil
            }
        }
        if matchingOperations[includeSuggestions] == nil {
            let worker = matchingWorker
            let beforeRead = beforeMatchingRead
            let beforeValidation = beforeMatchingValidation
            matchingOperations[includeSuggestions] = MatchingOperation(
                input: input,
                task: Task(priority: .utility) {
                    try await worker.run(input, beforeRead: beforeRead, beforeValidation: beforeValidation)
                })
        }
        let id = matchingOperations[includeSuggestions]!.id
        let token = UUID()
        matchingOperations[includeSuggestions]!.waiters.insert(token)
        let task = matchingOperations[includeSuggestions]!.task
        defer { releaseMatchingWaiter(token, operationID: id) }
        let result: VoiceMatchingWorker.Output
        do {
            result = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                Task { @MainActor [weak self] in self?.releaseMatchingWaiter(token, operationID: id) }
            }
        }
        catch {
            // A review made while reading is expected invalidation, not a storage failure.
            guard !Task.isCancelled, readable, !canonicalCommitInFlight, pendingDocument == nil,
                persistence.snapshot().revision == snapshot.revision,
                examples == input.examples, deletedPeople == input.deletedPeople
            else { throw CancellationError() }
            throw error
        }
        try Task.checkCancellation()
        // No suspension between this validation and returning profiles or applying suggestions.
        guard readable, !canonicalCommitInFlight, pendingDocument == nil,
            persistence.snapshot().revision == snapshot.revision,
            persistence.snapshot().fileRevisions == snapshot.fileRevisions,
            examples == input.examples, deletedPeople == input.deletedPeople,
            !includeSuggestions || latestSuggestionPolicy == input.policy
        else { throw CancellationError() }
        return result
    }

    private func releaseMatchingWaiter(_ token: UUID, operationID: UUID) {
        guard let mode = matchingOperations.first(where: { $0.value.id == operationID })?.key else { return }
        matchingOperations[mode]?.waiters.remove(token)
        if matchingOperations[mode]?.waiters.isEmpty == true {
            matchingOperations[mode]?.task.cancel()
            matchingOperations[mode] = nil
        }
    }

    func matchingBlockReason(for example: VoiceExample) -> String? {
        hasConflictingReview(example) ? "Conflicting person assignments · Not used for matching" : nil
    }

    private func hasConflictingReview(_ example: VoiceExample) -> Bool {
        guard let range = example.range else { return false }
        return examples.contains { other in
            guard other.id != example.id, other.meetingID == example.meetingID,
                other.audioRevision == example.audioRevision, other.review == .confirmed,
                other.personID != example.personID, !other.excluded, let otherRange = other.range
            else { return false }
            return otherRange.overlaps(range)
        }
    }

    /// File identity and modification metadata invalidate replacement and edits
    /// without rereading hours of audio on the UI actor.
    nonisolated static func revision(url: URL) -> String? {
        // Full attributesOfItem also resolves owner/group accounts through
        // Directory Services. Matching checks many records while holding a file
        // lock; request only the fields used by the existing revision format.
        // A fresh URL prevents cached resource values hiding external edits.
        let fresh = URL(fileURLWithPath: url.path)
        guard
            let values = try? fresh.resourceValues(forKeys: [
                .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey,
            ]),
            values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize,
            let modified = values.contentModificationDate
        else { return nil }
        return "\(size):\(modified.timeIntervalSince1970)"
    }

    func audioIsCurrent(_ example: VoiceExample) -> Bool {
        guard let range = example.range, let revision = example.audioRevision,
            let folder = try? MeetingFolderLocation.resolve(
                id: example.meetingID, directory: url.deletingLastPathComponent())
        else { return false }
        return Self.revision(url: folder.appendingPathComponent(range.audioFile)) == revision
    }

    func availabilityReason(for example: VoiceExample) -> String? {
        guard let range = example.range else {
            if let passage = example.firstPassage {
                guard
                    let folder = try? MeetingFolderLocation.resolve(
                        id: example.meetingID, directory: url.deletingLastPathComponent()),
                    Self.revision(url: folder.appendingPathComponent(passage.audioFile)) != nil
                else { return "The recording audio is unavailable." }
                return "No separate speech excerpt was found. Open the first speaker passage to review the recording."
            }
            return example.sourceResolutionIssue
                ?? "This sample has no saved audio excerpt. Find a playable example in its recording."
        }
        guard
            let folder = try? MeetingFolderLocation.resolve(
                id: example.meetingID, directory: url.deletingLastPathComponent()),
            let revision = Self.revision(url: folder.appendingPathComponent(range.audioFile))
        else { return "The recording audio is unavailable." }
        guard let recorded = example.audioRevision else {
            return "The saved excerpt has not been checked against its recording."
        }
        return recorded == revision
            ? nil : "The recording audio changed. Find a new excerpt to play this sample."
    }

    /// Locate playback audio while preserving the sample’s identity and model representations.
    @discardableResult
    func resolveLegacyExample(exampleID: UUID, meeting: Meeting, directory: URL, reportError: Bool = true)
        -> VoiceExample?
    {
        guard let index = document.examples.firstIndex(where: { $0.id == exampleID && $0.meetingID == meeting.id })
        else { return nil }
        guard let example = hydratedExample(id: exampleID) else { return nil }
        guard example.range == nil else { return example }
        guard let resolved = VoiceExampleResolution.resolve(example, meeting: meeting) else {
            if reportError {
                errorMessage =
                    "The original speaker could not be identified in this recording. Use Find Voices in Recordings to find new examples."
            }
            return nil
        }
        var next = document
        next.examples[index].firstPassage = resolved.firstPassage
        next.examples[index].sourceResolutionIssue = resolved.unavailableReason
        if let range = resolved.range, range.isValid,
            let revision = Self.revision(url: directory.appendingPathComponent(range.audioFile))
        {
            let sourceChanged = meeting.speakers.contains { speaker in
                (speaker.id == resolved.speakerID || speaker.voiceReviewOrigin?.speakerID == resolved.speakerID)
                    && speaker.voiceSampleRange?.audioFile == range.audioFile
                    && speaker.voiceSampleRevision.map { $0 != revision } == true
            }
            if sourceChanged {
                next.examples[index].firstPassage = nil
                next.examples[index].sourceResolutionIssue =
                    "The recording audio changed. Find a new excerpt to play this sample."
            }
            else {
                next.examples[index].transcriptAssociation = nil
                next.examples[index].detectedSpeakerID = nil
                next.examples[index].detectedSpeakerSpans = nil
                next.examples[index].audioFile = range.audioFile
                next.examples[index].audioRevision = revision
                next.examples[index].start = range.start
                next.examples[index].end = range.end
                next.examples[index].spans = range.spans
                next.examples[index].source = range.source
                next.examples[index].speakerID = resolved.speakerID
            }
        }
        let changed: Set<UUID> = example.review == .rejected || example.manuallyCleared ? [meeting.id] : []
        guard next.examples == document.examples || commit(next, changed: changed) else { return nil }
        return hydratedExample(id: exampleID)
    }

    func suggestReviewedPeople(from people: [Person], policy: VoiceMatchingPolicy = .default) async {
        do { try await suggestReviewedPeopleResult(from: people, policy: policy) }
        catch is CancellationError {}
        catch {
            errorMessage = "Couldn’t prepare voice matches. \(error.localizedDescription)"
        }
    }

    /// Settings invalidate an older matching publication before the coalesced
    /// refresh reaches its worker. Reviewed profiles and embeddings remain valid.
    func invalidateMatchingPolicy(_ policy: VoiceMatchingPolicy) {
        guard latestSuggestionPolicy != policy.normalized else { return }
        latestSuggestionPolicy = policy.normalized
        let affected = Set(
            projectionExamples.compactMap { id, examples in
                examples.contains { $0.transcriptAssociation != nil } ? id : nil
            })
        invalidateDecisionProjections(meetingIDs: affected)
        if !affected.isEmpty { didChangeProjection?(affected) }
        if let operation = matchingOperations[true], operation.input.policy != latestSuggestionPolicy {
            operation.task.cancel()
            matchingOperations[true] = nil
        }
    }

    func suggestReviewedPeopleResult(from people: [Person], policy: VoiceMatchingPolicy = .default) async throws {
        // Matching reads a snapshot; a write queued meanwhile makes it stale, so
        // the command publishes only when the library is still at that revision.
        for _ in 0..<3 {
            let result = try await matchingResult(from: people, includeSuggestions: true, policy: policy)
            try Task.checkCancellation()
            let revision = persistence?.snapshot().revision
            let outcome: Bool? = await perform { [self] in
                guard !Task.isCancelled else { return false }
                guard persistence?.snapshot().revision == revision else { return nil }
                return await applySuggestions(result)
            }
            try Task.checkCancellation()
            switch outcome {
            case true?: return
            case false?: throw ServiceError(errorMessage ?? "Couldn’t save voice matches.")
            case nil: continue
            }
        }
        // Writes kept arriving; the next matching request applies current suggestions.
    }

    private func applySuggestions(_ result: VoiceMatchingWorker.Output) async -> Bool {
        var edit = VoiceEdit()
        for suggestion in result.suggestions {
            guard let index = exampleIndices[suggestion.exampleID], document.examples[index].acceptsSuggestions else {
                continue
            }
            var value = document.examples[index]
            let personID = value.namedPersonID ?? suggestion.personID
            value.suggestedPersonID = personID
            let association = suggestion.transcriptAssociation
            value.transcriptAssociation =
                association?.isValid == true
                    && (value.namedPersonID == nil || value.namedPersonID == association?.personID)
                ? association : nil
            value.review = personID == nil ? .unassigned : .suggested
            if value != document.examples[index] { edit.set(value) }
        }
        return edit.isEmpty ? true : await commitInBackground(edit)
    }

    @discardableResult
    func suggest(exampleID: UUID, personID: UUID?) -> Bool {
        defer { releaseRepresentations() }
        guard let index = exampleIndices[exampleID], document.examples[index].acceptsSuggestions else { return true }
        let candidate = allowedSuggestion(
            for: document.examples[index], personID: document.examples[index].namedPersonID ?? personID)
        var value = document.examples[index]
        guard value.suggestedPersonID != candidate || value.transcriptAssociation != nil else { return true }
        value.transcriptAssociation = nil
        value.suggestedPersonID = candidate
        value.review = candidate == nil ? .unassigned : .suggested
        return commit(VoiceEdit(examples: [value]))
    }

    private func allowedSuggestion(for example: VoiceExample, personID: UUID?) -> UUID? {
        let effective = VoiceExactReviewDecisions(reviewEvidence(for: [example.id])).applying(to: example)
        guard let personID, !document.deletedPersonIDs.contains(personID),
            effective.acceptsSuggestions, !effective.rejectedPersonIDs.contains(personID)
        else { return nil }
        return personID
    }

    @discardableResult
    func ingest(meeting: Meeting, directory: URL) -> Bool {
        guard let additions = ingestAdditions(meeting: meeting, directory: directory) else { return false }
        return upsert(additions)
    }

    /// Stages a diarization result's new examples for the canonical save that
    /// writes the meeting, so their files are written off the main actor in the
    /// same transaction. Rare repairs of older examples still commit first, as
    /// `ingest` does, because the transcript projection depends on them.
    func stageDiarizationExamples(meeting: Meeting, directory: URL, turnExamples: [VoiceExample]) -> Bool {
        guard let additions = ingestAdditions(meeting: meeting, directory: directory) else { return false }
        return upsert(additions + turnExamples, staged: true)
    }

    /// Withdraws a staged change that will not reach a canonical save.
    func cancelStagedChanges() {
        guard !canonicalCommitInFlight, pendingDocument != nil, mayWriteNow else { return }
        pendingDocument = nil
        pendingChangedExampleIDs = nil
        releaseRepresentations()
    }

    /// Saved-speaker examples a meeting adds. Nil when a needed repair failed.
    private func ingestAdditions(meeting: Meeting, directory: URL) -> [VoiceExample]? {
        // One pass collects the meeting's examples; repairs below refresh it.
        var meetingExamples = examples.filter { $0.meetingID == meeting.id }
        for example in meetingExamples where example.range == nil {
            _ = resolveLegacyExample(exampleID: example.id, meeting: meeting, directory: directory, reportError: false)
        }
        meetingExamples = examples.filter { $0.meetingID == meeting.id }
        var additions: [VoiceExample] = []
        for speaker in meeting.speakers
        where speaker.canAssignPerson && speaker.voiceReviewOrigin == nil && speaker.independentTurnAttribution != true
        {
            if meetingExamples.contains(where: { $0.speakerID == speaker.id && audioIsCurrent($0) }) {
                continue
            }
            let pending = meetingExamples.filter {
                $0.speakerID == speaker.id && $0.isPlayable && $0.audioRevision == nil
            }
            if !pending.isEmpty {
                for value in pending { guard hydratedExample(id: value.id) != nil else { return nil } }
                var edit = VoiceEdit()
                for value in pending {
                    guard let index = exampleIndices[value.id], let file = value.audioFile else { continue }
                    var repaired = document.examples[index]
                    repaired.transcriptAssociation = nil
                    repaired.audioRevision = Self.revision(url: directory.appendingPathComponent(file))
                    edit.examples.append(repaired)
                }
                guard commit(edit) else { return nil }
                meetingExamples = examples.filter { $0.meetingID == meeting.id }
                continue
            }
            let embedding = speaker.resolvedVoiceEmbedding.flatMap {
                SpeakerRecognition.isValid($0.values) ? $0 : nil
            }
            let sourceChanged =
                speaker.voiceSampleRange.map { range in
                    speaker.voiceSampleRevision.map {
                        Self.revision(url: directory.appendingPathComponent(range.audioFile)) != $0
                    } ?? false
                } ?? false
            let reference = VoiceExample(meetingID: meeting.id, speakerID: speaker.id, source: speaker.track)
            let resolved = sourceChanged ? nil : VoiceExampleResolution.resolve(reference, meeting: meeting)
            let range = sourceChanged ? nil : (speaker.voiceSampleRange ?? resolved?.range)
            guard range?.isValid == true || embedding != nil else { continue }
            let prior = meetingExamples.first { $0.speakerID == speaker.id }
            if range == nil, let embedding, let prior,
                hydratedExample(id: prior.id)?.embeddings.contains(embedding) == true
            {
                continue
            }
            additions.append(
                VoiceExample(
                    meetingID: meeting.id, speakerID: speaker.id, source: range?.source ?? speaker.track,
                    audioFile: range?.audioFile,
                    audioRevision: range.flatMap { Self.revision(url: directory.appendingPathComponent($0.audioFile)) },
                    start: range?.start, end: range?.end,
                    suggestedPersonID: speaker.personID ?? prior?.suggestedPersonID,
                    review: (speaker.personID ?? prior?.suggestedPersonID) == nil ? .unassigned : .suggested,
                    embeddings: embedding.map { [$0] } ?? [],
                    groupID: prior.flatMap { $0.manuallyGrouped ? $0.groupID : nil } ?? speaker.id,
                    origin: .savedSpeaker, firstPassage: resolved?.firstPassage, spans: range?.spans,
                    detectedSpeakerID: speaker.id.uuidString,
                    detectedSpeakerResultID: meeting.speakerLabelSource?.resultID,
                    detectedSpeakerSpans: meeting.transcript.filter { $0.speakerID == speaker.id && $0.end > $0.start }
                        .map { .init(start: $0.start, end: $0.end) }))
        }
        return additions
    }

    @discardableResult
    func assign(
        meetingID: UUID, speakerID: UUID, personID: UUID?, staged: Bool = false,
        previousPersonID: UUID? = nil, exampleID: UUID? = nil,
        preservePreviousSpeakerDecision: Bool = true, updateReferenceEvidence: Bool = true,
        relatedExampleID: UUID? = nil
    ) -> Bool {
        guard admitVoiceWrite() else { return false }
        guard mayWriteNow, !canonicalCommitInFlight, pendingDocument == nil, readable, canWrite(), persistence != nil
        else {
            return false
        }
        var relatedIDs = Set<UUID>()
        if let relatedExampleID, let index = exampleIndices[relatedExampleID],
            document.examples[index].meetingID == meetingID
        {
            relatedIDs.insert(relatedExampleID)
            if let key = VoiceExactReviewDecisions.Key(document.examples[index]) {
                relatedIDs.formUnion(exactExampleIDs[key] ?? [])
            }
        }
        // Whole-speaker choices touch every example of that speaker in the meeting.
        let indices = document.examples.indices.filter { index in
            let example = document.examples[index]
            return example.id == exampleID || relatedIDs.contains(example.id)
                || (exampleID == nil && example.meetingID == meetingID && example.speakerID == speakerID)
        }
        var edit = VoiceEdit()
        let key = VoiceSpeakerDecisionKey(meetingID: meetingID, speakerID: speakerID)
        var undoDecisions: [VoiceSpeakerDecision]?
        if exampleID == nil {
            // Undo restores only this speaker's decision, including a recorded
            // earlier identity when the speaker had no decision of its own.
            undoDecisions = document.decisions.filter { VoiceSpeakerDecisionKey($0) == key }
            if preservePreviousSpeakerDecision, undoDecisions?.isEmpty == true {
                undoDecisions = [.init(meetingID: meetingID, speakerID: speakerID, personID: previousPersonID)]
            }
            var decisions = document.decisions.filter { VoiceSpeakerDecisionKey($0) != key }
            decisions.append(
                .init(
                    meetingID: meetingID, speakerID: speakerID, personID: personID,
                    referenceSelectionPending: !updateReferenceEvidence && personID != nil ? true : nil,
                    referenceSelectionID: !updateReferenceEvidence && personID != nil ? UUID() : nil))
            edit.decisions = decisions
        }
        edit.undo = appendingUndo(
            .init(
                examples: indices.map { VoiceExampleReviewSnapshot(document.examples[$0]) },
                decisions: undoDecisions, decisionKeys: undoDecisions == nil ? nil : [key]))
        for index in indices {
            var value = document.examples[index]
            defer { edit.examples.append(value) }
            if !updateReferenceEvidence {
                // Transcript identity and reference-audio review have separate
                // purposes. Keep explicit evidence and pending reviews intact.
                value.transcriptAssociation = nil
                value.suggestedPersonID = nil
                continue
            }
            if let rejected = value.personID ?? value.suggestedPersonID ?? value.transcriptAssociation?.personID,
                rejected != personID, !value.rejectedPersonIDs.contains(rejected)
            {
                value.rejectedPersonIDs.append(rejected)
            }
            value.transcriptAssociation = nil
            value.personID = personID
            value.namedPersonID = nil
            value.suggestedPersonID = nil
            value.review = personID == nil ? .rejected : .confirmed
            if let personID { value.rejectedPersonIDs.removeAll { $0 == personID } }
        }
        edit.reviewedMeetings = [meetingID]
        if staged {
            stage(edit)
            return true
        }
        return commit(edit)
    }

    func hasManualIdentity(meetingID: UUID, speakerID: UUID, personID: UUID) -> Bool {
        !document.deletedPersonIDs.contains(personID)
            && document.decisions.contains {
                $0.meetingID == meetingID && $0.speakerID == speakerID && $0.personID == personID
            }
    }

    private var canSaveSelectedReference: Bool {
        isLoaded && mayWriteNow && !canonicalCommitInFlight && pendingDocument == nil && readable && canWrite()
            && persistence != nil
    }

    @discardableResult
    func finishReferenceSelection(
        meetingID: UUID, speakerID: UUID, personID: UUID,
        result: VoiceReferenceSelectionResult? = nil, expectedSelectionID: UUID? = nil
    ) -> Bool {
        guard canSaveSelectedReference,
            let index = document.decisions.firstIndex(where: {
                $0.meetingID == meetingID && $0.speakerID == speakerID && $0.personID == personID
            })
        else { return false }
        if let expectedSelectionID,
            document.decisions[index].referenceSelectionID != expectedSelectionID
        {
            return false
        }
        let pending = result?.outcome == .scanNeeded
        guard
            document.decisions[index].referenceSelectionPending != pending
                || (result != nil && document.decisions[index].referenceSelectionResult != result)
        else { return true }
        var decisions = document.decisions
        decisions[index].referenceSelectionPending = pending
        if let result { decisions[index].referenceSelectionResult = result }
        return commit(VoiceEdit(decisions: decisions))
    }

    func referenceDecision(meetingID: UUID, speakerID: UUID, personID: UUID) -> VoiceSpeakerDecision? {
        guard let index = speakerDecisionIndices[.init(meetingID: meetingID, speakerID: speakerID)],
            decisions[index].personID == personID
        else { return nil }
        return decisions[index]
    }

    func referenceExample(id: UUID) -> VoiceExample? {
        exampleIndices[id].map { examples[$0] }
    }

    /// Publication already has metadata and persisted file revisions in memory.
    /// Resolve cross-person conflicts once here; a view lookup never reads files
    /// or scans all examples to discover whether its profile changed.
    /// `confirmed` lists confirmed, included examples in document order.
    private func updateReferenceFeedbackProfiles(confirmed: [VoiceExample]) {
        let deleted = Set(document.deletedPersonIDs)
        let groups: [UUID: [VoiceExample]]
        if confirmed != referenceFeedbackConfirmedMetadata || deleted != referenceFeedbackDeletedPeople {
            let conflicts = VoiceReviewConflicts.confirmedExampleIDs(in: confirmed)
            let eligible = confirmed.filter {
                !conflicts.contains($0.id) && $0.personID.map { !deleted.contains($0) } == true
            }
            groups = Dictionary(grouping: eligible, by: { $0.personID! }).mapValues {
                $0.sorted { $0.id.uuidString < $1.id.uuidString }
            }
            referenceFeedbackConfirmedMetadata = confirmed
            referenceFeedbackDeletedPeople = deleted
        }
        else {
            // Progress and representation updates do not repeat global conflict
            // sorting or rebuild unchanged effective metadata groups.
            groups = referenceFeedbackProfiles.mapValues(\.examples)
        }
        let files = persistence?.snapshot().fileRevisions ?? [:]
        referenceFeedbackFileRevisions = files
        var updated: [UUID: ReferenceFeedbackProfile] = [:]
        for (personID, examples) in groups {
            var revisions: [String: String] = [:]
            for example in examples {
                for path in ["examples/\(example.id.uuidString).json", "representations/\(example.id.uuidString).json"]
                {
                    revisions[path] = files[path]
                }
            }
            if let prior = referenceFeedbackProfiles[personID], prior.examples == examples,
                prior.fileRevisions == revisions
            {
                updated[personID] = prior
            }
            else {
                updated[personID] = .init(
                    examples: examples, fileRevisions: revisions,
                    exampleIDs: Set(examples.map(\.id)), revision: UUID())
            }
        }
        referenceFeedbackProfiles = updated
    }

    func referenceFeedbackDependency(
        personID: UUID, result: VoiceReferenceSelectionResult?
    ) -> VoiceReferenceFeedbackDependency {
        let profile = referenceFeedbackProfiles[personID]
        let sample = result?.sampleID.flatMap { referenceExample(id: $0) }
        let representation = result?.sampleID.flatMap {
            referenceFeedbackFileRevisions["representations/\($0.uuidString).json"]
        }
        return .init(
            profileRevision: profile?.revision, sample: sample, representationRevision: representation,
            profileEligible: result?.sampleID.map { profile?.exampleIDs.contains($0) == true } ?? false)
    }

    /// Ask the same cached profile builder used by recognition. Saved embeddings
    /// can remain usable when their original audio is unavailable for playback.
    func referenceSampleUsage(
        result: VoiceReferenceSelectionResult, personID: UUID, people: [Person]
    ) async throws -> VoiceReferenceSampleUsage {
        guard let sampleID = result.sampleID, let example = referenceExample(id: sampleID),
            example.personID == personID, example.review == .confirmed,
            !example.excluded, !example.manuallyCleared, example.audioRevision == result.audioRevision
        else { return .unavailable }
        let dependency = referenceFeedbackDependency(personID: personID, result: result)
        // A different person's commit may cancel the shared matching snapshot.
        // Retry only while this row's own evidence is unchanged, and stop after
        // a bounded number of attempts instead of keeping a spinner alive.
        for attempt in 0..<3 {
            do {
                let profiles = try await matchingPeople(from: people)
                try Task.checkCancellation()
                guard referenceFeedbackDependency(personID: personID, result: result) == dependency else {
                    throw CancellationError()
                }
                return profiles.first { $0.id == personID }?.voiceSamples.contains { $0.speakerID == sampleID } == true
                    ? .available : .stored
            }
            catch is CancellationError {
                try Task.checkCancellation()
                guard referenceFeedbackDependency(personID: personID, result: result) == dependency else {
                    throw CancellationError()
                }
                if attempt == 2 { throw ServiceError("Voice recognition is changing. Check this sample again.") }
                await Task.yield()
            }
        }
        throw CancellationError()
    }

    @discardableResult
    func restartReferenceSelection(meetingID: UUID, speakerID: UUID, personID: UUID) -> Bool {
        guard canSaveSelectedReference,
            let index = document.decisions.firstIndex(where: {
                $0.meetingID == meetingID && $0.speakerID == speakerID && $0.personID == personID
            })
        else { return false }
        var decisions = document.decisions
        decisions[index].referenceSelectionPending = true
        decisions[index].referenceSelectionID = UUID()
        decisions[index].referenceSelectionResult = nil
        return commit(VoiceEdit(decisions: decisions))
    }

    /// The worker cannot promote stale identity or replace an explicit excerpt review.
    func acceptSelectedReference(_ example: VoiceExample, personID: UUID, speakerID: UUID) -> Bool {
        guard canSaveSelectedReference,
            hasManualIdentity(meetingID: example.meetingID, speakerID: speakerID, personID: personID),
            example.currentSampleQuality?.issue == nil, example.currentSampleQuality != nil,
            audioIsCurrent(example), !example.embeddings.isEmpty,
            example.embeddings.allSatisfy(\.isValid),
            !document.examples.contains(where: {
                $0.meetingID == example.meetingID && $0.audioRevision == example.audioRevision
                    && $0.range == example.range && $0.isReviewed && $0.selectedReference == nil
            })
        else { return false }
        var selected = example
        selected.personID = personID
        selected.review = .confirmed
        selected.selectedReference = .init(meetingID: example.meetingID, speakerID: speakerID, personID: personID)
        if let index = exampleIndices[selected.id] {
            guard document.examples[index].selectedReference != nil else { return false }
        }
        var edit = VoiceEdit(examples: [selected])
        if let decision = document.decisions.firstIndex(where: {
            $0.meetingID == example.meetingID && $0.speakerID == speakerID && $0.personID == personID
        }) {
            var decisions = document.decisions
            decisions[decision].referenceSelectionPending = false
            decisions[decision].referenceSelectionResult = .init(
                outcome: .sampleAdded, sampleID: selected.id, audioRevision: selected.audioRevision)
            edit.decisions = decisions
        }
        return commit(edit)
    }

    struct CanonicalCommit: Sendable {
        var previous: VoiceLibraryDocument
        var next: VoiceLibraryDocument
        var persistence: VoiceLibraryPersistence.Snapshot
        /// Examples the staged write replaced or appended, when known.
        var changedExampleIDs: Set<UUID>? = nil
    }
    private func admitVoiceWrite() -> Bool {
        guard isLoaded else {
            errorMessage = "The voice library is still opening. Wait for it to finish, then try again."
            return false
        }
        guard readable else { return false }
        guard mayWriteNow, !canonicalCommitInFlight, pendingDocument == nil else {
            errorMessage = "Voice changes are still saving. Wait for them to finish, then try again."
            return false
        }
        return true
    }
    func beginCanonicalCommit() throws -> CanonicalCommit? {
        // Only the command that staged the change, or an unqueued caller, saves it.
        guard var pendingDocument, currentWriteCommand == nil || isInsideWriteCommand else { return nil }
        pendingDocument.withdrawInvalidSelectedReferences()
        guard !canonicalCommitInFlight, let persistence else { throw ServiceError("The voice library is unavailable.") }
        canonicalCommitInFlight = true
        return CanonicalCommit(
            previous: document, next: pendingDocument, persistence: persistence.snapshot(),
            changedExampleIDs: pendingChangedExampleIDs)
    }

    /// The edit a staged write made, when it named its examples and the
    /// document has not changed since staging.
    private func canonicalEdit(_ commit: CanonicalCommit) -> VoiceEdit? {
        guard let ids = commit.changedExampleIDs, commit.previous.decisions == commit.next.decisions,
            commit.previous.deletedPersonIDs == commit.next.deletedPersonIDs,
            commit.previous.examples.count == document.examples.count,
            commit.next.examples.count >= document.examples.count
        else { return nil }
        var edit = VoiceEdit()
        for id in ids.compactMap({ exampleIndices[$0] }).sorted() { edit.examples.append(commit.next.examples[id]) }
        let appended = commit.next.examples[document.examples.count...]
        guard appended.allSatisfy({ ids.contains($0.id) }) else { return nil }
        edit.examples += appended
        if commit.next.undo != document.undo { edit.undo = commit.next.undo }
        if commit.next.jobs != document.jobs { edit.jobs = commit.next.jobs }
        return edit
    }
    func finishCanonicalCommit(
        _ commit: CanonicalCommit?, state: VoiceLibraryPersistence.Snapshot?, committed: Bool,
        refreshFailed: Bool = false
    ) {
        guard let commit else { return }
        var affected = Set<UUID>()
        var reviewed = Set<UUID>()
        defer {
            canonicalCommitInFlight = false
            pendingDocument = nil
            pendingChangedExampleIDs = nil
            if committed { notifyProjectionChanges(affected: affected, reviewed: reviewed) }
        }
        if refreshFailed {
            readable = false
            errorMessage = "Couldn’t refresh the voice library after saving. Reopen the library before changing voices."
            unavailableError = errorMessage
        }
        else if let state {
            persistence?.adopt(state)
        }
        if committed {
            if let edit = canonicalEdit(commit) {
                (affected, reviewed) = apply(edit, warning: errorMessage)
                return
            }
            reviewed = Self.reviewChangeMeetingIDs(previous: commit.previous, next: commit.next)
            let changedRepresentations = commit.next.examples.contains { value in
                guard let index = exampleIndices[value.id] else { return !value.embeddings.isEmpty }
                return commit.previous.examples[index].embeddings != value.embeddings
            }
            if changedRepresentations { reviewVectors.removeAll() }
            document = commit.next
            if changedRepresentations { representationsRevision += 1 }
            affected = publish()
            hydratedIDs.formUnion(document.examples.filter { !$0.embeddings.isEmpty }.map(\.id))
            releaseRepresentations()
        }
    }

    private static func isProjectionEvidence(_ example: VoiceExample) -> Bool {
        example.review == .confirmed || example.transcriptAssociation != nil || !example.rejectedPersonIDs.isEmpty
            || example.manuallyCleared
    }

    /// Incremental form of `updateProjectionEvidence(metadata:)` for the
    /// meetings of changed examples, and for decisions when they changed.
    private func updateProjectionEvidence(
        changes: [(old: VoiceExample?, new: VoiceExample)], decisionsChanged: Bool
    ) -> Set<UUID> {
        var meetings = Set<UUID>()
        for change in changes {
            if let old = change.old, Self.isProjectionEvidence(old) { meetings.insert(old.meetingID) }
            if Self.isProjectionEvidence(change.new) { meetings.insert(change.new.meetingID) }
        }
        let changedIDs = Set(changes.map(\.new.id))
        var affected = Set<UUID>()
        for id in meetings {
            var values = (projectionExamples[id] ?? []).filter { !changedIDs.contains($0.id) }
            values += changes.map(\.new).filter { $0.meetingID == id && Self.isProjectionEvidence($0) }
            values.sort { exampleIndices[$0.id]! < exampleIndices[$1.id]! }
            let evidence = values.isEmpty ? nil : values.map(ProjectionEvidence.init)
            if projectionEvidence[id] != evidence { affected.insert(id) }
            projectionExamples[id] = values.isEmpty ? nil : values
            projectionEvidence[id] = evidence
            projectionAudioFiles[id] = values.isEmpty ? nil : Set(values.compactMap { $0.range?.audioFile })
        }
        if decisionsChanged {
            let nextDecisions = Dictionary(grouping: document.decisions, by: \.meetingID)
            for id in Set(projectionDecisions.keys).union(nextDecisions.keys)
            where projectionDecisions[id] != nextDecisions[id] {
                affected.insert(id)
            }
            projectionDecisions = nextDecisions
        }
        for id in affected {
            projectionRevisions[id, default: 0] += 1
            projectionCache[id] = nil
        }
        return affected
    }

    private func updateProjectionEvidence(metadata: [VoiceExample]) -> Set<UUID> {
        let nextExamples = Dictionary(grouping: metadata.filter(Self.isProjectionEvidence), by: \.meetingID)
        let nextEvidence = nextExamples.mapValues { $0.map(ProjectionEvidence.init) }
        let nextDecisions = Dictionary(grouping: document.decisions, by: \.meetingID)
        let ids = Set(projectionExamples.keys).union(nextExamples.keys)
            .union(projectionDecisions.keys).union(nextDecisions.keys)
        var affected = Set<UUID>()
        for id in ids where projectionEvidence[id] != nextEvidence[id] || projectionDecisions[id] != nextDecisions[id] {
            affected.insert(id)
            projectionRevisions[id, default: 0] += 1
            projectionCache[id] = nil
        }
        projectionExamples = nextExamples
        projectionEvidence = nextEvidence
        projectionAudioFiles = nextExamples.mapValues { Set($0.compactMap { $0.range?.audioFile }) }
        projectionDecisions = nextDecisions
        if deletedPeople != document.deletedPersonIDs {
            projectionDeletedPeopleRevision += 1
            projectionCache.removeAll()
            affected.formUnion(ids)
        }
        return affected
    }

    /// Paths from filesystem reconciliation include audio-only changes that do
    /// not alter the disposable meeting index or canonical meeting documents.
    @discardableResult
    func invalidateDecisionProjections(paths: [URL], root: URL, rebuild: Bool) -> Set<UUID> {
        let roots = Set([root.standardizedFileURL.path, LibraryFileMonitor.canonicalRoot(root).path])
        var ids = Set<UUID>()
        var all = rebuild
        for url in paths {
            let path = url.standardizedFileURL.path
            if roots.contains(path) {
                all = true
                break
            }
            guard let prefix = roots.first(where: { path.hasPrefix($0 + "/") }) else { continue }
            let components = path.dropFirst(prefix.count + 1).split(separator: "/")
            guard components.first == "meetings" else { continue }
            guard components.count > 1 else {
                all = true
                break
            }
            guard let id = MeetingFolderLocation.identity(String(components[1])) else {
                // Top-level sidecars and unfinished imports do not affect saved
                // meetings. A deeper malformed path still requests recovery.
                if components.count == 2 { continue }
                all = true
                break
            }
            if components.count <= 2 {
                ids.insert(id)
            }
            else {
                let relative = components.dropFirst(2).joined(separator: "/")
                if projectionAudioFiles[id]?.contains(relative) == true {
                    ids.insert(id)
                }
            }
        }
        if all {
            ids.formUnion(projectionRevisions.keys)
            ids.formUnion(projectionCache.keys)
        }
        invalidateDecisionProjections(meetingIDs: ids)
        return ids
    }

    /// Filesystem reconciliation calls this when a meeting's audio may have changed.
    func invalidateDecisionProjections(meetingIDs: Set<UUID>) {
        for id in meetingIDs {
            projectionRevisions[id, default: 0] += 1
            projectionCache[id] = nil
        }
    }

    private func cachedProjection(for meeting: Meeting) -> Meeting? {
        guard let cached = projectionCache[meeting.id],
            cached.revision == projectionRevisions[meeting.id, default: 0],
            cached.deletedPeopleRevision == projectionDeletedPeopleRevision,
            cached.input == meeting || cached.output == meeting
        else { return nil }
        return cached.output
    }

    private func cacheProjection(_ output: Meeting, input: Meeting) {
        if projectionCache.count >= 16, projectionCache[input.id] == nil {
            projectionCache.removeValue(forKey: projectionCache.keys.first!)
        }
        projectionCache[input.id] = .init(
            input: input, output: output, revision: projectionRevisions[input.id, default: 0],
            deletedPeopleRevision: projectionDeletedPeopleRevision)
    }

    private func needsDecisionProjection(_ meeting: Meeting) -> Bool {
        projectionExamples[meeting.id] != nil || projectionDecisions[meeting.id] != nil
            || meeting.speakers.contains { $0.voiceReviewOrigin != nil }
    }

    var canProjectDecisions: Bool { isLoaded && readable }

    struct ProjectionToken: Equatable, Sendable {
        fileprivate let meetingID: UUID
        fileprivate let revision: Int
        fileprivate let deletedPeopleRevision: Int
    }
    struct DecisionProjection: Sendable {
        let meeting: Meeting
        let token: ProjectionToken
    }
    private func projectionToken(for id: UUID) -> ProjectionToken {
        .init(
            meetingID: id, revision: projectionRevisions[id, default: 0],
            deletedPeopleRevision: projectionDeletedPeopleRevision)
    }
    /// Correctness depends on evidence generations, independently of cache eviction.
    func isCurrentDecisionProjection(_ token: ProjectionToken) -> Bool {
        canProjectDecisions && projectionToken(for: token.meetingID) == token
    }

    func adoptCommittedProjection(_ projection: DecisionProjection, canonical: Meeting) {
        guard canonical.id == projection.meeting.id, isCurrentDecisionProjection(projection.token) else { return }
        // Canonical save allocates speaker colors. Keep that equivalent output
        // as the cache input so a cold-load follow-up does not scan audio twice.
        cacheProjection(canonical, input: canonical)
    }

    /// Synchronous compatibility for callers that already own a canonical mutation.
    /// Derived refreshes use projectedDecisions so transcript work runs on a worker.
    func applyingDecisions(to meeting: Meeting) -> Meeting {
        guard isLoaded, readable else { return meeting }
        if let cached = cachedProjection(for: meeting) { return cached }
        guard needsDecisionProjection(meeting) else { return meeting }
        let evidence = VoiceDecisionProjection.currentEvidence(
            projectionExamples[meeting.id] ?? [], directory: url.deletingLastPathComponent())
        projectionComputationCount += 1
        let output = VoiceDecisionProjection.apply(
            to: meeting, evidence: evidence, decisions: projectionDecisions[meeting.id] ?? [],
            deletedPeople: Set(deletedPeople), policy: latestSuggestionPolicy)
        cacheProjection(output, input: meeting)
        return output
    }

    /// Compatibility for consumers that only need the computed meeting value.
    func projectedDecisions(to meeting: Meeting) async -> Meeting? {
        guard canProjectDecisions else { return meeting }
        return await decisionProjection(to: meeting)?.meeting
    }

    /// A nil result means this input was cancelled, unavailable, or superseded.
    /// Committers validate the token and their current meeting in the write lane.
    func decisionProjection(to meeting: Meeting) async -> DecisionProjection? {
        guard canProjectDecisions, !Task.isCancelled else { return nil }
        let token = projectionToken(for: meeting.id)
        if let cached = cachedProjection(for: meeting) { return .init(meeting: cached, token: token) }
        guard needsDecisionProjection(meeting) else { return .init(meeting: meeting, token: token) }
        let evidence = projectionExamples[meeting.id] ?? []
        let decisions = projectionDecisions[meeting.id] ?? []
        let deleted = Set(deletedPeople)
        let directory = url.deletingLastPathComponent()
        let beforeRead = beforeProjectionRead
        let policy = latestSuggestionPolicy
        projectionComputationCount += 1
        let output = await Task.detached(priority: .utility) {
            beforeRead?()
            let current = VoiceDecisionProjection.currentEvidence(evidence, directory: directory)
            return VoiceDecisionProjection.apply(
                to: meeting, evidence: current, decisions: decisions, deletedPeople: deleted, policy: policy)
        }.value
        guard !Task.isCancelled, isCurrentDecisionProjection(token) else { return nil }
        cacheProjection(output, input: meeting)
        return .init(meeting: output, token: token)
    }

    @discardableResult
    func mergePerson(id: UUID, into targetID: UUID, staged: Bool = false) -> Bool {
        mergePeople(ids: [id], into: targetID, staged: staged)
    }

    @discardableResult
    func mergePeople(ids: Set<UUID>, into targetID: UUID, staged: Bool = false) -> Bool {
        guard admitVoiceWrite() else { return false }
        guard mayWriteNow, !canonicalCommitInFlight, pendingDocument == nil, !ids.isEmpty, !ids.contains(targetID),
            readable,
            canWrite(), persistence != nil,
            !document.deletedPersonIDs.contains(targetID)
        else { return false }
        var next = document
        next.deletedPersonIDs += ids.subtracting(next.deletedPersonIDs).sorted { $0.uuidString < $1.uuidString }
        for index in next.examples.indices {
            if next.examples[index].transcriptAssociation.map({ ids.contains($0.personID) }) == true {
                next.examples[index].transcriptAssociation = nil
            }
            if next.examples[index].personID.map(ids.contains) == true { next.examples[index].personID = targetID }
            if next.examples[index].selectedReference.map({ ids.contains($0.personID) }) == true {
                next.examples[index].selectedReference?.personID = targetID
            }
            if next.examples[index].namedPersonID.map(ids.contains) == true {
                next.examples[index].namedPersonID = targetID
            }
            if next.examples[index].suggestedPersonID.map(ids.contains) == true {
                next.examples[index].suggestedPersonID = targetID
            }
            next.examples[index].rejectedPersonIDs = PersonMerge(sourceIDs: ids, targetID: targetID)
                .replacing(next.examples[index].rejectedPersonIDs)
            if next.examples[index].personID == targetID {
                next.examples[index].rejectedPersonIDs.removeAll { $0 == targetID }
            }
            if next.examples[index].rejectedPersonIDs.contains(targetID),
                next.examples[index].suggestedPersonID == targetID
            {
                next.examples[index].suggestedPersonID = nil
                if next.examples[index].namedPersonID == targetID { next.examples[index].namedPersonID = nil }
                if next.examples[index].review == .suggested { next.examples[index].review = .rejected }
            }
        }
        for index in next.decisions.indices where next.decisions[index].personID.map(ids.contains) == true {
            next.decisions[index].personID = targetID
        }
        // Review undo must not restore the removed directory identity.
        next.undo.removeAll()
        if staged {
            pendingDocument = next
            return true
        }
        return commit(next)
    }

    @discardableResult
    func removePerson(id: UUID, staged: Bool = false) -> Bool {
        guard admitVoiceWrite() else { return false }
        guard mayWriteNow, !canonicalCommitInFlight, pendingDocument == nil, readable, canWrite(), persistence != nil
        else {
            return false
        }
        var next = document
        if !next.deletedPersonIDs.contains(id) { next.deletedPersonIDs.append(id) }
        for index in next.examples.indices {
            if next.examples[index].transcriptAssociation?.personID == id {
                next.examples[index].transcriptAssociation = nil
            }
            if next.examples[index].personID == id {
                next.examples[index].personID = nil
                next.examples[index].review = .unassigned
            }
            if next.examples[index].suggestedPersonID == id { next.examples[index].suggestedPersonID = nil }
            if next.examples[index].namedPersonID == id { next.examples[index].namedPersonID = nil }
            next.examples[index].rejectedPersonIDs.removeAll { $0 == id }
        }
        for index in next.decisions.indices where next.decisions[index].personID == id {
            next.decisions[index].personID = nil
        }
        // A deleted contact cannot be resurrected through voice-review undo.
        next.undo.removeAll()
        if staged {
            pendingDocument = next
            return true
        }
        return commit(next)
    }
}
