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
    var todos: [MeetingTodo] = []
    var recordingProfile: RecordingProfile?
    var transcriptionAttempt: ProviderTranscriptionAttempt?
    var completedTaskIDs: [String: UUID] = [:]
    enum CodingKeys: String, CodingKey {
        case id, title, language, createdAt, duration, notes, summary, transcript, personIDs, tagIDs, audioFiles, todos,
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

/// The default provider for each capability, chosen in General.
struct DefaultProviders: Codable, Equatable, Sendable {
    var liveTranscription: UUID?
    var transcription: UUID?
    var diarization: UUID?
    var summarization: UUID?
    var search: UUID?
}

/// A Keychain item the settings migration renamed. The app moves it on its next launch,
/// because API keys never pass through the migration script.
struct CredentialMove: Codable, Equatable, Sendable {
    var from: String
    var to: String
}

struct AppSettings: Codable, Equatable {
    private static let defaultSpeakerProvider = ServiceProvider(kind: .speakerLabeling)
    private static let defaultQuickSearch = ServiceProvider(kind: .quickSearch)
    var connections: [ServiceConnection] = []
    var providers: [ServiceProvider] = [
        ThisMacProvider.record(), Self.defaultSpeakerProvider, Self.defaultQuickSearch,
        ServiceProvider(kind: .smartSearch), ServiceProvider(kind: .summarization),
    ]
    {
        didSet { retireRemovedKeys(oldValue) }
    }
    /// Keys of deleted providers. Their records keep the folder names, so new providers never reuse them.
    private(set) var retiredProviderKeys: [String] = []
    var defaultProviders = DefaultProviders(
        liveTranscription: ThisMacProvider.id, diarization: Self.defaultSpeakerProvider.id,
        search: Self.defaultQuickSearch.id)
    /// Text Search is built in and not stored with the providers; this switch decides whether search offers it.
    var isTextSearchEnabled = false
    /// Automatic diarization runs a local model, so battery use has its own switch.
    var autoDiarizeOnPowerAdapter = true
    /// Stored independently so turning the adapter switch back on restores this choice.
    var autoDiarizeOnBattery = false
    /// The After Recording diarization step. On Battery only extends it.
    var automaticDiarizationEnabled: Bool { autoDiarizeOnPowerAdapter }
    var automaticallyDiarizesOnBattery: Bool { autoDiarizeOnPowerAdapter && autoDiarizeOnBattery }
    var explicitlyDisabledFeatures: Set<String> = []
    /// Capabilities that have had a default, so a newly ready provider never replaces a choice.
    var initializedCapabilities: Set<ProviderCapability> = []
    /// Written by the settings migration and consumed on the next launch.
    var pendingCredentialMoves: [CredentialMove] = []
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
    /// The built-in This Mac provider. Settings always contain it.
    var thisMac: ServiceProvider {
        get { providers.first { $0.id == ThisMacProvider.id } ?? ThisMacProvider.record() }
        set {
            if let index = providers.firstIndex(where: { $0.id == ThisMacProvider.id }) {
                providers[index] = newValue
            }
            else {
                providers.insert(newValue, at: 0)
            }
        }
    }
    var liveTranscriptionEnabled: Bool {
        showLiveTranscript && defaultProviders.liveTranscription == ThisMacProvider.id
            && thisMac.supports(.liveTranscription)
    }
    var showLiveTranscript = true
    var captureSystemAudio = true
    var captureMicrophone = true
    var recordingFormat: RecordingFormat = .opus
    /// On: voice processing follows the output route and turns on when echo is
    /// detected. Off: recordings start unprocessed and nothing turns it on.
    var automaticVoiceProcessing = true
    /// Stop & Save an active recording when the screen locks or the Mac goes to sleep.
    var stopRecordingOnScreenLock = true
    var stopRecordingOnSleep = true
    /// `nil` records from the macOS default input.
    var microphoneDevice: MicrophoneDeviceChoice?
    /// A new provider of this kind, with a key unused by current and deleted providers.
    func newProvider(kind: ServiceProviderKind) -> ServiceProvider {
        ServiceProvider(kind: kind, among: providers, retired: retiredProviderKeys)
    }

    private mutating func retireRemovedKeys(_ previous: [ServiceProvider]) {
        let current = Set(providers.map(\.key))
        let retired = Set(retiredProviderKeys).union(previous.map(\.key)).subtracting(current)
        if retired != Set(retiredProviderKeys) { retiredProviderKeys = retired.sorted() }
    }

    enum CodingKeys: String, CodingKey {
        case connections, providers, retiredProviderKeys, defaultProviders, isTextSearchEnabled,
            autoDiarizeOnPowerAdapter, autoDiarizeOnBattery, recognizeSpeakers,
            initializedCapabilities, explicitlyDisabledFeatures, pendingCredentialMoves,
            defaultLanguage, useLastRecordingLanguage, lastRecordingLanguage, autoTranscribe, autoSummarize,
            autoExtractTodos, autoTranscribeEvenWithLiveTranscript, showLiveTranscript,
            captureSystemAudio, captureMicrophone, recordingFormat, automaticVoiceProcessing, microphoneDevice,
            stopRecordingOnScreenLock, stopRecordingOnSleep
    }

}
/// In-memory baseline for dirty checking and rollback; never serialized as a library.
struct LibrarySnapshot {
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
        // Required: settings saved before connections existed must be migrated, not reinterpreted.
        connections = try values.decode([ServiceConnection].self, forKey: .connections)
        providers = try values.decode([ServiceProvider].self, forKey: .providers)
        // Provider keys name library folders, so two providers can never share one.
        let keys = providers.map(\.key)
        let ids = providers.map(\.id) + connections.map(\.id)
        guard Set(keys).count == keys.count, ProviderKey.reserved.isDisjoint(with: keys), Set(ids).count == ids.count
        else {
            throw DecodingError.dataCorruptedError(
                forKey: .providers, in: values, debugDescription: "Each provider needs its own key and ID.")
        }
        guard providers.filter({ $0.kind == .appleSpeech }).map(\.id) == [ThisMacProvider.id],
            providers.first(where: { $0.id == ThisMacProvider.id })?.key == ProviderKey.thisMac
        else {
            throw DecodingError.dataCorruptedError(
                forKey: .providers, in: values, debugDescription: "Settings need the This Mac provider.")
        }
        let retired = try values.decodeIfPresent([String].self, forKey: .retiredProviderKeys) ?? []
        guard retired.allSatisfy(ProviderKey.isValid) else {
            throw DecodingError.dataCorruptedError(
                forKey: .retiredProviderKeys, in: values, debugDescription: "Retired provider keys must be valid keys.")
        }
        retiredProviderKeys = Array(Set(retired).subtracting(keys)).sorted()
        // Quick Search, Smart Search and Summarization can't be removed; restore them if a file lost them.
        for kind in [ServiceProviderKind.quickSearch, .smartSearch, .summarization]
        where !providers.contains(where: { $0.kind == kind }) {
            providers.append(newProvider(kind: kind))
        }
        defaultProviders = try values.decodeIfPresent(DefaultProviders.self, forKey: .defaultProviders) ?? .init()
        isTextSearchEnabled = try values.decodeIfPresent(Bool.self, forKey: .isTextSearchEnabled) ?? false
        recognizeSpeakers = try values.decodeIfPresent(Bool.self, forKey: .recognizeSpeakers) ?? false
        autoDiarizeOnPowerAdapter = try values.decodeIfPresent(Bool.self, forKey: .autoDiarizeOnPowerAdapter) ?? true
        autoDiarizeOnBattery = try values.decodeIfPresent(Bool.self, forKey: .autoDiarizeOnBattery) ?? false
        explicitlyDisabledFeatures =
            try values.decodeIfPresent(Set<String>.self, forKey: .explicitlyDisabledFeatures) ?? []
        if values.contains(.initializedCapabilities) {
            initializedCapabilities = try ProviderCapability.decodeActive(
                from: values.superDecoder(forKey: .initializedCapabilities))
        }
        pendingCredentialMoves =
            try values.decodeIfPresent([CredentialMove].self, forKey: .pendingCredentialMoves) ?? []
        defaultLanguage = try values.decodeIfPresent(String.self, forKey: .defaultLanguage) ?? "en"
        useLastRecordingLanguage = try values.decodeIfPresent(Bool.self, forKey: .useLastRecordingLanguage) ?? true
        lastRecordingLanguage = try values.decodeIfPresent(String.self, forKey: .lastRecordingLanguage)
        autoSummarize = try values.decodeIfPresent(Bool.self, forKey: .autoSummarize) ?? false
        autoExtractTodos = try values.decodeIfPresent(Bool.self, forKey: .autoExtractTodos) ?? true
        autoTranscribe = try values.decodeIfPresent(Bool.self, forKey: .autoTranscribe) ?? false
        autoTranscribeEvenWithLiveTranscript =
            try values.decodeIfPresent(Bool.self, forKey: .autoTranscribeEvenWithLiveTranscript) ?? false
        showLiveTranscript = try values.decodeIfPresent(Bool.self, forKey: .showLiveTranscript) ?? true
        captureSystemAudio = try values.decodeIfPresent(Bool.self, forKey: .captureSystemAudio) ?? true
        captureMicrophone = try values.decodeIfPresent(Bool.self, forKey: .captureMicrophone) ?? true
        recordingFormat = try values.decodeIfPresent(RecordingFormat.self, forKey: .recordingFormat) ?? .opus
        automaticVoiceProcessing = try values.decodeIfPresent(Bool.self, forKey: .automaticVoiceProcessing) ?? true
        microphoneDevice = try? values.decodeIfPresent(MicrophoneDeviceChoice.self, forKey: .microphoneDevice)
        stopRecordingOnScreenLock =
            try values.decodeIfPresent(Bool.self, forKey: .stopRecordingOnScreenLock) ?? true
        stopRecordingOnSleep = try values.decodeIfPresent(Bool.self, forKey: .stopRecordingOnSleep) ?? true
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(connections, forKey: .connections)
        try values.encode(providers, forKey: .providers)
        try values.encode(retiredProviderKeys, forKey: .retiredProviderKeys)
        try values.encode(defaultProviders, forKey: .defaultProviders)
        try values.encode(isTextSearchEnabled, forKey: .isTextSearchEnabled)
        try values.encode(autoDiarizeOnPowerAdapter, forKey: .autoDiarizeOnPowerAdapter)
        try values.encode(autoDiarizeOnBattery, forKey: .autoDiarizeOnBattery)
        try values.encode(recognizeSpeakers, forKey: .recognizeSpeakers)
        try values.encode(initializedCapabilities.map(\.rawValue).sorted(), forKey: .initializedCapabilities)
        try values.encode(explicitlyDisabledFeatures.sorted(), forKey: .explicitlyDisabledFeatures)
        if !pendingCredentialMoves.isEmpty {
            try values.encode(pendingCredentialMoves, forKey: .pendingCredentialMoves)
        }
        try values.encode(defaultLanguage, forKey: .defaultLanguage)
        try values.encode(useLastRecordingLanguage, forKey: .useLastRecordingLanguage)
        try values.encodeIfPresent(lastRecordingLanguage, forKey: .lastRecordingLanguage)
        try values.encode(autoTranscribe, forKey: .autoTranscribe)
        try values.encode(autoSummarize, forKey: .autoSummarize)
        try values.encode(autoExtractTodos, forKey: .autoExtractTodos)
        try values.encode(autoTranscribeEvenWithLiveTranscript, forKey: .autoTranscribeEvenWithLiveTranscript)
        try values.encode(showLiveTranscript, forKey: .showLiveTranscript)
        try values.encode(captureSystemAudio, forKey: .captureSystemAudio)
        try values.encode(captureMicrophone, forKey: .captureMicrophone)
        try values.encode(recordingFormat, forKey: .recordingFormat)
        try values.encode(automaticVoiceProcessing, forKey: .automaticVoiceProcessing)
        try values.encodeIfPresent(microphoneDevice, forKey: .microphoneDevice)
        try values.encode(stopRecordingOnScreenLock, forKey: .stopRecordingOnScreenLock)
        try values.encode(stopRecordingOnSleep, forKey: .stopRecordingOnSleep)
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
        try values.encode(todos, forKey: .todos)
        try values.encodeIfPresent(recordingProfile, forKey: .recordingProfile)
        try values.encodeIfPresent(transcriptionAttempt, forKey: .transcriptionAttempt)
    }
}
