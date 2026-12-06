import Foundation
import Testing

@testable import GdayMeetings

/// Opening a meeting shows it as soon as its files are read. Work for other meetings and
/// follow-up work for this one must not hold the selection back.
@MainActor struct MeetingLoadLatencyTests {
    @Test func coldSelectionDoesNotWaitForAnotherMeetingsWrite() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(dataDirectory: root)
        await store.libraryMonitor?.stop()
        store.libraryMonitor = nil
        let busy = await store.createMeeting(title: "Synthetic busy meeting")
        let cold = await store.createMeeting(title: "Synthetic cold meeting")
        store.clearLoadedMeetingCache()
        #expect(await store.ensureMeetingLoaded(id: busy))
        let gate = LoadTestGate()
        defer { gate.release() }
        store.canonicalWriteHook = { gate.enter() }
        var edited = try #require(store.meeting(id: busy))
        edited.title = "Synthetic edited meeting"
        let save = Task { await store.updateMeeting(edited) }
        try #require(try await waitForMainActorTestCondition { gate.started })

        let selection = Task { await store.ensureMeetingLoaded(id: cold) }
        #expect(try await waitForMainActorTestCondition { store.meeting(id: cold) != nil })
        gate.release()
        #expect(await selection.value)
        #expect(await save.value)
        #expect(try MeetingFolderStorage.read(id: busy, directory: root).title == "Synthetic edited meeting")
    }

    /// A person merge rewrites stored meetings outside memory, so a cold read waits for it
    /// and then shows the merged result instead of a half-written folder.
    @Test func coldSelectionWaitsForWriteThatRewritesStoredMeetings() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(voiceLibraryLoading: .immediate, dataDirectory: root)
        await store.libraryMonitor?.stop()
        store.libraryMonitor = nil
        let source = await store.addPerson(name: "Synthetic Source")
        let target = await store.addPerson(name: "Synthetic Target")
        let cold = await store.createMeeting(title: "Synthetic attended meeting")
        var attended = try #require(store.meeting(id: cold))
        attended.personIDs = [source]
        #expect(await store.updateMeeting(attended))
        store.clearLoadedMeetingCache()
        #expect(store.meeting(id: cold) == nil)
        let gate = LoadTestGate()
        defer { gate.release() }
        store.canonicalWriteHook = { gate.enter() }
        let merge = Task { await store.mergePeople(ids: [source, target], into: target) }
        try #require(try await waitForMainActorTestCondition { gate.started })

        let selection = Task { await store.ensureMeetingLoaded(id: cold) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(store.meeting(id: cold) == nil)
        gate.release()
        #expect(await merge.value)
        #expect(await selection.value)
        #expect(store.meeting(id: cold)?.personIDs == [target])
    }

    /// Voice projection runs after the meeting is shown and does not hold the read slot,
    /// so the next selection opens while it is still working. The projection still applies.
    @Test func voiceProjectionDoesNotDelayDisplayOrTheNextSelection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(voiceLibraryLoading: .immediate, dataDirectory: root)
        await store.libraryMonitor?.stop()
        store.libraryMonitor = nil
        let (reviewed, example) = try reviewedFixture(directory: root)
        try await store.insertImportedMeeting(reviewed)
        let next = await store.createMeeting(title: "Synthetic next meeting")
        let library = store.voiceLibrary
        library.didChange = nil
        library.didChangeProjection = nil
        #expect(library.upsert([example]))
        store.clearLoadedMeetingCache()
        let (started, continuation) = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        library.beforeProjectionRead = {
            continuation.yield(())
            release.wait()
        }
        let first = Task { await store.ensureMeetingLoaded(id: reviewed.id) }
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()
        #expect(store.meeting(id: reviewed.id) != nil)

        let second = Task { await store.ensureMeetingLoaded(id: next) }
        #expect(try await waitForMainActorTestCondition { store.meeting(id: next) != nil })
        library.beforeProjectionRead = nil
        release.signal()
        #expect(await second.value)
        #expect(await first.value)
        #expect(store.meeting(id: reviewed.id)?.speakers.first?.personID == example.personID)
    }

    /// Leaving a meeting while its projection runs cancels the follow-up. Returning shows
    /// the loaded meeting at once, and a later refresh still applies the projection.
    @Test func cancelledFollowUpLeavesMeetingOpenable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(voiceLibraryLoading: .immediate, dataDirectory: root)
        await store.libraryMonitor?.stop()
        store.libraryMonitor = nil
        let (reviewed, example) = try reviewedFixture(directory: root)
        try await store.insertImportedMeeting(reviewed)
        let library = store.voiceLibrary
        library.didChange = nil
        library.didChangeProjection = nil
        #expect(library.upsert([example]))
        store.clearLoadedMeetingCache()
        let (started, continuation) = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        library.beforeProjectionRead = {
            continuation.yield(())
            release.wait()
        }
        let first = Task { await store.ensureMeetingLoaded(id: reviewed.id) }
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()
        first.cancel()
        library.beforeProjectionRead = nil
        release.signal()
        #expect(await first.value == false)
        #expect(await store.ensureMeetingLoaded(id: reviewed.id))
        await store.refreshVoiceAssignments(meetingIDs: [reviewed.id], recomputeSuggestions: false)
        #expect(store.meeting(id: reviewed.id)?.speakers.first?.personID == example.personID)
        #expect(store.meetingLoadOperations.isEmpty)
    }

    /// Large transcripts decode in parallel chunks. Row order, the trailing row without a
    /// newline, bounded reads and the first invalid row must behave as a sequential read.
    @Test func parallelTranscriptDecodeMatchesSequentialRules() throws {
        let rows = (0..<1_000).map { index in
            TranscriptSegment(start: Double(index), end: Double(index) + 0.5, text: "Synthetic row \(index)")
        }
        let encoded = try TranscriptStorage.encoded(rows)
        #expect(try TranscriptStorage.decodeRows(encoded, bounded: false, count: nil) == rows)
        #expect(try TranscriptStorage.decodeRows(encoded.dropLast(), bounded: false, count: nil) == rows)
        #expect(throws: MeetingError.self) {
            try TranscriptStorage.decodeRows(encoded.dropLast(), bounded: true, count: nil)
        }
        #expect(throws: MeetingError.self) {
            try TranscriptStorage.decodeRows(encoded, bounded: true, count: rows.count - 1)
        }
        var invalid = rows
        invalid[900].end = -1
        #expect(throws: MeetingError.self) {
            try TranscriptStorage.decodeRows(TranscriptStorage.encoded(invalid), bounded: false, count: nil)
        }
        #expect(try TranscriptStorage.decodeRows(Data(), bounded: true, count: 0).isEmpty)
    }

    private func reviewedFixture(directory: URL) throws -> (Meeting, VoiceExample) {
        var meeting = Meeting(title: "Synthetic reviewed meeting", audioFiles: ["system.wav"])
        let speaker = MeetingSpeaker(label: "Speaker 1", track: "system", providerName: "Synthetic")
        meeting.speakers = [speaker]
        meeting.transcript = [.init(start: 0, end: 2, text: "Synthetic passage", speakerID: speaker.id)]
        let folder = try MeetingFolderLocation.newFolder(id: meeting.id, date: meeting.createdAt, directory: directory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("system.wav")
        try Data("synthetic audio".utf8).write(to: file)
        let example = VoiceExample(
            meetingID: meeting.id, speakerID: speaker.id, source: "system", audioFile: "system.wav",
            audioRevision: VoiceLibraryStore.revision(url: file), start: 0, end: 2,
            personID: UUID(), review: .confirmed)
        return (meeting, example)
    }
}

/// Blocks the first caller off the main thread until released.
private final class LoadTestGate: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var calls = 0
    private var released = false
    var started: Bool { lock.withLock { calls > 0 } }
    func enter() {
        let first = lock.withLock {
            calls += 1
            return calls == 1
        }
        if first { semaphore.wait() }
    }
    func release() {
        let signal = lock.withLock {
            defer { released = true }
            return !released
        }
        if signal { semaphore.signal() }
    }
}
