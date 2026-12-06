import Foundation
import Testing

@testable import GdayMeetings

@MainActor struct SpeakerRecognitionTests {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func provider() -> ServiceProvider {
        var value = ServiceProvider(kind: .runpod)
        value.endpoint = "https://api.runpod.ai/v2/synthetic"
        value.enabledCapabilities = [.transcription, .diarization]
        return value
    }

    @Test func providerPreservesTrackScopedLabelsAndValidVoiceData() throws {
        let result: [String: Any] = [
            "status": "COMPLETED",
            "output": [
                "tracks": [
                    "microphone": [
                        "segments": [["start": 0.0, "end": 1.0, "text": "One", "speaker": "SPEAKER_00"]],
                        "speaker_embeddings": ["SPEAKER_00": [1.0, 0.0]],
                    ],
                    "system": [
                        "segments": [["start": 1.0, "end": 2.0, "text": " \tTwo  words\n", "speaker": "SPEAKER_00"]],
                        "speaker_embeddings": ["SPEAKER_00": [Double.nan, 1.0]],
                    ],
                ]
            ],
        ]
        guard case .complete(let segments) = try RunPodProvider.parseStatus(result) else {
            Issue.record("Expected completed transcript")
            return
        }
        #expect(segments.count == 2)
        #expect(segments[0].embedding == [1, 0])
        #expect(segments[1].embedding == nil)
        let recognized = SpeakerRecognition.result(
            segments, attempt: .init(provider: provider(), meeting: Meeting()), people: [])
        #expect(recognized.speakers.count == 2)
        #expect(recognized.segments[1].text == " \tTwo  words\n")
        #expect(recognized.segments[1].start == 1)
        #expect(recognized.segments[1].end == 2)
        #expect(recognized.segments[0].speakerID != recognized.segments[1].speakerID)
        #expect(recognized.speakers.allSatisfy { $0.personID == nil && !$0.confirmed })
    }

    @Test func assigningReassigningAndRemovingPersistWithoutApprovingArbitraryVectors() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(voiceLibraryLoading: .immediate, dataDirectory: root)
        let first = await store.addPerson(name: "Alex")
        let second = await store.addPerson(name: "Sam")
        var meeting = Meeting(title: "Speaker assignment")
        let speaker = MeetingSpeaker(
            label: "SPEAKER_00", track: "system", providerName: "RunPod",
            voiceScope: "runpod:test", embedding: [1, 0])
        meeting.speakers = [speaker]
        meeting.transcript = [.init(speaker: speaker.label, text: "Hello", speakerID: speaker.id)]
        try await store.insertImportedMeeting(meeting)
        await store.assignSpeaker(meetingID: meeting.id, speakerID: speaker.id, personID: first)
        await store.assignSpeaker(meetingID: meeting.id, speakerID: speaker.id, personID: first)
        #expect(store.people.first { $0.id == first }?.voiceSamples.isEmpty == true)
        await store.assignSpeaker(meetingID: meeting.id, speakerID: speaker.id, personID: second)
        #expect(store.people.first { $0.id == first }?.voiceSamples.isEmpty == true)
        #expect(store.people.first { $0.id == second }?.voiceSamples.isEmpty == true)
        // Reopening represents a new owner, after the first owner's derived
        // reference work is durable and its filesystem monitor has stopped.
        await store.voicePreparation.awaitReferenceSelections()
        await store.flushVoiceAssignmentRefresh()
        await store.libraryMonitor?.stop()
        store.libraryMonitor = nil
        let reopened = MeetingStore(voiceLibraryLoading: .immediate, dataDirectory: root)
        #expect(await reopened.ensureMeetingLoaded(id: meeting.id))
        _ = try #require(reopened.meeting(id: meeting.id))
        let saved = try #require(reopened.meetings.first)
        #expect(saved.personIDs == [second])
        #expect(saved.speakerName(for: saved.transcript[0], people: reopened.people) == "Sam")
        #expect(saved.transcript[0].speaker == "SPEAKER_00")
        await reopened.assignSpeaker(meetingID: meeting.id, speakerID: speaker.id, personID: nil)
        #expect(reopened.meetings.first?.personIDs.isEmpty == true)
        #expect(reopened.people.allSatisfy { $0.voiceSamples.isEmpty })
        #expect(reopened.meetings.first?.speakers[0].personID == nil)
    }

    @Test func editingProjectedSpeakerUpdatesItsWholeDetectedIdentity() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(voiceLibraryLoading: .immediate, dataDirectory: root)
        let person = await store.addPerson(name: "Alex")
        let otherPerson = await store.addPerson(name: "Sam")
        let thirdPerson = await store.addPerson(name: "Taylor")
        var meeting = Meeting(title: "Speaker correction")
        let base = MeetingSpeaker(label: "voice_01", track: "system", providerName: "Synthetic")
        var projected = MeetingSpeaker(label: "voice_01", track: "system", providerName: "Synthetic")
        projected.voiceReviewOrigin = .init(speakerID: base.id)
        var passage = MeetingSpeaker(label: "voice_01", track: "system", providerName: "Passage review")
        passage.personID = otherPerson
        passage.manuallyAssigned = true
        passage.passageAssignmentOrigin = .init(speakerID: base.id, speaker: base.label)
        meeting.speakers = [base, projected, passage]
        meeting.transcript = [
            .init(start: 0, end: 4, speaker: base.label, text: "First passage", speakerID: base.id),
            .init(start: 5, end: 9, speaker: projected.label, text: "Second passage", speakerID: projected.id),
            .init(start: 10, end: 12, speaker: passage.label, text: "Corrected passage", speakerID: passage.id),
        ]
        try await store.insertImportedMeeting(meeting)
        #expect(await store.assignSpeaker(meetingID: meeting.id, speakerID: projected.id, personID: person))
        let updated = try #require(store.meeting(id: meeting.id))
        #expect(
            updated.transcript.prefix(2).allSatisfy { updated.speakerName(for: $0, people: store.people) == "Alex" })
        #expect(updated.speakerName(for: updated.transcript[2], people: store.people) == "Sam")
        #expect(store.people[0].voiceSamples.isEmpty)
        #expect(await store.assignSpeaker(meetingID: meeting.id, speakerID: passage.id, personID: thirdPerson))
        let passageEdit = try #require(store.meeting(id: meeting.id))
        #expect(
            passageEdit.transcript.prefix(2).allSatisfy {
                passageEdit.speakerName(for: $0, people: store.people) == "Alex"
            })
        #expect(passageEdit.speakerName(for: passageEdit.transcript[2], people: store.people) == "Taylor")
        let restored = try #require(
            TranscriptPassageAssignment.applying(
                to: passageEdit, rowID: passageEdit.transcript[2].id, personID: nil,
                people: Set(store.people.map(\.id)), restore: true))
        #expect(restored.speakerName(for: restored.transcript[2], people: store.people) == "Alex")
    }

    @Test func unknownEndpointVectorsNeverAutomaticallyMatch() {
        let person = Person(
            name: "Alex",
            voiceSamples: [
                .init(meetingID: UUID(), speakerID: UUID(), scope: "runpod:test", embedding: [1, 0])
            ])
        var speakers = [
            MeetingSpeaker(
                label: "A", track: "system", providerName: "RunPod", voiceScope: "runpod:test", embedding: [1, 0]),
            MeetingSpeaker(
                label: "B", track: "system", providerName: "RunPod", voiceScope: "runpod:test", embedding: [0.99, 0.01]),
            MeetingSpeaker(
                label: "C", track: "mic", providerName: "RunPod", voiceScope: "runpod:test", embedding: [1, 0]),
            MeetingSpeaker(
                label: "D", track: "other", providerName: "RunPod", voiceScope: "runpod:different", embedding: [1, 0]),
            MeetingSpeaker(
                label: "E", track: "other", providerName: "RunPod", voiceScope: "runpod:test", embedding: [0, 1]),
            MeetingSpeaker(
                label: "F", track: "other", providerName: "RunPod", voiceScope: "runpod:test", embedding: [1, 0, 0]),
        ]
        SpeakerRecognition.match(&speakers, people: [person])
        #expect(speakers.allSatisfy { $0.personID == nil })
        #expect(speakers.allSatisfy { $0.confirmed == ($0.personID != nil) })
        #expect(SpeakerRecognition.similarity([0, 0], [1, 0]) == nil)
        #expect(SpeakerRecognition.similarity([.infinity], [1]) == nil)
    }

    @Test func existingAutomaticMatchLoadsAsAssignedWithoutLearningItsVoice() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(voiceLibraryLoading: .immediate, dataDirectory: root)
        let personID = await store.addPerson(name: "Alex")
        var meeting = Meeting(title: "Automatic match")
        let speaker = MeetingSpeaker(
            label: "sys_SPEAKER_01", track: "system", providerName: "RunPod",
            voiceScope: "runpod:test", embedding: [1, 0], personID: personID, confidence: 0.91)
        // File imports may contain a person assignment without the derived
        // meeting association. Loading normalizes the association.
        meeting.speakers = [speaker]
        meeting.transcript = [.init(speaker: speaker.label, text: "Hello", speakerID: speaker.id)]
        try await store.insertImportedMeeting(meeting)
        let reopened = MeetingStore(voiceLibraryLoading: .immediate, dataDirectory: root)
        #expect(await reopened.ensureMeetingLoaded(id: meeting.id))
        _ = try #require(reopened.meeting(id: meeting.id))
        let saved = try #require(reopened.meetings.first)
        #expect(saved.personIDs == [personID])
        #expect(saved.speakers == MeetingSpeakerColors.assigning(meeting).speakers)
        #expect(saved.speakerName(for: saved.transcript[0], people: reopened.people) == "Alex")
        #expect(reopened.people[0].voiceSamples.isEmpty)
        let markdown = root.appendingPathComponent("automatic.md")
        try await reopened.exportMeeting(id: meeting.id, to: markdown)
        #expect(try String(contentsOf: markdown, encoding: .utf8).contains("**Alex:** Hello"))
        await reopened.assignSpeaker(meetingID: meeting.id, speakerID: speaker.id, personID: nil)
        #expect(reopened.meetings[0].personIDs.isEmpty)
        #expect(reopened.people[0].voiceSamples.isEmpty)
    }

    @Test func assigningWhileTranscribingPreservesSavedResultForExplicitReplacement() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(voiceLibraryLoading: .immediate, dataDirectory: root)
        let person = await store.addPerson(name: "Alex")
        var meeting = Meeting()
        let speaker = MeetingSpeaker(label: "A", track: "system", providerName: "RunPod")
        meeting.speakers = [speaker]
        meeting.transcript = [.init(speaker: "A", text: "Original", speakerID: speaker.id)]
        try await store.insertImportedMeeting(meeting)
        var attempt = ProviderTranscriptionAttempt(provider: provider(), meeting: meeting)
        let replacement = SpeakerRecognition.result(
            [.init(start: 0, end: 2, text: "Replacement", speaker: "B", track: "system", embedding: [1, 0])],
            attempt: attempt, people: store.people)
        attempt.result = replacement.segments
        attempt.resultSpeakers = replacement.speakers
        try await store.saveTranscriptionAttempt(attempt, meetingID: meeting.id)
        await store.assignSpeaker(meetingID: meeting.id, speakerID: speaker.id, personID: person)
        await #expect(throws: (any Error).self) {
            try await store.saveTranscriptionResult(replacement.segments, attempt: attempt, meetingID: meeting.id)
        }
        #expect(store.meetings[0].transcript[0].text == "Original")
        let reopened = MeetingStore(voiceLibraryLoading: .immediate, dataDirectory: root)
        #expect(await reopened.ensureMeetingLoaded(id: meeting.id))
        _ = try #require(reopened.meeting(id: meeting.id))
        await reopened.applySavedTranscriptionResult(meetingID: meeting.id)
        #expect(reopened.meetings[0].transcript[0].text == "Replacement")
        var expectedReplacement = meeting
        expectedReplacement.speakers = replacement.speakers
        #expect(
            reopened.meetings[0].speakers
                == MeetingSpeakerColors.assigning(expectedReplacement, previous: meeting).speakers)
        #expect(reopened.meetings[0].personIDs.isEmpty)
    }

    @Test func exportsResolveNamesAndExcludeVoiceDataAndPersonDeletionClearsLinks() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(voiceLibraryLoading: .immediate, dataDirectory: root)
        let person = await store.addPerson(name: "Alex")
        var meeting = Meeting()
        let speaker = MeetingSpeaker(
            label: "raw_label", track: "system", providerName: "RunPod",
            voiceScope: "runpod:test", embedding: [1, 0])
        meeting.speakers = [speaker]
        meeting.transcript = [.init(speaker: speaker.label, text: "Hello", speakerID: speaker.id)]
        try await store.insertImportedMeeting(meeting)
        await store.assignSpeaker(meetingID: meeting.id, speakerID: speaker.id, personID: person)
        let json = root.appendingPathComponent("export.json")
        try await store.exportMeeting(id: meeting.id, to: json)
        let exported = try JSONDecoder().decode(Meeting.self, from: Data(contentsOf: json))
        #expect(exported.speakers.isEmpty)
        #expect(exported.transcript[0].speaker == "Alex")
        #expect(exported.transcript[0].speakerID == nil)
        let markdown = root.appendingPathComponent("export.md")
        try await store.exportMeeting(id: meeting.id, to: markdown)
        #expect(try String(contentsOf: markdown, encoding: .utf8).contains("**Alex:** Hello"))
        await store.deletePerson(id: person)
        #expect(store.meetings[0].speakers[0].personID == nil)
        #expect(!store.meetings[0].speakers[0].confirmed)
        #expect(store.meetings[0].personIDs.isEmpty)
    }

    @Test func importingTextRestoresLabelsAndNeverReusesForeignPersonLinks() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(voiceLibraryLoading: .immediate, dataDirectory: root)
        let person = await store.addPerson(name: "Local Person")
        let speaker = MeetingSpeaker(
            label: "SPEAKER_00", track: "system", providerName: "RunPod",
            voiceEmbedding: .init(type: .community1, values: [1] + Array(repeating: 0, count: 255)),
            personID: person, confidence: 1, confirmed: true)
        var archive = Meeting()
        archive.speakers = [speaker]
        archive.personIDs = [person]
        archive.transcript = [.init(speaker: speaker.label, text: "Hello", speakerID: speaker.id)]
        let file = root.appendingPathComponent("input.json")
        try JSONEncoder().encode(archive).write(to: file)
        try await store.importArchive(url: file)
        #expect(store.meetings[0].speakers[0].personID == nil)
        #expect(store.meetings[0].speakers[0].voiceEmbedding == nil)
        #expect(!store.meetings[0].speakers[0].confirmed)
        #expect(store.meetings[0].personIDs.isEmpty)
        archive.speakers = []
        archive.transcript[0].speakerID = UUID()
        try JSONEncoder().encode(archive).write(to: file)
        try await store.importArchive(url: file)
        #expect(store.meetings[0].speakers.count == 1)
        #expect(store.meetings[0].speakers[0].id == store.meetings[0].transcript[0].speakerID)
        #expect(store.meetings[0].speakers[0].embedding == nil)
    }

    @Test func failedAssignmentSaveRollsBackVoiceSampleAndPersonLinkTogether() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(voiceLibraryLoading: .immediate, dataDirectory: root)
        let person = await store.addPerson(name: "Alex")
        let speaker = MeetingSpeaker(
            label: "SPEAKER_00", track: "system", providerName: "RunPod",
            voiceScope: "runpod:test", embedding: [1, 0])
        var meeting = Meeting()
        meeting.speakers = [speaker]
        try await store.insertImportedMeeting(meeting)
        let file = store.directory(for: meeting.id).appendingPathComponent("metadata.json")
        try FileManager.default.moveItem(at: file, to: root.appendingPathComponent("before.json"))
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        await store.assignSpeaker(meetingID: meeting.id, speakerID: speaker.id, personID: person)
        #expect(store.errorMessage != nil)
        #expect(store.people[0].voiceSamples.isEmpty)
        #expect(store.meetings[0].speakers[0].personID == nil)
        #expect(store.meetings[0].personIDs.isEmpty)
        #expect(store.voiceLibrary.decisions.isEmpty)
        #expect(VoiceLibraryStore(loading: .immediate, directory: root).decisions.isEmpty)
    }

    @Test func oldSavedResultRestoresSpeakerIdentitiesOnBothApplyPaths() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(voiceLibraryLoading: .immediate, dataDirectory: root)
        let result = [TranscriptSegment(speaker: "Legacy Speaker", text: "Retained result")]
        for explicit in [false, true] {
            var meeting = Meeting(title: "Old pending result")
            var attempt = ProviderTranscriptionAttempt(provider: provider(), meeting: meeting)
            attempt.originalSpeakers = nil
            attempt.resultSpeakers = nil
            attempt.result = result
            meeting.transcriptionAttempt = attempt
            try await store.insertImportedMeeting(meeting)
            if explicit {
                await store.applySavedTranscriptionResult(meetingID: meeting.id)
            }
            else {
                try await store.saveTranscriptionResult(result, attempt: attempt, meetingID: meeting.id)
            }
            let saved = try #require(store.meetings.first { $0.id == meeting.id })
            #expect(saved.speakers.count == 1)
            #expect(saved.speakers[0].id == saved.transcript[0].speakerID)
            #expect(saved.speakers[0].personID == nil)
            #expect(saved.speakers[0].embedding == nil)
        }
    }

    @Test func removingAssignmentRemovesSpeakerPersonAssociation() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(voiceLibraryLoading: .immediate, dataDirectory: root)
        let person = await store.addPerson(name: "Alex")
        var meeting = Meeting()
        let match = MeetingSpeaker(label: "A", track: "system", providerName: "RunPod", personID: person)
        meeting.personIDs = [person]
        meeting.speakers = [match]
        try await store.insertImportedMeeting(meeting)
        await store.assignSpeaker(meetingID: meeting.id, speakerID: match.id, personID: nil)
        #expect(store.meetings[0].personIDs.isEmpty)
        #expect(store.meetings[0].speakers[0].personID == nil)
        meeting.replaceSpeakers([])
        #expect(meeting.personIDs.isEmpty)
    }

    @Test func voiceDataHasNoOutboundPrivacyRoute() {
        var settings = AppSettings()
        settings.providers = [ThisMacProvider.record(), provider()]
        settings.defaultProviders.transcription = settings.providers[1].id
        let row = DataPrivacy.rows(.init(settings: settings)).first { $0.type == .voiceSamples }
        #expect(row?.sendsToProvider == false)
        #expect(row?.type.contents?.contains("Recognition runs on this Mac") == true)
    }
}
