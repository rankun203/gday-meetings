import Foundation

enum ThisMacProvider {
    static let id = UUID(uuidString: "5987605A-1329-46E3-906D-2EC2D08B4D16")!
    static let capabilities: Set<ProviderCapability> = [.liveTranscription, .transcription]
    /// The built-in provider record; settings always contain exactly one.
    static func record() -> ServiceProvider {
        var provider = ServiceProvider(kind: .appleSpeech, among: [])
        provider.id = id
        provider.key = ProviderKey.thisMac
        return provider
    }
}

enum TranscriptionLanguage {
    static func isExplicit(_ language: String) -> Bool {
        let value = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !value.isEmpty && value != "auto"
    }

    static func validate(_ language: String) throws {
        guard isExplicit(language) else {
            throw ServiceError("Choose a language for this meeting.")
        }
    }
}

/// App capability contracts are documented in docs/protocols/.
enum ProviderCapability: String, Codable, CaseIterable, Identifiable {
    case transcription, liveTranscription, diarization, summarization, search, playback
    static func decodeActive(from decoder: Decoder) throws -> Set<Self> {
        let values = try decoder.singleValueContainer().decode([String].self)
        return Set(values.compactMap(Self.init(rawValue:)))
    }
    var id: String { rawValue }
    var title: String {
        switch self {
        case .transcription: return "Transcription"
        case .liveTranscription: return "Live Transcription"
        case .diarization: return "Speaker Diarization"
        case .summarization: return "Summarization"
        case .search: return "Search"
        case .playback: return "Playback"
        }
    }
}

/// Where requests go and how they are authorized. Connections carry no feature settings.
enum ConnectionKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case openAICompatible, runpod, gdayWebsite, filedrop
    var id: String { rawValue }
    var title: String {
        switch self {
        case .openAICompatible: "OpenAI-Compatible LLM"
        case .runpod: "RunPod"
        case .gdayWebsite: "Gday Meetings Website"
        case .filedrop: "Filedrop"
        }
    }
    var systemImage: String { self == .gdayWebsite ? "globe" : "server.rack" }
    /// The provider created with a connection of this kind, for workers whose endpoint defines the feature.
    var workerProvider: ServiceProviderKind? {
        switch self {
        case .runpod: .runpod
        case .gdayWebsite: .gdayWebsite
        case .openAICompatible, .filedrop: nil
        }
    }
}

/// What one model at one endpoint supports, shared by every feature that uses that model.
/// Image support is the person's choice; the API is detected when the connection or a custom
/// endpoint is saved or refreshed, and corrected when a request finds it wrong. The price is
/// retrieved with the endpoint's model list, for models that settings use.
struct ModelFact: Codable, Equatable, Sendable {
    var endpoint: String
    var model: String
    var supportsImages: Bool?
    var api: ModelAPI?
    var apiCheckedAt: Date?
    /// Image support from the price list, used when the person chose none and the endpoint's
    /// model list doesn't say; `supportsImages` is the person's choice and always wins.
    var learnedImageSupport: Bool?
    var price: ModelPrice?

    var isEmpty: Bool { supportsImages == nil && api == nil && learnedImageSupport == nil && price == nil }
}

/// The OpenAI-compatible API a model answers on.
enum ModelAPI: String, Codable, Sendable {
    case responses, chatCompletions
}

/// How much a reasoning model thinks before answering, as the person chooses it for a connection
/// or provider. Nil where it is stored means Automatic: each task keeps its own default.
/// The raw values are the OpenAI and OpenRouter API values; models accept different subsets.
enum ReasoningEffort: String, Codable, CaseIterable, Sendable {
    case off = "none"
    case low, medium, high
    case extraHigh = "xhigh"

    var title: String {
        switch self {
        case .off: "None"
        case .low: "Low"
        case .medium: "Medium"
        case .high: "High"
        case .extraHigh: "Extra High"
        }
    }

    /// A stored value this version doesn't know reads as Automatic instead of failing settings.
    init?(stored: String?) {
        guard let stored, let value = Self(rawValue: stored) else { return nil }
        self = value
    }
}

struct ServiceConnection: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var kind: ConnectionKind
    var name: String
    var isEnabled = true
    var endpoint = ""
    /// Loaded from and saved to Keychain; never written to settings.json.
    var apiKey = ""
    /// OpenAI-compatible only: the model features use unless they choose their own.
    var model = ""
    /// OpenAI-compatible only: the effort features use unless they choose their own; nil is Automatic.
    var reasoningEffort: ReasoningEffort?
    /// OpenAI-compatible only: ask the provider to keep requests and responses (OpenAI's `store`).
    /// Off by default because stored requests keep meeting text on the provider's servers.
    var storesRequests = false
    var modelFacts: [ModelFact] = []
    /// RunPod only: the Filedrop connection that hosts audio for the worker.
    var uploadConnectionID: UUID?

    init(kind: ConnectionKind) {
        self.kind = kind
        name = kind.title
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, name, isEnabled, endpoint, model, reasoningEffort, storeRequests, modelFacts,
            uploadConnectionID
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        kind = try values.decode(ConnectionKind.self, forKey: .kind)
        name = try values.decode(String.self, forKey: .name)
        isEnabled = try values.decode(Bool.self, forKey: .isEnabled)
        endpoint = try values.decode(String.self, forKey: .endpoint)
        // Older versions saved model names as typed, padding included.
        model = (try values.decodeIfPresent(String.self, forKey: .model) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        reasoningEffort = ReasoningEffort(stored: try values.decodeIfPresent(String.self, forKey: .reasoningEffort))
        storesRequests = (try? values.decodeIfPresent(Bool.self, forKey: .storeRequests)) == true
        modelFacts = try values.decodeIfPresent([ModelFact].self, forKey: .modelFacts) ?? []
        uploadConnectionID = try values.decodeIfPresent(UUID.self, forKey: .uploadConnectionID)
    }
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(kind, forKey: .kind)
        try values.encode(name, forKey: .name)
        try values.encode(isEnabled, forKey: .isEnabled)
        try values.encode(endpoint, forKey: .endpoint)
        if kind == .openAICompatible {
            try values.encode(model, forKey: .model)
            try values.encodeIfPresent(reasoningEffort, forKey: .reasoningEffort)
            if storesRequests { try values.encode(true, forKey: .storeRequests) }
            if !modelFacts.isEmpty { try values.encode(modelFacts, forKey: .modelFacts) }
        }
        try values.encodeIfPresent(uploadConnectionID, forKey: .uploadConnectionID)
    }

    /// The saved image support for a model at this connection's endpoint, if the person chose one.
    func imageSupport(endpoint: String, model: String) -> Bool? {
        fact(endpoint: endpoint, model: model)?.supportsImages
    }
    mutating func setImageSupport(_ value: Bool?, endpoint: String, model: String) {
        updateFact(endpoint: endpoint, model: model) { $0.supportsImages = value }
    }
    /// The API detected for a model at an endpoint, if one was checked.
    func api(endpoint: String, model: String) -> ModelAPI? { fact(endpoint: endpoint, model: model)?.api }
    mutating func setAPI(_ value: ModelAPI, endpoint: String, model: String, checkedAt: Date = Date()) {
        updateFact(endpoint: endpoint, model: model) {
            $0.api = value
            $0.apiCheckedAt = checkedAt
        }
    }

    /// The price retrieved for a model at this connection's endpoint, if one is stored.
    func price(endpoint: String, model: String) -> ModelPrice? { fact(endpoint: endpoint, model: model)?.price }
    mutating func setPrice(_ value: ModelPrice?, endpoint: String, model: String) {
        setListFacts(
            price: value, imageSupport: fact(endpoint: endpoint, model: model)?.learnedImageSupport,
            endpoint: endpoint, model: model)
    }
    /// Stores what the price list told about a model: its price and image support.
    mutating func setListFacts(price: ModelPrice?, imageSupport: Bool?, endpoint: String, model: String) {
        let current = fact(endpoint: endpoint, model: model)
        guard current?.price != price || current?.learnedImageSupport != imageSupport else { return }
        updateFact(endpoint: endpoint, model: model) {
            $0.price = price
            $0.learnedImageSupport = imageSupport
        }
    }
    /// Everything stored about a model at an endpoint.
    func modelFact(endpoint: String, model: String) -> ModelFact? { fact(endpoint: endpoint, model: model) }
    /// This draft with the saved connection's model facts. The app records facts (detected APIs,
    /// prices) while a draft is open, and the connection pane edits none, so a draft never
    /// replaces them.
    func keepingFacts(of saved: ServiceConnection) -> ServiceConnection {
        var value = self
        value.modelFacts = saved.modelFacts
        return value
    }

    private func fact(endpoint: String, model: String) -> ModelFact? {
        modelFacts.first { $0.endpoint == endpoint && $0.model == model }
    }
    private mutating func updateFact(endpoint: String, model: String, _ change: (inout ModelFact) -> Void) {
        var fact = fact(endpoint: endpoint, model: model) ?? .init(endpoint: endpoint, model: model)
        change(&fact)
        modelFacts.removeAll { $0.endpoint == endpoint && $0.model == model }
        if !fact.isEmpty { modelFacts.append(fact) }
    }
}

/// How a feature is done. Providers that send requests reference a connection.
enum ServiceProviderKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case appleSpeech, speakerLabeling, quickSearch, smartSearch, summarization, runpod, gdayWebsite
    var id: String { rawValue }
    var title: String {
        switch self {
        case .appleSpeech: return "This Mac"
        case .speakerLabeling: return "Speaker Diarization"
        case .quickSearch: return "Quick Search"
        case .smartSearch: return "Smart Search"
        case .summarization: return "Summarization"
        case .runpod: return "RunPod Transcription"
        case .gdayWebsite: return "Gday Meetings Website Transcription"
        }
    }
    var systemImage: String {
        switch self {
        case .appleSpeech: "desktopcomputer"
        case .speakerLabeling: "person.wave.2"
        case .quickSearch: "bolt"
        case .smartSearch: "sparkles"
        case .summarization: "doc.plaintext"
        case .gdayWebsite: "globe"
        case .runpod: "server.rack"
        }
    }
    var capabilities: Set<ProviderCapability> {
        switch self {
        case .appleSpeech: return ThisMacProvider.capabilities
        case .speakerLabeling: return [.diarization]
        case .quickSearch, .smartSearch: return [.search]
        case .summarization: return [.summarization]
        // Search and remote playback have no app adapters. Do not advertise them as available.
        case .runpod, .gdayWebsite: return [.transcription, .diarization]
        }
    }
    /// The connection kind this provider sends requests through; nil when it runs on this Mac.
    var connectionKind: ConnectionKind? {
        switch self {
        case .smartSearch, .summarization: .openAICompatible
        case .runpod: .runpod
        case .gdayWebsite: .gdayWebsite
        case .appleSpeech, .speakerLabeling, .quickSearch: nil
        }
    }
    /// LLM features may use their own endpoint or model instead of the connection's.
    var allowsOverrides: Bool { connectionKind == .openAICompatible }
    /// Built-in providers stay in settings; the others can be removed.
    var isRemovable: Bool { ![.appleSpeech, .quickSearch, .smartSearch, .summarization].contains(self) }
    var isLocalSpeaker: Bool { self == .speakerLabeling }
    var isLocal: Bool { connectionKind == nil }
}

/// A provider's readable folder name in the library, such as `summarization` or `runpod-transcription-3f9a2c`.
/// It is assigned once when the provider is created and never follows a rename.
/// See docs/design/2026-12-06-library-storage-contract.md.
enum ProviderKey {
    static let thisMac = "this-mac"
    static let quickSearch = "quick-search"
    static let smartSearch = "smart-search"
    static let textSearch = "text-search"
    /// Text Search is built in and not stored with the providers, yet owns its folder name.
    static let reserved: Set<String> = [textSearch]

    static func base(for kind: ServiceProviderKind) -> String {
        switch kind {
        case .appleSpeech: thisMac
        case .speakerLabeling: "speaker-diarization"
        case .quickSearch: quickSearch
        case .smartSearch: smartSearch
        case .summarization: "summarization"
        case .runpod: "runpod-transcription"
        case .gdayWebsite: "gday-meetings-website"
        }
    }

    /// Kinds a library can hold more than once. Each instance key adds a hex suffix taken from the
    /// provider's ID, so it never changes on rename and never depends on what other providers exist.
    /// Summarization is one provider that can switch connection and model, so only RunPod has instances.
    static func hasInstances(_ kind: ServiceProviderKind) -> Bool { kind == .runpod }

    /// Lowercase ASCII words joined by single hyphens, so a key is always one safe path component.
    static func isValid(_ key: String) -> Bool {
        !key.isEmpty && key.count <= 64
            && key.split(separator: "-", omittingEmptySubsequences: false).allSatisfy { word in
                !word.isEmpty && word.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) }
            }
    }

    /// Single-instance kinds use their base. Other kinds, and a single-instance kind whose base is
    /// taken, use `base-` and the first 6 hex digits of the ID, extended by 2 digits while a provider
    /// or deleted provider holds that key. settings_connections.py applies the same rule.
    static func make(kind: ServiceProviderKind, id: UUID, taken: some Sequence<String>) -> String {
        let base = base(for: kind)
        let taken = Set(taken).union(reserved)
        if !hasInstances(kind), !taken.contains(base) { return base }
        let hex = id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        var length = 6
        while length < hex.count, taken.contains("\(base)-\(hex.prefix(length))") { length += 2 }
        return "\(base)-\(hex.prefix(length))"
    }
}

/// Smart Search stops at whichever limit it reaches first. Defaults come from `AgentLimits`.
struct SmartSearchLimits: Codable, Equatable, Sendable {
    /// Turns and tool calls are safety nets, so their ranges are wide.
    static let turnRange = 1...50
    static let toolCallRange = 4...256
    static let secondsRange = 30...300
    /// Context size of each request. The lower bound leaves room for a few passages.
    static let tokenRange = 20_000...500_000
    static let tokenStep = 10_000
    static let `default` = SmartSearchLimits(AgentLimits())

    var maxTurns: Int
    var maxToolCalls: Int
    var timeLimitSeconds: Int
    var maxTotalTokens: Int

    init(maxTurns: Int, maxToolCalls: Int, timeLimitSeconds: Int, maxTotalTokens: Int) {
        self.maxTurns = maxTurns
        self.maxToolCalls = maxToolCalls
        self.timeLimitSeconds = timeLimitSeconds
        self.maxTotalTokens = maxTotalTokens
    }
    init(_ limits: AgentLimits) {
        self.init(
            maxTurns: limits.maxTurns, maxToolCalls: limits.maxToolCalls,
            timeLimitSeconds: Int(limits.wallClock.components.seconds), maxTotalTokens: limits.maxTotalTokens)
    }

    var normalized: Self {
        func clamp(_ value: Int, _ range: ClosedRange<Int>) -> Int {
            min(max(value, range.lowerBound), range.upperBound)
        }
        return Self(
            maxTurns: clamp(maxTurns, Self.turnRange), maxToolCalls: clamp(maxToolCalls, Self.toolCallRange),
            timeLimitSeconds: clamp(timeLimitSeconds, Self.secondsRange),
            maxTotalTokens: clamp(maxTotalTokens, Self.tokenRange))
    }

    /// Agent limits with these values; other agent limits keep their defaults.
    var agentLimits: AgentLimits {
        let value = normalized
        var limits = AgentLimits()
        limits.maxTurns = value.maxTurns
        limits.maxToolCalls = value.maxToolCalls
        limits.wallClock = .seconds(value.timeLimitSeconds)
        limits.maxTotalTokens = value.maxTotalTokens
        return limits
    }
}

/// A stored provider. For providers with a connection, `endpoint`, `model` and `apiKey` are this
/// provider's own values and stay empty to use the connection's. `AppSettings.resolved(_:)` returns
/// a copy with the connection's values filled in, which is what request code receives.
struct ServiceProvider: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    /// Names this provider's folders. Set at creation; renaming leaves it unchanged.
    var key: String
    var kind: ServiceProviderKind
    var name: String
    var isEnabled = true
    var enabledCapabilities: Set<ProviderCapability> = []
    /// The connection this provider uses; nil means Automatic, the default connection of its kind.
    var connectionID: UUID?
    /// A custom endpoint for LLM features. It needs its own API key.
    var endpoint = ""
    /// A custom model for LLM features, or the local model of Speaker Diarization.
    var model = ""
    /// LLM features: this provider's own reasoning effort; nil uses the connection's. A resolved
    /// copy holds the effective choice, still nil when both are Automatic.
    var reasoningEffort: ReasoningEffort?
    /// LLM features: this provider's own Store Requests choice; nil uses the connection's. A resolved
    /// copy holds the effective value, false when neither turned it on.
    var storesRequests: Bool?
    /// Keychain value for a custom endpoint, or the connection's key in a resolved copy.
    var apiKey = ""
    /// LLM features with a custom endpoint: the price retrieved for the custom model there. The
    /// provider owns its endpoint, so it owns the price; connections own prices for their endpoint.
    var customModelFact: ModelFact?
    /// Filled in a resolved RunPod provider from its connection; not stored on the provider.
    var uploadProviderID: UUID?
    var quickSearch: QuickSearchConfiguration?
    var voiceMatching: VoiceMatchingPolicy?
    var voiceMatchingPolicy: VoiceMatchingPolicy {
        get { (voiceMatching ?? .default).normalized }
        set { voiceMatching = newValue.normalized }
    }
    /// This Mac: favor accuracy in live transcription.
    var favorAccuracy = false
    /// Summarization: nil uses the default prompt, so default-prompt users get prompt improvements.
    var summarizationPrompt: String?
    var summaryPrompt: String {
        get { summarizationPrompt ?? SummaryPrompt.defaultInstructions }
        set { summarizationPrompt = newValue == SummaryPrompt.defaultInstructions ? nil : newValue }
    }
    var smartSearchLimits: SmartSearchLimits?
    var searchLimits: SmartSearchLimits {
        get { (smartSearchLimits ?? .default).normalized }
        set { smartSearchLimits = newValue.normalized == .default ? nil : newValue.normalized }
    }
    /// True when this provider sends to its own endpoint instead of its connection's.
    var usesCustomEndpoint: Bool { kind.allowsOverrides && !endpoint.isEmpty }

    /// This draft with the saved provider's recorded price. The app records it while a draft is
    /// open and the pane never edits it, so a draft never replaces it.
    func keepingRecorded(of saved: ServiceProvider) -> ServiceProvider {
        var value = self
        value.customModelFact = saved.customModelFact
        return value
    }

    /// Trims the endpoint and model as the settings boundary stores them.
    mutating func normalizeOverrides() {
        endpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        model = model.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Pass the providers in settings and the retired keys so the new key is unique among them;
    /// `AppSettings.newProvider(kind:)` does both.
    init(kind: ServiceProviderKind, among existing: [ServiceProvider] = [], retired: [String] = []) {
        let id = UUID()
        self.id = id
        self.kind = kind
        key = ProviderKey.make(kind: kind, id: id, taken: existing.map(\.key) + retired)
        name = kind.title
        enabledCapabilities = kind.capabilities
        if kind == .speakerLabeling { model = "community1" }
        if kind == .quickSearch { quickSearch = QuickSearchConfiguration() }
    }

    enum CodingKeys: String, CodingKey {
        case id, key, kind, name, isEnabled, capabilities, connection, settings
    }
    private struct ConnectionReference: Codable {
        var connectionID: UUID?
        var endpoint: String?
        var model: String?
        var reasoningEffort: String?
        var storeRequests: Bool?
        var modelFact: ModelFact?
    }
    /// Kind-specific settings; only the fields a kind uses are written.
    private struct Settings: Codable {
        var favorAccuracy: Bool?
        var model: String?
        var voiceMatching: VoiceMatchingPolicy?
        var semanticModel: SemanticModelID?
        var speakerMatchBoost: Double?
        var prompt: String?
        var limits: SmartSearchLimits?
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        kind = try values.decode(ServiceProviderKind.self, forKey: .kind)
        id = try values.decode(UUID.self, forKey: .id)
        key = try values.decode(String.self, forKey: .key)
        guard ProviderKey.isValid(key) else {
            throw DecodingError.dataCorruptedError(
                forKey: .key, in: values, debugDescription: "Provider keys use lowercase letters, digits and hyphens.")
        }
        name = try values.decode(String.self, forKey: .name)
        isEnabled = try values.decode(Bool.self, forKey: .isEnabled)
        enabledCapabilities = try ProviderCapability.decodeActive(from: values.superDecoder(forKey: .capabilities))
        if let reference = try values.decodeIfPresent(ConnectionReference.self, forKey: .connection) {
            connectionID = reference.connectionID
            if kind.allowsOverrides {
                // Older versions saved these as typed, padding included.
                endpoint = (reference.endpoint ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                model = (reference.model ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                reasoningEffort = ReasoningEffort(stored: reference.reasoningEffort)
                storesRequests = reference.storeRequests
                customModelFact = reference.modelFact
            }
        }
        let settings = try values.decodeIfPresent(Settings.self, forKey: .settings) ?? Settings()
        favorAccuracy = settings.favorAccuracy ?? false
        if kind == .speakerLabeling { model = settings.model ?? "community1" }
        voiceMatching = settings.voiceMatching?.normalized
        if kind == .quickSearch {
            quickSearch = QuickSearchConfiguration(
                semanticModel: settings.semanticModel, speakerMatchBoost: settings.speakerMatchBoost)
        }
        summarizationPrompt = settings.prompt
        smartSearchLimits = settings.limits?.normalized
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(key, forKey: .key)
        try values.encode(kind, forKey: .kind)
        try values.encode(name, forKey: .name)
        try values.encode(isEnabled, forKey: .isEnabled)
        try values.encode(enabledCapabilities.map(\.rawValue).sorted(), forKey: .capabilities)
        if kind.connectionKind != nil {
            try values.encode(
                ConnectionReference(
                    connectionID: connectionID, endpoint: kind.allowsOverrides && !endpoint.isEmpty ? endpoint : nil,
                    model: kind.allowsOverrides && !model.isEmpty ? model : nil,
                    reasoningEffort: kind.allowsOverrides ? reasoningEffort?.rawValue : nil,
                    storeRequests: kind.allowsOverrides ? storesRequests : nil,
                    modelFact: usesCustomEndpoint ? customModelFact : nil),
                forKey: .connection)
        }
        var settings = Settings()
        switch kind {
        case .appleSpeech: settings.favorAccuracy = favorAccuracy
        case .speakerLabeling:
            settings.model = model
            settings.voiceMatching = voiceMatching
        case .runpod: settings.voiceMatching = voiceMatching
        case .quickSearch:
            settings.semanticModel = quickSearch?.semanticModel
            settings.speakerMatchBoost = quickSearch?.speakerMatchBoost
        case .summarization: settings.prompt = summarizationPrompt
        case .smartSearch: settings.limits = smartSearchLimits
        case .gdayWebsite: break
        }
        try values.encode(settings, forKey: .settings)
    }

    func supports(_ capability: ProviderCapability) -> Bool {
        isEnabled && kind.capabilities.contains(capability) && enabledCapabilities.contains(capability)
    }
}

struct ProviderAudioTrack {
    let url: URL
    let trackName: String
    let sourceType: String
}
enum ProviderTranscriptionStatus {
    case pending, queued, processing
    case complete([ServerTranscriptSegment])
    case failed(String)
}
protocol TranscriptionProvider {
    func submit(tracks: [ProviderAudioTrack], language: String, diarize: Bool) async throws -> ProviderResult<String>
    func status(jobID: String) async throws -> ProviderResult<ProviderTranscriptionStatus>
    @discardableResult func cancel(jobID: String) async throws -> ProviderResult<Void>
}
protocol SummarizationProvider {
    func summarize(transcript: String, instructions: String) async throws -> ProviderResult<String>
}
struct ProviderSearchDocument: Codable {
    let meetingID: String
    let revision: String
    let title: String
    let transcript: String
    let summary: String
}
struct ProviderPlaybackResource {
    let meetingID: String
    let duration: TimeInterval
    let request: URLRequest
}
protocol PlaybackProvider {
    func upload(file: URL, meetingID: String) async throws -> ProviderResult<Void>
    func playback(meetingID: String) async throws -> ProviderResult<ProviderPlaybackResource>
    func remove(meetingID: String) async throws -> ProviderResult<Void>
}

enum ProviderEndpoint {
    static func base(_ text: String) throws -> URL {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
            let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
            url.query == nil, url.fragment == nil,
            url.scheme == "https" || (url.scheme == "http" && ["localhost", "127.0.0.1", "[::1]"].contains(host))
        else { throw ServiceError("Enter an HTTPS endpoint URL. HTTP is supported on localhost.") }
        return url
    }
    /// A service on this Mac, such as a local model server, which may accept requests without a key.
    /// OpenAI's own API. Only it receives `store: true` and its newer request fields; other
    /// OpenAI-compatible hosts may reject or ignore them.
    static func isOpenAI(_ text: String) -> Bool {
        guard let host = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines))?.host?.lowercased()
        else { return false }
        return host == "openai.com" || host.hasSuffix(".openai.com")
    }
    static func isLocal(_ text: String) -> Bool {
        guard let host = try? base(text).host else { return false }
        return ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host)
    }
    static func runpod(_ text: String) throws -> URL {
        let url = try base(text)
        guard !["run", "runsync", "health", "status", "cancel"].contains(url.lastPathComponent) else {
            throw ServiceError("Enter the RunPod endpoint URL without /run, /runsync, /health, /status, or /cancel.")
        }
        return url
    }
    static func authorized(_ url: URL, key: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        if !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        return request
    }
}

struct RunPodProvider: TranscriptionProvider {
    let provider: ServiceProvider
    static let maximumRequestBytes = 10_000_000
    func submit(tracks: [ProviderAudioTrack], language: String, diarize: Bool = false) async throws -> ProviderResult<
        String
    > {
        return try await ProviderDataOperation.perform(
            targetID: provider.id, target: provider.name, endpoint: provider.endpoint,
            bodies: tracks.map { $0.trackName + " audio link" } + ["language"], purpose: "Transcription submission"
        ) {

            let request = try submissionRequest(tracks: tracks, language: language, diarize: diarize)
            let result = try await ServiceHTTP.json(
                request,
                trace: .init(
                    provider: provider.name, data: "transcription job (\(tracks.count) audio links, language)"))
            guard let id = result["id"] as? String, !id.isEmpty else {
                throw ServiceError(
                    "RunPod returned no job ID. Check the endpoint's job history before submitting again.")
            }
            return id

        }
    }
    func submissionRequest(tracks: [ProviderAudioTrack], language: String, diarize: Bool) throws -> URLRequest {
        guard provider.kind == .runpod, provider.supports(.transcription) else {
            throw ServiceError("Enable Transcription for this RunPod provider before submitting audio.")
        }
        guard !diarize || provider.supports(.diarization) else {
            throw ServiceError("Enable Speaker Diarization for this provider before requesting it.")
        }
        guard !provider.apiKey.isEmpty else { throw ServiceError("Enter the RunPod API key.") }
        guard !tracks.isEmpty else { throw ServiceError("Add an audio recording before transcribing.") }
        try TranscriptionLanguage.validate(language)
        var names = Set<String>()
        let payload: [[String: Any]] = try tracks.map { track in
            guard !track.trackName.isEmpty, names.insert(track.trackName).inserted else {
                throw ServiceError("Each audio track must have a different name.")
            }
            guard track.url.scheme == "https", track.url.host != nil,
                track.url.user == nil, track.url.password == nil, track.url.fragment == nil
            else {
                throw ServiceError("RunPod requires an HTTPS audio URL that the worker can download.")
            }
            return [
                "audio_url": track.url.absoluteString,
                "track_name": track.trackName, "source_type": track.sourceType,
            ]
        }
        var request = try ServiceHTTP.request(
            ProviderEndpoint.runpod(provider.endpoint).appendingPathComponent("run"),
            json: ["input": ["tracks": payload, "language": language, "diarize": diarize]])
        guard (request.httpBody?.count ?? 0) <= Self.maximumRequestBytes else {
            throw ServiceError("The RunPod request exceeds 10 MB. Reduce the number of audio tracks.")
        }
        request.setValue("Bearer \(provider.apiKey)", forHTTPHeaderField: "Authorization")
        return request
    }
    func status(jobID: String) async throws -> ProviderResult<ProviderTranscriptionStatus> {
        return try await ProviderDataOperation.perform(
            targetID: provider.id, target: provider.name, endpoint: provider.endpoint, bodies: ["transcript"],
            purpose: "Transcription result"
        ) {

            try Self.parseStatus(await ServiceHTTP.json(jobRequest("status", jobID: jobID), trace: jobTrace))

        }
    }
    func status(jobID: String, expectedTracks: Set<String>) async throws -> ProviderResult<ProviderTranscriptionStatus>
    {
        return try await ProviderDataOperation.perform(
            targetID: provider.id, target: provider.name, endpoint: provider.endpoint, bodies: ["transcript"],
            purpose: "Transcription result"
        ) {

            try Self.parseStatus(
                await ServiceHTTP.json(jobRequest("status", jobID: jobID), trace: jobTrace),
                expectedTracks: expectedTracks)

        }
    }
    @discardableResult func cancel(jobID: String) async throws -> ProviderResult<Void> {
        return try await ProviderDataOperation.perform(
            targetID: provider.id, target: provider.name, endpoint: provider.endpoint, bodies: ["job identifier"],
            purpose: "Cancel transcription"
        ) {

            var request = try jobRequest("cancel", jobID: jobID)
            request.httpMethod = "POST"
            _ = try await ServiceHTTP.json(request, trace: .init(provider: provider.name, data: "job cancellation"))

        }
    }
    private var jobTrace: NetworkTrace { .init(provider: provider.name, data: "job status request") }
    private func jobRequest(_ operation: String, jobID: String) throws -> URLRequest {
        guard !jobID.isEmpty, !jobID.contains("/"), !provider.apiKey.isEmpty else {
            throw ServiceError("The RunPod job ID or API key is missing.")
        }
        return ProviderEndpoint.authorized(
            try ProviderEndpoint.runpod(provider.endpoint)
                .appendingPathComponent(operation).appendingPathComponent(jobID), key: provider.apiKey)
    }
    static func parseStatus(_ result: [String: Any], expectedTracks: Set<String>? = nil) throws
        -> ProviderTranscriptionStatus
    {
        guard let status = result["status"] as? String else { throw ServiceError("RunPod returned no job status.") }
        switch status {
        case "IN_QUEUE": return .queued
        case "IN_PROGRESS": return .processing
        case "FAILED", "CANCELLED", "TIMED_OUT":
            return .failed("RunPod transcription \(status.lowercased().replacingOccurrences(of: "_", with: " ")).")
        case "COMPLETED":
            guard let output = result["output"] as? [String: Any],
                let tracks = output["tracks"] as? [String: [String: Any]], !tracks.isEmpty
            else {
                throw ServiceError("RunPod returned no transcript. Check that the endpoint uses the Gday audio worker.")
            }
            if let expectedTracks, Set(tracks.keys) != expectedTracks {
                throw ServiceError(
                    "RunPod returned different audio tracks from those submitted. The transcript was not applied.")
            }
            var segments: [ServerTranscriptSegment] = []
            for (track, body) in tracks {
                guard let entries = body["segments"] as? [[String: Any]] else {
                    throw ServiceError("The transcript is missing an audio track's segments.")
                }
                let embeddings = body["speaker_embeddings"] as? [String: Any] ?? [:]
                let declaredType = body["speaker_embedding_type"]
                let embeddingType = declaredType.flatMap { value -> Data? in
                    guard JSONSerialization.isValidJSONObject(value) else { return nil }
                    return try? JSONSerialization.data(withJSONObject: value)
                }
                .flatMap { try? JSONDecoder().decode(EmbeddingType.self, from: $0) }

                for entry in entries {
                    guard let start = entry["start"] as? Double, let end = entry["end"] as? Double,
                        let text = entry["text"] as? String, start.isFinite, end.isFinite, start >= 0, end >= start
                    else {
                        throw ServiceError("The transcript contains an invalid timestamp or text.")
                    }
                    let label = entry["speaker"] as? String
                    let embedding = label.flatMap { embeddings[$0] as? [Double] }
                    // Invalid optional voice data must not discard usable text.
                    segments.append(
                        .init(
                            start: start, end: end, text: text, speaker: label, track: track,
                            embedding: declaredType == nil
                                ? embedding.flatMap { SpeakerRecognition.isValid($0) ? $0 : nil } : nil,
                            voiceEmbedding: embeddingType.flatMap { type in
                                embedding.flatMap {
                                    TypedVoiceEmbedding.normalizing(
                                        type: type, values: $0,
                                        provenance: body["speaker_embedding_provenance"] as? String)
                                }
                            }, timing: ServerTranscriptSegment.wordTiming(entry, text: text)))
                }
            }
            return .complete(segments.sorted { $0.start == $1.start ? $0.track < $1.track : $0.start < $1.start })
        default: throw ServiceError("RunPod returned an unsupported job status.")
        }
    }
}

struct OpenAISummaryProvider: SummarizationProvider {
    let provider: ServiceProvider
    func summarize(transcript: String, instructions: String) async throws -> ProviderResult<String> {
        try await complete(messages: [
            .init(role: "system", content: instructions), .init(role: "user", content: transcript),
        ])
    }
    func complete(
        messages: [LLMMessage], bodies: [String] = ["transcript", "instructions"], filePaths: [String] = [],
        purpose: String = "Summary",
        onPartial: (@MainActor (String) -> Void)? = nil
    ) async throws -> ProviderResult<String> {
        return try await ProviderDataOperation.perform(
            targetID: provider.id, target: provider.name, endpoint: provider.endpoint, bodies: bodies,
            filePaths: filePaths, purpose: purpose
        ) {

            guard provider.kind == .summarization, provider.supports(.summarization) else {
                throw ServiceError("Enable this Summarization provider before sending meeting text.")
            }
            _ = try ProviderEndpoint.base(provider.endpoint)
            guard !provider.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ServiceError("Enter a model name for \(provider.name).")
            }
            if let onPartial {
                return try await LLMService.stream(
                    baseURL: provider.endpoint, apiKey: provider.apiKey, model: provider.model,
                    reasoningEffort: provider.reasoningEffort, storesRequests: provider.storesRequests == true,
                    messages: messages, provider: provider.name, onPartial: onPartial)
            }
            return try await LLMService.complete(
                baseURL: provider.endpoint, apiKey: provider.apiKey, model: provider.model,
                reasoningEffort: provider.reasoningEffort, storesRequests: provider.storesRequests == true,
                messages: messages, provider: provider.name)

        }
    }
}

@MainActor enum ProviderConnectionChecker {
    /// Checks a connection with credentials only. A model is checked when one is set.
    static func check(_ connection: ServiceConnection, server: GdayServerService? = nil) async throws
        -> ProviderResult<String>
    {
        guard connection.isEnabled else { throw ServiceError("Enable this connection to check it.") }
        if connection.kind == .filedrop { return try await FiledropProvider(connection: connection).checkConnection() }
        return try await check(
            kind: connection.kind, targetID: connection.id, name: connection.name, endpoint: connection.endpoint,
            apiKey: connection.apiKey, model: connection.model.isEmpty ? nil : connection.model,
            requiresTranscription: false, server: server)
    }

    /// Checks a resolved provider: its endpoint, credentials, and what its feature needs.
    static func check(_ provider: ServiceProvider, server: GdayServerService? = nil) async throws
        -> ProviderResult<String>
    {
        guard provider.isEnabled else { throw ServiceError("Enable this provider to check its connection.") }
        guard let kind = provider.kind.connectionKind else {
            throw ServiceError("Manage local model readiness in Service Providers.")
        }
        if kind == .openAICompatible, provider.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ServiceError("Choose a model for \(provider.name).")
        }
        return try await check(
            kind: kind, targetID: provider.id, name: provider.name, endpoint: provider.endpoint,
            apiKey: provider.apiKey, model: kind == .openAICompatible ? provider.model : nil,
            requiresTranscription: provider.enabledCapabilities.contains(.transcription), server: server)
    }

    private static func check(
        kind: ConnectionKind, targetID: UUID, name: String, endpoint: String, apiKey: String, model: String?,
        requiresTranscription: Bool, server suppliedServer: GdayServerService?
    ) async throws -> ProviderResult<String> {
        try await ProviderDataOperation.perform(
            targetID: targetID, target: name, endpoint: endpoint, bodies: ["connection metadata"],
            purpose: "Connection check"
        ) {
            let server = suppliedServer ?? GdayServerService.shared
            let checkTrace = NetworkTrace(provider: name, data: "connection check")
            switch kind {
            case .filedrop:
                throw ServiceError("Check Filedrop from its connection.")
            case .runpod:
                guard !apiKey.isEmpty else { throw ServiceError("Enter the RunPod API key.") }
                let url = try ProviderEndpoint.runpod(endpoint).appendingPathComponent("health")
                let response = try await ServiceHTTP.json(
                    ProviderEndpoint.authorized(url, key: apiKey), trace: checkTrace)
                guard response["jobs"] is [String: Any], response["workers"] is [String: Any] else {
                    throw ServiceError("This endpoint did not return RunPod health information.")
                }
                return "Healthy"
            case .openAICompatible:
                let models = try ProviderModelList.parse(
                    await ServiceHTTP.json(
                        ProviderModelList.request(endpoint: endpoint, apiKey: apiKey), trace: checkTrace))
                if let model, !models.contains(where: { $0.id == model }) {
                    throw ServiceError("The model is not in this connection's model list. Check the model name.")
                }
                return "Healthy"
            case .gdayWebsite:
                let origin = try ServiceHTTP.origin(endpoint)
                guard server.connected,
                    server.origin.flatMap(URL.init(string:)).map({ ServiceHTTP.sameOrigin($0, origin) }) == true
                else {
                    throw ServiceError("Sign in to this Gday Meetings website.")
                }
                let response = try await ServiceHTTP.json(
                    server.authorizedRequest("api/platform/capabilities"), trace: checkTrace)
                guard response["durableTasks"] is Bool else {
                    throw ServiceError("This website did not return its capabilities.")
                }
                if requiresTranscription, response["transcription"] as? Bool != true {
                    throw ServiceError("This website has no transcription worker configured.")
                }
                return "Healthy"
            }
        }
    }
}

struct FiledropInfo {
    let allowedExtensions: [String]
    let maxFileBytes: Int
    let expirySeconds: TimeInterval
}
struct FiledropUpload {
    let url: URL
    let expiresAt: Date
}
protocol FileTransferProvider {
    func upload(file: URL) async throws -> ProviderResult<FiledropUpload>
}

struct FiledropProvider: FileTransferProvider {
    let connection: ServiceConnection
    private var provider: ServiceConnection { connection }

    func info() async throws -> ProviderResult<FiledropInfo> {
        return try await ProviderDataOperation.perform(
            targetID: provider.id, target: provider.name, endpoint: provider.endpoint, bodies: ["upload limits"],
            purpose: "Provider information"
        ) {

            let base = try ProviderEndpoint.base(provider.endpoint)
            let result = try await ServiceHTTP.json(
                URLRequest(url: base.appendingPathComponent("info")),
                trace: .init(provider: provider.name, data: "upload limits request"))
            guard let extensions = result["allowed_extensions"] as? [String], !extensions.isEmpty,
                let maximum = result["max_file_size_bytes"] as? Int, maximum > 0,
                let expiry = result["expiry_secs"] as? Double, expiry.isFinite, expiry > 0
            else {
                throw ServiceError("Filedrop returned invalid upload limits.")
            }
            return FiledropInfo(
                allowedExtensions: extensions.map { $0.lowercased() }, maxFileBytes: maximum, expirySeconds: expiry)

        }
    }

    func checkConnection() async throws -> ProviderResult<String> {
        return try await ProviderDataOperation.perform(
            targetID: provider.id, target: provider.name, endpoint: provider.endpoint, bodies: ["connection metadata"],
            purpose: "Connection check"
        ) {

            let base = try ProviderEndpoint.base(provider.endpoint)
            let health = try await ServiceHTTP.json(
                URLRequest(url: base.appendingPathComponent("health")),
                trace: .init(provider: provider.name, data: "connection check"))
            guard let status = health["status"] as? String, ["available", "ok"].contains(status) else {
                throw ServiceError("Filedrop is not accepting uploads. Check its available storage.")
            }
            let information = try await info()
            ProviderDataOperation.metrics?.record(
                sent: information.dataFlow.requestBytes ?? 0, received: information.dataFlow.responseBytes)
            guard !provider.apiKey.isEmpty else { throw ServiceError("Enter the Filedrop API key.") }
            // Authentication precedes filename validation. Omitting a filename checks
            // credentials without creating a file or sending meeting content.
            var request = ProviderEndpoint.authorized(base.appendingPathComponent("upload"), key: provider.apiKey)
            request.httpMethod = "POST"
            request.httpBody = Data()
            let (data, response) = try await ServiceHTTP.data(
                for: request, trace: .init(provider: provider.name, data: "API key check (no file)"))
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401 || code == 403 { throw ServiceError("Filedrop rejected the API key. Enter a valid key.") }
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            guard code == 400,
                (json?["error"] as? String) == "filename required (?filename=name.opus or Content-Disposition header)"
            else {
                throw ServiceError("Filedrop did not confirm the upload API. Check the endpoint URL.")
            }
            return "Healthy"

        }
    }

    func upload(file: URL) async throws -> ProviderResult<FiledropUpload> {
        return try await ProviderDataOperation.perform(
            targetID: provider.id, target: provider.name, endpoint: provider.endpoint, bodies: [file.lastPathComponent],
            purpose: "Audio upload"
        ) {

            guard provider.kind == .filedrop, provider.isEnabled else {
                throw ServiceError("Enable the Filedrop connection that RunPod uses for audio uploads.")
            }
            guard !provider.apiKey.isEmpty else { throw ServiceError("Enter the Filedrop API key.") }
            let base = try ProviderEndpoint.base(provider.endpoint)
            let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size > 0 else { throw ServiceError("The audio file is empty.") }
            let limits = try await info().value
            guard size <= limits.maxFileBytes else {
                throw ServiceError(
                    "The audio file exceeds Filedrop's upload limit. Increase the server limit or use a smaller recording."
                )
            }
            guard limits.allowedExtensions.contains(file.pathExtension.lowercased()) else {
                throw ServiceError("Filedrop does not accept this audio format. Check its allowed file extensions.")
            }
            var components = URLComponents(url: base.appendingPathComponent("upload"), resolvingAgainstBaseURL: false)!
            components.queryItems = [URLQueryItem(name: "filename", value: file.lastPathComponent)]
            var request = ProviderEndpoint.authorized(components.url!, key: provider.apiKey)
            request.httpMethod = "POST"
            request.timeoutInterval = 900
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            let (data, response) = try await ServiceHTTP.upload(
                for: request, fromFile: file, trace: .init(provider: provider.name, data: "recorded audio"))
            let result = try ServiceHTTP.decode(data, response)
            guard let uploadedSize = result["size"] as? Int, uploadedSize == size else {
                throw ServiceError("Filedrop did not confirm the complete audio upload. Try uploading again.")
            }
            guard let text = result["url"] as? String,
                let url = URL(string: text, relativeTo: base.appendingPathComponent(""))?.absoluteURL,
                ServiceHTTP.sameOrigin(url, base), url.user == nil, url.password == nil,
                url.fragment == nil, !url.pathExtension.isEmpty
            else {
                throw ServiceError("Filedrop returned an invalid audio URL.")
            }
            guard let expiry = result["expires_in_secs"] as? Double, expiry.isFinite, expiry > 0 else {
                throw ServiceError("Filedrop returned no valid file expiry.")
            }
            return FiledropUpload(url: url, expiresAt: Date().addingTimeInterval(expiry))

        }
    }
}
