import Foundation

struct TranscriptSegment: Codable, Identifiable, Equatable {
    var id = UUID()
    var start: Double = 0
    var end: Double = 0
    var speaker = "Speaker"
    var text = ""
    var speakerID: UUID?
    var source: LiveAudioSource?
    var session: UUID?
    var sourcePlaceholder: Bool?
    var personID: UUID?
    var associationUncertain: Bool?
    var analysisTrackID: String?
    var timing: TranscriptTextTiming?
    var sourceSpans: [TranscriptSourceSpan]?
    enum CodingKeys: String, CodingKey {
        case id, start, end, speaker, text, speakerID, source, session, sourcePlaceholder, personID,
            associationUncertain, analysisTrackID, timing, sourceSpans
    }

}
struct MeetingTodo: Codable, Identifiable, Equatable {
    var id = UUID()
    var title = ""
    var isCompleted = false
    enum CodingKeys: String, CodingKey { case id, title, isCompleted }

}
struct ChatMessage: Codable, Identifiable, Equatable {
    var id = UUID()
    var role = "user"
    var content = ""
    var createdAt = Date()
    enum CodingKeys: String, CodingKey { case id, role, content, createdAt }

}
struct Meeting: Codable, Identifiable, Equatable {
    var id = MeetingIdentity.newID()
    var title = "Untitled Meeting"
    var language = "en"
    var createdAt = Date()
    var duration: TimeInterval = 0
    var notes = ""
    var summary = ""
    var transcript: [TranscriptSegment] = []
    var transcriptSource: TranscriptSource?
    var speakerLabelSource: SpeakerLabelSource?
    var liveTranscriptAdopted = false
    var speakers: [MeetingSpeaker] = []
    var personIDs: [UUID] = []
    var tagIDs: [UUID] = []
    var audioFiles: [String] = []
    var chat: [ChatMessage] = []
    var todos: [MeetingTodo] = []
    var recordingProfile: RecordingProfile?
    var transcriptionAttempt: ProviderTranscriptionAttempt?
    var completedTaskIDs: [String: UUID] = [:]
    enum CodingKeys: String, CodingKey {
        case id, title, language, createdAt, duration, notes, summary, transcript, personIDs, tagIDs, audioFiles, chat,
            todos,
            recordingProfile, transcriptionAttempt, speakers, liveTranscriptAdopted, completedTaskIDs, transcriptSource,
            speakerLabelSource
    }

}
struct Person: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var name = ""
    var email = ""
    var notes = ""
    var voiceSamples: [PersonVoiceSample] = []
    var tagIDs: [UUID] = []
    enum CodingKeys: String, CodingKey { case id, name, email, notes, voiceSamples, tagIDs }

}
struct MeetingTag: Codable, Identifiable, Equatable {
    var id = UUID()
    var name = ""
    var color = "blue"
    var isExcluded = false
    enum CodingKeys: String, CodingKey { case id, name, color, isExcluded }

}
enum RecordingFormat: String, Codable, CaseIterable {
    case opus, m4a, wav
}

/// A microphone chosen in New Recording. The UID identifies the device when it
/// reconnects; the name labels it while it is disconnected.
struct MicrophoneDeviceChoice: Codable, Equatable {
    var uid: String
    var name: String
}

struct AppSettings: Codable, Equatable {
    private static let defaultSearchProvider = ServiceProvider(kind: .localSearch)
    private static let defaultSpeakerProvider = ServiceProvider(kind: .speakerLabeling)
    var serviceProviders: [ServiceProvider] = [Self.defaultSearchProvider, Self.defaultSpeakerProvider] {
        didSet { retireRemovedKeys(oldValue) }
    }
    /// Keys of deleted providers. Their records keep the folder names, so new providers never reuse them.
    private(set) var retiredProviderKeys: [String] = []
    var searchDefaultsVersion = 1
    var transcriptionProviderID: UUID?
    var summaryProviderID: UUID?
    var searchProviderID: UUID? = Self.defaultSearchProvider.id
    var diarizationProviderID: UUID? = Self.defaultSpeakerProvider.id
    /// Automatic diarization runs a local model, so battery use has its own switch.
    var autoDiarizeOnPowerAdapter = true
    /// Stored independently so turning the adapter switch back on restores this choice.
    var autoDiarizeOnBattery = false
    /// The After Recording diarization step. On Battery only extends it.
    var automaticDiarizationEnabled: Bool { autoDiarizeOnPowerAdapter }
    var automaticallyDiarizesOnBattery: Bool { autoDiarizeOnPowerAdapter && autoDiarizeOnBattery }
    var explicitlyDisabledFeatures: Set<String> = []
    var initializedProviderCapabilities: Set<ProviderCapability> = []
    var recognizeSpeakers = false
    var defaultLanguage = "en"
    var useLastRecordingLanguage = true
    var lastRecordingLanguage: String?
    var effectiveDefaultLanguage: String {
        useLastRecordingLanguage ? (lastRecordingLanguage ?? defaultLanguage) : defaultLanguage
    }
    static let lastRecordingLanguageSelection = "last-recording"
    var defaultLanguageSelection: String {
        get { useLastRecordingLanguage ? Self.lastRecordingLanguageSelection : defaultLanguage }
        set {
            useLastRecordingLanguage = newValue == Self.lastRecordingLanguageSelection
            if !useLastRecordingLanguage { defaultLanguage = newValue }
        }
    }
    var autoSummarize = false
    var autoExtractTodos = true
    var autoTranscribe = false
    var autoTranscribeEvenWithLiveTranscript = false
    var liveTranscriptionProviderID: UUID? = ThisMacProvider.id
    var thisMacCapabilityVersion = 2
    var thisMacFavorAccuracy = false
    var thisMacCapabilities: Set<ProviderCapability> = ThisMacProvider.capabilities
    var liveTranscriptionEnabled: Bool {
        showLiveTranscript && liveTranscriptionProviderID == ThisMacProvider.id
            && thisMacCapabilities.contains(.liveTranscription)
    }
    var showLiveTranscript = true
    var captureSystemAudio = true
    var captureMicrophone = true
    var recordingFormat: RecordingFormat = .opus
    /// On: voice processing follows the output route and turns on when echo is
    /// detected. Off: recordings start unprocessed and nothing turns it on.
    var automaticVoiceProcessing = true
    /// `nil` records from the macOS default input.
    var microphoneDevice: MicrophoneDeviceChoice?
    /// A new provider of this kind, with a key unused by current and deleted providers.
    func newProvider(kind: ServiceProviderKind) -> ServiceProvider {
        ServiceProvider(kind: kind, among: serviceProviders, retired: retiredProviderKeys)
    }

    private mutating func retireRemovedKeys(_ previous: [ServiceProvider]) {
        let current = Set(serviceProviders.map(\.key))
        let retired = Set(retiredProviderKeys).union(previous.map(\.key)).subtracting(current)
        if retired != Set(retiredProviderKeys) { retiredProviderKeys = retired.sorted() }
    }

    enum CodingKeys: String, CodingKey {
        // The single switch's key keeps its saved value for the power adapter.
        case autoDiarizeOnPowerAdapter = "autoDiarize"
        case autoDiarizeOnBattery
        case diarizationProviderID = "speakerDiarizationProviderID"
        case serviceProviders, retiredProviderKeys, transcriptionProviderID, summaryProviderID, searchProviderID,
            searchDefaultsVersion,
            recognizeSpeakers,
            initializedProviderCapabilities, explicitlyDisabledFeatures,
            defaultLanguage, useLastRecordingLanguage, lastRecordingLanguage, autoTranscribe, autoSummarize,
            autoExtractTodos,
            autoTranscribeEvenWithLiveTranscript, showLiveTranscript, liveTranscriptionProviderID, thisMacCapabilities,
            thisMacCapabilityVersion, thisMacFavorAccuracy,
            captureSystemAudio,
            captureMicrophone, recordingFormat, automaticVoiceProcessing, microphoneDevice
    }

}
/// In-memory baseline for dirty checking and rollback; never serialized as a library.
struct LibrarySnapshot {
    var contextualChats: [String: [ChatMessage]] = [:]
    var meetings: [Meeting] = []
    var people: [Person] = []
    var tags: [MeetingTag] = []
}
enum MeetingError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}

extension TranscriptSegment {
    init(from decoder: Decoder) throws {
        self.init()
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        start = try values.decodeIfPresent(Double.self, forKey: .start) ?? 0
        end = try values.decodeIfPresent(Double.self, forKey: .end) ?? 0
        speaker = try values.decodeIfPresent(String.self, forKey: .speaker) ?? "Speaker"
        text = try values.decodeIfPresent(String.self, forKey: .text) ?? ""
        speakerID = try values.decodeIfPresent(UUID.self, forKey: .speakerID)
        source = try values.decodeIfPresent(LiveAudioSource.self, forKey: .source)
        session = try values.decodeIfPresent(UUID.self, forKey: .session)
        sourcePlaceholder = try values.decodeIfPresent(Bool.self, forKey: .sourcePlaceholder)
        personID = try values.decodeIfPresent(UUID.self, forKey: .personID)
        associationUncertain = try values.decodeIfPresent(Bool.self, forKey: .associationUncertain)
        analysisTrackID = try values.decodeIfPresent(String.self, forKey: .analysisTrackID)
        timing = try values.decodeIfPresent(TranscriptTextTiming.self, forKey: .timing)
        sourceSpans = try values.decodeIfPresent([TranscriptSourceSpan].self, forKey: .sourceSpans)
    }
}

extension MeetingTodo {
    init(from decoder: Decoder) throws {
        self.init()
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try values.decodeIfPresent(String.self, forKey: .title) ?? ""
        isCompleted = try values.decodeIfPresent(Bool.self, forKey: .isCompleted) ?? false
    }
}

extension ChatMessage {
    init(from decoder: Decoder) throws {
        self.init()
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        role = try values.decodeIfPresent(String.self, forKey: .role) ?? "user"
        content = try values.decodeIfPresent(String.self, forKey: .content) ?? ""
        createdAt = try values.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
    }
}

extension Meeting {
    init(from decoder: Decoder) throws {
        self.init()
        let values = try decoder.container(keyedBy: CodingKeys.self)
        completedTaskIDs = try values.decodeIfPresent([String: UUID].self, forKey: .completedTaskIDs) ?? [:]
        id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try values.decodeIfPresent(String.self, forKey: .title) ?? "Untitled Meeting"
        language = try values.decodeIfPresent(String.self, forKey: .language) ?? "en"
        createdAt = try values.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        duration = try values.decodeIfPresent(TimeInterval.self, forKey: .duration) ?? 0
        notes = try values.decodeIfPresent(String.self, forKey: .notes) ?? ""
        summary = try values.decodeIfPresent(String.self, forKey: .summary) ?? ""
        transcript = try values.decodeIfPresent([TranscriptSegment].self, forKey: .transcript) ?? []
        transcriptSource = try values.decodeIfPresent(TranscriptSource.self, forKey: .transcriptSource)
        speakerLabelSource = try values.decodeIfPresent(SpeakerLabelSource.self, forKey: .speakerLabelSource)
        liveTranscriptAdopted = try values.decodeIfPresent(Bool.self, forKey: .liveTranscriptAdopted) ?? false
        speakers = try values.decodeIfPresent([MeetingSpeaker].self, forKey: .speakers) ?? []
        personIDs = try values.decodeIfPresent([UUID].self, forKey: .personIDs) ?? []
        tagIDs = try values.decodeIfPresent([UUID].self, forKey: .tagIDs) ?? []
        audioFiles = try values.decodeIfPresent([String].self, forKey: .audioFiles) ?? []
        chat = try values.decodeIfPresent([ChatMessage].self, forKey: .chat) ?? []
        todos = try values.decodeIfPresent([MeetingTodo].self, forKey: .todos) ?? []
        recordingProfile = try values.decodeIfPresent(RecordingProfile.self, forKey: .recordingProfile)
        transcriptionAttempt = try values.decodeIfPresent(
            ProviderTranscriptionAttempt.self, forKey: .transcriptionAttempt)
    }
}

extension Person {
    init(from decoder: Decoder) throws {
        self.init()
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try values.decodeIfPresent(String.self, forKey: .name) ?? ""
        email = try values.decodeIfPresent(String.self, forKey: .email) ?? ""
        voiceSamples = try values.decodeIfPresent([PersonVoiceSample].self, forKey: .voiceSamples) ?? []
        tagIDs = try values.decodeIfPresent([UUID].self, forKey: .tagIDs) ?? []
        notes = try values.decodeIfPresent(String.self, forKey: .notes) ?? ""
    }
}

extension MeetingTag {
    init(from decoder: Decoder) throws {
        self.init()
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try values.decodeIfPresent(String.self, forKey: .name) ?? ""
        color = try values.decodeIfPresent(String.self, forKey: .color) ?? "blue"
        isExcluded = try values.decodeIfPresent(Bool.self, forKey: .isExcluded) ?? false
    }
}

extension AppSettings {
    /// Evaluate after live recognition finishes for the recording being saved.
    /// Empty sessions and provisional text do not count as finalized live text.
    func shouldAutomaticallyTranscribe(hasUsableFinalizedLiveTranscript: Bool) -> Bool {
        autoTranscribe && (autoTranscribeEvenWithLiveTranscript || !hasUsableFinalizedLiveTranscript)
    }

    init(from decoder: Decoder) throws {
        self.init()
        let values = try decoder.container(keyedBy: CodingKeys.self)
        serviceProviders = try values.decodeIfPresent([ServiceProvider].self, forKey: .serviceProviders) ?? []
        // Provider keys name library folders, so two providers can never share one.
        let keys = serviceProviders.map(\.key)
        guard Set(keys).count == keys.count, ProviderKey.builtIn.isDisjoint(with: keys) else {
            throw DecodingError.dataCorruptedError(
                forKey: .serviceProviders, in: values, debugDescription: "Each provider needs its own key.")
        }
        let retired = try values.decodeIfPresent([String].self, forKey: .retiredProviderKeys) ?? []
        guard retired.allSatisfy(ProviderKey.isValid) else {
            throw DecodingError.dataCorruptedError(
                forKey: .retiredProviderKeys, in: values, debugDescription: "Retired provider keys must be valid keys.")
        }
        retiredProviderKeys = Array(Set(retired).subtracting(keys)).sorted()
        transcriptionProviderID = try values.decodeIfPresent(UUID.self, forKey: .transcriptionProviderID)
        summaryProviderID = try values.decodeIfPresent(UUID.self, forKey: .summaryProviderID)
        searchProviderID = try values.decodeIfPresent(UUID.self, forKey: .searchProviderID)
        searchDefaultsVersion = try values.decodeIfPresent(Int.self, forKey: .searchDefaultsVersion) ?? 0
        if searchDefaultsVersion < 1 {
            if !serviceProviders.contains(where: { $0.kind == .localSearch }) {
                serviceProviders.append(newProvider(kind: .localSearch))
            }
            searchDefaultsVersion = 1
        }
        selectSoleSearchProvider()
        diarizationProviderID = try values.decodeIfPresent(UUID.self, forKey: .diarizationProviderID)
        recognizeSpeakers = try values.decodeIfPresent(Bool.self, forKey: .recognizeSpeakers) ?? false
        autoDiarizeOnPowerAdapter =
            try values.decodeIfPresent(Bool.self, forKey: .autoDiarizeOnPowerAdapter) ?? true
        // Settings saved before the battery switch keep their single-switch behavior on battery.
        autoDiarizeOnBattery =
            try values.decodeIfPresent(Bool.self, forKey: .autoDiarizeOnBattery) ?? autoDiarizeOnPowerAdapter
        explicitlyDisabledFeatures =
            try values.decodeIfPresent(Set<String>.self, forKey: .explicitlyDisabledFeatures) ?? []
        if values.contains(.initializedProviderCapabilities),
            try !values.decodeNil(forKey: .initializedProviderCapabilities)
        {
            initializedProviderCapabilities = try ProviderCapability.decodeActive(
                from: values.superDecoder(forKey: .initializedProviderCapabilities))
        }
        else {
            initializedProviderCapabilities = []
        }
        defaultLanguage = try values.decodeIfPresent(String.self, forKey: .defaultLanguage) ?? "en"
        useLastRecordingLanguage = try values.decodeIfPresent(Bool.self, forKey: .useLastRecordingLanguage) ?? true
        lastRecordingLanguage = try values.decodeIfPresent(String.self, forKey: .lastRecordingLanguage)
        autoSummarize = try values.decodeIfPresent(Bool.self, forKey: .autoSummarize) ?? false
        autoExtractTodos = try values.decodeIfPresent(Bool.self, forKey: .autoExtractTodos) ?? true
        autoTranscribe = try values.decodeIfPresent(Bool.self, forKey: .autoTranscribe) ?? false
        autoTranscribeEvenWithLiveTranscript =
            try values.decodeIfPresent(Bool.self, forKey: .autoTranscribeEvenWithLiveTranscript) ?? false
        liveTranscriptionProviderID = try values.decodeIfPresent(UUID.self, forKey: .liveTranscriptionProviderID)
        thisMacCapabilities =
            try values.decodeIfPresent(Set<ProviderCapability>.self, forKey: .thisMacCapabilities)
            ?? ThisMacProvider.capabilities
        thisMacFavorAccuracy = try values.decodeIfPresent(Bool.self, forKey: .thisMacFavorAccuracy) ?? false
        if (try values.decodeIfPresent(Int.self, forKey: .thisMacCapabilityVersion) ?? 1) < 2 {
            thisMacCapabilities.insert(.transcription)
        }
        showLiveTranscript = try values.decodeIfPresent(Bool.self, forKey: .showLiveTranscript) ?? true
        captureSystemAudio = try values.decodeIfPresent(Bool.self, forKey: .captureSystemAudio) ?? true
        captureMicrophone = try values.decodeIfPresent(Bool.self, forKey: .captureMicrophone) ?? true
        recordingFormat = try values.decodeIfPresent(RecordingFormat.self, forKey: .recordingFormat) ?? .opus
        automaticVoiceProcessing = try values.decodeIfPresent(Bool.self, forKey: .automaticVoiceProcessing) ?? true
        microphoneDevice = try? values.decodeIfPresent(MicrophoneDeviceChoice.self, forKey: .microphoneDevice)
        if !values.contains(.explicitlyDisabledFeatures) {
            let legacyFeatures: [(CodingKeys, WritableKeyPath<AppSettings, Bool>)] = [
                (.showLiveTranscript, \.showLiveTranscript),
                (.recognizeSpeakers, \.recognizeSpeakers),
                (.autoTranscribe, \.autoTranscribe),
                (.autoSummarize, \.autoSummarize),
                (.autoExtractTodos, \.autoExtractTodos),
            ]
            for (key, path) in legacyFeatures where values.contains(key) && !self[keyPath: path] {
                recordExplicitFeatureChoice(path, enabled: false)
            }
            if values.contains(.recognizeSpeakers), !automaticDiarizationEnabled {
                recordExplicitFeatureChoice(\.autoDiarizeOnPowerAdapter, enabled: false)
            }
        }
        if !values.contains(.initializedProviderCapabilities) {
            for capability in ProviderCapability.allCases where selectedProvider(for: capability) != nil {
                initializedProviderCapabilities.insert(capability)
            }
        }
        if diarizationProviderID == nil,
            !values.contains(.autoDiarizeOnPowerAdapter) || !initializedProviderCapabilities.contains(.diarization)
        {
            let local =
                serviceProviders.first { $0.kind == .speakerLabeling }
                ?? newProvider(kind: .speakerLabeling)
            if !serviceProviders.contains(where: { $0.id == local.id }) { serviceProviders.append(local) }
            diarizationProviderID = local.id
            initializedProviderCapabilities.insert(.diarization)
        }

    }
}

// Export encoders may omit notes when publishing a separate Markdown sidecar.
extension CodingUserInfoKey {
    static let notesInSidecars = CodingUserInfoKey(rawValue: "notesInSidecars")!
}
extension Meeting {
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(completedTaskIDs, forKey: .completedTaskIDs)
        try values.encode(id, forKey: .id)
        try values.encode(title, forKey: .title)
        try values.encode(language, forKey: .language)
        try values.encode(createdAt, forKey: .createdAt)
        try values.encode(duration, forKey: .duration)
        if encoder.userInfo[.notesInSidecars] as? Bool != true { try values.encode(notes, forKey: .notes) }
        try values.encode(summary, forKey: .summary)
        try values.encode(transcript, forKey: .transcript)
        try values.encodeIfPresent(transcriptSource, forKey: .transcriptSource)
        try values.encodeIfPresent(speakerLabelSource, forKey: .speakerLabelSource)
        try values.encode(liveTranscriptAdopted, forKey: .liveTranscriptAdopted)
        try values.encode(speakers, forKey: .speakers)
        try values.encode(personIDs, forKey: .personIDs)
        try values.encode(tagIDs, forKey: .tagIDs)
        try values.encode(audioFiles, forKey: .audioFiles)
        try values.encode(chat, forKey: .chat)
        try values.encode(todos, forKey: .todos)
        try values.encodeIfPresent(recordingProfile, forKey: .recordingProfile)
        try values.encodeIfPresent(transcriptionAttempt, forKey: .transcriptionAttempt)
    }
}
