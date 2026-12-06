import Foundation

enum RecordingPipelineOutcome: String, Codable, Sendable {
    case completed, disabled, noData, noSummaryResult
}

/// The graph is admitted atomically before capture stops. Ordinary task recovery
/// and scheduling own every subsequent transition.
enum RecordingPipeline {
    static func isSettled(_ task: ManagedTaskRecord) -> Bool {
        !task.state.isActive && task.state != .paused
            && !(task.state == .failed && task.recovery == .automatic)
    }
    static func tasks(meeting: Meeting, settings: AppSettings, transcribeAfter: Bool) -> [ManagedTaskRecord] {
        recording.materialize(
            meeting: meeting, admission: .init(settings: settings, transcribeAfter: transcribeAfter))
    }

    /// Content-writing tasks of these meetings that have not settled, read from the durable journal
    /// so rows outside the bounded UI cache still count. Call on the task-journal queue.
    static func unsettledContentTasks(
        in journal: ManagedTaskJournal, meetingIDs: [UUID],
        writers: Set<BackgroundJob.Kind> = RecordingPipeline.contentWriters
    ) throws -> [ManagedTaskRecord] {
        guard !meetingIDs.isEmpty, !writers.isEmpty else { return [] }
        let meetings = meetingIDs.map { ManagedTaskIndex.literal($0.uuidString) }.joined(separator: ",")
        let kinds = writers.map { ManagedTaskIndex.literal($0.rawValue) }.sorted().joined(separator: ",")
        return try journal.query(
            where: "meeting IN (\(meetings)) AND kind IN (\(kinds))"
                + " AND state IN ('queued','running','paused','failed')", limit: Int.max
        ).filter { !RecordingPipeline.isSettled($0) }
    }

    /// Task kinds whose unsettled work holds back search indexing for the meeting.
    static let contentWriters = recording.contentWriters

    /// After a recording: save it, transcribe unless live text suffices, label speakers,
    /// associate People, summarize, then extract to-dos. Optional steps release their
    /// dependents whether they succeed or fail; nothing runs from an unsaved recording.
    static let recording = PipelineDefinition(steps: [
        PipelineStep(
            kind: .recordingFinalization, writes: [.audio, .transcript],
            admitted: {
                $0.progress = "Saving recording…"
                $0.state = .running
            },
            unsuccessfulReason: "Skipped because the recording could not be fully saved."),
        PipelineStep(
            kind: .transcription, needs: [.succeeded(.recordingFinalization)], writes: [.transcript],
            enabled: { $0.transcribeAfter && $0.settings.autoTranscribe },
            provider: \.defaultProviders.transcription,
            configure: { $0.preferFinalizedLiveTranscript = !$1.autoTranscribeEvenWithLiveTranscript },
            prepare: { input in
                let meeting = input.meeting
                if input.task.preferFinalizedLiveTranscript == true && meeting.liveTranscriptAdopted
                    && meeting.transcript.contains(where: {
                        !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    })
                {
                    return .alreadySatisfied("Using the finalized live transcript.")
                }
                if meeting.audioFiles.isEmpty { return .skip("There is no saved audio to transcribe.") }
                return .run
            }),
        PipelineStep(
            kind: .diarization, needs: [.succeeded(.recordingFinalization), .settled(.transcription)],
            writes: [.speakerLabels], enabled: { $0.settings.automaticDiarizationEnabled },
            provider: \.defaultProviders.diarization,
            prepare: { input in
                let meeting = input.meeting
                if meeting.audioFiles.isEmpty { return .skip("There is no saved audio to diarize.") }
                if meeting.transcript.isEmpty { return .skip("There is no transcript to label.") }
                if meeting.transcriptionAttempt != nil {
                    return .skip("The pending transcription needs review before speaker labeling.")
                }
                return .run
            }),
        PipelineStep(
            kind: .speakerAssociation, needs: [.succeeded(.recordingFinalization), .settled(.diarization)],
            writes: [.people], enabled: { $0.settings.recognizeSpeakers },
            prepare: { input in
                input.meeting.speakers.isEmpty ? .skip("There are no speakers to associate with People.") : .run
            }),
        PipelineStep(
            kind: .summary,
            needs: [
                .succeeded(.recordingFinalization), .settled(.transcription), .settled(.diarization),
                .settled(.speakerAssociation),
            ],
            writes: [.summary], enabled: { $0.settings.autoSummarize }, provider: \.defaultProviders.summarization,
            prepare: { input in
                // A prepared request has its input; later edits cannot turn it into a no-data step.
                if try input.hasPreparedSummary() { return .run }
                let meeting = input.meeting
                if meeting.transcript.allSatisfy({ $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
                    && meeting.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                {
                    return .skip("There is no transcript or notes to summarize.")
                }
                return .run
            }),
        PipelineStep(
            kind: .todoExtraction, needs: [.succeeded(.recordingFinalization), .settled(.summary)],
            writes: [.todos], enabled: { $0.settings.autoExtractTodos },
            prepare: { input in
                if let summary = input.dependencies.first(where: { $0.kind == .summary }),
                    summary.pipelineOutcome != .disabled,
                    summary.state != .completed || summary.pipelineOutcome == .noData
                {
                    return .skip("There is no generated summary to extract to-dos from.")
                }
                if input.meeting.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return .skip("There is no saved summary to extract to-dos from.")
                }
                return .run
            },
            // An enabled summary that produced nothing leaves extraction waiting for a summary
            // retry, which releases this same stage.
            skippedOutcome: { dependencies in
                dependencies.contains {
                    $0.kind == .summary && $0.pipelineOutcome != .disabled
                        && ($0.state != .completed || $0.pipelineOutcome == .noData)
                }
                    ? .noSummaryResult : .noData
            }),
    ])
}

extension MeetingStore {
    /// Returns the same graph when Stop is retried for this recording.
    func admitRecordingPipeline(id: UUID, transcribeAfter: Bool) async -> UUID? {
        await managedTaskPreparation?.value
        return await managedTaskCommands.run {
            guard self.libraryWritable, let meeting = self.meeting(id: id) else { return nil }
            let journal = self.managedTaskJournal
            do {
                let existing = try await self.managedTaskIO.perform {
                    try journal.query(
                        where: "meeting=" + ManagedTaskIndex.literal(id.uuidString)
                            + " AND kind='recordingFinalization'", limit: 1
                    ).first
                }
                if let existing { return existing.id }
                await self.loadManagedTaskAwakeTime()
                let ledger = self.managedTaskAwakeLedger
                let tasks = RecordingPipeline.tasks(
                    meeting: meeting, settings: self.settings,
                    transcribeAfter: transcribeAfter
                ).map {
                    var task = $0
                    task.awakeBudgetStart = ledger
                    return task
                }
                for task in tasks where task.kind == .summary && task.pipelineOutcome != .disabled {
                    try await self.reserveSummaryGeneration(task: task)
                }
                let snapshot = try await self.managedTaskIO.perform {
                    try journal.upsertBatch(tasks)
                    return try ManagedTaskSnapshot.read(journal)
                }
                self.applyManagedTaskSnapshot(snapshot)
                return tasks.first?.id
            }
            catch {
                self.managedTaskJournalError =
                    "Couldn’t save the recording’s processing tasks. \(error.localizedDescription)"
                return nil
            }
        }
    }

    func finishRecordingPipelineAdmission(taskID: UUID, meetingID: UUID, saved: Bool) async {
        let committed =
            saved
            ? await enqueueCanonical {
                guard let index = self.meetings.firstIndex(where: { $0.id == meetingID }) else { return false }
                self.meetings[index].completedTaskIDs[BackgroundJob.Kind.recordingFinalization.rawValue] = taskID
                return await self.performCanonicalSave(meetingID: meetingID)
            } : false
        await completeManagedTask(
            taskID, state: committed ? .completed : .failed,
            recovery: committed ? .none : .blocked,
            message: committed
                ? nil : "The recording could not be fully saved. Review its saved audio before processing.")
    }

    func pipelineDependencyRecords(_ task: ManagedTaskRecord) async throws -> [ManagedTaskRecord] {
        let ids = task.dependencyIDs ?? []
        guard !ids.isEmpty else { return [] }
        let journal = managedTaskJournal
        let predicate = ids.map { ManagedTaskIndex.literal($0.uuidString) }.joined(separator: ",")
        return try await managedTaskIO.perform {
            let values = try journal.query(where: "id IN (" + predicate + ")", limit: ids.count)
            guard values.count == ids.count else { throw ServiceError("A processing dependency is missing.") }
            return values
        }
    }

    func runnableManagedTasks(
        kind: BackgroundJob.Kind, limit: Int, excluding: String,
        admitting admits: @escaping @Sendable (ManagedTaskRecord) -> Bool = { _ in true }
    ) async throws -> [ManagedTaskRecord] {
        let journal = managedTaskJournal
        let occupied = Set(backgroundJobs.filter { $0.key.kind == kind }.compactMap(\.meetingID))
        // Search waits for the meeting's content writers, including ones admitted after it queued.
        let writers = kind == .searchIndex ? RecordingPipeline.contentWriters : []
        return try await managedTaskIO.perform {
            var selected: [ManagedTaskRecord] = []
            var occupiedMeetings = occupied
            var cursor = ""
            while selected.count < limit {
                let page = try journal.query(
                    where: "kind=" + ManagedTaskIndex.literal(kind.rawValue)
                        + " AND state='queued'" + excluding + cursor, order: "priority DESC,created,id", limit: 50)
                for candidate in page where !occupiedMeetings.contains(candidate.meetingID) && admits(candidate) {
                    if !writers.isEmpty,
                        try !RecordingPipeline.unsettledContentTasks(
                            in: journal, meetingIDs: [candidate.meetingID], writers: writers
                        ).isEmpty
                    {
                        continue
                    }
                    let ids = candidate.dependencyIDs ?? []
                    let dependencies =
                        ids.isEmpty
                        ? []
                        : try journal.query(
                            where: "id IN ("
                                + ids.map { ManagedTaskIndex.literal($0.uuidString) }.joined(separator: ",") + ")",
                            limit: ids.count)
                    // Missing dependencies reach the worker and become a visible failure.
                    if dependencies.allSatisfy(RecordingPipeline.isSettled) {
                        selected.append(candidate)
                        occupiedMeetings.insert(candidate.meetingID)
                        if selected.count == limit { return selected }
                    }
                }
                guard page.count == 50, let last = page.last else { return selected }
                let date = last.createdAt.timeIntervalSince1970
                cursor =
                    " AND (priority<\(last.queuePriority) OR (priority=\(last.queuePriority) AND (created>\(date)"
                    + " OR (created=\(date) AND id>\(ManagedTaskIndex.literal(last.id.uuidString))))))"
            }
            return selected
        }
    }

    /// Meetings whose content is still being produced, each with one unsettled task.
    func meetingsAwaitingContent(_ meetingIDs: [UUID]) async throws -> [UUID: ManagedTaskRecord] {
        guard !meetingIDs.isEmpty else { return [:] }
        let journal = managedTaskJournal
        let tasks = try await managedTaskIO.perform {
            try RecordingPipeline.unsettledContentTasks(in: journal, meetingIDs: meetingIDs)
        }
        return Dictionary(tasks.map { ($0.meetingID, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// The last content writer of a meeting settled: index it now rather than at the next unrelated scan.
    func noteContentTaskTransition(previous: ManagedTaskRecord?, current: ManagedTaskRecord?) {
        guard let previous, !previous.isPreview, RecordingPipeline.contentWriters.contains(previous.kind),
            !RecordingPipeline.isSettled(previous), current.map(RecordingPipeline.isSettled) ?? true
        else { return }
        let meetingID = previous.meetingID
        // One check per meeting covers a burst of settlements, such as a batch of timeouts.
        guard quickSearch.contentSettlementChecks.insert(meetingID).inserted else { return }
        Task { [weak self] in
            guard let self else { return }
            self.quickSearch.contentSettlementChecks.remove(meetingID)
            guard !self.isChangingLibrary, !self.isPreparingToQuit,
                (try? await self.meetingsAwaitingContent([meetingID]).isEmpty) == true
            else { return }
            self.scheduleSearchIndexing()
        }
    }

    /// Read durable rows, including dependencies that have left the bounded UI cache.
    func pipelineDependenciesReady(_ task: ManagedTaskRecord) async throws -> Bool {
        let dependencies = try await pipelineDependencyRecords(task)
        return dependencies.allSatisfy(RecordingPipeline.isSettled)
    }

    /// The reason a pipeline step finishes without running, with the outcome to record.
    func pipelineSkip(_ task: ManagedTaskRecord, meeting: Meeting) async throws -> (
        reason: String, outcome: RecordingPipelineOutcome
    )? {
        guard task.pipelineID != nil, RecordingPipeline.recording.step(task.kind) != nil else { return nil }
        let dependencies = try await pipelineDependencyRecords(task)
        let folder = directory(for: meeting.id)
        return try RecordingPipeline.recording.skip(
            .init(
                task: task, meeting: meeting, dependencies: dependencies,
                hasPreparedSummary: { try SummaryHistory.generation(taskID: task.id, at: folder) != nil }))
    }

    func performPipelineSpeakerAssociation(id: UUID) async throws {
        setJobProgress(.speakerAssociation, .meeting(id), "Preparing speaker examples…")
        await voiceLibrary.awaitLoaded()
        guard let meeting = meeting(id: id) else { throw MissingManagedTaskMeeting() }
        let folder = directory(for: id)
        guard await voiceLibrary.perform({ [voiceLibrary] in voiceLibrary.ingest(meeting: meeting, directory: folder) })
        else {
            throw ServiceError(voiceLibrary.errorMessage ?? "Couldn’t prepare speaker examples.")
        }
        setJobProgress(.speakerAssociation, .meeting(id), "Comparing voices with the People Library…")
        let policy =
            settings.providers.first {
                $0.id == settings.defaultProviders.diarization
            }?.voiceMatchingPolicy ?? .default
        try await voiceLibrary.suggestReviewedPeopleResult(from: people, policy: policy)
        try Task.checkCancellation()
        setJobProgress(.speakerAssociation, .meeting(id), "Saving speaker associations…")
        let saved = await enqueueCanonical {
            guard let index = self.meetings.firstIndex(where: { $0.id == id }) else { return false }
            var current = self.voiceLibrary.applyingDecisions(to: self.meetings[index])
            self.markManagedTaskCompletion(on: &current, kind: .speakerAssociation)
            self.meetings[index] = current
            return await self.performCanonicalSave()
        }
        guard saved else { throw ServiceError(errorMessage ?? "Couldn’t save speaker associations.") }
    }

    /// A failed summary has no derived output. Its successful retry releases the
    /// same extraction stage; completed extractions are never replayed here.
    func resumePipelineTodoAfterSummary(_ summary: ManagedTaskRecord) async {
        guard let run = summary.pipelineID, summary.kind == .summary,
            (try? hasCompletedSummary(taskID: summary.id, meetingID: summary.meetingID)) == true
        else { return }
        let journal = managedTaskJournal
        do {
            let tasks = try await managedTaskIO.perform {
                try journal.query(
                    where: "meeting=" + ManagedTaskIndex.literal(summary.meetingID.uuidString)
                        + " AND kind='todoExtraction'", limit: Int.max)
            }
            for var task in tasks
            where task.pipelineID == run && task.state == .completed && task.pipelineOutcome == .noSummaryResult {
                task.state = .queued
                task.pipelineOutcome = nil
                task.recovery = .automatic
                task.finishedAt = nil
                task.errorMessage = nil
                task.progress = "Waiting to extract to-dos"
                guard await saveManagedTask(task) else { return }
            }
        }
        catch { managedTaskJournalError = "Couldn’t resume to-do extraction. \(error.localizedDescription)" }
    }

    func performPipelineTodoExtraction(_ task: ManagedTaskRecord) async throws {
        setJobProgress(.todoExtraction, .meeting(task.meetingID), "Reading the saved summary…")
        let summaryTask = try await pipelineDependencyRecords(task).first { $0.kind == .summary }
        let generated = try summaryTask.flatMap { dependency in
            dependency.pipelineOutcome == .completed
                ? try SummaryHistory.generation(taskID: dependency.id, at: directory(for: task.meetingID))?.result
                : nil
        }
        setJobProgress(.todoExtraction, .meeting(task.meetingID), "Extracting and saving to-dos…")
        let saved = await enqueueCanonical {
            guard let index = self.meetings.firstIndex(where: { $0.id == task.meetingID }) else { return false }
            var current = self.meetings[index]
            let known = Set(current.todos.map { $0.title.lowercased() })
            current.todos += Self.actionItems(from: generated ?? current.summary).filter {
                !known.contains($0.title.lowercased())
            }
            current.completedTaskIDs[BackgroundJob.Kind.todoExtraction.rawValue] = task.id
            self.meetings[index] = current
            return await self.performCanonicalSave()
        }
        guard saved else { throw ServiceError(errorMessage ?? "Couldn’t save extracted to-dos.") }
    }
}
