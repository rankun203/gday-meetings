import Foundation
import Testing

@testable import GdayMeetings

/// Reasoning Effort on connections and providers: storage, resolution and the requests it shapes.
struct ReasoningEffortTests {
    static func llmConnection(effort: ReasoningEffort? = nil) -> ServiceConnection {
        var connection = ServiceConnection(kind: .openAICompatible)
        connection.endpoint = "https://ai.example.com/v1"
        connection.apiKey = "test-key"
        connection.model = "gpt-6-luna"
        connection.reasoningEffort = effort
        return connection
    }

    static func settings(connection: ServiceConnection, provider: ServiceProvider) -> AppSettings {
        var settings = AppSettings()
        settings.connections = [connection]
        settings.providers.removeAll { $0.kind == provider.kind }
        settings.providers.append(provider)
        return settings
    }

    static func roundTrip<T: Codable>(_ value: T) throws -> (T, [String: Any]) {
        let data = try JSONEncoder().encode(value)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        return (try JSONDecoder().decode(T.self, from: data), object)
    }

    // MARK: Storage

    @Test func automaticIsNotWrittenAndAChoiceRoundTrips() throws {
        let (automatic, automaticJSON) = try Self.roundTrip(Self.llmConnection())
        #expect(automatic.reasoningEffort == nil)
        #expect(automaticJSON["reasoningEffort"] == nil)

        let (chosen, chosenJSON) = try Self.roundTrip(Self.llmConnection(effort: .extraHigh))
        #expect(chosen.reasoningEffort == .extraHigh)
        #expect(chosenJSON["reasoningEffort"] as? String == "xhigh")

        var provider = ServiceProvider(kind: .smartSearch)
        let (plain, plainJSON) = try Self.roundTrip(provider)
        #expect(plain.reasoningEffort == nil)
        #expect((plainJSON["connection"] as? [String: Any])?["reasoningEffort"] == nil)
        provider.reasoningEffort = .high
        let (overridden, overriddenJSON) = try Self.roundTrip(provider)
        #expect(overridden.reasoningEffort == .high)
        #expect((overriddenJSON["connection"] as? [String: Any])?["reasoningEffort"] as? String == "high")
    }

    @Test func olderAndUnknownValuesReadAsAutomatic() throws {
        // Settings saved before this field, and a value from a newer version, both read as Automatic.
        let id = UUID().uuidString
        for extra in ["", #","reasoningEffort":"ultra""#] {
            let json = """
                {"id":"\(id)","kind":"openAICompatible","name":"Synthetic","isEnabled":true,
                "endpoint":"https://ai.example.com/v1","model":"gpt-6-luna"\(extra)}
                """
            let connection = try JSONDecoder().decode(ServiceConnection.self, from: Data(json.utf8))
            #expect(connection.reasoningEffort == nil)
            #expect(connection.model == "gpt-6-luna")
        }
        let provider = """
            {"id":"\(id)","key":"smart-search","kind":"smartSearch","name":"Smart Search","isEnabled":true,
            "capabilities":["search"],"connection":{"connectionID":null,"reasoningEffort":"ultra"},"settings":{}}
            """
        #expect(try JSONDecoder().decode(ServiceProvider.self, from: Data(provider.utf8)).reasoningEffort == nil)
    }

    @Test func workerConnectionsAndProvidersNeverStoreAnEffort() throws {
        var connection = ServiceConnection(kind: .runpod)
        connection.reasoningEffort = .high
        #expect(try Self.roundTrip(connection).1["reasoningEffort"] == nil)
        var provider = ServiceProvider(kind: .runpod)
        provider.reasoningEffort = .high
        let (decoded, json) = try Self.roundTrip(provider)
        #expect(decoded.reasoningEffort == nil)
        #expect((json["connection"] as? [String: Any])?["reasoningEffort"] == nil)
    }

    // MARK: Resolution

    @Test func providerChoiceWinsThenConnectionThenAutomatic() {
        var provider = ServiceProvider(kind: .summarization)
        #expect(
            Self.settings(connection: Self.llmConnection(), provider: provider).resolved(provider).reasoningEffort
                == nil)
        #expect(
            Self.settings(connection: Self.llmConnection(effort: .medium), provider: provider).resolved(provider)
                .reasoningEffort == .medium)
        provider.reasoningEffort = .off
        #expect(
            Self.settings(connection: Self.llmConnection(effort: .medium), provider: provider).resolved(provider)
                .reasoningEffort == .off)
        // The effort override is independent of the model: the connection's model at the provider's effort.
        let resolved = Self.settings(connection: Self.llmConnection(), provider: provider).resolved(provider)
        #expect(resolved.model == "gpt-6-luna")
        #expect(resolved.reasoningEffort == .off)
    }

    @Test func smartSearchConfigurationCarriesTheResolvedEffort() throws {
        var provider = ServiceProvider(kind: .smartSearch)
        let settings = Self.settings(connection: Self.llmConnection(effort: .low), provider: provider)
        #expect(try #require(settings.smartSearchConfiguration()).reasoningEffort == .low)
        provider.reasoningEffort = .high
        let overridden = Self.settings(connection: Self.llmConnection(effort: .low), provider: provider)
        #expect(try #require(overridden.smartSearchConfiguration()).reasoningEffort == .high)
    }

    // MARK: Requests

    static func connection(selected: ReasoningEffort?, task: String? = "low", model: String = "gpt-6-luna")
        -> AgentConnection
    {
        AgentConnection(
            providerID: UUID(), name: "Synthetic AI", endpoint: "https://ai.example.com/v1", apiKey: "test-key",
            model: model, reasoningEffort: task, selectedReasoningEffort: selected)
    }

    @Test func responsesBodySendsTheChosenEffortElseTheTasks() {
        let request = AgentResponsesTests.request()
        func effort(_ connection: AgentConnection) -> String? {
            let body = OpenAIAgentModelClient(connection: connection).responsesBody(request)
            return (body["reasoning"] as? [String: Any])?["effort"] as? String
        }
        #expect(effort(Self.connection(selected: nil)) == "low")
        #expect(effort(Self.connection(selected: .high)) == "high")
        #expect(effort(Self.connection(selected: .off)) == "none")
        // The evaluation harness sets the task effort directly; with no choice in settings it applies.
        #expect(effort(Self.connection(selected: nil, task: "medium")) == "medium")
        #expect(effort(Self.connection(selected: nil, task: nil)) == nil)
    }

    @Test func chatBodyKeepsTheToolsRuleUnlessAnEffortIsChosen() {
        let request = AgentResponsesTests.request()
        func effort(_ connection: AgentConnection) -> String? {
            OpenAIAgentModelClient(connection: connection).body(request)["reasoning_effort"] as? String
        }
        #expect(effort(Self.connection(selected: nil)) == "none")
        #expect(effort(Self.connection(selected: nil, model: "synthetic-mini")) == nil)
        #expect(effort(Self.connection(selected: .medium)) == "medium")
        #expect(effort(Self.connection(selected: .low, model: "synthetic-mini")) == "low")
    }

    @Test func chosenEffortIsNeverDroppedSilently() async throws {
        // A model that rejects reasoning settings: Automatic retries without them (see
        // AgentResponsesTests), while a chosen effort fails with a message that names it.
        let memory = AgentAPIMemory()
        let transport = MockAgentTransport([
            .init(
                status: 400, mimeType: "application/json",
                body: #"{"error":{"message":"Unsupported value: 'reasoning.effort' does not support 'xhigh'."}}"#)
        ])
        let client = OpenAIAgentModelClient(
            connection: Self.connection(selected: .extraHigh), transport: transport, memory: memory)
        let error = await #expect(throws: ServiceError.self) {
            _ = try await client.respond(AgentResponsesTests.request())
        }
        #expect(error?.message.contains("Reasoning Effort Extra High") == true)
        #expect(transport.paths == ["/v1/responses"])

        // A model remembered as rejecting reasoning still receives a chosen effort.
        let remembered = AgentAPIMemory()
        let retry = MockAgentTransport([.init(body: AgentResponsesTests.responsesStream)])
        let chosen = OpenAIAgentModelClient(
            connection: Self.connection(selected: .medium), transport: retry, memory: remembered)
        remembered.remember(.responses(reasoning: false), for: chosen.memoryKey)
        _ = try await chosen.respond(AgentResponsesTests.request())
        #expect((retry.body(0)["reasoning"] as? [String: Any])?["effort"] as? String == "medium")
    }

    @Test func chosenEffortRejectionIsNamedOnChatCompletionsToo() async throws {
        let rejection = #"{"error":{"message":"Unsupported value: 'reasoning_effort' does not support 'xhigh'."}}"#
        func client(_ transport: MockAgentTransport) -> OpenAIAgentModelClient {
            OpenAIAgentModelClient(
                connection: AgentConnection(
                    providerID: UUID(), name: "Synthetic AI", endpoint: "https://ai.example.com/v1/chat/completions",
                    apiKey: "test-key", model: "gpt-6-luna", selectedReasoningEffort: .extraHigh),
                transport: transport, memory: AgentAPIMemory())
        }
        // Without tools, as in the JSON fallback, the rejection names the setting.
        var plain = AgentResponsesTests.request()
        plain.tools = []
        let error = await #expect(throws: ServiceError.self) {
            _ = try await client(
                MockAgentTransport([.init(status: 400, mimeType: "application/json", body: rejection)])
            ).respond(plain)
        }
        #expect(error?.message.contains("Reasoning Effort Extra High") == true)
        // A rejection of the tools keeps its own handling, which leads to the JSON fallback.
        let tools = #"{"error":{"message":"Function tools are not supported with reasoning effort xhigh."}}"#
        await #expect(throws: AgentModelError.self) {
            _ = try await client(MockAgentTransport([.init(status: 400, mimeType: "application/json", body: tools)]))
                .respond(AgentResponsesTests.request())
        }
    }

    @Test func usageNamesTheEffortTheRequestSent() async throws {
        let transport = MockAgentTransport([.init(body: AgentResponsesTests.responsesStream)])
        let client = OpenAIAgentModelClient(
            connection: Self.connection(selected: .high), transport: transport, memory: AgentAPIMemory())
        let usage = try #require(try await client.respond(AgentResponsesTests.request()).usage)
        #expect(usage.reasoningEffort == "high")
        #expect(usage.summaryText(locale: Locale(identifier: "en_US")).hasPrefix("gpt-6-luna · high effort · "))
        #expect(AgentUsage(reasoningEffort: "none").effortText == "reasoning off")
        #expect(AgentUsage().effortText == nil)
        // A run's total keeps the latest effort reported.
        #expect((AgentUsage(reasoningEffort: "low") + AgentUsage()).reasoningEffort == "low")
    }

    static let endpoint = URL(string: "https://ai.example.com/v1/chat/completions")!

    @Test func summarizationSendsAnEffortOnlyWhenChosen() {
        let messages = [LLMMessage(role: "user", content: "Synthetic transcript.")]
        #expect(
            LLMService.body(
                endpoint: Self.endpoint, model: "gpt-6-luna", reasoningEffort: nil, messages: messages, stream: true)[
                    "reasoning_effort"] == nil)
        #expect(
            LLMService.body(
                endpoint: Self.endpoint, model: "gpt-6-luna", reasoningEffort: .high, messages: messages, stream: false)[
                    "reasoning_effort"] as? String == "high")
    }
}
