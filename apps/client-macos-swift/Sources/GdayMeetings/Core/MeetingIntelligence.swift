import Foundation

extension MeetingStore {
    func transcribe(id: UUID, providerID: UUID? = nil) async {
        guard let taskID = await queueTranscription(id: id, providerID: providerID) else { return }
        await waitForManagedTask(taskID)
    }

    func performTranscription(id: UUID, providerID: UUID?) async throws {
        guard let meeting = self.meeting(id: id) else {
            throw ServiceError("This meeting no longer exists.")
        }
        let provider = try transcriptionProvider(for: meeting, providerID: providerID)
        setJobProgress(.transcription, .meeting(id), "Starting transcription with \(provider.name)…")
        try await transcribeWithProvider(id: id, provider: provider)
    }

    var eligibleTranscriptionProviders: [ServiceProvider] {
        ([ThisMacProvider.transcriptionProvider(settings: settings)] + settings.serviceProviders).filter {
            ProviderConfigurationEligibility.canSelect($0, for: .transcription, providers: settings.serviceProviders)
        }
    }

    func transcriptionProvider(for meeting: Meeting, providerID requestedID: UUID? = nil) throws -> ServiceProvider {
        if let attempt = meeting.transcriptionAttempt, let requestedID, requestedID != attempt.providerID {
            throw ServiceError("Resume or discard the pending transcription before choosing another provider.")
        }
        let providerID = meeting.transcriptionAttempt?.providerID ?? requestedID ?? settings.transcriptionProviderID
        guard let providerID,
            let provider = providerID == ThisMacProvider.id
                ? ThisMacProvider.transcriptionProvider(settings: settings)
                : settings.serviceProviders.first(where: { $0.id == providerID })
        else {
            throw ServiceError("Choose a transcription provider in Settings → General.")
        }
        guard provider.supports(.transcription) else {
            throw ServiceError("Enable Transcription for \(provider.name) in Service Providers.")
        }
        if let attempt = meeting.transcriptionAttempt {
            guard attempt.endpoint == provider.endpoint, attempt.kind == provider.kind else {
                throw ServiceError("Restore this provider's original address to resume the saved transcription.")
            }
        }
        if provider.kind == .runpod, meeting.transcriptionAttempt?.taskID == nil {
            _ = try uploadProvider(for: provider, attempt: meeting.transcriptionAttempt)
        }
        return provider
    }

    func summaryProvider(providerID: UUID? = nil) throws -> OpenAISummaryProvider {
        guard let id = providerID ?? settings.summaryProviderID,
            let provider = settings.serviceProviders.first(where: { $0.id == id }),
            provider.kind == .openAICompatible, provider.supports(.summarization)
        else { throw ServiceError("Choose and enable a summary provider in Settings → General.") }
        return OpenAISummaryProvider(provider: provider)
    }
    /// Called only after a transcript has been committed to the local library.
    func scheduleAutomaticSummary(id: UUID) {
        guard settings.autoSummarize, libraryWritable,
            let meeting = self.meeting(id: id),
            meeting.transcript.contains(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        else { return }
        pendingAutomaticSummaries.insert(id)
        startPendingAutomaticSummary(id: id)
    }

    func startPendingAutomaticSummary(id: UUID) {
        guard settings.autoSummarize else {
            pendingAutomaticSummaries.remove(id)
            return
        }
        guard pendingAutomaticSummaries.contains(id), !scheduledAutomaticSummaries.contains(id)
        else { return }
        scheduledAutomaticSummaries.insert(id)
        Task { [weak self] in
            guard let self else { return }
            self.scheduledAutomaticSummaries.remove(id)
            guard self.settings.autoSummarize else {
                self.pendingAutomaticSummaries.remove(id)
                return
            }
            // Admission reuses this committed source or cancels an obsolete one.
            guard self.pendingAutomaticSummaries.remove(id) != nil
            else { return }
            await self.queueSummary(id: id, automatically: true)
        }
    }

    func summarize(id: UUID) async {
        guard let taskID = await queueSummary(id: id) else { return }
        await waitForManagedTask(taskID)
    }

    func performSummary(id: UUID, providerID: UUID?, instructions: String? = nil) async throws {
        guard let meeting = self.meeting(id: id) else {
            throw ServiceError("This meeting no longer exists.")
        }
        setJobProgress(.summary, .meeting(id), "Preparing summary…")
        let task = managedTasks.first {
            $0.kind == .summary && $0.meetingID == id && $0.state.isActive && managedTaskOperations[$0.id] != nil
        }
        let existing = try task.flatMap { try SummaryHistory.generation(taskID: $0.id, at: directory(for: id)) }
        if existing?.result != nil { return }
        var provider = try summaryProvider(providerID: existing?.providerID ?? providerID).provider
        if let expected = existing?.endpointFingerprint,
            expected != SummaryGeneration.endpointFingerprint(provider.endpoint)
        {
            throw ServiceError("Restore this provider’s original address to retry the saved summary request.")
        }
        let request: SummaryGeneration
        if let existing {
            request = existing
        }
        else if let task {
            request = try await prepareSummaryRequest(task: task)
        }
        else {
            guard !meeting.transcript.isEmpty || !meeting.notes.isEmpty else {
                throw ServiceError("Add notes or transcribe the meeting before generating a summary.")
            }
            let messages = try await summaryMessages(provider: provider, meeting: meeting, instructions: instructions)
            var bodies = summaryDataBodies(meeting, messages: messages)
            if instructions?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                bodies.append("User Instructions")
            }
            request = try await prepareSummaryGeneration(
                meetingID: id, taskID: task?.id, provider: provider, messages: messages, bodies: bodies,
                filePaths: summaryDataFilePaths(meeting, messages: messages),
                extractTodos: task?.pipelineID == nil && (task?.extractTodosAfterSummary ?? settings.autoExtractTodos))
        }
        if request.result != nil { return }
        if let model = request.model { provider.model = model }
        summaryDraftGenerationIDs[id] = request.id
        summaryDrafts.values[id] = ""
        defer {
            if summaryDraftGenerationIDs[id] == request.id {
                summaryDraftGenerationIDs.removeValue(forKey: id)
                summaryDrafts.values.removeValue(forKey: id)
            }
        }
        setJobProgress(.summary, .meeting(id), "Writing summary…")
        let response = try await OpenAISummaryProvider(provider: provider).complete(
            messages: request.messages, bodies: request.bodies, filePaths: request.filePaths, purpose: "Summary",
            onPartial: { [weak self] text in
                guard !Task.isCancelled, let self, self.summaryDraftGenerationIDs[id] == request.id else { return }
                self.summaryDrafts.values[id] = text
            })
        recordDataFlow(response.dataFlow, meetingID: id)
        try Task.checkCancellation()
        setJobProgress(.summary, .meeting(id), "Saving summary…")
        try await commitSummaryGeneration(request, result: response.value, meetingID: id)
    }
    static func actionItems(from summary: String) -> [MeetingTodo] {
        var seen = Set<String>()
        return summary.components(separatedBy: .newlines).compactMap { line in
            let text = line.trimmingCharacters(in: .whitespaces)
            guard
                text.hasPrefix("- [ ] ") || text.hasPrefix("* [ ] ") || text.hasPrefix("- [x] ")
                    || text.hasPrefix("- [X] ")
            else { return nil }
            let title = String(text.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            guard !title.isEmpty, seen.insert(title.lowercased()).inserted else { return nil }
            return MeetingTodo(title: title, isCompleted: text.hasPrefix("- [x]") || text.hasPrefix("- [X]"))
        }
    }
}
