import Foundation
import Testing

@testable import GdayMeetings

/// Scripted HTTP responses for the agent model client, recording each request.
final class MockAgentTransport: AgentHTTPTransport, @unchecked Sendable {
    struct Response {
        var status = 200
        var mimeType = "text/event-stream"
        var body: String
        var retryAfter: Duration? = nil
    }
    private let lock = NSLock()
    private var responses: [Response]
    private(set) var requests: [URLRequest] = []

    init(_ responses: [Response]) { self.responses = responses }

    var paths: [String] { lock.withLock { requests.map { $0.url?.path ?? "" } } }

    func body(_ index: Int) -> [String: Any] {
        let request = lock.withLock { requests[index] }
        return (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]) ?? [:]
    }

    func exchange<T>(
        _ request: URLRequest, trace: NetworkTrace,
        consume: (AgentHTTPHead, AgentBytes) async throws -> (value: T, receivedBytes: Int)
    ) async throws -> T {
        let response: Response = try lock.withLock {
            requests.append(request)
            guard !responses.isEmpty else { throw URLError(.badServerResponse) }
            return responses.removeFirst()
        }
        let head = AgentHTTPHead(status: response.status, mimeType: response.mimeType, retryAfter: response.retryAfter)
        return try await consume(head, AgentBytes(Data(response.body.utf8))).value
    }
}

struct AgentResponsesTests {
    static func connection(api: AgentAPIPreference = .automatic, model: String = "gpt-6-luna") -> AgentConnection {
        AgentConnection(
            providerID: UUID(), name: "Synthetic AI", endpoint: "https://ai.example.com/v1", apiKey: "test-key",
            model: model, reasoningEffort: "low", api: api)
    }

    static func request(onArguments: (@Sendable (Int, String, String) -> Void)? = nil) -> AgentModelRequest {
        AgentModelRequest(
            messages: [
                AgentMessage(role: .system, content: "Synthetic rules."),
                AgentMessage(role: .user, content: "Find the sample."),
                AgentMessage(
                    role: .assistant, content: "",
                    toolCalls: [AgentToolCall(id: "call_1", name: "search", arguments: #"{"query":"sample"}"#)],
                    reasoning: [["type": "reasoning", "id": "rs_1", "summary": [], "encrypted_content": "opaque"]]),
                AgentMessage(role: .tool, content: "p1. meetings/a/notes.md", toolCallID: "call_1"),
            ],
            tools: [
                AgentToolSpec(
                    name: "finish", description: "Answer.",
                    parameters: AgentSchema.object(["answer": AgentSchema.string("Answer.")]))
            ],
            maxOutputTokens: 900, bodies: [], purpose: "Test", onToolArguments: onArguments)
    }

    static func sse(_ events: [String]) -> String { events.map { "data: \($0)\n\n" }.joined() }

    static let responsesStream = sse([
        #"{"type":"response.created","response":{"id":"resp_1"}}"#,
        #"{"type":"response.output_item.done","output_index":0,"item":{"type":"reasoning","id":"rs_2","summary":[],"encrypted_content":"next"}}"#,
        #"{"type":"response.output_item.added","output_index":1,"item":{"type":"function_call","id":"fc_1","call_id":"call_2","name":"finish","arguments":""}}"#,
        #"{"type":"response.function_call_arguments.delta","output_index":1,"delta":"{\"answer\":"}"#,
        #"{"type":"response.function_call_arguments.delta","output_index":1,"delta":"\"Friday\"}"}"#,
        #"{"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":1200,"output_tokens":40,"input_tokens_details":{"cached_tokens":1024}},"output":[{"type":"reasoning","id":"rs_2","summary":[],"encrypted_content":"next"},{"type":"function_call","id":"fc_1","call_id":"call_2","name":"finish","arguments":"{\"answer\":\"Friday\"}"}]}}"#,
    ])

    static let chatStream = sse([
        #"{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_c","function":{"name":"finish","arguments":"{\"answer\":\"x\"}"}}]}}]}"#,
        #"{"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}"#,
        "[DONE]",
    ])

    @Test func responsesRequestIsStatelessAndCarriesReasoning() async throws {
        let transport = MockAgentTransport([.init(body: Self.responsesStream)])
        let client = OpenAIAgentModelClient(
            connection: Self.connection(), transport: transport, memory: AgentAPIMemory())
        let reply = try await client.respond(Self.request())
        #expect(transport.paths == ["/v1/responses"])
        let body = transport.body(0)
        #expect(body["store"] as? Bool == false)
        #expect(body["include"] as? [String] == ["reasoning.encrypted_content"])
        #expect((body["reasoning"] as? [String: Any])?["effort"] as? String == "low")
        #expect(body["max_output_tokens"] as? Int == 900)
        let input = try #require(body["input"] as? [[String: Any]])
        #expect(
            input.map { ($0["type"] as? String) ?? ($0["role"] as? String) ?? "" } == [
                "system", "user", "reasoning", "function_call", "function_call_output",
            ])
        // Item IDs name server-side state that `store: false` never keeps.
        #expect(input[2]["id"] == nil)
        #expect(input[2]["encrypted_content"] as? String == "opaque")
        #expect(input[3]["call_id"] as? String == "call_1")
        #expect(input[4]["output"] as? String == "p1. meetings/a/notes.md")
        let tool = try #require((body["tools"] as? [[String: Any]])?.first)
        #expect(tool["name"] as? String == "finish")
        #expect(tool["type"] as? String == "function")

        #expect(reply.toolCalls == [AgentToolCall(id: "call_2", name: "finish", arguments: #"{"answer":"Friday"}"#)])
        #expect(reply.finishReason == "tool_calls")
        // The response names no model and reports no cost: the configured model fills in, cost stays
        // unknown. The usage records the effort the request sent.
        #expect(
            reply.usage
                == AgentUsage(
                    inputTokens: 1200, outputTokens: 40, cachedInputTokens: 1024, model: "gpt-6-luna",
                    reasoningEffort: "low"))
        #expect(reply.reasoning.first?["encrypted_content"] == "next")
    }

    @Test func responsesUsageCarriesTheReportedModelAndCost() throws {
        let body = #"""
            {"model":"openai/gpt-6-luna-0601","status":"completed","usage":{"input_tokens":2000,"output_tokens":50,"input_tokens_details":{"cached_tokens":1500},"cost":0.0041},"output":[{"type":"message","content":[{"type":"output_text","text":"Done."}]}]}
            """#
        let reply = try AgentResponsesDecoder.decodeComplete(Data(body.utf8))
        #expect(
            reply.usage
                == AgentUsage(
                    inputTokens: 2000, outputTokens: 50, cachedInputTokens: 1500, model: "openai/gpt-6-luna-0601",
                    cost: 0.0041))
    }

    @Test func chatUsageCarriesTheStreamedModelAndCost() throws {
        var decoder = AgentStreamDecoder()
        let stream = Self.sse([
            #"{"model":"openai/gpt-6-luna","choices":[{"index":0,"delta":{"content":"Done."}}]}"#,
            #"{"model":"openai/gpt-6-luna","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}"#,
            #"{"choices":[],"usage":{"prompt_tokens":900,"completion_tokens":12,"cost":0}}"#,
            "[DONE]",
        ])
        for byte in Array(stream.utf8) { try decoder.receive(byte) }
        let reply = try decoder.reply()
        // A free model reports zero, which is a known cost.
        #expect(reply.usage == AgentUsage(inputTokens: 900, outputTokens: 12, model: "openai/gpt-6-luna", cost: 0))
    }

    @Test func chatUsageWithoutCostLeavesItUnknown() throws {
        let body =
            #"{"choices":[{"index":0,"message":{"content":"Done."},"finish_reason":"stop"}],"usage":{"prompt_tokens":10,"completion_tokens":2}}"#
        let reply = try AgentStreamDecoder.decodeComplete(Data(body.utf8))
        #expect(reply.usage?.cost == nil)
        #expect(reply.usage?.model == nil)
    }

    @Test func usageTotalsKnowTheirCostOnlyWhenEveryPartReportedOne() {
        let first = AgentUsage(inputTokens: 1000, outputTokens: 10, cachedInputTokens: 400, model: "a", cost: 0.001)
        let second = AgentUsage(inputTokens: 2000, outputTokens: 20, model: "b", cost: 0.002)
        let total = AgentUsage.zero + first + second
        #expect(total.inputTokens == 3000 && total.outputTokens == 30 && total.cachedInputTokens == 400)
        #expect(abs((total.cost ?? -1) - 0.003) < 1e-12)
        #expect(total.model == "b")
        #expect((total + AgentUsage(inputTokens: 5)).cost == nil)
        #expect((AgentUsage(inputTokens: 5) + first).cost == nil)
        #expect(AgentUsage.zero.cost == 0)
    }

    @Test func responsesStreamReportsArgumentsAsTheyGrow() async throws {
        final class Seen: @unchecked Sendable {
            let lock = NSLock()
            var values: [String] = []
        }
        let seen = Seen()
        let transport = MockAgentTransport([.init(body: Self.responsesStream)])
        let client = OpenAIAgentModelClient(
            connection: Self.connection(), transport: transport, memory: AgentAPIMemory())
        _ = try await client.respond(
            Self.request { _, name, arguments in
                seen.lock.withLock { seen.values.append(name + " " + arguments) }
            })
        #expect(seen.values.first == "finish {\"answer\":")
        #expect(seen.values.contains("finish {\"answer\":\"Friday\"}"))
    }

    @Test func missingResponsesAPIFallsBackOnceAndIsRemembered() async throws {
        let memory = AgentAPIMemory()
        let transport = MockAgentTransport([
            .init(status: 404, mimeType: "application/json", body: #"{"error":{"message":"Not found"}}"#),
            .init(body: Self.chatStream), .init(body: Self.chatStream),
        ])
        let client = OpenAIAgentModelClient(connection: Self.connection(), transport: transport, memory: memory)
        let first = try await client.respond(Self.request())
        #expect(first.toolCalls.first?.id == "call_c")
        _ = try await client.respond(Self.request())
        // The second turn skips the failed attempt.
        #expect(transport.paths == ["/v1/responses", "/v1/chat/completions", "/v1/chat/completions"])
        #expect(memory.choice(for: client.memoryKey) == .chatCompletions)
        // Chat Completions keeps its behavior: reasoning off for gpt-6, as tools require there.
        #expect(transport.body(1)["reasoning_effort"] as? String == "none")
        // Hosts other than OpenAI may reject `store`, so Chat Completions leaves it out there.
        #expect(transport.body(1)["store"] == nil)
    }

    @Test func rejectedRequestsDoNotFallBack() async throws {
        // An auth failure is the person's to fix; it never switches APIs.
        let transport = MockAgentTransport([
            .init(status: 401, mimeType: "application/json", body: #"{"error":{"message":"Invalid key"}}"#)
        ])
        let client = OpenAIAgentModelClient(
            connection: Self.connection(), transport: transport, memory: AgentAPIMemory())
        await #expect(
            throws: AgentModelError.httpStatus(statusCode: 401, message: "Invalid key", retryAfter: nil)
        ) { _ = try await client.respond(Self.request()) }
        #expect(transport.paths == ["/v1/responses"])
        #expect(OpenAIAgentModelClient.responsesMissing(statusCode: 405, message: ""))
        #expect(OpenAIAgentModelClient.responsesMissing(statusCode: 400, message: "Unrecognized request URL"))
        #expect(!OpenAIAgentModelClient.responsesMissing(statusCode: 400, message: "Invalid tool schema"))
    }

    @Test func modelsWithoutReasoningRetryWithoutIt() async throws {
        let memory = AgentAPIMemory()
        let transport = MockAgentTransport([
            .init(
                status: 400, mimeType: "application/json",
                body:
                    #"{"error":{"message":"Unsupported parameter: 'reasoning.effort' is not supported with this model."}}"#
            ),
            .init(body: Self.responsesStream),
        ])
        let client = OpenAIAgentModelClient(
            connection: Self.connection(model: "synthetic-mini"), transport: transport, memory: memory)
        _ = try await client.respond(Self.request())
        #expect(transport.paths == ["/v1/responses", "/v1/responses"])
        #expect(transport.body(1)["reasoning"] == nil)
        #expect(transport.body(1)["include"] == nil)
        // Reasoning items aren't sent to a model that rejected reasoning.
        let input = transport.body(1)["input"] as? [[String: Any]] ?? []
        #expect(!input.contains { $0["type"] as? String == "reasoning" })
        #expect(memory.choice(for: client.memoryKey) == .responses(reasoning: false))
    }

    @Test func choosingChatCompletionsSkipsTheResponsesAPI() async throws {
        let transport = MockAgentTransport([.init(body: Self.chatStream)])
        let client = OpenAIAgentModelClient(
            connection: Self.connection(api: .chatCompletions), transport: transport, memory: AgentAPIMemory())
        _ = try await client.respond(Self.request())
        #expect(transport.paths == ["/v1/chat/completions"])
    }

    @Test func nonStreamingResponsesAndIncompleteRepliesDecode() throws {
        let reply = try AgentResponsesDecoder.decodeComplete(
            Data(
                #"{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[{"type":"message","content":[{"type":"output_text","text":"Partial"}]}],"usage":{"input_tokens":10,"output_tokens":5}}"#
                    .utf8))
        #expect(reply.content == "Partial")
        #expect(reply.finishReason == "length")
        #expect(reply.toolCalls.isEmpty)
    }

    @Test func failedResponseEventsBecomeErrors() async throws {
        let transport = MockAgentTransport([
            .init(body: Self.sse([#"{"type":"response.failed","response":{"error":{"message":"Server overloaded"}}}"#]))
        ])
        let client = OpenAIAgentModelClient(
            connection: Self.connection(api: .responses), transport: transport, memory: AgentAPIMemory())
        await #expect(throws: AgentModelError.providerFailed(code: nil, message: "Server overloaded")) {
            _ = try await client.respond(Self.request())
        }
    }

    @Test func cutOffStreamsNeverRunTheirCalls() async throws {
        // The connection dropped after finish's arguments, before the terminal event.
        let cut = Self.sse([
            #"{"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","call_id":"call_9","name":"finish","arguments":""}}"#,
            #"{"type":"response.function_call_arguments.delta","output_index":0,"delta":"{\"answer\":\"Fri"}"#,
        ])
        let transport = MockAgentTransport([.init(body: cut)])
        let client = OpenAIAgentModelClient(
            connection: Self.connection(api: .responses), transport: transport, memory: AgentAPIMemory())
        await #expect(throws: AgentModelError.streamEnded) {
            _ = try await client.respond(Self.request())
        }
        // Chat Completions: a call without a finish reason or [DONE] is cut off too.
        let chatCut = Self.sse([
            #"{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_c","function":{"name":"finish","arguments":"{\"answer\":"}}]}}]}"#
        ])
        let chat = OpenAIAgentModelClient(
            connection: Self.connection(api: .chatCompletions), transport: MockAgentTransport([.init(body: chatCut)]),
            memory: AgentAPIMemory())
        await #expect(throws: AgentModelError.streamEnded) {
            _ = try await chat.respond(Self.request())
        }
    }

    @Test func partialJSONKeepsCompleteValuesAndMarksCutStrings() throws {
        let cut = AgentPartialJSON.cut
        #expect(AgentPartialJSON.parse(#"{"a":1}"#) == ["a": 1])
        #expect(AgentPartialJSON.parse(#"{"lead":"The rev"#) == ["lead": .string("The rev" + cut)])
        #expect(AgentPartialJSON.parse(#"{"cite":["p1","p"#) == ["cite": [.string("p1"), .string("p" + cut)]])
        #expect(AgentPartialJSON.parse(#"{"a":"x","b"#) == ["a": "x"])
        #expect(AgentPartialJSON.parse(#"{"a":"x","#) == ["a": "x"])
        #expect(AgentPartialJSON.parse(#"{"a":[1,2"#) == ["a": [1]])
        #expect(AgentPartialJSON.parse(#"{"a":"line\"#) == ["a": .string("line" + cut)])
        #expect(AgentPartialJSON.parse(#"{"a":"caf\u00"#) == ["a": .string("caf" + cut)])
        #expect(
            AgentPartialJSON.parse(#"{"points":[{"meeting":"meetings/x","text":"Hi"},{"mee"#)
                == ["points": [["meeting": "meetings/x", "text": "Hi"], [:]]])
        #expect(AgentPartialJSON.text(.string("p" + cut))! == ("p", false))
        #expect(AgentPartialJSON.parse("") == nil)
    }

    @Test func datesCarryAWeekdayAndARelativePhrase() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Australia/Sydney"))
        func at(_ day: Int, _ hour: Int) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: 5))!
        }
        // Sunday 6 December 2026, afternoon; weeks start on Sunday in this calendar.
        let now = at(6, 14)
        #expect(AgentText.date(at(6, 9), now: now, calendar: calendar) == "2026-12-06 Sun 09:05, this morning")
        #expect(AgentText.date(at(5, 22), now: now, calendar: calendar) == "2026-12-05 Sat 22:05, last night")
        #expect(AgentText.date(at(4, 10), now: now, calendar: calendar) == "2026-12-04 Fri 10:05, last Friday morning")
        #expect(AgentText.date(at(1, 15), now: now, calendar: calendar).hasSuffix("last Tuesday afternoon"))
        #expect(AgentText.date(at(7, 10), now: now, calendar: calendar).hasSuffix("tomorrow morning"))
        let earlier = calendar.date(byAdding: .day, value: -20, to: now)!
        #expect(AgentText.date(earlier, now: now, calendar: calendar).hasSuffix("2 weeks ago"))
        let time = AgentTimeContext(now: now, timeZone: calendar.timeZone)
        #expect(
            SmartSearchTask.input(query: "budget", time: time)
                == "Now: 2026-12-06 Sun 14:05 (Australia/Sydney).\nSearch: budget")
        var absolute = time
        absolute.style = .absolute
        #expect(SmartSearchTask.input(query: "budget", time: absolute) == "Today is 2026-12-06.\nSearch: budget")
        #expect(absolute.format(at(4, 10)) == "2026-12-04")
        absolute.style = .none
        #expect(SmartSearchTask.input(query: "budget", time: absolute) == "Search: budget")
        // Tools show dates in the run's time zone: 23:30 UTC on 3 December is 4 December in Sydney.
        let utcLate = Date(timeIntervalSince1970: 1_796_340_600)
        let shown = AgentRunContext.$time.withValue(time) { AgentText.shown(utcLate) }
        #expect(shown.hasPrefix("2026-12-04 Fri"))
        #expect(AgentText.shown(utcLate) == "2026-12-03")
    }
}
