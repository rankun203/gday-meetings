import CryptoKit
import Foundation

enum VoiceReviewState: String, Codable, Sendable {
    case unassigned, suggested, confirmed, rejected
}

enum VoiceExampleOrigin: String, Codable, Sendable {
    case legacyProfile, savedSpeaker, liveSpeech, discovery
}

/// A reversible machine attribution. Only a separately confirmed excerpt may
/// become reference evidence for future matching.
struct VoiceTranscriptAssociation: Codable, Equatable, Sendable {
    enum Tier: String, Codable, Sendable { case automatic, tentative }
    var personID: UUID
    var score: Double
    var margin: Double
    var policy: VoiceMatchingPolicy
    var tier: Tier = .automatic

    var isValid: Bool {
        let policy = policy.normalized
        return score.isFinite && (-1...1).contains(score)
            && margin.isFinite && (0...2).contains(margin)
            && margin >= policy.minimumMargin
            && (tier == .automatic
                ? score >= policy.automaticThreshold : score > 0 && score >= policy.suggestionThreshold)
    }
}

/// Optional playback location for a voice sample. Identity decisions and model
/// representations remain usable when the source recording is unavailable.
struct VoiceSampleRange: Codable, Equatable, Sendable {
    var audioFile: String
    var source: String
    var start: Double
    var end: Double
    var spans: [SpeakerEvidenceSpan]? = nil

    private enum CodingKeys: String, CodingKey { case audioFile, source, start, end, spans }
    init(audioFile: String, source: String, start: Double, end: Double, spans: [SpeakerEvidenceSpan]? = nil) {
        self.audioFile = audioFile
        self.source = source
        self.start = start
        self.end = end
        self.spans = spans
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        audioFile = try values.decode(String.self, forKey: .audioFile)
        source = try values.decode(String.self, forKey: .source)
        let legacyStart = try values.decode(Double.self, forKey: .start)
        let legacyEnd = try values.decode(Double.self, forKey: .end)
        spans = try values.decodeIfPresent([SpeakerEvidenceSpan].self, forKey: .spans)
        start = spans?.first?.start ?? legacyStart
        end = spans?.last?.end ?? legacyEnd
        if spans != nil {
            guard isValid, (legacyStart == 0 && legacyEnd == 0) || (legacyStart == start && legacyEnd == end) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .spans, in: values,
                    debugDescription: "Invalid fragmented voice sample range")
            }
        }
    }
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(audioFile, forKey: .audioFile)
        try values.encode(source, forKey: .source)
        // Older apps ignore spans. An invalid legacy range prevents them from
        // playing other speakers in the gaps or inventing a transcript fallback.
        try values.encode(spans == nil ? start : 0, forKey: .start)
        try values.encode(spans == nil ? end : 0, forKey: .end)
        try values.encodeIfPresent(spans, forKey: .spans)
    }

    var supportSpans: [SpeakerEvidenceSpan] { spans ?? [.init(start: start, end: end)] }
    var speechDuration: Double { supportSpans.reduce(0) { $0 + $1.end - $1.start } }
    func contains(start: Double, end: Double) -> Bool {
        isValid && supportSpans.contains { start >= $0.start && end <= $0.end }
    }
    func overlaps(_ other: VoiceSampleRange) -> Bool {
        isValid && other.isValid && audioFile == other.audioFile
            && supportSpans.contains { span in other.supportSpans.contains { span.overlaps($0) } }
    }
    private var validSupport: Bool {
        let values = supportSpans
        return !values.isEmpty && values.allSatisfy(\.isValid)
            && values.first?.start == start && values.last?.end == end
            && zip(values, values.dropFirst()).allSatisfy { $0.end <= $1.start }
    }

    var isValid: Bool {
        !audioFile.isEmpty && !audioFile.hasPrefix("/") && !audioFile.split(separator: "/").contains("..")
            && start.isFinite && end.isFinite && start >= 0 && end > start && validSupport
    }
}

struct VoiceExample: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var meetingID: UUID
    var speakerID: UUID
    var source: String
    var audioFile: String?
    var audioRevision: String?
    var start: Double?
    var end: Double?
    var personID: UUID?
    var suggestedPersonID: UUID?
    var transcriptAssociation: VoiceTranscriptAssociation? = nil
    /// A person explicitly chosen for a proposed group. This association remains
    /// inferred until this individual excerpt is confirmed.
    var namedPersonID: UUID?
    var review: VoiceReviewState = .unassigned
    var rejectedPersonIDs: [UUID] = []
    var excluded = false
    var manuallyCleared = false
    var embeddings: [TypedVoiceEmbedding] = []
    var groupID = UUID()
    var manuallyGrouped = false
    var createdAt = Date()
    var origin: VoiceExampleOrigin?
    /// Stable evidence identity for automatically selected live representatives.
    var observationID: String?
    var firstPassage: VoiceSampleRange?
    var sourceResolutionIssue: String?
    var spans: [SpeakerEvidenceSpan]? = nil

    /// Full detected-speaker scope on this audio revision, independent of the
    /// excerpt selected for playback and reference review.
    var detectedSpeakerID: String? = nil
    var detectedSpeakerResultID: UUID? = nil
    var detectedSpeakerConfiguration: VoiceDiscoveryConfiguration? = nil
    var detectedSpeakerSpans: [SpeakerEvidenceSpan]? = nil
    /// Machine attribution is restricted to this turn, including speech beyond the excerpt.
    var attributionTurn: SpeakerEvidenceSpan? = nil

    var sampleQuality: VoiceSampleQuality? = nil
    /// Automatic evidence selection follows a manual recording-speaker identity.
    /// Explicit excerpt confirmation clears this dependency.
    var selectedReference: VoiceSelectedReference? = nil

    var voiceEmbeddings: [TypedVoiceEmbedding] { embeddings }

    var range: VoiceSampleRange? {
        guard let audioFile, let start, let end else { return nil }
        let value = VoiceSampleRange(audioFile: audioFile, source: source, start: start, end: end, spans: spans)
        return value.isValid ? value : nil
    }
    var isPlayable: Bool { range != nil }
    /// Rejection settles one sample-person pair; other people remain eligible.
    var acceptsSuggestions: Bool {
        selectedReference == nil && personID == nil && review != .confirmed && !excluded && !manuallyCleared
    }
    var needsReview: Bool { acceptsSuggestions && (review != .rejected || suggestedPersonID != nil) }
    /// Compare human decisions and the audio being reviewed. Background
    /// suggestions and newly prepared embeddings do not invalidate a question.
    func hasSameReviewEvidence(as other: VoiceExample) -> Bool {
        id == other.id && personID == other.personID && namedPersonID == other.namedPersonID
            && (review == .confirmed) == (other.review == .confirmed)
            && Set(rejectedPersonIDs) == Set(other.rejectedPersonIDs)
            && excluded == other.excluded && manuallyCleared == other.manuallyCleared
            && selectedReference == other.selectedReference
            && range == other.range && audioRevision == other.audioRevision
            && meetingID == other.meetingID && speakerID == other.speakerID
            && manuallyGrouped == other.manuallyGrouped && (!manuallyGrouped || groupID == other.groupID)
    }

    var isReviewed: Bool { review == .confirmed || review == .rejected || excluded || manuallyCleared }
}

/// A durable nil decision is distinct from a speaker which has never been reviewed.
struct VoiceSpeakerDecision: Codable, Hashable, Sendable {
    var meetingID: UUID
    var speakerID: UUID
    var personID: UUID?
    var referenceSelectionPending: Bool? = nil
    /// A new identity choice starts a new attempt, including choosing the same person again.
    var referenceSelectionID: UUID? = nil
    var referenceSelectionResult: VoiceReferenceSelectionResult? = nil
}

/// Records what happened to recognition evidence separately from transcript identity.
struct VoiceReferenceSelectionResult: Codable, Hashable, Sendable {
    enum Outcome: String, Codable, Hashable, Sendable {
        case sampleAdded, sampleAvailable, scanNeeded, audioUnavailable, noSuitableSample
        case alreadyRepresented, conflictingEvidence, failed, passageOnly
    }
    var outcome: Outcome
    var sampleID: UUID? = nil
    var audioRevision: String? = nil
}

enum VoiceReferenceSampleUsage: Equatable {
    case available, stored, unavailable
}

struct VoiceProjectionOrigin: Codable, Equatable, Sendable {
    var speakerID: UUID
    var personID: UUID?
    var manuallyAssigned: Bool?
    var confidence: Double?
    var manualReviewThrough: [String: Double]?
    /// A reviewed discovery can establish attendance without a transcript label.
    /// Rebuilding removes this derived speaker instead of restoring a base label.
    var evidenceOnly: Bool? = nil
    /// Machine identity confidence stays separate from acoustic uncertainty.
    var transcriptAssociationTier: VoiceTranscriptAssociation.Tier? = nil

    static func identity(exampleID: UUID, segmentID: UUID) -> UUID {
        let hash = Array(SHA256.hash(data: Data((exampleID.uuidString + segmentID.uuidString).utf8)))
        return UUID(
            uuid: (
                hash[0], hash[1], hash[2], hash[3], hash[4], hash[5], hash[6], hash[7],
                hash[8], hash[9], hash[10], hash[11], hash[12], hash[13], hash[14], hash[15]
            ))
    }
}

struct VoiceExampleReviewSnapshot: Codable, Equatable {
    var id: UUID
    var personID: UUID?
    var suggestedPersonID: UUID?
    var transcriptAssociation: VoiceTranscriptAssociation?
    var namedPersonID: UUID?
    var review: VoiceReviewState
    var rejectedPersonIDs: [UUID]
    var excluded: Bool
    var manuallyCleared: Bool
    var groupID: UUID
    var manuallyGrouped: Bool
    var selectedReference: VoiceSelectedReference?

    init(_ example: VoiceExample) {
        id = example.id
        personID = example.personID
        suggestedPersonID = example.suggestedPersonID
        transcriptAssociation = example.transcriptAssociation
        namedPersonID = example.namedPersonID
        review = example.review
        rejectedPersonIDs = example.rejectedPersonIDs
        excluded = example.excluded
        manuallyCleared = example.manuallyCleared
        groupID = example.groupID
        manuallyGrouped = example.manuallyGrouped
        selectedReference = example.selectedReference
    }

    func restore(_ example: inout VoiceExample) {
        example.personID = personID
        example.suggestedPersonID = suggestedPersonID
        example.transcriptAssociation = transcriptAssociation
        example.namedPersonID = namedPersonID
        example.review = review
        example.rejectedPersonIDs = rejectedPersonIDs
        example.excluded = excluded
        example.manuallyCleared = manuallyCleared
        example.groupID = groupID
        example.manuallyGrouped = manuallyGrouped
        example.selectedReference = selectedReference
    }
}

struct VoiceSpeakerDecisionKey: Codable, Hashable, Sendable {
    var meetingID: UUID
    var speakerID: UUID

    init(meetingID: UUID, speakerID: UUID) {
        self.meetingID = meetingID
        self.speakerID = speakerID
    }

    init(_ decision: VoiceSpeakerDecision) {
        self.init(meetingID: decision.meetingID, speakerID: decision.speakerID)
    }
}

struct VoiceLibraryUndo: Codable, Equatable {
    // Optional so pre-existing undo records remain readable. New actions always
    // have a token; sessions never claim an older unidentifiable action.
    var id: UUID? = UUID()
    var createdPerson: Person? = nil
    var examples: [VoiceExampleReviewSnapshot]
    /// Speaker decisions before the action. Nil when the action changed none.
    /// With `decisionKeys`, holds only those keys' earlier values; without
    /// them (older records), holds the complete earlier list.
    var decisions: [VoiceSpeakerDecision]?
    var decisionKeys: [VoiceSpeakerDecisionKey]? = nil
    /// Stable, increasing storage identity. Each entry keeps its own file, so
    /// appending writes one file and trimming the history removes one.
    var sequence: Int? = nil
    /// Index of an older record still stored under its positional filename.
    var legacyPosition: Int? = nil

    private enum CodingKeys: String, CodingKey {
        case id, createdPerson, examples, decisions, decisionKeys, sequence
    }

    init(
        id: UUID? = UUID(), createdPerson: Person? = nil, examples: [VoiceExampleReviewSnapshot],
        decisions: [VoiceSpeakerDecision]?, decisionKeys: [VoiceSpeakerDecisionKey]? = nil
    ) {
        self.id = id
        self.createdPerson = createdPerson
        self.examples = examples
        self.decisions = decisions
        self.decisionKeys = decisionKeys
    }

    /// Storage bookkeeping (the legacy filename) is not part of the entry's value.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.createdPerson == rhs.createdPerson && lhs.examples == rhs.examples
            && lhs.decisions == rhs.decisions && lhs.decisionKeys == rhs.decisionKeys && lhs.sequence == rhs.sequence
    }

    /// Restores this entry's speaker decisions into `current`.
    func restoringDecisions(_ current: [VoiceSpeakerDecision]) -> [VoiceSpeakerDecision] {
        guard let decisions else { return current }
        guard let decisionKeys else { return decisions }
        let keys = Set(decisionKeys)
        return current.filter { !keys.contains(VoiceSpeakerDecisionKey($0)) } + decisions
    }
}

struct VoiceLibraryDocument: Codable, Equatable {
    static let undoLimit = 20
    var version = 1
    var examples: [VoiceExample] = []
    var decisions: [VoiceSpeakerDecision] = []
    var undo: [VoiceLibraryUndo] = []
    var jobs: [VoicePreparationJob] = []
    var deletedPersonIDs: [UUID] = []

    /// Appends a reversible action and keeps the most recent entries.
    mutating func appendUndo(_ entry: VoiceLibraryUndo) {
        var value = entry
        value.sequence = (undo.compactMap(\.sequence).max() ?? 0) + 1
        value.legacyPosition = nil
        undo.append(value)
        if undo.count > Self.undoLimit { undo.removeFirst(undo.count - Self.undoLimit) }
    }
}

/// Provenance of a bounded, local selection after the user names a detected speaker.
struct VoiceSelectedReference: Codable, Equatable, Sendable {
    static let policy = "manual-speaker-exclusive-pcm-v1"
    var meetingID: UUID
    var speakerID: UUID
    var personID: UUID
    var policy: String = Self.policy
}

extension VoiceLibraryDocument {
    /// Undo, deletion and corrections withdraw dependent evidence atomically.
    /// Independent excerpt confirmations have no selection dependency.
    mutating func withdrawInvalidSelectedReferences() {
        for index in examples.indices {
            guard let origin = examples[index].selectedReference,
                deletedPersonIDs.contains(origin.personID)
                    || !decisions.contains(where: {
                        $0.meetingID == origin.meetingID && $0.speakerID == origin.speakerID
                            && $0.personID == origin.personID
                    })
            else { continue }
            examples[index].personID = nil
            examples[index].review = .unassigned
        }
    }
}
