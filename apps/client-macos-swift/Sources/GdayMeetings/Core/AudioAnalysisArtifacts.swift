import Foundation

/// Immutable input text. Later projections and edits never replace this artifact.
enum TranscriptionAudioBinding: String, Codable { case admittedInput, observedSnapshot }

struct TranscriptionAnalysisArtifact: Codable {
    var version = 1
    var source: TranscriptSource
    var audio: [AnalysisAudioReference]?
    var request: TranscriptionAnalysisRequest?
    var binding: TranscriptionAudioBinding
    var segments: [TranscriptSegment]
}

/// Binds a saved acoustic result to the input used for its transcript projection.
struct DiarizationProjectionArtifact: Codable {
    var version = 1
    var sourceID: UUID
    var resultID: UUID
    var audio: [AnalysisAudioReference]
}

enum AudioAnalysisArtifacts {
    static func audio(files: [URL], revisions: [URL: String]) -> [AnalysisAudioReference] {
        files.enumerated().compactMap { index, file in
            revisions[file].map {
                AnalysisAudioReference(
                    trackID: "track\(index)", source: LocalDiarizationInputPolicy.sourceName(for: file), revision: $0)
            }
        }
    }

    static func immutable<T: Encodable>(
        _ value: T, file: MeetingFile, meetingID: UUID, directory: URL
    ) throws -> CanonicalMeetingArtifact {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(value)
        let previous = try PrivateTranscriptFile.read(file, at: directory)
        if let previous, previous != data {
            throw ServiceError("The saved analysis has different content. Run the analysis again.")
        }
        return .init(meetingID: meetingID, path: file.relativePath, data: data, previous: previous)
    }

    static func source(
        meeting: Meeting, audio: [AnalysisAudioReference]?, directory: URL,
        binding: TranscriptionAudioBinding = .observedSnapshot, request: TranscriptionAnalysisRequest? = nil
    ) throws -> CanonicalMeetingArtifact? {
        let source =
            meeting.transcriptSource ?? .unattributed(id: meeting.id, generatedAt: meeting.createdAt)
        let file = MeetingFile.transcription(providerKey: source.providerKey, sourceID: source.id)
        if let bytes = try PrivateTranscriptFile.read(file, at: directory) {
            let saved = try JSONDecoder().decode(TranscriptionAnalysisArtifact.self, from: bytes)
            try validate(saved)
            guard saved.version == 1, saved.source.id == source.id,
                saved.audio == nil || saved.audio == audio,
                Set(saved.segments.map(\.id)).count == saved.segments.count,
                saved.segments.allSatisfy({ row in
                    row.start.isFinite && row.end.isFinite && row.start >= 0 && row.end >= row.start
                        && (row.timing == nil || (row.timing?.text == row.text && row.timing?.isValid == true))
                })
            else {
                throw ServiceError(
                    "The source audio changed. Transcribe the current recording before labeling speakers.")
            }
            return .init(meetingID: meeting.id, path: file.relativePath, data: bytes, previous: bytes)
        }
        let value = TranscriptionAnalysisArtifact(
            source: source, audio: audio, request: request, binding: binding, segments: meeting.transcript)
        try validate(value)
        return try immutable(value, file: file, meetingID: meeting.id, directory: directory)
    }

    static func validate(_ value: TranscriptionAnalysisArtifact) throws {
        if let audio = value.audio {
            guard Set(audio.map(\.trackID)).count == audio.count,
                audio.allSatisfy({
                    !$0.trackID.isEmpty && !$0.revision.isEmpty
                        && $0.recordingOffset.isFinite && $0.recordingOffset >= 0
                })
            else { throw AudioAnalysisContractError.invalidRequest }
        }
        if let request = value.request {
            try AudioAnalysisCapabilities.remoteWorker.validate(request)
            guard request.context.audio == value.audio, request.context.requestID == value.source.id else {
                throw AudioAnalysisContractError.invalidRequest
            }
        }
    }

    static func history(meeting: Meeting, directory: URL) throws -> CanonicalMeetingArtifact? {
        let previous = try PrivateTranscriptFile.read(.transcriptRevisions, at: directory)
        guard let data = try TranscriptRevisions.preserving(meeting, previous: previous) else { return nil }
        return .init(
            meetingID: meeting.id, path: MeetingFile.transcriptRevisions.relativePath, data: data, previous: previous)
    }
}
