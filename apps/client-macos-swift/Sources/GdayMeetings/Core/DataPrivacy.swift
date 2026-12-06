import Foundation

/// Data types the app manages, in Settings → Data Privacy order.
enum PrivacyDataType: String, CaseIterable, Identifiable {
    case audio, meetingDetails, notes, transcripts, summaries, todos, peopleAndTags, voiceSamples,
        credentials, settings, logs
    var id: String { rawValue }
    var title: String {
        switch self {
        case .audio: "Recorded Audio"
        case .meetingDetails: "Meeting Details"
        case .notes: "Notes"
        case .transcripts: "Transcripts"
        case .summaries: "Summaries"
        case .todos: "To-Dos"
        case .peopleAndTags: "People and Tags"
        case .voiceSamples: "Voice Recognition Data"
        case .credentials: "Credentials"
        case .settings: "Settings"
        case .logs: "Logs"
        }
    }
    /// Clarifies types whose title alone does not say what they contain.
    var contents: String? {
        switch self {
        case .audio: "Microphone and system audio tracks. Live transcription audio is processed on this Mac."
        case .meetingDetails: "Title, date, duration, language, and recording devices"
        case .notes:
            "Notes text and referenced images. Summary providers receive images when Image Input supports them."
        case .peopleAndTags: "Names, email addresses, notes, and speaker assignments"
        case .voiceSamples:
            "Voice patterns from transcription results and speaker assignments. Recognition runs on this Mac."
        case .credentials: "Connection API keys and website sign-in, stored in Keychain"
        default: nil
        }
    }
    var systemImage: String {
        switch self {
        case .audio: "waveform"
        case .meetingDetails: "calendar"
        case .notes: "note.text"
        case .transcripts: "text.quote"
        case .summaries: "sparkles"
        case .todos: "checklist"
        case .peopleAndTags: "person.2"
        case .voiceSamples: "waveform.badge.person.crop"
        case .credentials: "key"
        case .settings: "gearshape"
        case .logs: "doc.text"
        }
    }
}

/// What sends data. Cases are in sentence order: automatic first, then actions.
enum PrivacyTrigger: Int, Comparable {
    case afterRecording, afterTranscription, transcribe, summarize, smartSearch, archive
    /// Opening an enabled connection or provider checks it and lists its models; saving and
    /// Check Connection happen in that pane.
    case openProvider
    /// A disabled connection is contacted only to list models while its endpoint or key is edited.
    case editProvider
    /// Load Languages, which only website providers offer. RunPod's list is built in.
    case loadLanguages
    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    /// Completes "when you …". Automatic triggers are not user actions.
    fileprivate var action: String? {
        switch self {
        case .transcribe: "transcribe a meeting"
        case .summarize: "generate a summary"
        case .smartSearch: "search with Smart Search"
        case .archive: "choose Archive to Server"
        case .openProvider: "open it in Service Providers"
        case .editProvider: "edit it in Service Providers"
        case .loadLanguages: "choose Load Languages"
        case .afterRecording, .afterTranscription: nil
        }
    }
}

/// A path data can take off this Mac. Capabilities add routes declaratively; a
/// capability that processes data on this Mac (for example, on-device
/// Live Transcription) adds a route with no receivers, so it does not send data to a provider.
struct PrivacyRoute {
    let data: Set<PrivacyDataType>
    let trigger: PrivacyTrigger
    let receivers: [PrivacyReceiver]
}

/// Where a route sends data: a provider through its connection, or a connection itself.
struct PrivacyReceiver: Equatable {
    enum Role { case filedrop, runpod, other }
    let id: UUID
    let name: String
    let endpoint: String
    var role = Role.other

    /// Names the provider and, when different, the connection it sends through.
    init(provider: ServiceProvider, settings: AppSettings) {
        let resolved = settings.resolved(provider)
        id = provider.id
        endpoint = resolved.endpoint
        role = provider.kind == .runpod ? .runpod : .other
        // An LLM provider names the connection it chose; a RunPod or website provider is defined by its
        // connection, so its own name says where data goes.
        if provider.kind.allowsOverrides, !provider.usesCustomEndpoint,
            let connection = settings.connection(for: provider), connection.name != provider.name
        {
            name = "\(provider.name) (\(connection.name))"
        }
        else {
            name = provider.name
        }
    }

    init(connection: ServiceConnection) {
        id = connection.id
        name = connection.name
        endpoint = connection.endpoint
        role = connection.kind == .filedrop ? .filedrop : .other
    }
}

struct PrivacyDestination: Identifiable, Equatable {
    let id: UUID
    let provider: String
    let host: String
    let triggers: [PrivacyTrigger]
    /// Credentials accompany requests rather than being the content sent.
    var authenticates = false
    var text: String {
        "Sent to \(provider) (\(host)) \(authenticates ? "to authenticate " : "")\(Self.phrase(triggers))"
    }

    static func phrase(_ triggers: [PrivacyTrigger]) -> String {
        var parts: [String] = []
        if triggers.contains(.afterRecording) { parts.append("after recording when automatic transcription applies") }
        if triggers.contains(.afterTranscription) {
            parts.append("after a transcript is saved when Automatically Summarize is on")
        }
        let actions = triggers.compactMap(\.action)
        if !actions.isEmpty { parts.append("when you " + join(actions)) }
        return parts.joined(separator: " and ")
    }
    private static func join(_ items: [String]) -> String {
        // A comma keeps an action that contains "or" readable as one item.
        guard items.count > 2 || items.dropLast().contains(where: { $0.contains(" or ") }) else {
            return items.joined(separator: " or ")
        }
        return items.dropLast().joined(separator: ", ") + ", or " + items.last!
    }
}

struct PrivacyRow: Identifiable, Equatable {
    let type: PrivacyDataType
    let destinations: [PrivacyDestination]
    let note: String?
    var id: PrivacyDataType { type }
    var sendsToProvider: Bool { !destinations.isEmpty }
    var storageStatus: String {
        switch type {
        case .credentials: "Stored in Keychain on This Mac"
        case .logs: "Saved on This Mac"
        default: "Saved in Data Folder"
        }
    }
    var storageSymbol: String {
        switch type {
        case .credentials: "key"
        case .logs: "laptopcomputer"
        default: "folder"
        }
    }
}

/// Inputs that decide where data can go. Keep this free of services so the
/// panel can be derived and tested without Keychain or network access.
struct PrivacyContext {
    struct PendingTranscription: Equatable {
        let providerID: UUID
        let uploadProviderID: UUID?
    }
    var settings: AppSettings
    /// The origin of the signed-in Gday Meetings website, if any. Website requests need it.
    var signedInWebsiteOrigin: String?
    /// Unsent transcription attempts resume with their original providers.
    var pendingTranscriptions: [PendingTranscription] = []

    /// Attempts that will upload audio when resumed. Submitted jobs only poll for status.
    static func pending(in meetings: [Meeting]) -> [PendingTranscription] {
        meetings.compactMap(\.transcriptionAttempt)
            .filter { $0.taskID == nil && $0.result == nil && $0.failure == nil && !$0.submissionUncertain }
            .map { PendingTranscription(providerID: $0.providerID, uploadProviderID: $0.uploadProviderID) }
    }
}

/// Derives Settings → Data Privacy from connections and providers. Each rule mirrors the
/// guard that allows the matching request: MeetingIntelligence (summaries),
/// ProviderTranscription (transcription), SearchProviderChoice (Smart Search),
/// ServerArchive (archive), ServiceProvidersView and ProviderModelListPolicy
/// (checks and model lists), and ProviderLanguageSelection (language discovery).
enum DataPrivacy {
    static func routes(_ context: PrivacyContext) -> [PrivacyRoute] {
        let settings = context.settings
        func signedIn(_ endpoint: String) -> Bool {
            guard let origin = context.signedInWebsiteOrigin else { return false }
            return (try? ServiceHTTP.origin(endpoint).absoluteString) == origin
        }
        func receiver(_ provider: ServiceProvider) -> PrivacyReceiver { .init(provider: provider, settings: settings) }
        var routes: [PrivacyRoute] = []

        // Manual transcription can choose any configured provider. Only the
        // default provider can run automatically; pending attempts retain theirs.
        var transcriptions: [(UUID?, UUID?, Bool)] = settings.providers.map {
            ($0.id, nil, settings.autoTranscribe && $0.id == settings.defaultProviders.transcription)
        }
        transcriptions += context.pendingTranscriptions.map { ($0.providerID, $0.uploadProviderID, false) }
        for (id, uploadID, automatic) in transcriptions {
            guard let stored = settings.provider(id), stored.supports(.transcription) else { continue }
            let transcriber = settings.resolved(stored)
            guard transcriber.isEnabled else { continue }
            let triggers: [PrivacyTrigger] = automatic ? [.afterRecording, .transcribe] : [.transcribe]
            switch transcriber.kind {
            case .runpod:
                // RunPod downloads the audio from Filedrop through a temporary link.
                guard (try? ProviderEndpoint.runpod(transcriber.endpoint)) != nil, hasText(transcriber.apiKey),
                    let upload = settings.connection(uploadID ?? transcriber.uploadProviderID),
                    upload.kind == .filedrop, upload.isEnabled, hasText(upload.apiKey),
                    (try? ProviderEndpoint.base(upload.endpoint)) != nil
                else { continue }
                for trigger in triggers {
                    routes.append(
                        .init(
                            data: [.audio], trigger: trigger, receivers: [.init(connection: upload), receiver(stored)]))
                    // RunPod receives the meeting language, not its title.
                    routes.append(.init(data: [.meetingDetails], trigger: trigger, receivers: [receiver(stored)]))
                }
            case .gdayWebsite:
                guard signedIn(transcriber.endpoint) else { continue }
                for trigger in triggers {
                    routes.append(
                        .init(data: [.audio, .meetingDetails], trigger: trigger, receivers: [receiver(stored)]))
                }
            case .appleSpeech, .speakerLabeling, .quickSearch, .smartSearch, .summarization:
                continue
            }
        }

        // Summaries send meeting context and Summary Prompt; existing summaries and to-dos are not included.
        if let stored = settings.provider(settings.defaultProviders.summarization), stored.kind == .summarization,
            stored.supports(.summarization), settings.connectionIssue(for: stored) == nil
        {
            let summarizer = settings.resolved(stored)
            if summarizer.isEnabled, hasText(summarizer.model), (try? ProviderEndpoint.base(summarizer.endpoint)) != nil
            {
                let data: Set<PrivacyDataType> = [.meetingDetails, .notes, .transcripts, .peopleAndTags, .settings]
                routes.append(.init(data: data, trigger: .summarize, receivers: [receiver(stored)]))
                if settings.autoSummarize {
                    routes.append(.init(data: data, trigger: .afterTranscription, receivers: [receiver(stored)]))
                }
            }
        }

        // Smart Search sends the query, People names, and the passages it reads.
        if let configuration = settings.smartSearchConfiguration(),
            let stored = settings.provider(configuration.providerID)
        {
            routes.append(
                .init(
                    data: [.meetingDetails, .notes, .transcripts, .summaries, .peopleAndTags], trigger: .smartSearch,
                    receivers: [receiver(stored)]))
        }

        for website in settings.providers where website.kind == .gdayWebsite {
            let resolved = settings.resolved(website)
            // Archive to Server needs only an enabled, signed-in website; no capability gates it.
            guard resolved.isEnabled, signedIn(resolved.endpoint) else { continue }
            routes.append(
                .init(
                    data: [.audio, .meetingDetails, .notes, .transcripts, .summaries, .todos, .peopleAndTags],
                    trigger: .archive, receivers: [receiver(website)]))
        }

        // Credentials go with every request above, and with free checks and model lists
        // when an enabled connection's pane opens. Disabled connections are contacted only
        // to list models while their endpoint or key is edited.
        var credentialRoutes: [PrivacyRoute] = []
        for connection in settings.connections {
            guard (try? ProviderEndpoint.base(connection.endpoint)) != nil,
                connection.kind == .gdayWebsite ? signedIn(connection.endpoint) : hasText(connection.apiKey)
            else { continue }
            let users = Set(settings.providers(using: connection.id).map(\.id))
            var triggers = Set(
                routes.filter { route in
                    route.receivers.contains { users.contains($0.id) || $0.id == connection.id }
                }.map(\.trigger))
            if connection.isEnabled {
                triggers.insert(.openProvider)
                let websiteLanguages = settings.providers.contains {
                    users.contains($0.id) && $0.kind == .gdayWebsite && $0.supports(.transcription)
                }
                if websiteLanguages { triggers.insert(.loadLanguages) }
            }
            else if connection.kind == .openAICompatible {
                triggers.insert(.editProvider)
            }
            credentialRoutes += triggers.sorted().map {
                .init(data: [.credentials], trigger: $0, receivers: [.init(connection: connection)])
            }
        }
        for provider in settings.providers where provider.usesCustomEndpoint && hasText(provider.apiKey) {
            guard (try? ProviderEndpoint.base(provider.endpoint)) != nil else { continue }
            var triggers = Set(routes.filter { $0.receivers.contains { $0.id == provider.id } }.map(\.trigger))
            if provider.isEnabled { triggers.insert(.openProvider) }
            credentialRoutes += triggers.sorted().map {
                .init(data: [.credentials], trigger: $0, receivers: [receiver(provider)])
            }
        }
        return routes + credentialRoutes
    }

    static func rows(_ context: PrivacyContext) -> [PrivacyRow] {
        let routes = routes(context)
        return PrivacyDataType.allCases.map { type in
            var order: [UUID] = []
            var receivers: [UUID: (provider: PrivacyReceiver, triggers: Set<PrivacyTrigger>)] = [:]
            for route in routes where route.data.contains(type) {
                for receiver in route.receivers {
                    if receivers[receiver.id] == nil {
                        order.append(receiver.id)
                        receivers[receiver.id] = (receiver, [])
                    }
                    receivers[receiver.id]?.triggers.insert(route.trigger)
                }
            }
            let destinations = order.compactMap { id -> PrivacyDestination? in
                guard let entry = receivers[id] else { return nil }
                return PrivacyDestination(
                    id: id, provider: entry.provider.name, host: host(entry.provider.endpoint),
                    triggers: entry.triggers.sorted(), authenticates: type == .credentials)
            }
            return PrivacyRow(type: type, destinations: destinations, note: note(type, destinations, context))
        }
    }

    private static func note(_ type: PrivacyDataType, _ destinations: [PrivacyDestination], _ context: PrivacyContext)
        -> String?
    {
        let ids = Set(destinations.map(\.id))
        let filedrop = context.settings.connections.contains { ids.contains($0.id) && $0.kind == .filedrop }
        let runpod = context.settings.providers.contains { ids.contains($0.id) && $0.kind == .runpod }
        switch type {
        case .audio where filedrop:
            return "Anyone with the Filedrop link can download the audio until the link expires."
        case .meetingDetails where runpod:
            return "RunPod receives only the meeting language."
        case .settings where !destinations.isEmpty:
            return "Only the Summary Prompt is sent."
        default:
            return nil
        }
    }

    /// Host and nondefault port, without path, query, or credentials.
    static func host(_ endpoint: String) -> String {
        guard let url = URL(string: endpoint.trimmingCharacters(in: .whitespacesAndNewlines)), let host = url.host
        else { return "no address" }
        return host + (url.port.map { ":\($0)" } ?? "")
    }

    private static func hasText(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
