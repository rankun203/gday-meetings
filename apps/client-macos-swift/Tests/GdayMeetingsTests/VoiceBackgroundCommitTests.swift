import Foundation
import Testing

@testable import GdayMeetings

/// Holds callers until the test releases them, and counts arrivals so a test
/// can wait for a specific interleaving instead of relying on scheduling.
actor VoiceTestGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var arrivals = 0

    func wait() async {
        arrivals += 1
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

@MainActor
private final class VoiceTestFlag {
    var value = false
}

@MainActor
private final class VoiceTestLog {
    var entries: [String] = []
}

/// A switch shared between the store's write hook and a test.
private final class WriteFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var active = false
    private var matching: (@Sendable (URL) -> Bool)?
    var isActive: Bool {
        get { lock.withLock { active } }
        set { lock.withLock { active = newValue } }
    }
    func fail(when predicate: @escaping @Sendable (URL) -> Bool) { lock.withLock { matching = predicate } }
    func shouldFail(_ url: URL) -> Bool {
        lock.withLock { active && (matching?(url) ?? true) }
    }
}

/// Holds the first real background voice commit on its worker, after the
/// command has started persisting, until the test releases it.
private final class CommitBarrier: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var entered = 0
    var arrivals: Int { lock.withLock { entered } }
    func enter() {
        let first = lock.withLock {
            entered += 1
            return entered == 1
        }
        if first { semaphore.wait() }
    }
    func release() { semaphore.signal() }
}

/// Returns one vector, turning on write failures after a set number of calls
/// and optionally holding one call at a gate.
private actor ScriptedExtractor: VoiceExampleEmbeddingExtracting {
    let result: TypedVoiceEmbedding
    let failure: WriteFailure?
    let failAfter: Int
    let hold: (call: Int, gate: VoiceTestGate)?
    private(set) var calls = 0
    init(
        result: TypedVoiceEmbedding, failure: WriteFailure? = nil, failAfter: Int = 0,
        hold: (call: Int, gate: VoiceTestGate)? = nil
    ) {
        self.result = result
        self.failure = failure
        self.failAfter = failAfter
        self.hold = hold
    }
    func extract(example: VoiceExample, directory: URL, type: EmbeddingType) async throws -> TypedVoiceEmbedding {
        calls += 1
        if calls == failAfter { failure?.isActive = true }
        if let hold, hold.call == calls { await hold.gate.wait() }
        return result
    }
}

@MainActor
struct VoiceBackgroundCommitTests {
    private func directory() throws -> URL {
        let value = FileManager.default.temporaryDirectory.appendingPathComponent("voice-background-\(UUID())")
        try FileManager.default.createDirectory(at: value, withIntermediateDirectories: true)
        return value
    }

    private var vector: TypedVoiceEmbedding {
        let type = EmbeddingType.community1
        return TypedVoiceEmbedding(type: type, values: [1] + Array(repeating: 0, count: type.dimension - 1))
    }

    private func examples(_ count: Int) -> [VoiceExample] {
        (0..<count).map { index in
            VoiceExample(
                meetingID: UUID(), speakerID: UUID(), source: "system", audioFile: "system.wav",
                audioRevision: "synthetic", start: Double(index), end: Double(index) + 3, embeddings: [vector])
        }
    }

    private func audioExamples(_ count: Int, in root: URL) throws -> [VoiceExample] {
        try audioFixtures(count, in: root).map(\.example)
    }

    private func audioFixtures(_ count: Int, in root: URL) throws -> [(example: VoiceExample, audio: URL)] {
        try (0..<count).map { _ in
            let meetingID = UUID()
            let folder = try MeetingFolderLocation.newFolder(id: meetingID, date: Date(), directory: root)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let audio = folder.appendingPathComponent("system.wav")
            try Data("Synthetic audio fixture.".utf8).write(to: audio)
            let example = VoiceExample(
                meetingID: meetingID, speakerID: UUID(), source: "system", audioFile: "system.wav",
                audioRevision: VoiceLibraryStore.revision(url: audio), start: 0, end: 3, review: .unassigned)
            return (example, audio)
        }
    }

    /// Waits for observable state, failing after a bound instead of hanging.
    private func until(
        _ description: String, timeout: Duration = .seconds(10), _ condition: @MainActor () async -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !(await condition()) {
            guard clock.now < deadline else {
                Issue.record("Timed out waiting for \(description).")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func job(_ examples: [VoiceExample]) -> VoicePreparationJob {
        VoicePreparationJob(
            providerID: UUID(), providerName: "Synthetic Provider", type: .community1, discover: false,
            exampleIDs: examples.map(\.id), state: .running)
    }

    // MARK: Ordering

    /// Review finding 1: a speaker assignment and a review queued behind a
    /// running voice save both finish. The assignment takes its meeting-queue
    /// position before its voice command, so neither queue waits on the other.
    @Test func assignmentAndReviewBehindVoiceSaveDoNotDeadlock() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(voiceLibraryLoading: .immediate, dataDirectory: root)
        await store.libraryMonitor?.stop()
        store.libraryMonitor = nil
        let person = await store.addPerson(name: "Person A")
        let speaker = MeetingSpeaker(
            label: "sys_01", track: "system", providerName: "Synthetic", independentTurnAttribution: true)
        var meeting = Meeting(title: "Synthetic ordering")
        meeting.speakers = [speaker]
        meeting.transcript = [
            .init(
                start: 0, end: 2, speaker: speaker.label, text: "First passage", speakerID: speaker.id, source: .system)
        ]
        try await store.insertImportedMeeting(meeting)
        await store.flushVoiceAssignmentRefresh()
        let library = store.voiceLibrary
        let sample = examples(1)[0]
        #expect(library.upsert([sample]))

        // A voice save in progress, held open by the test.
        let save = VoiceTestGate()
        let blocker = Task { await library.perform { await save.wait() } }
        try await until("the held save") { await save.arrivals == 1 }
        let assignment = Task {
            await store.assignSpeaker(meetingID: meeting.id, speakerID: speaker.id, personID: person)
        }
        // The assignment owns its meeting-queue position and waits for the voice queue.
        try await until("the assignment's voice command") { library.pendingWriteCommandCount == 2 }
        let reviewQueued = VoiceTestFlag()
        let review = Task {
            reviewQueued.value = true
            return await store.reviewVoiceExamples(.confirm(ids: [sample.id], personID: person))
        }
        try await until("the queued review") { reviewQueued.value }
        await save.release()
        await blocker.value

        let finished = VoiceTestFlag()
        let outcome = Task {
            let result = (await assignment.value, await review.value)
            finished.value = true
            return result
        }
        try await until("both operations to finish") { finished.value }
        let (assigned, reviewed) = await outcome.value
        #expect(assigned)
        #expect(reviewed)
        #expect(store.meeting(id: meeting.id)?.speakers.first { $0.id == speaker.id }?.personID == person)
        #expect(library.referenceExample(id: sample.id)?.review == .confirmed)
        #expect(library.pendingWriteCommandCount == 0)
    }

    /// Review finding 2: naming a group waits its turn instead of failing
    /// while another voice save owns the library.
    @Test func namingWaitsForRunningVoiceSave() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(voiceLibraryLoading: .immediate, dataDirectory: root)
        await store.libraryMonitor?.stop()
        store.libraryMonitor = nil
        let person = await store.addPerson(name: "Person A")
        let library = store.voiceLibrary
        let sample = examples(1)[0]
        #expect(library.upsert([sample]))
        let save = VoiceTestGate()
        let blocker = Task { await library.perform { await save.wait() } }
        try await until("the held save") { await save.arrivals == 1 }
        let naming = Task {
            await store.nameVoiceGroup(
                exampleIDs: [sample.id], confirmedExampleID: sample.id, personID: person, newPersonName: nil,
                expectedExamples: [sample])
        }
        try await until("the naming command") { library.pendingWriteCommandCount == 2 }
        await save.release()
        await blocker.value
        #expect(await naming.value == person)
        #expect(library.referenceExample(id: sample.id)?.review == .confirmed)
    }

    /// Commands run in the order they were requested, including Undo, and a
    /// synchronous write cannot pass queued commands.
    @Test func commandsRunInRequestOrder() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VoiceLibraryStore(loading: .immediate, directory: root)
        let values = examples(4)
        #expect(store.upsert(values))
        let person = UUID()
        let save = VoiceTestGate()
        let blocker = Task { await store.perform { await save.wait() } }
        try await until("the held save") { await save.arrivals == 1 }
        let first = Task { await store.review(.confirm(ids: [values[0].id], personID: person)) }
        try await until("the first decision") { store.pendingWriteCommandCount == 2 }
        let second = Task { await store.review(.confirm(ids: [values[1].id], personID: person)) }
        try await until("the second decision") { store.pendingWriteCommandCount == 3 }
        let third = Task { await store.review(.reject(ids: [values[2].id], personID: person)) }
        try await until("the third decision") { store.pendingWriteCommandCount == 4 }
        let undo = Task { await store.review(.undo) }
        try await until("the Undo") { store.pendingWriteCommandCount == 5 }
        // Writing now would pass the queued commands.
        #expect(!store.suggest(exampleID: values[3].id, personID: person))
        // Interface job changes take the next queue position at once.
        let jobChange = store.changeJobs { _ in [job([values[3]])] }
        #expect(store.pendingWriteCommandCount == 6)
        await save.release()
        await blocker.value
        #expect(await first.value)
        #expect(await second.value)
        #expect(await third.value)
        #expect(await undo.value)
        #expect(await jobChange.value)
        #expect(store.referenceExample(id: values[0].id)?.review == .confirmed)
        #expect(store.referenceExample(id: values[1].id)?.review == .confirmed)
        // Undo reverted the latest decision only.
        #expect(store.referenceExample(id: values[2].id)?.review == values[2].review)
        #expect(store.jobs.count == 1)

        let reopened = VoiceLibraryStore(loading: .immediate, directory: root)
        let byID: (VoiceExample, VoiceExample) -> Bool = { $0.id.uuidString < $1.id.uuidString }
        #expect(reopened.examples.sorted(by: byID) == store.examples.sorted(by: byID))
        #expect(reopened.reviewUndoID == store.reviewUndoID)
        #expect(reopened.jobs == store.jobs)
    }

    /// Undo followed by the same decision again leaves one reversible entry.
    @Test func undoThenReapply() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VoiceLibraryStore(loading: .immediate, directory: root)
        let values = examples(2)
        #expect(store.upsert(values))
        let person = UUID()
        #expect(await store.review(.confirm(ids: [values[0].id], personID: person)))
        let firstUndo = store.reviewUndoID
        #expect(await store.review(.undo, expectedUndoID: firstUndo))
        #expect(store.referenceExample(id: values[0].id)?.review == values[0].review)
        #expect(!store.canUndo)
        #expect(await store.review(.confirm(ids: [values[0].id], personID: person)))
        #expect(store.referenceExample(id: values[0].id)?.review == .confirmed)
        #expect(store.canUndo)
        #expect(store.reviewUndoID != firstUndo)
        let reopened = VoiceLibraryStore(loading: .immediate, directory: root)
        #expect(reopened.referenceExample(id: values[0].id)?.review == .confirmed)
        #expect(await reopened.review(.undo, expectedUndoID: store.reviewUndoID))
        #expect(reopened.referenceExample(id: values[0].id)?.review == values[0].review)
    }

    // MARK: Undo storage

    /// Rewrites a library's Undo history in the version-2 layout: three-digit
    /// positional files without a sequence, and a version-2 header.
    private func writeVersionTwoUndo(root: URL) throws {
        let folder = root.appendingPathComponent("voice-library/undo")
        let sequenced = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        for (position, name) in sequenced.enumerated() {
            let url = folder.appendingPathComponent(name)
            var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            object["sequence"] = nil
            try JSONSerialization.data(withJSONObject: object).write(
                to: folder.appendingPathComponent(String(format: "%03d.json", position)))
            try FileManager.default.removeItem(at: url)
        }
        try setHeaderVersion(2, root: root)
    }

    private func setHeaderVersion(_ version: Int, root: URL) throws {
        let header = root.appendingPathComponent("voice-library/state.json")
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: header)) as? [String: Any])
        object["version"] = version
        try JSONSerialization.data(withJSONObject: object).write(to: header)
    }

    private func headerVersion(root: URL) throws -> Int? {
        let header = root.appendingPathComponent("voice-library/state.json")
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: header)) as? [String: Any]
        return object?["version"] as? Int
    }

    private func confirmedHistory(root: URL, count: Int) throws -> (values: [VoiceExample], undoIDs: [UUID?]) {
        let store = VoiceLibraryStore(loading: .immediate, directory: root)
        let values = examples(count)
        #expect(store.upsert(values))
        var undoIDs: [UUID?] = []
        for value in values {
            #expect(store.confirm(ids: [value.id], personID: UUID()))
            undoIDs.append(store.reviewUndoID)
        }
        return (values, undoIDs)
    }

    /// A version-2 library's positional Undo files are renamed to sequence
    /// names on load, keep their order, and raise the header to version 3, so
    /// an older app refuses the library instead of misreading it.
    @Test func versionTwoUndoMigratesToSequenceNames() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (values, undoIDs) = try confirmedHistory(root: root, count: 3)
        try writeVersionTwoUndo(root: root)
        #expect(try headerVersion(root: root) == 2)

        let reopened = VoiceLibraryStore(loading: .immediate, directory: root)
        #expect(reopened.reviewUndoID == undoIDs.last!)
        let folder = root.appendingPathComponent("voice-library/undo")
        let migrated = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        #expect(migrated == ["0000000000000001.json", "0000000000000002.json", "0000000000000003.json"])
        #expect(try headerVersion(root: root) == 3)
        // Undo walks the migrated history newest first.
        #expect(await reopened.review(.undo, expectedUndoID: undoIDs[2]))
        #expect(reopened.referenceExample(id: values[2].id)?.review != .confirmed)
        #expect(reopened.referenceExample(id: values[1].id)?.review == .confirmed)
        #expect(reopened.reviewUndoID == undoIDs[1])
    }

    /// A migration interrupted after its transaction is recorded completes on
    /// the next load with the history intact.
    @Test func interruptedUndoMigrationCompletesOnReopen() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (_, undoIDs) = try confirmedHistory(root: root, count: 3)
        try writeVersionTwoUndo(root: root)
        let failure = WriteFailure()
        failure.fail { $0.deletingLastPathComponent().lastPathComponent == "undo" }
        failure.isActive = true
        let interrupted = VoiceLibraryStore(
            loading: .immediate, directory: root,
            write: { data, url in
                if failure.shouldFail(url) { throw CocoaError(.fileWriteOutOfSpace) }
                try data.write(to: url, options: .atomic)
            })
        // The rename is recorded but not materialized; reads use the record.
        #expect(interrupted.reviewUndoID == undoIDs.last!)
        #expect(
            FileManager.default.fileExists(atPath: root.appendingPathComponent("voice-library/transaction.json").path))

        let reopened = VoiceLibraryStore(loading: .immediate, directory: root)
        #expect(reopened.errorMessage == nil)
        #expect(reopened.reviewUndoID == undoIDs.last!)
        let folder = root.appendingPathComponent("voice-library/undo")
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        #expect(names == ["0000000000000001.json", "0000000000000002.json", "0000000000000003.json"])
    }

    /// A header newer than this app supports fails closed.
    @Test func newerLibraryVersionIsRefused() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try confirmedHistory(root: root, count: 1)
        try setHeaderVersion(4, root: root)
        let reopened = VoiceLibraryStore(loading: .immediate, directory: root)
        #expect(reopened.errorMessage != nil)
        #expect(!reopened.upsert(examples(1)))
    }

    // MARK: Preparation

    /// Review finding 3: audio replaced while a checkpoint waits for the
    /// library gets no receipt and no vector, stays retryable, and the other
    /// examples are saved with both.
    @Test func checkpointRejectsAudioReplacedWhileWaiting() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VoiceLibraryStore(loading: .immediate, directory: root)
        let fixtures = try audioFixtures(3, in: root)
        let fresh = fixtures.map(\.example)
        #expect(store.upsert(fresh))
        let extraction = VoiceTestGate()
        let preparation = VoiceLibraryPreparation(
            library: store, extractor: ScriptedExtractor(result: vector, hold: (3, extraction)))
        let task = job(fresh)
        #expect(store.setJobs([task]))
        let run = Task { await preparation.run(jobID: task.id, directory: { _ in root }) }
        try await until("the last extraction") { await extraction.arrivals == 1 }
        let save = VoiceTestGate()
        let blocker = Task { await store.perform { await save.wait() } }
        try await until("the held save") { await save.arrivals == 1 }
        await extraction.release()
        // The final checkpoint is queued behind the held save.
        try await until("the queued checkpoint") { store.pendingWriteCommandCount == 2 }
        try Data("Replacement synthetic audio with a different length.".utf8)
            .write(to: fixtures[0].audio)
        await save.release()
        await blocker.value
        await run.value

        for library in [store, VoiceLibraryStore(loading: .immediate, directory: root)] {
            let saved = try #require(library.jobs.first)
            #expect(Set(saved.completedExampleIDs) == [fresh[1].id, fresh[2].id])
            #expect(saved.failures[fresh[0].id.uuidString] != nil)
            #expect(library.hydratedExample(id: fresh[0].id)?.embeddings.isEmpty == true)
            for value in fresh.dropFirst() { #expect(library.hydratedExample(id: value.id)?.embeddings == [vector]) }
            library.releaseRepresentations()
        }
    }

    /// A checkpoint that fails after an earlier one succeeded: every receipt
    /// on disk has its vector, and resuming completes the rest.
    @Test func failedCheckpointAfterSuccessKeepsReceiptsWithVectors() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let failure = WriteFailure()
        let write: @Sendable (Data, URL) throws -> Void = { data, url in
            if failure.shouldFail(url) { throw CocoaError(.fileWriteOutOfSpace) }
            try data.write(to: url, options: .atomic)
        }
        let fresh = try audioExamples(80, in: root)
        let task = job(fresh)
        do {
            let store = VoiceLibraryStore(loading: .immediate, directory: root, write: write)
            #expect(store.upsert(fresh))
            // The first checkpoint saves 64 items; writes fail from item 70, so
            // the final checkpoint fails.
            let preparation = VoiceLibraryPreparation(
                library: store, extractor: ScriptedExtractor(result: vector, failure: failure, failAfter: 70))
            #expect(store.setJobs([task]))
            await preparation.run(jobID: task.id, directory: { _ in root })
            #expect(store.jobs.first?.state != .completed)
        }
        failure.isActive = false

        let reopened = VoiceLibraryStore(loading: .immediate, directory: root, write: write)
        let saved = try #require(reopened.jobs.first)
        #expect(!saved.completedExampleIDs.isEmpty)
        #expect(saved.completedExampleIDs.count < fresh.count)
        for id in saved.completedExampleIDs {
            #expect(reopened.hydratedExample(id: id)?.embeddings == [vector])
        }
        reopened.releaseRepresentations()
        // Opening preparation pauses the interrupted job; resume it directly.
        let resumed = VoiceLibraryPreparation(library: reopened, extractor: ScriptedExtractor(result: vector))
        var running = try #require(reopened.jobs.first)
        running.state = .running
        #expect(reopened.setJobs([running]))
        await resumed.run(jobID: task.id, directory: { _ in root })
        #expect(reopened.jobs.first?.state == .completed)
        let final = VoiceLibraryStore(loading: .immediate, directory: root)
        #expect(Set(final.jobs.first?.completedExampleIDs ?? []) == Set(fresh.map(\.id)))
        for value in fresh { #expect(final.hydratedExample(id: value.id)?.embeddings == [vector]) }
    }

    // MARK: Diarization completion

    /// Review finding 5: a transcript-history change on disk with an unchanged
    /// meeting makes a prepared completion stale, so it is prepared again.
    @Test func preparedCompletionTracksHistoryFile() async throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        var meeting = Meeting(title: "Synthetic completion")
        meeting.transcript = [.init(start: 0, end: 2, text: "First passage", source: .system)]
        let speaker = MeetingSpeaker(label: "A", track: "track0", providerName: "Synthetic")
        let result = LocalDiarizationResult(
            modelRevision: "synthetic", ranges: [.init(track: "track0", label: "A", start: 0, end: 2)],
            speakers: [speaker], trackSources: ["track0": "system"])
        let completion = try SpeakerLabelCompletion(
            result: result, meeting: meeting, providerKey: "speaker-diarization", folder: folder, files: [],
            revisions: [:], fileCount: 1)
        #expect(completion.isCurrent(folder: folder))
        let revisions = MeetingPaths(folder).url(.transcriptRevisions)
        try FileManager.default.createDirectory(
            at: revisions.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: revisions)
        #expect(!completion.isCurrent(folder: folder))
    }

    // MARK: Round-two review

    /// Starts a real voice commit and returns once it is held mid-save.
    private func holdCommit(
        _ library: VoiceLibraryStore, example: UUID, barrier: CommitBarrier
    ) async throws -> Task<Bool, Never> {
        library.beforeBackgroundCommit = { barrier.enter() }
        let held = Task { await library.review(.confirm(ids: [example], personID: UUID())) }
        try await until("the held commit") { barrier.arrivals == 1 }
        return held
    }

    private func liveDraft(_ id: UUID) -> LiveTranscriptDraft {
        var value = LiveTranscriptDraft(meetingID: id, locale: "en-US")
        value.accept(.init(session: UUID(), source: .microphone, start: 1, end: 2, text: "First phrase"))
        value.accept(.init(session: UUID(), source: .system, start: 3, end: 4, text: "Second phrase"))
        return value
    }

    /// Finding 1: edits made while adoption waits for a voice save are kept,
    /// and the adopted transcript is saved with them.
    @Test func liveAdoptionKeepsMetadataEditedWhileWaiting() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(voiceLibraryLoading: .immediate, dataDirectory: root)
        await store.libraryMonitor?.stop()
        store.libraryMonitor = nil
        let id = await store.createMeeting(title: "Synthetic adoption")
        let library = store.voiceLibrary
        let sample = examples(1)[0]
        #expect(library.upsert([sample]))
        let barrier = CommitBarrier()
        let held = try await holdCommit(library, example: sample.id, barrier: barrier)
        let draft = liveDraft(id)
        let adoption = Task { await store.adoptLiveTranscript(draft) }
        try await until("the queued adoption") { library.pendingWriteCommandCount == 2 }
        var edited = try #require(store.meeting(id: id))
        edited.title = "Edited title"
        edited.tagIDs = [UUID()]
        let edit = Task { await store.updateMeeting(edited) }
        try await until("the edit") { store.meeting(id: id)?.title == "Edited title" }
        barrier.release()
        _ = await held.value
        #expect(await adoption.value)
        #expect(await edit.value)

        let reopened = MeetingStore(voiceLibraryLoading: .immediate, dataDirectory: root)
        #expect(await reopened.ensureMeetingLoaded(id: id))
        let saved = try #require(reopened.meeting(id: id))
        #expect(saved.title == "Edited title")
        #expect(saved.tagIDs == edited.tagIDs)
        #expect(saved.transcript == draft.segments)
        #expect(saved.liveTranscriptAdopted)
    }

    /// Finding 1: a transcript edited while adoption waits wins; adoption is
    /// refused and the metadata edit is kept.
    @Test func liveAdoptionYieldsToTranscriptEditedWhileWaiting() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(voiceLibraryLoading: .immediate, dataDirectory: root)
        await store.libraryMonitor?.stop()
        store.libraryMonitor = nil
        let id = await store.createMeeting(title: "Synthetic adoption")
        let library = store.voiceLibrary
        let sample = examples(1)[0]
        #expect(library.upsert([sample]))
        let barrier = CommitBarrier()
        let held = try await holdCommit(library, example: sample.id, barrier: barrier)
        let adoption = Task { await store.adoptLiveTranscript(liveDraft(id)) }
        try await until("the queued adoption") { library.pendingWriteCommandCount == 2 }
        var edited = try #require(store.meeting(id: id))
        edited.title = "Edited title"
        edited.transcript = [.init(speaker: "Editor", text: "Typed while waiting")]
        let edit = Task { await store.updateMeeting(edited) }
        try await until("the edit") { store.meeting(id: id)?.title == "Edited title" }
        barrier.release()
        _ = await held.value
        #expect(!(await adoption.value))
        #expect(await edit.value)

        let reopened = MeetingStore(voiceLibraryLoading: .immediate, dataDirectory: root)
        #expect(await reopened.ensureMeetingLoaded(id: id))
        let saved = try #require(reopened.meeting(id: id))
        #expect(saved.title == "Edited title")
        #expect(saved.transcript == edited.transcript)
        #expect(!saved.liveTranscriptAdopted)
    }

    private func preparation(
        _ library: VoiceLibraryStore, extractor: ScriptedExtractor
    ) -> VoiceLibraryPreparation {
        VoiceLibraryPreparation(library: library, extractor: extractor)
    }

    /// Finding 2: a second start while the first waits for a save is refused
    /// at once, and the first job's worker runs to completion.
    @Test func secondStartBehindSaveIsRefused() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = VoiceLibraryStore(loading: .immediate, directory: root)
        let sample = examples(1)[0]
        #expect(library.upsert([sample]))
        let preparation = preparation(library, extractor: ScriptedExtractor(result: vector))
        let barrier = CommitBarrier()
        let held = try await holdCommit(library, example: sample.id, barrier: barrier)
        let provider = ServiceProvider(kind: .speakerLabeling)
        let first = Task { await preparation.start(provider: provider, meetings: [], directory: { _ in root }) }
        try await until("the first start") { library.pendingWriteCommandCount == 2 }
        #expect(await preparation.start(provider: provider, meetings: [], directory: { _ in root }) == nil)
        #expect(preparation.errorMessage != nil)
        #expect(library.pendingWriteCommandCount == 2)
        barrier.release()
        _ = await held.value
        let jobID = try #require(await first.value)
        try await until("the job to finish") { library.jobs.first?.state == .completed }
        #expect(library.jobs.map(\.id) == [jobID])
    }

    /// Finding 2: Pause after Resume, both behind a save, leaves the job
    /// paused without extracting; Pause then Resume again completes it.
    @Test func pauseAndResumeBehindSaveKeepRequestOrder() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = VoiceLibraryStore(loading: .immediate, directory: root)
        let fixtures = try audioExamples(1, in: root)
        let sample = examples(1)[0]
        #expect(library.upsert(fixtures + [sample]))
        let extractor = ScriptedExtractor(result: vector)
        let preparation = preparation(library, extractor: extractor)
        var task = job(fixtures)
        task.state = .paused
        #expect(library.setJobs([task]))

        let barrier = CommitBarrier()
        let held = try await holdCommit(library, example: sample.id, barrier: barrier)
        preparation.resume(jobID: task.id, directory: { _ in root })
        preparation.pause(jobID: task.id)
        #expect(library.pendingWriteCommandCount == 3)
        barrier.release()
        _ = await held.value
        try await until("the queued controls") { library.pendingWriteCommandCount == 0 }
        #expect(library.jobs.first?.state == .paused)
        #expect(await extractor.calls == 0)

        let second = CommitBarrier()
        let heldAgain = try await holdCommit(library, example: fixtures[0].id, barrier: second)
        preparation.resume(jobID: task.id, directory: { _ in root })
        preparation.pause(jobID: task.id)
        preparation.resume(jobID: task.id, directory: { _ in root })
        second.release()
        _ = await heldAgain.value
        try await until("the job to finish") { library.jobs.first?.state == .completed }
        #expect(await extractor.calls == 1)
        #expect(VoiceLibraryStore(loading: .immediate, directory: root).jobs.first?.state == .completed)
    }

    /// Finding 2: a start whose save fails reports it and starts no worker.
    @Test func failedDeferredStartReportsAndStartsNothing() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let failure = WriteFailure()
        let library = VoiceLibraryStore(
            loading: .immediate, directory: root,
            write: { data, url in
                if failure.shouldFail(url) { throw CocoaError(.fileWriteOutOfSpace) }
                try data.write(to: url, options: .atomic)
            })
        let sample = examples(1)[0]
        #expect(library.upsert([sample]))
        let preparation = preparation(library, extractor: ScriptedExtractor(result: vector))
        let barrier = CommitBarrier()
        let held = try await holdCommit(library, example: sample.id, barrier: barrier)
        let provider = ServiceProvider(kind: .speakerLabeling)
        let start = Task { await preparation.start(provider: provider, meetings: [], directory: { _ in root }) }
        try await until("the queued start") { library.pendingWriteCommandCount == 2 }
        failure.isActive = true
        barrier.release()
        _ = await held.value
        #expect(await start.value == nil)
        #expect(preparation.errorMessage != nil)
        #expect(library.jobs.isEmpty)
        failure.isActive = false
        // The failed start released its reservation.
        #expect(await preparation.start(provider: provider, meetings: [], directory: { _ in root }) != nil)
    }

    /// Finding 2: shutdown behind a held save drains the pending start and
    /// leaves the job paused, with no worker left running.
    @Test func shutdownDrainsControlsBehindSave() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = VoiceLibraryStore(loading: .immediate, directory: root)
        let sample = examples(1)[0]
        #expect(library.upsert([sample]))
        let extractor = ScriptedExtractor(result: vector)
        let preparation = preparation(library, extractor: extractor)
        let barrier = CommitBarrier()
        let held = try await holdCommit(library, example: sample.id, barrier: barrier)
        let provider = ServiceProvider(kind: .speakerLabeling)
        let start = Task { await preparation.start(provider: provider, meetings: [], directory: { _ in root }) }
        try await until("the queued start") { library.pendingWriteCommandCount == 2 }
        let finished = VoiceTestFlag()
        let shutdown = Task {
            await preparation.shutdown()
            finished.value = true
        }
        try await until("the queued pause") { library.pendingWriteCommandCount == 3 }
        #expect(!finished.value)
        barrier.release()
        _ = await held.value
        await shutdown.value
        #expect(library.pendingWriteCommandCount == 0)
        #expect(await start.value != nil)
        #expect(library.jobs.first?.state == .paused)
        #expect(VoiceLibraryStore(loading: .immediate, directory: root).jobs.first?.state == .paused)
    }

    /// Finding 3: an example skipped as excluded and restored before the
    /// checkpoint is not counted, so a reopened job prepares it.
    @Test func restoredExampleIsNotCountedWithoutVector() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VoiceLibraryStore(loading: .immediate, directory: root)
        var fixtures = try audioExamples(2, in: root)
        fixtures[0].excluded = true
        #expect(store.upsert(fixtures))
        let extraction = VoiceTestGate()
        let preparation = VoiceLibraryPreparation(
            library: store, extractor: ScriptedExtractor(result: vector, hold: (1, extraction)))
        let task = job(fixtures)
        #expect(store.setJobs([task]))
        let run = Task { await preparation.run(jobID: task.id, directory: { _ in root }) }
        try await until("the extraction") { await extraction.arrivals == 1 }
        #expect(await store.review(.exclude(ids: [fixtures[0].id], excluded: false)))
        await extraction.release()
        await run.value

        let reopened = VoiceLibraryStore(loading: .immediate, directory: root)
        let saved = try #require(reopened.jobs.first)
        #expect(saved.completedExampleIDs == [fixtures[1].id])
        #expect(saved.failures[fixtures[0].id.uuidString] != nil)
        #expect(reopened.hydratedExample(id: fixtures[1].id)?.embeddings == [vector])
    }

    /// Finding 4: an operation cancelled while queued behind a save never runs.
    @Test func cancelledBeforeAdmissionDoesNotRun() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(voiceLibraryLoading: .immediate, dataDirectory: root)
        await store.libraryMonitor?.stop()
        store.libraryMonitor = nil
        let library = store.voiceLibrary
        let sample = examples(1)[0]
        #expect(library.upsert([sample]))
        let barrier = CommitBarrier()
        let held = try await holdCommit(library, example: sample.id, barrier: barrier)
        let ran = VoiceTestFlag()
        let operation = Task {
            await store.enqueueVoiceCanonical {
                ran.value = true
                return true
            }
        }
        try await until("the queued operation") { library.pendingWriteCommandCount == 2 }
        operation.cancel()
        barrier.release()
        _ = await held.value
        #expect(!(await operation.value))
        #expect(!ran.value)
    }

    /// Finding 4: cancelling during a durable commit lets it finish and
    /// reports it as saved.
    @Test func cancelledDuringPersistenceReportsCommit() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(voiceLibraryLoading: .immediate, dataDirectory: root)
        await store.libraryMonitor?.stop()
        store.libraryMonitor = nil
        let library = store.voiceLibrary
        let sample = examples(1)[0]
        #expect(library.upsert([sample]))
        let person = UUID()
        let barrier = CommitBarrier()
        library.beforeBackgroundCommit = { barrier.enter() }
        let operation = Task {
            await store.enqueueVoiceCanonical {
                await library.review(.confirm(ids: [sample.id], personID: person))
            }
        }
        try await until("the commit") { barrier.arrivals == 1 }
        operation.cancel()
        barrier.release()
        #expect(await operation.value)
        let reopened = VoiceLibraryStore(loading: .immediate, directory: root)
        #expect(reopened.referenceExample(id: sample.id)?.review == .confirmed)
    }

    // MARK: Round-three review

    /// Notes saved and closed while adoption waits are kept, whether the
    /// adoption's metadata save succeeds or fails.
    @Test(arguments: [true, false])
    func liveAdoptionKeepsNotesSavedWhileWaiting(metadataSaves: Bool) async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(voiceLibraryLoading: .immediate, dataDirectory: root)
        await store.libraryMonitor?.stop()
        store.libraryMonitor = nil
        let id = await store.createMeeting(title: "Synthetic adoption")
        let library = store.voiceLibrary
        let sample = examples(1)[0]
        #expect(library.upsert([sample]))
        if !metadataSaves {
            let metadata = store.directory(for: id).appendingPathComponent("metadata.json")
            try FileManager.default.removeItem(at: metadata)
            try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: false)
        }
        let barrier = CommitBarrier()
        let held = try await holdCommit(library, example: sample.id, barrier: barrier)
        let draft = liveDraft(id)
        let adoption = Task { await store.adoptLiveTranscript(draft) }
        try await until("the queued adoption") { library.pendingWriteCommandCount == 2 }
        store.editNotes(id: id, text: "Notes typed while adoption waits")
        #expect(await store.flushNotes())
        barrier.release()
        _ = await held.value
        #expect(await adoption.value == metadataSaves)
        #expect(store.meeting(id: id)?.notes == "Notes typed while adoption waits")

        let reopened = MeetingStore(voiceLibraryLoading: .immediate, dataDirectory: root)
        if metadataSaves {
            #expect(await reopened.ensureMeetingLoaded(id: id))
            #expect(reopened.meeting(id: id)?.notes == "Notes typed while adoption waits")
            #expect(reopened.meeting(id: id)?.transcript == draft.segments)
        }
        else {
            #expect(
                try String(contentsOf: store.directory(for: id).appendingPathComponent("notes.md"), encoding: .utf8)
                    == "Notes typed while adoption waits")
        }
    }

    /// Work a command starts independently, such as a refresh task, does not
    /// inherit its write ownership: it queues behind commands requested before it.
    @Test func workStartedInsideCommandQueuesBehindEarlierCommands() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VoiceLibraryStore(loading: .immediate, directory: root)
        let log = VoiceTestLog()
        let spawn = VoiceTestGate()
        let finish = VoiceTestGate()
        let parent = Task {
            await store.perform {
                await spawn.wait()
                let child = Task { await store.perform { log.entries.append("child") } }
                await finish.wait()
                log.entries.append("parent")
                return child
            }
        }
        try await until("the running command") { await spawn.arrivals == 1 }
        let later = Task { await store.perform { log.entries.append("later") } }
        try await until("the later command") { store.pendingWriteCommandCount == 2 }
        await spawn.release()
        try await until("the child's queued command") { store.pendingWriteCommandCount == 3 }
        #expect(log.entries.isEmpty)
        await finish.release()
        let child = await parent.value
        await later.value
        await child.value
        #expect(log.entries == ["parent", "later", "child"])
    }

    /// Publication starts the store's assignment refresh, whose suggestion
    /// save must queue: a review queued behind the first one still succeeds.
    @Test func refreshAfterPublicationDoesNotOvertakeQueuedReview() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(voiceLibraryLoading: .immediate, dataDirectory: root)
        await store.libraryMonitor?.stop()
        store.libraryMonitor = nil
        let person = await store.addPerson(name: "Person A")
        let library = store.voiceLibrary
        let samples = examples(3)
        #expect(library.upsert(samples))
        await store.flushVoiceAssignmentRefresh()
        let barrier = CommitBarrier()
        library.beforeBackgroundCommit = { barrier.enter() }
        let first = Task { await store.reviewVoiceExamples(.confirm(ids: [samples[0].id], personID: person)) }
        try await until("the held review commit") { barrier.arrivals == 1 }
        // The second review waits in the meeting queue behind the first.
        let requested = VoiceTestFlag()
        let second = Task {
            requested.value = true
            return await store.reviewVoiceExamples(.confirm(ids: [samples[1].id], personID: person))
        }
        try await until("the second review") { requested.value }
        #expect(barrier.arrivals == 1)
        barrier.release()
        #expect(await first.value)
        #expect(await second.value)
        await store.flushVoiceAssignmentRefresh()
        #expect(library.errorMessage == nil)
        #expect(library.pendingWriteCommandCount == 0)
        let reopened = VoiceLibraryStore(loading: .immediate, directory: root)
        #expect(reopened.referenceExample(id: samples[0].id)?.review == .confirmed)
        #expect(reopened.referenceExample(id: samples[1].id)?.review == .confirmed)
        #expect(reopened.referenceExample(id: samples[2].id)?.suggestedPersonID == person)
    }

    /// A start that arrives after shutdown begins is refused, and admission
    /// reopens when the shutdown is abandoned.
    @Test func startAfterShutdownBeginsIsRefused() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = VoiceLibraryStore(loading: .immediate, directory: root)
        let sample = examples(1)[0]
        #expect(library.upsert([sample]))
        let preparation = preparation(library, extractor: ScriptedExtractor(result: vector))
        let barrier = CommitBarrier()
        let held = try await holdCommit(library, example: sample.id, barrier: barrier)
        let provider = ServiceProvider(kind: .speakerLabeling)
        let pending = Task { await preparation.start(provider: provider, meetings: [], directory: { _ in root }) }
        try await until("the queued start") { library.pendingWriteCommandCount == 2 }
        let shutdown = Task { await preparation.shutdown() }
        try await until("the shutdown's pause") { library.pendingWriteCommandCount == 3 }
        #expect(await preparation.start(provider: provider, meetings: [], directory: { _ in root }) == nil)
        #expect(library.pendingWriteCommandCount == 3)
        barrier.release()
        _ = await held.value
        await shutdown.value
        #expect(await pending.value != nil)
        #expect(preparation.pendingRunCount == 0)
        #expect(library.jobs.count == 1)
        #expect(library.jobs.first?.state == .paused)

        preparation.reopenAfterShutdown()
        let jobID = try #require(library.jobs.first?.id)
        preparation.resume(jobID: jobID, directory: { _ in root })
        try await until("the resumed job to finish") { library.jobs.first?.state == .completed }
    }

    // MARK: Measurement

    /// The review path's write work, for comparison with `VoiceWriteWorkTests`.
    @Test func reviewDecisionWork() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let counter = VoiceWriteWorkCounter()
        let store = VoiceLibraryStore(
            loading: .immediate, directory: root,
            write: { data, url in
                counter.record(url)
                try data.write(to: url, options: .atomic)
            })
        let values = examples(2_000)
        #expect(store.upsert(values))
        let person = UUID()
        for value in values.prefix(20) { #expect(await store.review(.confirm(ids: [value.id], personID: person))) }
        counter.reset()
        #expect(await store.review(.confirm(ids: [values[20].id], personID: person)))
        let work = counter.summary
        #expect(work.mainThread == 0)
        print(
            "VOICE_REVIEW_WORK examples=2000 writes=\(work.writes) transactions=\(work.transactions) "
                + "mainThreadWrites=\(work.mainThread) categories=\(work.categories.sorted { $0.key < $1.key })")
    }
}
