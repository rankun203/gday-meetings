import Foundation
import Testing

@testable import GdayMeetings

@MainActor struct ProviderRoutingTests {
    private func store() throws -> MeetingStore {
        MeetingStore(dataDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    }

    @Test func noProviderDoesNotStartTranscription() async throws {
        let store = try store()
        let id = await store.createMeeting(title: "Offline recording")
        await store.transcribe(id: id)
        #expect(store.errorMessage == nil)
        #expect(store.managedTasks.last?.errorMessage == "Choose a transcription provider in Settings → General.")
        #expect(store.meetings.first?.transcriptionAttempt == nil)
        #expect(store.backgroundJobs.isEmpty)
    }

    @Test func missingSummaryProviderPointsToGeneral() async throws {
        let store = try store()
        #expect {
            _ = try store.summaryProvider()
        } throws: { error in
            error.localizedDescription == "Choose and enable a Summarization provider in Settings → General."
        }
    }

    @Test func runpodRequiresExplicitEnabledUploadConnection() async throws {
        let store = try store()
        let upload = ServiceConnection.filedrop(endpoint: "https://files.example.invalid")
        var connection = ServiceConnection(kind: .runpod)
        connection.endpoint = "https://api.runpod.example.invalid/v2/fixture"
        connection.apiKey = "fixture-key"
        var runpod = store.settings.newProvider(kind: .runpod)
        runpod.enabledCapabilities = [.transcription]
        runpod.connectionID = connection.id
        store.settings.connections = [connection, upload]
        store.settings.providers.append(runpod)
        store.settings.defaultProviders.transcription = runpod.id
        #expect(throws: (any Error).self) { try store.transcriptionProvider(for: Meeting()) }
        store.settings.connections[0].uploadConnectionID = upload.id
        #expect(try store.transcriptionProvider(for: Meeting()).id == runpod.id)
        store.settings.connections[1].isEnabled = false
        #expect(throws: (any Error).self) { try store.transcriptionProvider(for: Meeting()) }
        store.settings.connections[1].isEnabled = true
        store.settings.connections[0].isEnabled = false
        #expect(throws: (any Error).self) { try store.transcriptionProvider(for: Meeting()) }
    }

    @Test func pendingJobRetainsProviderAndEndpoint() async throws {
        let store = try store()
        var old = ServiceProvider(kind: .runpod)
        old.endpoint = "https://old.example/v2/endpoint"
        old.apiKey = "fixture-key"
        old.enabledCapabilities = [.transcription]
        var newer = ServiceProvider(kind: .runpod, among: [old])
        newer.enabledCapabilities = [.transcription]
        store.settings.addConnected(old)
        store.settings.addConnected(newer)
        store.settings.defaultProviders.transcription = newer.id
        var meeting = Meeting()
        meeting.transcriptionAttempt = ProviderTranscriptionAttempt(
            providerID: old.id, providerKey: "runpod", endpoint: old.endpoint, kind: old.kind, title: meeting.title,
            taskID: "saved-job")
        #expect(try store.transcriptionProvider(for: meeting).id == old.id)
        // Changing the connection's endpoint strands the saved job.
        let index = store.settings.connections.firstIndex { $0.endpoint == old.endpoint }!
        store.settings.connections[index].endpoint = "https://changed.example/v2/endpoint"
        #expect(throws: (any Error).self) { try store.transcriptionProvider(for: meeting) }
    }

    @Test func editedTranscriptRetainsCompletedResultForExplicitReplacement() async throws {
        let store = try store()
        let id = await store.createMeeting(title: "Edited transcript")
        let meeting = try #require(store.meetings.first { $0.id == id })
        let generated = [TranscriptSegment(start: 1.5, end: 3.0, speaker: "Speaker A", text: "Generated text")]
        let attempt = ProviderTranscriptionAttempt(
            providerID: UUID(), providerKey: "runpod", endpoint: "https://example.test", kind: .runpod,
            title: meeting.title,
            originalTranscript: [], result: generated)
        try await store.saveTranscriptionAttempt(attempt, meetingID: meeting.id)
        var edited = try #require(store.meetings.first)
        edited.transcript = [TranscriptSegment(text: "An edit made during processing")]
        await store.updateMeeting(edited)
        await #expect(throws: (any Error).self) {
            try await store.saveTranscriptionResult(generated, attempt: attempt, meetingID: meeting.id)
        }
        #expect(store.meetings.first?.transcript == edited.transcript)
        #expect(store.meetings.first?.transcriptionAttempt?.result == generated)
        await store.applySavedTranscriptionResult(meetingID: meeting.id)
        let applied = try #require(store.meetings.first)
        #expect(applied.transcript.count == generated.count)
        let segment = try #require(applied.transcript.first)
        #expect(segment.id == generated[0].id)
        #expect(segment.text == generated[0].text)
        #expect(segment.start == generated[0].start)
        #expect(segment.end == generated[0].end)
        #expect(segment.speaker == generated[0].speaker)
        let identity = try #require(applied.speakers.first { $0.id == segment.speakerID })
        #expect(identity.label == generated[0].speaker)
        #expect(identity.personID == nil)
        #expect(applied.transcriptionAttempt == nil)
    }

    @Test func completedProviderResultSelectsNewSourceAndPreservesLiveVersion() async throws {
        let store = try store()
        let id = await store.createMeeting(title: "Live then provider")
        var meeting = try #require(store.meeting(id: id))
        let liveSource = TranscriptSource(
            id: UUID(), providerKey: ProviderKey.thisMac, providerName: "This Mac", generatedAt: Date())
        meeting.transcript = [.init(text: "Live words")]
        meeting.transcriptSource = liveSource
        meeting.liveTranscriptAdopted = true
        await store.updateMeeting(meeting)
        let otherID = await store.createMeeting(title: "Another meeting")
        let other = try #require(store.meeting(id: otherID))
        let result = [TranscriptSegment(text: "Provider words")]
        let attempt = ProviderTranscriptionAttempt(
            providerID: UUID(), providerKey: "runpod", endpoint: "https://example.test", kind: .runpod,
            title: meeting.title,
            originalTranscript: meeting.transcript, result: result)
        try await store.saveTranscriptionResult(result, attempt: attempt, meetingID: id)
        let applied = try #require(store.meeting(id: id))
        #expect(applied.transcript.map(\.text) == ["Provider words"])
        #expect(applied.transcriptSource?.id != liveSource.id)
        #expect(applied.transcriptSource?.providerName == "RunPod Transcription")
        let history = try TranscriptRevisions.read(at: store.directory(for: id)).revisions
        #expect(history.contains { $0.id == liveSource.id && $0.segments == meeting.transcript })
        #expect(store.meeting(id: otherID)?.transcript == other.transcript)
    }
}
