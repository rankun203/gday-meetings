import Foundation

extension UIPreview {
    /// Reproduce a label-only snapshot without running a model or reading a library.
    @MainActor static func seedTranscriptLabelingHistory(
        store: MeetingStore, meeting: Meeting, live: LiveTranscriptDraft
    ) async throws {
        guard
            ProcessInfo.processInfo.arguments.contains("--synthetic-labeling-history")
                || Bundle.main.object(forInfoDictionaryKey: "GdaySyntheticLabelingHistory") as? Bool == true
        else { return }
        var original = meeting
        original.transcriptSource = store.liveTranscriptSource(live, meeting: meeting)
        original.liveTranscriptAdopted = true
        try TranscriptRevisions.preserve(original, at: store.directory(for: meeting.id))
        var labeled = original
        let result = LocalDiarizationResult(
            modelRevision: "synthetic-labeling-v1", ranges: [], speakers: labeled.speakers)
        let providerKey = ProviderKey.base(for: .speakerLabeling)
        labeled.speakerLabelSource = .init(
            resultID: result.id, providerKey: providerKey, providerName: "Community-1",
            generatedAt: result.generatedAt)
        try PrivateTranscriptFile.write(
            JSONEncoder().encode(result), file: .speakerLabels(providerKey: providerKey, resultID: result.id),
            at: store.directory(for: meeting.id))
        _ = await store.updateMeeting(labeled)
    }
}
