import Foundation
import Testing

@testable import GdayMeetings

/// A model that replays a script. Each step sees the request, so tests can assert on it.
final class ScriptedAgentModel: AgentModelClient, @unchecked Sendable {
    typealias Step = @Sendable (AgentModelRequest) async throws -> AgentModelReply
    private let lock = NSLock()
    private var steps: [Step]
    private var recorded: [AgentModelRequest] = []
    private let fallback: Step?

    init(_ steps: [Step], fallback: Step? = nil) {
        self.steps = steps
        self.fallback = fallback
    }

    var requests: [AgentModelRequest] { lock.withLock { recorded } }

    func respond(_ request: AgentModelRequest) async throws -> AgentModelReply {
        let step: Step? = lock.withLock {
            recorded.append(request)
            return steps.isEmpty ? fallback : steps.removeFirst()
        }
        guard let step else { throw AgentModelError.invalidResponse("Script ended.") }
        return try await step(request)
    }

    static func calls(_ calls: [(String, AgentJSON)], content: String = "") -> Step {
        { _ in
            AgentModelReply(
                content: content,
                toolCalls: calls.enumerated().map {
                    AgentToolCall(id: "c\($0.offset)", name: $0.element.0, arguments: $0.element.1.text)
                },
                finishReason: "tool_calls", usage: AgentUsage(inputTokens: 100, outputTokens: 10), dataFlow: nil)
        }
    }
    static func text(_ content: String, finish: String = "stop") -> Step {
        { _ in AgentModelReply(content: content, toolCalls: [], finishReason: finish, usage: nil, dataFlow: nil) }
    }
}

/// Tracks peak concurrency and can sleep to hold a call open.
actor AgentProbeState {
    var running = 0
    var peak = 0
    var calls = 0
    func enter() {
        running += 1
        calls += 1
        peak = max(peak, running)
    }
    func leave() { running -= 1 }
}

struct AgentProbeTool: AgentTool {
    let state: AgentProbeState
    var delay: Duration = .zero
    var paths: [String] = []
    var spec: AgentToolSpec {
        AgentToolSpec(name: "probe", description: "Test tool.", parameters: AgentSchema.object([:]))
    }
    var capability: AgentToolCapability { .read }
    func summarize(_ arguments: AgentJSON) -> String { "probe " + (arguments["tag"]?.stringValue ?? "") }
    func execute(_ arguments: AgentJSON) async throws -> AgentToolResult {
        await state.enter()
        if delay > .zero { try await Task.sleep(for: delay) }
        await state.leave()
        return AgentToolResult(text: "probe ok", summary: "1 item", count: 1, paths: paths)
    }
}

struct AgentCoreTests {
    static let finish = AgentFinishTool(
        description: "Return the answer.",
        parameters: AgentSchema.object(["answer": AgentSchema.string("Answer.")], required: ["answer"]))

    static func task(limits: AgentLimits = AgentLimits(), mode: AgentToolMode = .native) -> AgentTask {
        AgentTask(
            name: "Test task", context: AgentContext(guide: "Synthetic guide.", paths: ["AGENTS.md"]),
            instructions: "Answer the question.", input: "Where is the sample?", limits: limits, mode: mode)
    }

    static func runner(
        _ model: ScriptedAgentModel, state: AgentProbeState = AgentProbeState(), delay: Duration = .zero,
        recorder: (any AgentDataRecorder)? = nil, paths: [String] = []
    ) throws -> AgentRunner {
        AgentRunner(
            model: model,
            tools: try AgentToolRegistry([AgentProbeTool(state: state, delay: delay, paths: paths), finish]),
            recorder: recorder)
    }

    static func collect(_ run: AgentRun) async -> [AgentEvent] {
        var events: [AgentEvent] = []
        for await event in run.events { events.append(event) }
        return events
    }

    @Test func finishToolEndsTheRunWithItsArgumentsAndOrderedEvents() async throws {
        let model = ScriptedAgentModel([
            ScriptedAgentModel.calls([("probe", ["tag": "a"])]),
            ScriptedAgentModel.calls([("finish", ["answer": "Found it"])]),
        ])
        let run = try await Self.runner(model).start(Self.task())
        let events = await Self.collect(run)
        let outcome = await run.outcome.value
        #expect(outcome.ending == .finished)
        #expect(outcome.result == ["answer": "Found it"])
        #expect(outcome.turns == 2)
        #expect(outcome.toolCounts == ["probe": 1, "finish": 1])
        #expect(outcome.usage.inputTokens == 200)
        let kinds = events.map { event -> String in
            switch event {
            case .started: "started"
            case .turnStarted(let turn): "turn\(turn)"
            case .modelReplied(_, let calls, _): "reply\(calls)"
            case .toolStarted(let activity): "start:" + activity.summary
            case .toolFinished(let activity, let result): "end:\(activity.name):\(result.summary)"
            case .finished: "finished"
            case .cancelled: "cancelled"
            case .failed: "failed"
            }
        }
        #expect(
            kinds == [
                "started", "turn1", "reply1", "start:probe a", "end:probe:1 item", "turn2", "reply1", "start:finish",
                "end:finish:Finished", "finished",
            ])
        // Tool results go back to the model as tool messages answering each call.
        let second = model.requests[1].messages
        #expect(second.last?.role == .tool)
        #expect(second.last?.toolCallID == "c0")
        #expect(second.last?.content == "probe ok")
    }

    @Test func requestPrefixIsStableAndOrdered() async throws {
        let model = ScriptedAgentModel([
            ScriptedAgentModel.calls([("probe", [:])]), ScriptedAgentModel.calls([("finish", ["answer": "x"])]),
        ])
        let run = try await Self.runner(model).start(Self.task())
        _ = await run.outcome.value
        let requests = model.requests
        #expect(requests[0].tools.map(\.name) == ["probe", "finish"])
        #expect(requests[0].messages[0] == requests[1].messages[0])
        let system = requests[0].messages[0].content
        let rules = try #require(system.range(of: "Use few turns"))
        let guide = try #require(system.range(of: "Synthetic guide."))
        let task = try #require(system.range(of: "# Task: Test task"))
        #expect(rules.lowerBound < guide.lowerBound && guide.lowerBound < task.lowerBound)
        #expect(requests[0].maxOutputTokens == AgentLimits().maxOutputTokens)
        #expect(requests[0].messages[1] == AgentMessage(role: .user, content: "Where is the sample?"))
    }

    @Test func textReplyWithoutToolCallsEndsAsAnswer() async throws {
        let model = ScriptedAgentModel([ScriptedAgentModel.text("The sample is in the notes.")])
        let run = try await Self.runner(model).start(Self.task())
        let outcome = await run.outcome.value
        #expect(outcome.ending == .answered)
        #expect(outcome.answer == "The sample is in the notes.")
    }

    @Test func lastTurnOffersOnlyFinishAndStopsAtTheTurnLimit() async throws {
        let model = ScriptedAgentModel([], fallback: ScriptedAgentModel.calls([("probe", [:])]))
        var limits = AgentLimits()
        limits.maxTurns = 3
        let run = try await Self.runner(model).start(Self.task(limits: limits))
        let outcome = await run.outcome.value
        #expect(outcome.ending == .limit(.turns))
        #expect(model.requests.count == 3)
        #expect(model.requests[2].tools.map(\.name) == ["finish"])
        #expect(model.requests[2].messages.last?.content.contains("Budget reached") == true)
    }

    @Test func toolCallLimitSkipsExtraCallsThenAsksForFinish() async throws {
        let state = AgentProbeState()
        let model = ScriptedAgentModel([
            ScriptedAgentModel.calls(Array(repeating: ("probe", [:]), count: 5)),
            ScriptedAgentModel.calls([("finish", ["answer": "partial"])]),
        ])
        var limits = AgentLimits()
        limits.maxToolCalls = 3
        let run = try await Self.runner(model, state: state).start(Self.task(limits: limits))
        let outcome = await run.outcome.value
        #expect(outcome.ending == .finished)
        #expect(await state.calls == 3)
        let results = model.requests[1].messages.filter { $0.role == .tool }.map(\.content)
        #expect(results.filter { $0.contains("Tool call limit reached") }.count == 2)
        #expect(model.requests[1].tools.map(\.name) == ["finish"])
    }

    @Test func wallClockLimitStopsASlowModel() async throws {
        let model = ScriptedAgentModel([
            { _ in
                try await Task.sleep(for: .seconds(10))
                return AgentModelReply(content: "late", toolCalls: [], finishReason: "stop", usage: nil, dataFlow: nil)
            }
        ])
        var limits = AgentLimits()
        limits.wallClock = .milliseconds(200)
        let clock = ContinuousClock.now
        let run = try await Self.runner(model).start(Self.task(limits: limits))
        let outcome = await run.outcome.value
        #expect(outcome.ending == .limit(.time))
        #expect(clock.duration(to: .now) < .seconds(3))
    }

    @Test func callsFromOneTurnRunConcurrentlyWithinTheBound() async throws {
        for bound in [2, 4] {
            let state = AgentProbeState()
            let model = ScriptedAgentModel([
                ScriptedAgentModel.calls(Array(repeating: ("probe", [:]), count: 4)),
                ScriptedAgentModel.calls([("finish", ["answer": "done"])]),
            ])
            var limits = AgentLimits()
            limits.maxConcurrentTools = bound
            let run = try await Self.runner(model, state: state, delay: .milliseconds(150)).start(
                Self.task(limits: limits))
            let outcome = await run.outcome.value
            #expect(outcome.ending == .finished)
            #expect(await state.peak == bound)
            // Results return in call order regardless of completion order.
            let ids = model.requests[1].messages.filter { $0.role == .tool }.compactMap(\.toolCallID)
            #expect(ids == ["c0", "c1", "c2", "c3"])
        }
    }

    @Test func cancellingDuringTheModelTurnEndsTheRun() async throws {
        let model = ScriptedAgentModel([
            { _ in
                try await Task.sleep(for: .seconds(10))
                return AgentModelReply(content: "late", toolCalls: [], finishReason: "stop", usage: nil, dataFlow: nil)
            }
        ])
        let run = try await Self.runner(model).start(Self.task())
        try await Task.sleep(for: .milliseconds(50))
        run.cancel()
        let events = await Self.collect(run)
        #expect(await run.outcome.value.ending == .cancelled)
        if case .cancelled = events.last {
        }
        else {
            Issue.record("Expected a cancelled event, got \(String(describing: events.last))")
        }
    }

    @Test func cancellingDuringAToolEndsTheRunPromptly() async throws {
        let model = ScriptedAgentModel([ScriptedAgentModel.calls([("probe", [:])])])
        let run = try await Self.runner(model, delay: .seconds(10)).start(Self.task())
        let clock = ContinuousClock.now
        for await event in run.events {
            if case .toolStarted = event { run.cancel() }
        }
        #expect(await run.outcome.value.ending == .cancelled)
        #expect(clock.duration(to: .now) < .seconds(3))
    }

    @Test func stoppingTheEventConsumerCancelsTheRun() async throws {
        let model = ScriptedAgentModel([
            { _ in
                try await Task.sleep(for: .seconds(10))
                return AgentModelReply(content: "late", toolCalls: [], finishReason: "stop", usage: nil, dataFlow: nil)
            }
        ])
        let run = try await Self.runner(model).start(Self.task())
        let consumer = Task { for await _ in run.events {} }
        try await Task.sleep(for: .milliseconds(50))
        consumer.cancel()
        #expect(await run.outcome.value.ending == .cancelled)
    }

    @Test func newerRunCancelsThePreviousRun() async throws {
        let model = ScriptedAgentModel(
            [
                { _ in
                    try await Task.sleep(for: .seconds(10))
                    return AgentModelReply(
                        content: "late", toolCalls: [], finishReason: "stop", usage: nil, dataFlow: nil)
                }
            ], fallback: ScriptedAgentModel.text("second"))
        let runner = try Self.runner(model)
        let first = await runner.start(Self.task())
        try await Task.sleep(for: .milliseconds(50))
        let second = await runner.start(Self.task())
        #expect(await first.outcome.value.ending == .cancelled)
        #expect(await second.outcome.value.answer == "second")
    }

    @Test func malformedCallsReturnErrorsAndTheRunContinues() async throws {
        let model = ScriptedAgentModel([
            { _ in
                AgentModelReply(
                    content: "",
                    toolCalls: [
                        AgentToolCall(id: "a", name: "missing", arguments: "{}"),
                        AgentToolCall(id: "b", name: "probe", arguments: "{not json"),
                        AgentToolCall(id: "c", name: "finish", arguments: "{}"),
                    ], finishReason: "tool_calls", usage: nil, dataFlow: nil)
            },
            ScriptedAgentModel.calls([("finish", ["answer": "ok"])]),
        ])
        let run = try await Self.runner(model).start(Self.task())
        let outcome = await run.outcome.value
        #expect(outcome.ending == .finished)
        let results = model.requests[1].messages.filter { $0.role == .tool }
        #expect(results.map(\.toolCallID) == ["a", "b", "c"])
        #expect(results[0].content.contains("Unknown tool missing"))
        #expect(results[1].content.contains("JSON object"))
        #expect(results[2].content.contains("Call finish alone"))
    }

    @Test func finishWithMissingFieldsIsRejectedAndRetried() async throws {
        let model = ScriptedAgentModel([
            ScriptedAgentModel.calls([("finish", [:])]), ScriptedAgentModel.calls([("finish", ["answer": "ok"])]),
        ])
        let run = try await Self.runner(model).start(Self.task())
        let outcome = await run.outcome.value
        #expect(outcome.ending == .finished)
        #expect(model.requests[1].messages.last?.content.contains("Missing answer") == true)
    }

    @Test func finishValidationErrorsGoBackToTheModel() async throws {
        let finish = AgentFinishTool(
            description: "Answer.", parameters: AgentSchema.object(["answer": AgentSchema.string("Answer.")]),
            validate: { arguments in
                guard arguments["answer"] == "valid" else { throw AgentToolError("Unknown answer.") }
            })
        let model = ScriptedAgentModel([
            ScriptedAgentModel.calls([("finish", ["answer": "typo"])]),
            ScriptedAgentModel.calls([("finish", ["answer": "valid"])]),
        ])
        let run = await AgentRunner(model: model, tools: try AgentToolRegistry([finish])).start(Self.task())
        let outcome = await run.outcome.value
        #expect(outcome.result == ["answer": "valid"])
        #expect(model.requests[1].messages.last?.content == "Error: Unknown answer.")
    }

    @Test func finishSentWithOtherCallsWaitsForTheirResults() async throws {
        let state = AgentProbeState()
        let model = ScriptedAgentModel([
            ScriptedAgentModel.calls([("probe", [:]), ("finish", ["answer": "early"])]),
            ScriptedAgentModel.calls([("finish", ["answer": "late"])]),
        ])
        let run = try await Self.runner(model, state: state).start(Self.task())
        let outcome = await run.outcome.value
        #expect(outcome.result == ["answer": "late"])
        #expect(await state.calls == 1)
    }

    @Test func repeatedUnusableRepliesStopTheRun() async throws {
        let model = ScriptedAgentModel([], fallback: ScriptedAgentModel.text("cut", finish: "length"))
        let run = try await Self.runner(model).start(Self.task())
        let outcome = await run.outcome.value
        #expect(outcome.ending == .limit(.malformedReplies))
        #expect(model.requests.count == AgentLimits().maxMalformedReplies + 1)
        #expect(model.requests[1].messages.last?.content.contains("cut off") == true)
    }

    @Test func rejectedToolsFallBackToJSONReplies() async throws {
        let model = ScriptedAgentModel([
            { _ in throw AgentModelError.toolsRejected(statusCode: 400, detail: "Tools need reasoning off.") },
            ScriptedAgentModel.text("```json\n{\"calls\":[{\"tool\":\"probe\",\"arguments\":{\"tag\":\"x\"}}]}\n```"),
            ScriptedAgentModel.text("{\"tool\":\"finish\",\"arguments\":{\"answer\":\"json\"}}"),
        ])
        let run = try await Self.runner(model).start(Self.task())
        let outcome = await run.outcome.value
        #expect(outcome.ending == .finished)
        #expect(outcome.mode == .json)
        #expect(outcome.result == ["answer": "json"])
        #expect(outcome.trace.contains { $0.kind == "fallback" && $0.detail.contains("Tools need reasoning off.") })
        let requests = model.requests
        #expect(!requests[0].tools.isEmpty)
        #expect(requests[1].tools.isEmpty)
        #expect(requests[1].messages[0].content.contains("# Reply format"))
        #expect(requests[1].messages[0].content.contains("- probe: Test tool."))
        // JSON mode carries tool results as a user message; no tool roles are sent.
        #expect(!requests[2].messages.contains { $0.role == .tool })
        #expect(requests[2].messages.last?.content.hasPrefix("Tool results:") == true)
        #expect(requests[2].messages.last?.content.contains("probe ok") == true)
    }

    @Test func jsonModeRejectsProseAndAsksForCalls() async throws {
        let model = ScriptedAgentModel([
            ScriptedAgentModel.text("I will look around."),
            ScriptedAgentModel.text("{\"calls\":[{\"tool\":\"finish\",\"arguments\":{\"answer\":\"y\"}}]}"),
        ])
        let run = try await Self.runner(model).start(Self.task(mode: .json))
        let outcome = await run.outcome.value
        #expect(outcome.ending == .finished)
        #expect(model.requests[1].messages.last?.content == "Reply with tool calls as instructed.")
    }

    @Test func nativeModeKeepsAnOrdinaryJSONAnswer() {
        #expect(AgentPrompt.parseJSONCalls("{\"name\":\"Sample\"}", turn: 1)?.first?.name == "Sample")
        #expect(AgentPrompt.parseJSONCalls("No calls here.", turn: 1) == nil)
        #expect(AgentPrompt.parseJSONCalls("{\"answer\":1}", turn: 1) == nil)
    }

    @Test func dataRecorderGetsEachFileOnceWithTheRequestReceipt() async throws {
        final class Recorder: AgentDataRecorder, @unchecked Sendable {
            let lock = NSLock()
            var records: [(DataFlow, [String])] = []
            func record(_ flow: DataFlow, newPaths: [String]) { lock.withLock { records.append((flow, newPaths)) } }
        }
        let flow = DataFlow(
            location: .remote, targetID: UUID(), targetName: "Synthetic AI", startedAt: Date(), bodies: [],
            purpose: "Test task")
        let withFlow: (@escaping ScriptedAgentModel.Step) -> ScriptedAgentModel.Step = { step in
            { request in
                var reply = try await step(request)
                reply.dataFlow = flow
                return reply
            }
        }
        let model = ScriptedAgentModel([
            withFlow(ScriptedAgentModel.calls([("probe", [:])])), withFlow(ScriptedAgentModel.calls([("probe", [:])])),
            withFlow(ScriptedAgentModel.calls([("finish", ["answer": "x"])])),
        ])
        let recorder = Recorder()
        let run = try await Self.runner(model, recorder: recorder, paths: ["meetings/a/transcript.jsonl"]).start(
            Self.task())
        _ = await run.outcome.value
        #expect(recorder.records.map(\.1) == [["AGENTS.md"], ["meetings/a/transcript.jsonl"], []])
        #expect(model.requests[0].bodies.contains("AGENTS.md"))
        #expect(model.requests[1].bodies.contains("Library file excerpts from tool results"))
    }

    @Test func writeToolsNeedAnApprovalHook() {
        struct Writer: AgentTool {
            var spec: AgentToolSpec {
                AgentToolSpec(name: "write", description: "", parameters: AgentSchema.object([:]))
            }
            var capability: AgentToolCapability { .write }
            func execute(_ arguments: AgentJSON) async throws -> AgentToolResult {
                AgentToolResult(text: "", summary: "")
            }
        }
        #expect(throws: AgentToolError.self) { try AgentToolRegistry([Writer()]) }
        #expect(throws: AgentToolError.self) { try AgentToolRegistry([Self.finish, Self.finish]) }
    }
}

struct AgentModelClientTests {
    static let connection = AgentConnection(
        providerID: UUID(), name: "Synthetic AI", endpoint: "https://ai.example.com/v1", apiKey: "", model: "test-model"
    )

    static func decode(_ sse: String, chunk: Int = 7) throws -> AgentModelReply {
        var decoder = AgentStreamDecoder()
        let bytes = Array(sse.utf8)
        // Feed in small chunks so lines and UTF-8 sequences split across reads.
        for start in stride(from: 0, to: bytes.count, by: chunk) {
            for byte in bytes[start..<min(start + chunk, bytes.count)] { try decoder.receive(byte) }
        }
        try decoder.flush()
        return try decoder.reply()
    }

    @Test func streamedToolCallDeltasAccumulateByIndex() throws {
        let sse = """
            data: {"choices":[{"index":0,"delta":{"role":"assistant","tool_calls":[{"index":0,"id":"call_a","type":"function","function":{"name":"search","arguments":""}}]}}]}

            data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":1,"id":"call_b","function":{"name":"read","arguments":"{\\"path\\":"}}]}}]}

            data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\\"query\\":\\"café\\"}"}}]}}]}

            data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":1,"function":{"arguments":"\\"notes.md\\"}"}}]}}]}

            data: {"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}

            data: {"choices":[],"usage":{"prompt_tokens":1200,"completion_tokens":30,"prompt_tokens_details":{"cached_tokens":1024}}}

            data: [DONE]

            """
        let reply = try Self.decode(sse)
        #expect(
            reply.toolCalls == [
                AgentToolCall(id: "call_a", name: "search", arguments: "{\"query\":\"café\"}"),
                AgentToolCall(id: "call_b", name: "read", arguments: "{\"path\":\"notes.md\"}"),
            ])
        #expect(reply.finishReason == "tool_calls")
        #expect(reply.usage == AgentUsage(inputTokens: 1200, outputTokens: 30, cachedInputTokens: 1024))
    }

    @Test func streamWithoutIndexesAndNonStreamingResponsesDecode() throws {
        let sse = """
            data: {"choices":[{"delta":{"tool_calls":[{"id":"x","function":{"name":"list","arguments":"{}"}}]}}]}

            data: {"choices":[{"delta":{"tool_calls":[{"id":"y","function":{"name":"grep","arguments":"{\\"pattern\\":\\"a\\"}"}}]},"finish_reason":"tool_calls"}]}
            """
        #expect(try Self.decode(sse).toolCalls.map(\.name) == ["list", "grep"])
        let complete = try AgentStreamDecoder.decodeComplete(
            Data(
                #"{"choices":[{"index":0,"message":{"content":"","tool_calls":[{"id":"z","type":"function","function":{"name":"finish","arguments":"{\"answer\":\"a\"}"}}]},"finish_reason":"tool_calls"}]}"#
                    .utf8))
        #expect(complete.toolCalls == [AgentToolCall(id: "z", name: "finish", arguments: "{\"answer\":\"a\"}")])
        #expect(throws: AgentModelError.self) {
            try Self.decode("data: {\"error\":{\"message\":\"overloaded\"}}\n\n")
        }
    }

    @Test func requestBodyDeclaresToolsAndOutputCap() throws {
        let client = OpenAIAgentModelClient(connection: Self.connection)
        let request = AgentModelRequest(
            messages: [
                AgentMessage(role: .system, content: "rules"), AgentMessage(role: .user, content: "q"),
                AgentMessage(
                    role: .assistant, content: "", toolCalls: [AgentToolCall(id: "c", name: "list", arguments: "{}")]),
                AgentMessage(role: .tool, content: "result", toolCallID: "c"),
            ],
            tools: [AgentToolSpec(name: "list", description: "List.", parameters: AgentSchema.object([:]))],
            maxOutputTokens: 800, bodies: [], purpose: "Test")
        let body = client.body(request)
        #expect(body["max_tokens"] as? Int == 800)
        #expect(body["stream"] as? Bool == true)
        #expect((body["tools"] as? [[String: Any]])?.count == 1)
        let messages = try #require(body["messages"] as? [[String: Any]])
        #expect(messages[2]["tool_calls"] != nil)
        #expect(messages[3]["tool_call_id"] as? String == "c")
        var openAI = Self.connection
        openAI.endpoint = "https://api.openai.com/v1"
        let openAIBody = OpenAIAgentModelClient(connection: openAI).body(request)
        #expect(openAIBody["max_completion_tokens"] as? Int == 800)
        #expect(openAIBody["max_tokens"] == nil)
        // Equal requests encode to identical bytes, so provider prompt caches can match the prefix.
        let encoded = (0..<5).map { _ in
            try? JSONSerialization.data(withJSONObject: client.body(request), options: [.sortedKeys])
        }
        #expect(Set(encoded).count == 1)
        var noTools = request
        noTools.tools = []
        #expect(client.body(noTools)["tools"] == nil)
    }
}
