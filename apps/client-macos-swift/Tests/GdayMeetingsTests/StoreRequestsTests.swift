import Foundation
import Testing

@testable import GdayMeetings

/// Store Requests on connections and providers: storage, resolution, and the `store` value each
/// request sends. Only OpenAI endpoints receive the setting.
struct StoreRequestsTests {
    static let openAI = "https://api.openai.com/v1"
    static let otherHost = "https://openrouter.example.com/api/v1"

    static func llmConnection(endpoint: String = openAI, stores: Bool = false) -> ServiceConnection {
        var connection = ReasoningEffortTests.llmConnection()
        connection.endpoint = endpoint
        connection.storesRequests = stores
        return connection
    }

    // MARK: Storage

    @Test func offIsTheDefaultAndIsNotWritten() throws {
        #expect(ServiceConnection(kind: .openAICompatible).storesRequests == false)
        let (off, offJSON) = try ReasoningEffortTests.roundTrip(Self.llmConnection())
        #expect(off.storesRequests == false)
        #expect(offJSON["storeRequests"] == nil)
        let (on, onJSON) = try ReasoningEffortTests.roundTrip(Self.llmConnection(stores: true))
        #expect(on.storesRequests)
        #expect(onJSON["storeRequests"] as? Bool == true)

        var provider = ServiceProvider(kind: .summarization)
        #expect(provider.storesRequests == nil)
        let (inherit, inheritJSON) = try ReasoningEffortTests.roundTrip(provider)
        #expect(inherit.storesRequests == nil)
        #expect((inheritJSON["connection"] as? [String: Any])?["storeRequests"] == nil)
        for value in [true, false] {
            provider.storesRequests = value
            let (chosen, chosenJSON) = try ReasoningEffortTests.roundTrip(provider)
            #expect(chosen.storesRequests == value)
            #expect((chosenJSON["connection"] as? [String: Any])?["storeRequests"] as? Bool == value)
        }
    }

    @Test func olderSettingsReadAsOffAndInherit() throws {
        let id = UUID().uuidString
        let connection = """
            {"id":"\(id)","kind":"openAICompatible","name":"Synthetic","isEnabled":true,
            "endpoint":"https://api.openai.com/v1","model":"gpt-6-luna"}
            """
        #expect(try JSONDecoder().decode(ServiceConnection.self, from: Data(connection.utf8)).storesRequests == false)
        let provider = """
            {"id":"\(id)","key":"smart-search","kind":"smartSearch","name":"Smart Search","isEnabled":true,
            "capabilities":["search"],"connection":{"connectionID":null},"settings":{}}
            """
        #expect(try JSONDecoder().decode(ServiceProvider.self, from: Data(provider.utf8)).storesRequests == nil)
    }

    @Test func workerConnectionsAndProvidersNeverStoreTheSetting() throws {
        var connection = ServiceConnection(kind: .runpod)
        connection.storesRequests = true
        #expect(try ReasoningEffortTests.roundTrip(connection).1["storeRequests"] == nil)
        var provider = ServiceProvider(kind: .runpod)
        provider.storesRequests = true
        let (decoded, json) = try ReasoningEffortTests.roundTrip(provider)
        #expect(decoded.storesRequests == nil)
        #expect((json["connection"] as? [String: Any])?["storeRequests"] == nil)
    }

    // MARK: Resolution

    @Test func providerChoiceWinsElseTheConnectionsElseOff() {
        func resolved(connection: Bool, provider: Bool?) -> Bool? {
            var value = ServiceProvider(kind: .summarization)
            value.storesRequests = provider
            return ReasoningEffortTests.settings(connection: Self.llmConnection(stores: connection), provider: value)
                .resolved(value).storesRequests
        }
        #expect(resolved(connection: false, provider: nil) == false)
        #expect(resolved(connection: true, provider: nil) == true)
        #expect(resolved(connection: false, provider: true) == true)
        #expect(resolved(connection: true, provider: false) == false)
    }

    @Test func smartSearchConfigurationCarriesTheResolvedValue() throws {
        var provider = ServiceProvider(kind: .smartSearch)
        let inherit = ReasoningEffortTests.settings(connection: Self.llmConnection(stores: true), provider: provider)
        #expect(try #require(inherit.smartSearchConfiguration()).storesRequests)
        provider.storesRequests = false
        let off = ReasoningEffortTests.settings(connection: Self.llmConnection(stores: true), provider: provider)
        #expect(try #require(off.smartSearchConfiguration()).storesRequests == false)
    }

    // MARK: Requests

    @Test func onlyOpenAIHostsCount() {
        #expect(ProviderEndpoint.isOpenAI("https://api.openai.com/v1"))
        #expect(ProviderEndpoint.isOpenAI(" https://API.OpenAI.com/v1/responses "))
        #expect(!ProviderEndpoint.isOpenAI("https://openrouter.ai/api/v1"))
        #expect(!ProviderEndpoint.isOpenAI("https://notopenai.com/v1"))
        #expect(!ProviderEndpoint.isOpenAI("http://localhost:11434/v1"))
        #expect(!ProviderEndpoint.isOpenAI(""))
    }

    static func agent(endpoint: String, stores: Bool) -> OpenAIAgentModelClient {
        OpenAIAgentModelClient(
            connection: AgentConnection(
                providerID: UUID(), name: "Synthetic AI", endpoint: endpoint, apiKey: "test-key", model: "gpt-6-luna",
                storesRequests: stores))
    }

    @Test func openAIReceivesTheResolvedValueOnBothAPIs() {
        let request = AgentResponsesTests.request()
        for stores in [true, false] {
            let client = Self.agent(endpoint: Self.openAI, stores: stores)
            #expect(client.responsesBody(request)["store"] as? Bool == stores)
            #expect(client.body(request)["store"] as? Bool == stores)
        }
    }

    @Test func otherHostsGetFalseOnResponsesAndNothingOnChat() {
        // OpenRouter's Responses API accepts only `store: false`; its Chat Completions has no `store`.
        let client = Self.agent(endpoint: Self.otherHost, stores: true)
        let request = AgentResponsesTests.request()
        #expect(client.responsesBody(request)["store"] as? Bool == false)
        #expect(client.body(request)["store"] == nil)
    }

    @Test func providerConnectionCarriesTheSetting() {
        var provider = ServiceProvider(kind: .smartSearch)
        provider.endpoint = Self.openAI
        provider.storesRequests = true
        #expect(AgentConnection(provider: provider).responsesStore)
        provider.storesRequests = nil
        #expect(!AgentConnection(provider: provider).responsesStore)
    }

    @Test func summarizationSendsStoreOnlyToOpenAI() throws {
        let messages = [LLMMessage(role: "user", content: "Synthetic transcript.")]
        func store(_ endpoint: String, _ stores: Bool) throws -> Any? {
            LLMService.body(
                endpoint: try #require(URL(string: endpoint + "/chat/completions")), model: "gpt-6-luna",
                reasoningEffort: nil, storesRequests: stores, messages: messages, stream: true)["store"]
        }
        #expect(try store(Self.openAI, true) as? Bool == true)
        #expect(try store(Self.openAI, false) as? Bool == false)
        #expect(try store(Self.otherHost, true) == nil)
    }

    @Test @MainActor func savedOnSettingNeverReachesAnotherHost() async throws {
        // A local server stands in for a non-OpenAI host; both summary transports leave `store` out.
        let server = try HTTPFixture { _ in
            .init(body: #"{"choices":[{"message":{"content":"Summary"},"finish_reason":"stop"}]}"#)
        }
        try await server.start()
        defer { server.stop() }
        var provider = ServiceProvider(kind: .summarization)
        provider.storesRequests = true
        let settings = ReasoningEffortTests.settings(
            connection: Self.llmConnection(endpoint: server.origin + "/v1", stores: true), provider: provider)
        let resolved = settings.resolved(provider)
        #expect(resolved.storesRequests == true)
        let messages = [LLMMessage(role: "user", content: "Synthetic transcript.")]
        _ = try await OpenAISummaryProvider(provider: resolved).complete(messages: messages)
        _ = try await OpenAISummaryProvider(provider: resolved).complete(messages: messages, onPartial: { _ in })
        #expect(server.requests.count == 2)
        for request in server.requests {
            let json = try #require(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
            #expect(json["store"] == nil)
        }
    }

    @Test func apiCheckNeverStores() async throws {
        // The API check sends a fixed word; it never asks the provider to keep it, whatever the setting.
        let sent = SentRequests()
        _ = await ModelAPIProbe.detect(
            targetID: UUID(), name: "Synthetic AI", endpoint: Self.openAI, apiKey: "test-key", model: "gpt-6-luna"
        ) { request, _ in
            sent.append(request)
            let response = HTTPURLResponse(
                url: try #require(request.url), statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data("{}".utf8), response)
        }
        let body = try #require(sent.first?.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["store"] as? Bool == false)
    }
}

/// Requests captured by a test transport, across the `@Sendable` boundary.
private final class SentRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []
    var first: URLRequest? { lock.withLock { requests.first } }
    func append(_ request: URLRequest) { lock.withLock { requests.append(request) } }
}
