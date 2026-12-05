import Combine
import CoreServices
import Foundation
import Testing

@testable import GdayMeetings

/// Synthetic recording workloads that count the library and checkpoint work an
/// active recording causes. The counts are deterministic for a given workload.
struct RecordingSelfIndexTests {
    final class Callbacks: @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [String: Int] = [:]
        private var documentPaths: [URL] = []
        func record(_ name: String, paths: [URL] = []) {
            lock.lock()
            defer { lock.unlock() }
            counts[name, default: 0] += 1
            if name == "documents" { documentPaths += paths }
        }
        func count(_ name: String) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return counts[name] ?? 0
        }
        var documents: [URL] {
            lock.lock()
            defer { lock.unlock() }
            return documentPaths
        }
    }

    struct Library {
        let root: URL
        let recording: Meeting
        let other: Meeting
        var recordingFolder: URL { MeetingFolderStorage.folder(id: recording.id, directory: root) }
        var otherFolder: URL { MeetingFolderStorage.folder(id: other.id, directory: root) }
    }

    static func makeLibrary() throws -> Library {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        let root = LibraryFileMonitor.canonicalRoot(temporary)
        let recording = Meeting(title: "Synthetic recording")
        let other = Meeting(title: "Synthetic neighbour")
        try MeetingFolderStorage.write(recording, directory: root)
        try MeetingFolderStorage.write(other, directory: root)
        try LibraryIndex(directory: root).rebuild()
        try JSONEncoder().encode(FSEventsGetCurrentEventId()).write(
            to: root.appendingPathComponent(".index-events.json"))
        return Library(root: root, recording: recording, other: other)
    }

    /// Batches come only from the test, so counts do not depend on FSEvents timing.
    static func coordinator(_ library: Library, callbacks: Callbacks) -> LibraryMonitorCoordinator {
        LibraryMonitorCoordinator(
            root: library.root, report: { _, _, _, _, _ in },
            changed: { _ in callbacks.record("changed") },
            directoryChanged: { _, _ in callbacks.record("directory") },
            filesChanged: { _, _ in callbacks.record("files") },
            documentsChanged: { paths, _ in callbacks.record("documents", paths: paths) },
            monitorsFiles: false)
    }

    static func cursor(_ library: Library) throws -> UInt64 {
        try JSONDecoder().decode(
            UInt64.self, from: Data(contentsOf: library.root.appendingPathComponent(".index-events.json")))
    }

    static func phrase(_ index: Int, session: UUID) -> LiveTranscriptPhrase {
        // Gaps above the paragraph join limit commit one paragraph per final phrase.
        .init(
            session: session, source: .microphone, start: Double(index * 3), end: Double(index * 3) + 2,
            text: "Synthetic sentence \(index).")
    }

    /// One simulated second per batch: the checkpoint, rows, and an audio page
    /// change in the recording folder, as FSEvents reports them while recording.
    static func runRecordingWorkload(
        _ library: Library, coordinator: LibraryMonitorCoordinator, seconds: Int
    ) async throws {
        let stream = LiveTranscriptStream()
        stream.reset(labeling: false, sources: [.microphone])
        let storage = LiveTranscriptProjectionStorage()
        let draft = LiveTranscriptDraft(meetingID: library.recording.id, locale: "en")
        let session = UUID()
        let folder = library.recordingFolder
        let audio = folder.appendingPathComponent("audio-microphone.opus")
        for second in 0..<seconds {
            if second % 3 == 0 {
                stream.accept(phrase(second / 3, session: session), final: true)
                try await storage.save(draft, snapshot: stream.snapshot, at: folder)
            }
            try Data(count: 64).write(to: audio)
            coordinator.process(
                .init(
                    paths: [
                        folder.appendingPathComponent(LiveTranscriptProjection.checkpointName),
                        folder.appendingPathComponent(TranscriptStorage.filename), audio,
                        folder.appendingPathComponent(DataEventJournal.filename),
                    ], requiresScan: false, eventID: 0))
            await coordinator.waitUntilIdle()
        }
    }

    @Test func measureRecordingWorkloadLibraryActivity() async throws {
        let library = try Self.makeLibrary()
        defer { try? FileManager.default.removeItem(at: library.root) }
        let callbacks = Callbacks()
        let coordinator = Self.coordinator(library, callbacks: callbacks)
        await coordinator.waitUntilIdle()
        let start = coordinator.activity
        let seconds = 300
        coordinator.beginRecordingExemption(library.recording.id)
        try await Self.runRecordingWorkload(library, coordinator: coordinator, seconds: seconds)
        let during = coordinator.activity
        print(
            "MEASURE library during seconds=\(seconds) reconciles=\(during.reconciles - start.reconciles) indexOpens=\(during.indexOpens - start.indexOpens) changed=\(callbacks.count("changed")) documents=\(callbacks.count("documents")) files=\(callbacks.count("files"))"
        )
        coordinator.endRecordingExemption(library.recording.id)
        await coordinator.waitUntilIdle()
        let after = coordinator.activity
        print(
            "MEASURE library total reconciles=\(after.reconciles - start.reconciles) indexOpens=\(after.indexOpens - start.indexOpens) changed=\(callbacks.count("changed")) documents=\(callbacks.count("documents")) files=\(callbacks.count("files"))"
        )
        #expect(during.reconciles == start.reconciles)
        #expect(after.reconciles - start.reconciles == 1)
        #expect(after.indexOpens <= 1)
        await coordinator.stop()
    }

    @Test @MainActor func measureLiveCheckpointActivity() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let controller = LiveTranscriptController()
        controller.begin(
            meetingID: UUID(), language: "en", directory: directory, sources: [.microphone],
            sink: LiveAudioSink(), enabled: false)
        let token = controller.generation
        let session = UUID()
        // Ten seconds of speech: five provisional revisions per second, one final every two seconds.
        for step in 0..<50 {
            let index = step / 10
            let final = step % 10 == 9
            var value = Self.phrase(index, session: session)
            if !final { value.text = "Synthetic sentence \(index) part \(step % 10)" }
            controller.receive(value, final: final, token: token)
            try await Task.sleep(for: .milliseconds(200))
        }
        await controller.flushCheckpoint()
        let during = await controller.projectionStorage.activity
        let clock = ContinuousClock()
        let started = clock.now
        await controller.finish()
        let stop = started.duration(to: clock.now)
        let after = await controller.projectionStorage.activity
        let events =
            (try? Data(contentsOf: directory.appendingPathComponent(DataEventJournal.filename)))?
            .split(separator: 10).count ?? 0
        print(
            "MEASURE checkpoint during: saves=\(during.saves) rowSyncs=\(during.rowSyncs) checkpointWrites=\(during.checkpointWrites); total: saves=\(after.saves) rowSyncs=\(after.rowSyncs) checkpointWrites=\(after.checkpointWrites) dataEvents=\(events) finish=\(stop)"
        )
        #expect(try TranscriptStorage.read(at: directory).count == 5)
    }

    @Test func recordingFolderWritesAreHeldAndIndexedOnceAtFinalization() async throws {
        let library = try Self.makeLibrary()
        defer { try? FileManager.default.removeItem(at: library.root) }
        let callbacks = Callbacks()
        let coordinator = Self.coordinator(library, callbacks: callbacks)
        let index = try LibraryIndex(directory: library.root)
        coordinator.beginRecordingExemption(library.recording.id)
        try await Self.runRecordingWorkload(library, coordinator: coordinator, seconds: 30)
        // A path spelled with the store's directory, as canonical saves report it.
        let notes = library.recordingFolder.appendingPathComponent("notes.md")
        try Data("Outside edit with xylophone".utf8).write(to: notes)
        coordinator.process(.init(paths: [notes], requiresScan: false, eventID: 0))
        await coordinator.waitUntilIdle()
        #expect(coordinator.activity.reconciles == 0)
        #expect(callbacks.count("changed") == 0)
        #expect(callbacks.count("documents") == 0)
        #expect(callbacks.count("files") == 0)
        #expect(try index.searchPage(query: "Synthetic sentence 9").total == 0)

        coordinator.endRecordingExemption(library.recording.id)
        await coordinator.waitUntilIdle()
        #expect(coordinator.activity.reconciles == 1)
        #expect(callbacks.count("changed") == 1)
        #expect(callbacks.count("documents") == 1)
        #expect(callbacks.documents.contains(notes))
        #expect(try index.searchPage(query: "Synthetic sentence 9").total == 1)
        #expect(try index.searchPage(query: "xylophone").total == 1)

        // After finalization, the meeting is an ordinary folder again.
        try Data("Later edit with marimba".utf8).write(to: notes)
        coordinator.process(.init(paths: [notes], requiresScan: false, eventID: 0))
        await coordinator.waitUntilIdle()
        #expect(coordinator.activity.reconciles == 2)
        #expect(try index.searchPage(query: "marimba").total == 1)
        await coordinator.stop()
    }

    @Test func otherMeetingEditsAreReconciledDuringRecording() async throws {
        let library = try Self.makeLibrary()
        defer { try? FileManager.default.removeItem(at: library.root) }
        let callbacks = Callbacks()
        let coordinator = Self.coordinator(library, callbacks: callbacks)
        let index = try LibraryIndex(directory: library.root)
        coordinator.beginRecordingExemption(library.recording.id)
        let notes = library.otherFolder.appendingPathComponent("notes.md")
        try Data("Neighbour edit with ocarina".utf8).write(to: notes)
        let checkpoint = library.recordingFolder.appendingPathComponent(LiveTranscriptProjection.checkpointName)
        coordinator.process(.init(paths: [checkpoint, notes], requiresScan: false, eventID: 0))
        await coordinator.waitUntilIdle()
        #expect(coordinator.activity.reconciles == 1)
        #expect(callbacks.count("changed") == 1)
        #expect(callbacks.documents == [notes])
        #expect(try index.searchPage(query: "ocarina").total == 1)
        coordinator.endRecordingExemption(library.recording.id)
        await coordinator.waitUntilIdle()
        // The held checkpoint replays once; the neighbour is not indexed again.
        #expect(coordinator.activity.reconciles == 2)
        #expect(callbacks.documents == [notes, checkpoint])
        await coordinator.stop()
    }

    /// A crash while recording leaves held paths unreconciled. The event cursor
    /// stays before them, so a relaunch replays and indexes the recording.
    @Test func crashWhileHoldingKeepsTheCursorBeforeHeldEvents() async throws {
        let library = try Self.makeLibrary()
        defer { try? FileManager.default.removeItem(at: library.root) }
        let initial = try Self.cursor(library)
        let callbacks = Callbacks()
        let coordinator = Self.coordinator(library, callbacks: callbacks)
        coordinator.beginRecordingExemption(library.recording.id)
        let rows = library.recordingFolder.appendingPathComponent(TranscriptStorage.filename)
        let notes = library.otherFolder.appendingPathComponent("notes.md")
        try Data("Neighbour edit".utf8).write(to: notes)
        coordinator.process(.init(paths: [rows, notes], requiresScan: false, eventID: initial + 10))
        await coordinator.waitUntilIdle()
        #expect(coordinator.activity.reconciles == 1)
        #expect(try Self.cursor(library) == initial)
        await coordinator.stop()

        // The relaunched coordinator has no exemption and acknowledges normally.
        let relaunched = Self.coordinator(library, callbacks: callbacks)
        relaunched.process(.init(paths: [rows], requiresScan: false, eventID: initial + 20))
        await relaunched.waitUntilIdle()
        #expect(try Self.cursor(library) == initial + 20)
        await relaunched.stop()
    }

    @Test func finalizationReplayAcknowledgesHeldEvents() async throws {
        let library = try Self.makeLibrary()
        defer { try? FileManager.default.removeItem(at: library.root) }
        let initial = try Self.cursor(library)
        let coordinator = Self.coordinator(library, callbacks: Callbacks())
        coordinator.beginRecordingExemption(library.recording.id)
        let rows = library.recordingFolder.appendingPathComponent(TranscriptStorage.filename)
        coordinator.process(.init(paths: [rows], requiresScan: false, eventID: initial + 5))
        await coordinator.waitUntilIdle()
        #expect(coordinator.activity.reconciles == 0)
        coordinator.endRecordingExemption(library.recording.id)
        await coordinator.waitUntilIdle()
        #expect(try Self.cursor(library) == initial + 5)
        await coordinator.stop()
    }

    final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        private(set) var cursors: [UInt64] = []
        let reached = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let library: Library
        init(_ library: Library) { self.library = library }
        func enter() {
            lock.lock()
            calls += 1
            let first = calls == 1
            cursors.append((try? RecordingSelfIndexTests.cursor(library)) ?? 0)
            lock.unlock()
            guard first else { return }
            reached.signal()
            release.wait()
        }
        var recordedCursors: [UInt64] {
            lock.lock()
            defer { lock.unlock() }
            return cursors
        }
    }

    /// Finalization while another batch is mid-reconciliation must not let that
    /// batch acknowledge the held recording events before their replay succeeds.
    @Test(arguments: [true, false])
    func cursorStaysBehindHeldEventsUntilTheirReplaySucceeds(replaySucceeds: Bool) async throws {
        let library = try Self.makeLibrary()
        defer { try? FileManager.default.removeItem(at: library.root) }
        let initial = try Self.cursor(library)
        let coordinator = Self.coordinator(library, callbacks: Callbacks())
        await coordinator.waitUntilIdle()
        let gate = Gate(library)
        coordinator.beforeAcknowledgement = { gate.enter() }
        coordinator.beginRecordingExemption(library.recording.id)
        let rows = library.recordingFolder.appendingPathComponent(TranscriptStorage.filename)
        let metadata = library.recordingFolder.appendingPathComponent("metadata.json")
        if !replaySucceeds { try Data("not metadata".utf8).write(to: metadata) }
        let notes = library.otherFolder.appendingPathComponent("notes.md")
        try Data("Neighbour edit".utf8).write(to: notes)
        coordinator.process(.init(paths: [rows, metadata, notes], requiresScan: false, eventID: initial + 10))
        await Task.detached { gate.reached.wait() }.value
        coordinator.endRecordingExemption(library.recording.id)
        gate.release.signal()
        await coordinator.waitUntilIdle()
        // The mixed batch did not acknowledge; only the replay may.
        #expect(gate.recordedCursors.first == initial)
        if replaySucceeds {
            #expect(gate.recordedCursors == [initial, initial])
            #expect(try Self.cursor(library) == initial + 10)
        }
        else {
            #expect(gate.recordedCursors == [initial])
            #expect(try Self.cursor(library) == initial)
        }
        await coordinator.stop()
    }

    @Test @MainActor func exemptionLastsThroughFinalization() async throws {
        let library = try Self.makeLibrary()
        defer { try? FileManager.default.removeItem(at: library.root) }
        let coordinator = Self.coordinator(library, callbacks: Callbacks())
        let recordingID = CurrentValueSubject<UUID?, Never>(nil)
        let finalizing = CurrentValueSubject<Bool, Never>(false)
        coordinator.followRecording(
            LibraryMonitorCoordinator.recordingOwner(recordingID: recordingID, finalizing: finalizing))
        let rows = library.recordingFolder.appendingPathComponent(TranscriptStorage.filename)
        func touch() async {
            coordinator.process(.init(paths: [rows], requiresScan: false, eventID: 0))
            await coordinator.waitUntilIdle()
        }
        await touch()
        #expect(coordinator.activity.reconciles == 1)
        recordingID.send(library.recording.id)
        await touch()
        finalizing.send(true)
        await touch()
        // Stop clears the recording ID before finishing finalization.
        recordingID.send(nil)
        await touch()
        #expect(coordinator.activity.reconciles == 1)
        finalizing.send(false)
        await coordinator.waitUntilIdle()
        #expect(coordinator.activity.reconciles == 2)
        await touch()
        #expect(coordinator.activity.reconciles == 3)
        await coordinator.stop()
    }

    @Test func coordinatorKeepsOneIndexOpen() async throws {
        let library = try Self.makeLibrary()
        defer { try? FileManager.default.removeItem(at: library.root) }
        let coordinator = Self.coordinator(library, callbacks: Callbacks())
        let notes = library.otherFolder.appendingPathComponent("notes.md")
        for number in 0..<5 {
            try Data("Revision \(number)".utf8).write(to: notes)
            coordinator.process(.init(paths: [notes], requiresScan: false, eventID: 0))
            await coordinator.waitUntilIdle()
        }
        #expect(coordinator.activity == .init(reconciles: 5, indexOpens: 1))
        await coordinator.stop()
    }

    @Test @MainActor func provisionalRevisionsDoNotSaveTheCheckpoint() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let controller = LiveTranscriptController()
        controller.begin(
            meetingID: UUID(), language: "en", directory: directory, sources: [.microphone],
            sink: LiveAudioSink(), enabled: false)
        let token = controller.generation
        let session = UUID()
        controller.receive(Self.phrase(0, session: session), final: true, token: token)
        await controller.flushCheckpoint()
        let saved = await controller.projectionStorage.activity
        let journal = directory.appendingPathComponent(DataEventJournal.filename)
        let events = try Data(contentsOf: journal)
        for part in 0..<12 {
            var provisional = Self.phrase(1, session: session)
            provisional.text = "Synthetic provisional \(part)"
            controller.receive(provisional, final: false, token: token)
        }
        await controller.flushCheckpoint()
        #expect(await controller.projectionStorage.activity == saved)
        #expect(try Data(contentsOf: journal) == events)
        controller.receive(Self.phrase(1, session: session), final: true, token: token)
        await controller.flushCheckpoint()
        let next = await controller.projectionStorage.activity
        #expect(next.saves == saved.saves + 1)
        #expect(next.checkpointWrites == saved.checkpointWrites + 1)
        // Recording updates do not add data history lines; Stop records the final file.
        #expect(try Data(contentsOf: journal) == events)
        await controller.finish()
        #expect(
            try TranscriptStorage.read(at: directory).map(\.text) == ["Synthetic sentence 0.", "Synthetic sentence 1."])
        #expect(try Data(contentsOf: journal).count > events.count)
    }

    @Test func checkpointWithoutNewRowsSkipsTheRowSync() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        let session = UUID()
        let stream = LiveTranscriptStream()
        stream.reset(labeling: false, sources: [.microphone])
        let storage = LiveTranscriptProjectionStorage()
        var draft = LiveTranscriptDraft(meetingID: id, locale: "en")
        for index in 0..<3 { stream.accept(Self.phrase(index, session: session), final: true) }
        try await storage.save(draft, snapshot: stream.snapshot, at: directory)
        let first = await storage.activity
        // Identical input writes nothing.
        try await storage.save(draft, snapshot: stream.snapshot, at: directory)
        #expect(await storage.activity.rowSyncs == first.rowSyncs)
        #expect(await storage.activity.checkpointWrites == first.checkpointWrites)
        // Metadata alone replaces the checkpoint without touching the rows.
        draft.gaps.append(.init(source: .microphone, start: 1, end: 2, reason: "Synthetic gap"))
        try await storage.save(draft, snapshot: stream.snapshot, at: directory)
        #expect(await storage.activity.rowSyncs == first.rowSyncs)
        #expect(await storage.activity.checkpointWrites == first.checkpointWrites + 1)
        #expect(try LiveTranscriptDraft.read(at: directory, meetingID: id)?.gaps.count == 1)
    }

    /// Crash recovery reads the committed prefix, including after an append
    /// whose checkpoint never committed. The finished save keeps no stale rows.
    @Test func crashRecoveryAndFinishedSaveIgnoreUncommittedRows() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        let session = UUID()
        let stream = LiveTranscriptStream()
        stream.reset(labeling: false, sources: [.microphone])
        let storage = LiveTranscriptProjectionStorage()
        let draft = LiveTranscriptDraft(meetingID: id, locale: "en")
        // More than one frozen block, so rows are appended to transcript.jsonl.
        for index in 0..<70 { stream.accept(Self.phrase(index, session: session), final: true) }
        try await storage.save(draft, snapshot: stream.snapshot, at: directory)
        try await storage.save(draft, snapshot: stream.snapshot, at: directory)
        #expect(await storage.activity.rowSyncs == 1)
        // The process stops here: a fresh reader recovers the committed rows and tail.
        let recovered = try #require(try LiveTranscriptDraft.recover(at: directory, meetingID: id))
        #expect(recovered.segments.map(\.text) == (0..<70).map { "Synthetic sentence \($0)." })

        // A symbolic link makes the checkpoint replacement fail after the rows append.
        let checkpoint = directory.appendingPathComponent(LiveTranscriptProjection.checkpointName)
        let committed = try Data(contentsOf: checkpoint)
        let copy = directory.appendingPathComponent("committed-copy")
        try FileManager.default.moveItem(at: checkpoint, to: copy)
        try FileManager.default.createSymbolicLink(at: checkpoint, withDestinationURL: copy)
        for index in 70..<140 { stream.accept(Self.phrase(index, session: session), final: true) }
        await #expect(throws: (any Error).self) {
            try await storage.save(draft, snapshot: stream.snapshot, at: directory)
        }
        #expect(await storage.activity.rowSyncs == 2)
        try FileManager.default.removeItem(at: checkpoint)
        try FileManager.default.moveItem(at: copy, to: checkpoint)
        #expect(try Data(contentsOf: checkpoint) == committed)
        #expect(try LiveTranscriptDraft.recover(at: directory, meetingID: id)?.segments.count == 70)

        stream.finish()
        try await storage.save(draft, snapshot: stream.snapshot, at: directory, finished: true)
        #expect(try TranscriptStorage.read(at: directory).map(\.text) == (0..<140).map { "Synthetic sentence \($0)." })
    }
}
