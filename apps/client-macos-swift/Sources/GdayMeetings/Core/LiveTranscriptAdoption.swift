import Foundation

extension LiveTranscriptDraft {
    var hasUsableText: Bool {
        if let savedSegments { return !savedSegments.isEmpty }
        return !segments.isEmpty
    }
}

extension MeetingStore {
    func liveTranscriptSource(_ draft: LiveTranscriptDraft, meeting: Meeting) -> TranscriptSource {
        let file = MeetingPaths(directory(for: meeting.id)).transcriptCheckpoint
        let saved = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        // A finalized live transcript belongs to this Mac.
        return TranscriptSource(
            id: draft.phrases.sorted(by: LiveTranscriptPhrase.ordered).first?.session ?? meeting.id,
            providerKey: ProviderKey.thisMac, providerName: draft.provider, generatedAt: saved ?? meeting.createdAt)
    }

    /// Publish speaker and source metadata after an interrupted recording, using
    /// the same canonical segments that were already loaded from disk.
    func recoverUnadoptedLiveTranscripts() async {
        guard libraryWritable else { return }
        for meeting in meetings {
            await recoverUnadoptedLiveTranscript(meeting)
        }
    }

    func recoverUnadoptedLiveTranscript(_ meeting: Meeting) async {
        guard libraryWritable, await recoverRecordingFinalization(id: meeting.id),
            let meeting = self.meeting(id: meeting.id)
        else { return }
        scheduleLiveSourcePlaceholderRecovery(meeting)
        guard libraryWritable, recordingID != meeting.id, !meeting.liveTranscriptAdopted,
            meeting.speakers.isEmpty, meeting.transcriptionAttempt == nil
        else { return }
        do {
            if let draft = try LiveTranscriptDraft.recover(at: directory(for: meeting.id), meetingID: meeting.id) {
                _ = await adoptLiveTranscript(draft)
            }
        }
        catch {
            errorMessage = "Couldn’t recover the live transcript for \(meeting.title). The saved file was kept."
        }
    }

    /// Publish the recording's source and speaker metadata without copying its
    /// already saved segments. Explicit replacement preserves a prior revision.
    @discardableResult
    func adoptLiveTranscript(_ draft: LiveTranscriptDraft, replacing: Bool = false) async -> Bool {
        await voiceLibrary.awaitLoaded()
        guard await ensureMeetingLoaded(id: draft.meetingID) else { return false }
        guard await flushCanonicalWrites() else { return false }
        let blockingTranscription: Bool
        do {
            let journal = managedTaskJournal
            let id = draft.meetingID
            blockingTranscription = try await managedTaskIO.perform {
                try journal.query(
                    where: "meeting=" + ManagedTaskIndex.literal(id.uuidString)
                        + " AND kind='transcription' AND state IN ('queued','running')", limit: Int.max
                )
                .contains { $0.pipelineID == nil || $0.state == .running }
            }
        }
        catch {
            errorMessage = "Couldn’t check the recording’s transcription tasks. \(error.localizedDescription)"
            return false
        }
        guard libraryWritable, draft.hasUsableText,
            let validated = self.meeting(id: draft.meetingID),
            validated.transcriptionAttempt == nil,
            !blockingTranscription,
            !backgroundJobs.contains(where: { $0.key.kind == .transcription && $0.meetingID == validated.id })
        else { return false }
        let source = liveTranscriptSource(draft, meeting: validated)
        var speakers = draft.speakers
        for index in speakers.indices where !people.contains(where: { $0.id == speakers[index].personID }) {
            speakers[index].personID = nil
            speakers[index].confirmed = false
        }
        if validated.transcript == draft.segments && validated.speakers == speakers
            && validated.liveTranscriptAdopted && validated.transcriptSource?.id == source.id
        {
            return true
        }
        guard
            replacing || (validated.transcript.isEmpty && validated.speakers.isEmpty)
                || validated.transcript == draft.segments
        else { return false }
        var adopted = validated
        adopted.transcript = draft.segments
        adopted.transcriptSource = source
        adopted.speakerLabelSource = nil
        adopted.liveTranscriptAdopted = true
        adopted.replaceSpeakers(speakers)
        let proposed = adopted
        // Adoption is a delta on the validated meeting. Once its turn comes, it
        // is merged into the meeting as it is then: other edits made while it
        // waited are kept, and a transcript changed meanwhile rejects it.
        return await enqueueVoiceCanonical { [self] in
            guard !Task.isCancelled, libraryWritable, !deletingMeetingIDs.contains(validated.id),
                let index = meetings.firstIndex(where: { $0.id == validated.id })
            else { return false }
            let current = meetings[index]
            guard current.transcriptionAttempt == nil,
                !backgroundJobs.contains(where: { $0.key.kind == .transcription && $0.meetingID == current.id }),
                var merged = try? RecordingMeetingMerge.merge(baseline: validated, proposed: proposed, disk: current)
            else { return false }
            // The merge keeps the proposal's notes for its recording caller, whose
            // proposal is the live editor state. Here the current meeting holds
            // the newest notes, which may have been saved while adoption waited.
            merged.notes = current.notes
            // History comes from the validated transcript, which the merge
            // confirmed is still the meeting's transcript.
            if current.transcript == validated.transcript, !current.transcript.isEmpty,
                current.transcript != draft.segments || current.transcriptSource.map({ $0.id != source.id }) == true
            {
                guard preserveTranscript(current) else { return false }
            }
            _ = voiceLibrary.ingest(meeting: merged, directory: directory(for: merged.id))
            merged = voiceLibrary.applyingDecisions(to: merged)
            meetings[index] = merged
            invalidateExternalMeetingReloads(ids: [merged.id])
            // A recording's save is scoped to its meeting and keeps the merge in
            // memory on failure; otherwise a failed save rolls the adoption back.
            return await performCanonicalSave(
                meetingID: recordingID == merged.id ? merged.id : nil, commitVoice: true)
        }
    }
}
