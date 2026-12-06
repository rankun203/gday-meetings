import Foundation
import Testing

@testable import GdayMeetings

/// Incomplete connections and providers stay saved for later, and nothing uses them until complete.
@MainActor struct ProviderValidityTests {
    private static func llm(name: String, key: String = "fixture-key", model: String = "model-a") -> ServiceConnection {
        var connection = ServiceConnection(kind: .openAICompatible)
        connection.name = name
        connection.endpoint = "https://llm.example.invalid/v1"
        connection.apiKey = key
        connection.model = model
        return connection
    }

    @Test func connectionsNameWhatTheyStillNeed() {
        #expect(Self.llm(name: "A").missingRequirement == nil)
        #expect(Self.llm(name: "A", key: " ").missingRequirement == "Enter the API key.")
        var noEndpoint = Self.llm(name: "A")
        noEndpoint.endpoint = ""
        #expect(noEndpoint.missingRequirement == "Enter the endpoint URL.")
        var website = ServiceConnection(kind: .gdayWebsite)
        website.endpoint = "https://meetings.example.invalid"
        #expect(website.missingRequirement == nil)  // The website signs in instead of using a key.
    }

    @Test func automaticSkipsIncompleteConnectionsAndKeepsThem() throws {
        var settings = AppSettings()
        let draft = Self.llm(name: "Unfinished", key: "")
        let ready = Self.llm(name: "Ready")
        settings.connections = [draft, ready]
        let summarization = try #require(settings.providers.first { $0.kind == .summarization })
        #expect(summarization.connectionID == nil)
        #expect(settings.connection(for: summarization)?.id == ready.id)
        #expect(settings.connectionIssue(for: summarization) == nil)
        #expect(settings.connections.map(\.id) == [draft.id, ready.id])
    }

    @Test func automaticSkipsAConnectionWithoutTheModelTheProviderNeeds() throws {
        var settings = AppSettings()
        let noModel = Self.llm(name: "No Model", model: "")
        let ready = Self.llm(name: "Ready")
        settings.connections = [noModel, ready]
        let smart = try #require(settings.providers.first { $0.kind == .smartSearch })
        #expect(settings.connection(for: smart)?.id == ready.id)
        #expect(settings.smartSearchConfiguration()?.model == "model-a")
        // A provider with its own model can use the first complete connection.
        var own = smart
        own.model = "model-own"
        #expect(settings.connection(for: own)?.id == noModel.id)
    }

    @Test func incompleteConnectionIsNotUsedAnywhere() throws {
        var settings = AppSettings()
        settings.connections = [Self.llm(name: "Unfinished", key: "")]
        let summarization = try #require(settings.providers.first { $0.kind == .summarization })
        #expect(settings.connectionIssue(for: summarization) == "Unfinished: Enter the API key.")
        #expect(!ProviderConfigurationEligibility.canSelect(summarization, for: .summarization, settings: settings))
        #expect(settings.smartSearchConfiguration() == nil)
        #expect(settings.searchChoice(for: settings.providers.first { $0.kind == .smartSearch }?.id) == .smart)
    }

    @Test func customEndpointNeedsAKeyAndModel() throws {
        var settings = AppSettings()
        var provider = try #require(settings.providers.first { $0.kind == .summarization })
        provider.endpoint = "https://custom.example.invalid/v1"
        provider.model = "model-b"
        settings.providers = settings.providers.map { $0.id == provider.id ? provider : $0 }
        #expect(settings.connectionIssue(for: provider) == "Enter the API key for the custom endpoint.")
        provider.apiKey = "fixture-key"
        #expect(settings.connectionIssue(for: provider) == nil)
        // A model server on this Mac may accept requests without a key.
        provider.apiKey = ""
        provider.endpoint = "http://127.0.0.1:11434/v1"
        #expect(settings.connectionIssue(for: provider) == nil)
        var local = Self.llm(name: "Local", key: "")
        local.endpoint = "http://localhost:11434/v1"
        #expect(local.missingRequirement == nil)
    }

    @Test func incompleteWorkerCannotTranscribe() throws {
        let store = MeetingStore(
            dataDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        var worker = ServiceProvider(kind: .runpod)
        worker.endpoint = "https://api.runpod.example.invalid/v2/worker"
        worker.enabledCapabilities = [.transcription]
        store.settings.addConnected(worker)
        store.settings.defaultProviders.transcription = worker.id
        let meeting = Meeting(title: "Synthetic meeting")
        #expect(throws: (any Error).self) { try store.transcriptionProvider(for: meeting) }
        #expect(store.settings.connectionIssue(for: worker) == "RunPod: Enter the API key.")
    }

    @Test func summarizationIsBuiltInAndRestored() throws {
        #expect(!ServiceProviderKind.summarization.isRemovable)
        let settings = try AppSettings.decoding("{}")
        #expect(settings.providers.filter { $0.kind == .summarization }.map(\.key) == ["summarization"])
    }
}

/// The API each model answers on is detected once, saved per connection, and corrected at run time.
struct ModelAPITests {
    private static func probe(status: Int, body: String = "") async -> ModelAPI? {
        await ModelAPIProbe.detect(
            targetID: UUID(), name: "Example", endpoint: "https://llm.example.invalid/v1", apiKey: "fixture-key",
            model: "model-a"
        ) { request, _ in
            #expect(request.url?.path == "/v1/responses")
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (Data(body.utf8), response)
        }
    }

    @Test func probeReadsTheResponsesAnswer() async {
        #expect(await Self.probe(status: 200) == .responses)
        #expect(await Self.probe(status: 404, body: "Not Found") == .chatCompletions)
        // A rejected key or a server error says nothing about the API.
        #expect(await Self.probe(status: 401, body: "Invalid API key") == nil)
        #expect(await Self.probe(status: 500) == nil)
    }

    @Test func savedAPIKeepsImageSupportAndSurvivesEncoding() throws {
        var connection = ServiceConnection(kind: .openAICompatible)
        connection.setImageSupport(true, endpoint: "https://e.invalid/v1", model: "m")
        let checked = Date(timeIntervalSince1970: 1_000)
        connection.setAPI(.chatCompletions, endpoint: "https://e.invalid/v1", model: "m", checkedAt: checked)
        let decoded = try JSONDecoder().decode(ServiceConnection.self, from: JSONEncoder().encode(connection))
        #expect(decoded.modelFacts == connection.modelFacts)
        #expect(decoded.imageSupport(endpoint: "https://e.invalid/v1", model: "m") == true)
        #expect(decoded.api(endpoint: "https://e.invalid/v1", model: "m") == .chatCompletions)
        #expect(decoded.modelFacts.first?.apiCheckedAt == checked)
    }

    @MainActor @Test func savingAnAPIKeepsReadinessResults() {
        var settings = AppSettings()
        var connection = ServiceConnection(kind: .openAICompatible)
        connection.endpoint = "https://e.invalid/v1"
        settings.connections = [connection]
        let before = ProviderHealthStore.Configuration(settings)
        settings.connections[0].setAPI(.responses, endpoint: "https://e.invalid/v1", model: "m")
        #expect(ProviderHealthStore.Configuration(settings) == before)
        settings.connections[0].setImageSupport(true, endpoint: "https://e.invalid/v1", model: "m")
        #expect(ProviderHealthStore.Configuration(settings) != before)
    }

    @Test func memoryStartsWithTheSavedAPIAndReportsCorrections() {
        let memory = AgentAPIMemory()
        let key = "https://e.invalid/v1|m"
        let reports = Reports()
        memory.onAPIChange { reports.append($0, $1) }
        memory.seed([key: .chatCompletions])
        #expect(memory.choice(for: key) == .chatCompletions)
        memory.remember(.chatCompletions, for: key)
        #expect(reports.values.isEmpty)
        memory.remember(.responses(reasoning: false), for: key)
        #expect(reports.values.map(\.1) == [.responses])
        // A matching seed keeps what this session learned.
        memory.seed([key: .responses])
        #expect(memory.choice(for: key) == .responses(reasoning: false))
    }

    @Test func settingsKeyDetectedAPIsLikeTheAgentClient() throws {
        var settings = AppSettings()
        var connection = ServiceConnection(kind: .openAICompatible)
        connection.endpoint = "https://e.invalid/v1"
        connection.model = "m"
        connection.setAPI(.chatCompletions, endpoint: "https://e.invalid/v1", model: "m")
        settings.connections = [connection]
        let client = OpenAIAgentModelClient(
            connection: AgentConnection(
                providerID: UUID(), name: "Example",
                endpoint: try ProviderEndpoint.base("https://e.invalid/v1")
                    .absoluteString, apiKey: "", model: "m"))
        #expect(settings.detectedModelAPIs == [client.memoryKey: .chatCompletions])
        #expect(settings.modelAPITarget(memoryKey: client.memoryKey)?.connectionID == connection.id)
    }

    private final class Reports: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [(String, ModelAPI)] = []
        var values: [(String, ModelAPI)] { lock.withLock { stored } }
        func append(_ key: String, _ api: ModelAPI) { lock.withLock { stored.append((key, api)) } }
    }
}
