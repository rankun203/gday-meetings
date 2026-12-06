import Foundation
import Testing

@testable import GdayMeetings

/// The declarative table replaced a hand-wired graph. The legacy builders below are verbatim
/// copies of the code it replaced, kept only to prove the refactor changed no behavior.
struct PipelineStepTests {
    @Test func recordingTableIsValidAndOrdered() {
        let table = RecordingPipeline.recording
        #expect(table.validationErrors.isEmpty)
        #expect(
            table.steps.map(\.kind) == [
                .recordingFinalization, .transcription, .diarization, .speakerAssociation, .summary, .todoExtraction,
            ])
        #expect(table.transitiveNeeds(of: .todoExtraction) == Set(table.steps.dropLast().map(\.kind)))
        #expect(!RecordingPipeline.contentWriters.contains(.searchIndex))
        #expect(RecordingPipeline.contentWriters == Set(table.steps.map(\.kind)))
    }

    @Test func validationRejectsDuplicateUnknownAndCyclicSteps() {
        let duplicate = PipelineDefinition(steps: [.init(kind: .summary), .init(kind: .summary)])
        #expect(duplicate.validationErrors.contains { $0.contains("declared twice") })
        let unknown = PipelineDefinition(steps: [.init(kind: .summary, needs: [.settled(.transcription)])])
        #expect(unknown.validationErrors.contains { $0.contains("not declared before") })
        let cycle = PipelineDefinition(steps: [
            .init(kind: .transcription, needs: [.settled(.summary)]),
            .init(kind: .summary, needs: [.settled(.transcription)]),
        ])
        #expect(cycle.validationErrors.contains { $0.contains("depends on itself") })
        let repeated = PipelineDefinition(steps: [
            .init(kind: .transcription),
            .init(kind: .summary, needs: [.settled(.transcription), .succeeded(.transcription)]),
        ])
        #expect(repeated.validationErrors.contains { $0.contains("repeats a need") })
    }

    @Test func tableProducesTheHandWiredGraphForEverySettingsCombination() {
        let meeting = Meeting(title: "Synthetic graph fixture")
        let remote = ServiceProvider(kind: .summarization)
        for mask in 0..<(1 << 8) {
            var settings = AppSettings()
            settings.autoTranscribe = mask & 1 != 0
            settings.autoDiarizeOnPowerAdapter = mask & 2 != 0
            settings.recognizeSpeakers = mask & 4 != 0
            settings.autoSummarize = mask & 8 != 0
            settings.autoExtractTodos = mask & 16 != 0
            settings.autoTranscribeEvenWithLiveTranscript = mask & 32 != 0
            if mask & 128 != 0 {
                settings.providers = [ThisMacProvider.record(), remote]
                settings.defaultProviders.transcription = ThisMacProvider.id
                settings.defaultProviders.summarization = remote.id
                settings.defaultProviders.diarization = remote.id
            }
            let transcribeAfter = mask & 64 != 0
            let table = RecordingPipeline.tasks(meeting: meeting, settings: settings, transcribeAfter: transcribeAfter)
            let legacy = Self.legacyTasks(meeting: meeting, settings: settings, transcribeAfter: transcribeAfter)
            #expect(Set(table.map(\.pipelineID)).count == 1)
            #expect(Set(table.map(\.id)).count == table.count)
            #expect(Self.normalized(table) == Self.normalized(legacy), "settings mask \(mask)")
        }
    }

    @Test func stepPreparationMatchesTheHandWiredSkipRules() throws {
        let label = MeetingSpeaker(label: "Speaker 1", track: "system", providerName: "Fixture", personID: nil)
        let attempt = ProviderTranscriptionAttempt(
            providerID: UUID(), providerKey: "runpod", endpoint: "https://example.com", kind: .gdayWebsite,
            title: "Pending",
            idempotencyKey: "pending")
        var meetings: [Meeting] = []
        for mask in 0..<(1 << 8) {
            var meeting = Meeting(title: "Synthetic skip fixture")
            if mask & 1 != 0 { meeting.audioFiles = ["audio.opus"] }
            if mask & 2 != 0 {
                meeting.transcript = [TranscriptSegment(start: 0, end: 1, speaker: "", text: "Spoken words")]
            }
            else if mask & 4 != 0 {
                meeting.transcript = [TranscriptSegment(start: 0, end: 1, speaker: "", text: "  ")]
            }
            meeting.liveTranscriptAdopted = mask & 8 != 0
            if mask & 16 != 0 { meeting.transcriptionAttempt = attempt }
            if mask & 32 != 0 { meeting.speakers = [label] }
            if mask & 64 != 0 { meeting.notes = "Synthetic notes" }
            if mask & 128 != 0 { meeting.summary = "- [ ] Synthetic follow-up" }
            meetings.append(meeting)
        }
        func dependency(_ kind: BackgroundJob.Kind, _ state: ManagedTaskState, _ outcome: RecordingPipelineOutcome?)
            -> ManagedTaskRecord
        {
            var task = ManagedTaskRecord(kind: kind, meetingID: UUID(), meetingTitle: "Fixture")
            task.state = state
            task.pipelineOutcome = outcome
            return task
        }
        let finalization: [ManagedTaskRecord] = [
            dependency(.recordingFinalization, .completed, .completed),
            dependency(.recordingFinalization, .failed, nil),
        ]
        let summaries: [ManagedTaskRecord?] = [
            nil, dependency(.summary, .completed, .completed), dependency(.summary, .completed, .noData),
            dependency(.summary, .completed, .disabled), dependency(.summary, .failed, nil),
        ]
        var compared = 0
        for kind in RecordingPipeline.recording.steps.map(\.kind) {
            for meeting in meetings {
                for saved in finalization {
                    for summary in summaries where summary == nil || kind == .todoExtraction {
                        for prefersLive in [false, true] {
                            for prepared in [false, true] where !prepared || kind == .summary {
                                var task = ManagedTaskRecord(kind: kind, meetingID: meeting.id, meetingTitle: "Fixture")
                                task.pipelineID = UUID()
                                task.preferFinalizedLiveTranscript = prefersLive
                                // The root step has no dependencies in any admitted graph.
                                let dependencies =
                                    kind == .recordingFinalization ? [] : [saved] + (summary.map { [$0] } ?? [])
                                let actual = try RecordingPipeline.recording.skip(
                                    .init(
                                        task: task, meeting: meeting, dependencies: dependencies,
                                        hasPreparedSummary: { prepared }))
                                let expected = Self.legacySkip(
                                    task, meeting: meeting, dependencies: dependencies, prepared: prepared)
                                #expect(actual?.reason == expected?.reason)
                                #expect(actual?.outcome == expected?.outcome)
                                compared += 1
                            }
                        }
                    }
                }
            }
        }
        #expect(compared > 5000)
        var standalone = ManagedTaskRecord(kind: .transcription, meetingID: UUID(), meetingTitle: "Fixture")
        standalone.pipelineID = nil
        #expect(
            try RecordingPipeline.recording.skip(
                .init(task: standalone, meeting: Meeting(), dependencies: [], hasPreparedSummary: { false })) == nil)
    }

    // MARK: - Legacy reference

    private static func normalized(_ records: [ManagedTaskRecord]) -> [ManagedTaskRecord] {
        let kinds = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0.kind) })
        func stable(_ kind: BackgroundJob.Kind?) -> UUID {
            let index = kind.flatMap { kind in records.firstIndex { $0.kind == kind }.map { $0 + 1 } } ?? 0
            return UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index))!
        }
        return records.map { original in
            var record = original
            record.id = stable(record.kind)
            record.pipelineID = stable(nil)
            record.dependencyIDs = record.dependencyIDs?.map { stable(kinds[$0]) }
            record.createdAt = .distantPast
            record.timeline = record.timeline?.map {
                TaskAttemptEvent(id: stable(nil), kind: $0.kind, date: .distantPast, reason: $0.reason)
            }
            return record
        }
    }

    private static func legacyTasks(meeting: Meeting, settings: AppSettings, transcribeAfter: Bool)
        -> [ManagedTaskRecord]
    {
        let run = UUID()
        var records: [ManagedTaskRecord] = []
        func node(
            _ kind: BackgroundJob.Kind, enabled: Bool = true, dependencies: [UUID] = [],
            provider: UUID? = nil
        ) -> UUID {
            var task = ManagedTaskRecord(kind: kind, meetingID: meeting.id, meetingTitle: meeting.title)
            task.pipelineID = run
            task.dependencyIDs = dependencies
            task.providerID = provider
            task.providerName =
                provider == ThisMacProvider.id
                ? "This Mac"
                : settings.providers.first(where: { $0.id == provider })?.name
            task.isAutomatic = true
            task.extractTodosAfterSummary = false
            if !enabled {
                task.pipelineOutcome = .disabled
                task.progress = "Waiting for dependencies; this step is turned off."
            }
            else {
                task.progress = "Waiting for dependencies"
            }
            task.recordTransition(from: nil)
            records.append(task)
            return task.id
        }
        let saved = node(.recordingFinalization)
        records[0].progress = "Saving recording…"
        records[0].state = .running
        let transcript = node(
            .transcription, enabled: transcribeAfter && settings.autoTranscribe,
            dependencies: [saved], provider: settings.defaultProviders.transcription)
        records[records.count - 1].preferFinalizedLiveTranscript = !settings.autoTranscribeEvenWithLiveTranscript
        let labels = node(
            .diarization, enabled: settings.automaticDiarizationEnabled,
            dependencies: [saved, transcript], provider: settings.defaultProviders.diarization)
        let people = node(
            .speakerAssociation, enabled: settings.recognizeSpeakers,
            dependencies: [saved, labels])
        let summary = node(
            .summary, enabled: settings.autoSummarize,
            dependencies: [saved, transcript, labels, people], provider: settings.defaultProviders.summarization)
        _ = node(
            .todoExtraction, enabled: settings.autoExtractTodos,
            dependencies: [saved, summary])
        return records
    }

    private static func legacySkip(
        _ task: ManagedTaskRecord, meeting: Meeting, dependencies: [ManagedTaskRecord], prepared: Bool
    ) -> (reason: String, outcome: RecordingPipelineOutcome)? {
        guard let reason = legacyReason(task, meeting: meeting, dependencies: dependencies, prepared: prepared)
        else { return nil }
        let awaitingSummary =
            task.kind == .todoExtraction
            && dependencies.contains {
                $0.kind == .summary && $0.pipelineOutcome != .disabled
                    && ($0.state != .completed || $0.pipelineOutcome == .noData)
            }
        return (reason, awaitingSummary ? .noSummaryResult : .noData)
    }

    private static func legacyReason(
        _ task: ManagedTaskRecord, meeting: Meeting, dependencies: [ManagedTaskRecord], prepared: Bool
    ) -> String? {
        guard task.pipelineID != nil else { return nil }
        if dependencies.contains(where: { $0.kind == .recordingFinalization && $0.state != .completed }) {
            return "Skipped because the recording could not be fully saved."
        }
        switch task.kind {
        case .transcription:
            if task.preferFinalizedLiveTranscript == true && meeting.liveTranscriptAdopted
                && meeting.transcript.contains(where: {
                    !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                })
            {
                return "Using the finalized live transcript."
            }
            if meeting.audioFiles.isEmpty { return "There is no saved audio to transcribe." }
        case .diarization:
            if meeting.audioFiles.isEmpty { return "There is no saved audio to diarize." }
            if meeting.transcript.isEmpty { return "There is no transcript to label." }
            if meeting.transcriptionAttempt != nil {
                return "The pending transcription needs review before speaker labeling."
            }
        case .speakerAssociation:
            if meeting.speakers.isEmpty { return "There are no speakers to associate with People." }
        case .summary:
            if prepared { return nil }
            if meeting.transcript.allSatisfy({ $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
                && meeting.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                return "There is no transcript or notes to summarize."
            }
        case .todoExtraction:
            if let summary = dependencies.first(where: { $0.kind == .summary }),
                summary.pipelineOutcome != .disabled,
                summary.state != .completed || summary.pipelineOutcome == .noData
            {
                return "There is no generated summary to extract to-dos from."
            }
            if meeting.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "There is no saved summary to extract to-dos from."
            }
        default: break
        }
        return nil
    }
}
