import Foundation

struct AgentLimits: Sendable, Equatable {
    var maxTurns = 6
    var maxToolCalls = 32
    var wallClock: Duration = .seconds(90)
    /// Output tokens per model turn. Calls and final reasons are meant to be short.
    var maxOutputTokens = 1_500
    /// Tool calls from one turn run concurrently up to this many at a time.
    var maxConcurrentTools = 6
    /// Unusable replies, such as unparseable JSON, tolerated before the run stops.
    var maxMalformedReplies = 2
}

enum AgentToolMode: String, Sendable, Equatable {
    /// Chat Completions `tools` with native tool calls.
    case native
    /// Tools described in the system message; the model replies with a JSON object the loop parses.
    case json
}

/// One unit of agent work: the shared library context, a task-specific instruction, and the input.
struct AgentTask: Sendable {
    /// A short name for Data Privacy and logs, such as "Smart search".
    var name: String
    var context: AgentContext
    /// The task's own instructions, appended after the library guide as a sub-task.
    var instructions: String
    var input: String
    var limits = AgentLimits()
    var mode: AgentToolMode = .native
}

enum AgentLimitKind: String, Sendable, Equatable {
    case turns, toolCalls, time, malformedReplies
}

struct AgentOutcome: Sendable, Equatable {
    enum Ending: Sendable, Equatable {
        /// The model called the finish tool; `result` holds its arguments.
        case finished
        /// The model stopped calling tools; `answer` holds its text.
        case answered
        case limit(AgentLimitKind)
        case cancelled
        case failed(String)
    }
    var ending: Ending
    var result: AgentJSON? = nil
    var answer: String? = nil
    var turns = 0
    var toolCalls = 0
    /// Calls per tool name, such as `["search": 8, "read": 3]`.
    var toolCounts: [String: Int] = [:]
    var usage = AgentUsage()
    var duration: Duration = .zero
    var mode: AgentToolMode = .native
    var trace: [AgentTraceEntry] = []
}

/// One tool call as progress UI shows it.
struct AgentToolActivity: Sendable, Equatable, Identifiable {
    /// Unique within the run.
    let id: String
    let turn: Int
    let name: String
    let summary: String
    let arguments: AgentJSON
}

/// Typed progress. Events are small and ordered; a UI can apply them directly.
enum AgentEvent: Sendable, Equatable {
    case started(runID: UUID)
    case turnStarted(turn: Int)
    case modelReplied(turn: Int, toolCalls: Int, usage: AgentUsage?)
    case toolStarted(AgentToolActivity)
    case toolFinished(AgentToolActivity, AgentToolResult)
    case finished(AgentOutcome)
    case cancelled(AgentOutcome)
    case failed(AgentOutcome)
}

/// A log line without file content or model text.
struct AgentTraceEntry: Sendable, Equatable, Codable {
    let milliseconds: Int
    let kind: String
    let detail: String
}

/// Receives each model request's transfer receipt with the library-relative files
/// whose content reached the provider for the first time in that request.
protocol AgentDataRecorder: Sendable {
    func record(_ flow: DataFlow, newPaths: [String])
}

struct AgentRun: Sendable {
    let id: UUID
    let events: AsyncStream<AgentEvent>
    let outcome: Task<AgentOutcome, Never>
    func cancel() { outcome.cancel() }
}

/// Starts agent runs. A newer run cancels the previous one.
actor AgentRunner {
    private let model: any AgentModelClient
    private let tools: AgentToolRegistry
    private let recorder: (any AgentDataRecorder)?
    private var current: Task<AgentOutcome, Never>?

    init(model: any AgentModelClient, tools: AgentToolRegistry, recorder: (any AgentDataRecorder)? = nil) {
        self.model = model
        self.tools = tools
        self.recorder = recorder
    }

    func start(_ task: AgentTask) -> AgentRun {
        current?.cancel()
        let id = UUID()
        let (events, continuation) = AsyncStream.makeStream(of: AgentEvent.self)
        let loop = AgentLoop(model: model, tools: tools, recorder: recorder, task: task, emit: continuation)
        let run = Task.detached(priority: .userInitiated) {
            continuation.yield(.started(runID: id))
            let outcome = await loop.run()
            switch outcome.ending {
            case .cancelled: continuation.yield(.cancelled(outcome))
            case .failed: continuation.yield(.failed(outcome))
            default: continuation.yield(.finished(outcome))
            }
            continuation.finish()
            return outcome
        }
        // A consumer that stops listening, such as a dismissed view, cancels the run.
        continuation.onTermination = { termination in
            if case .cancelled = termination { run.cancel() }
        }
        current = run
        return AgentRun(id: id, events: events, outcome: run)
    }

    func cancel() { current?.cancel() }
}

private struct AgentDeadlineError: Error {}

/// The turn loop. It runs on one task; only tool calls within a turn run concurrently.
struct AgentLoop: Sendable {
    let model: any AgentModelClient
    let tools: AgentToolRegistry
    let recorder: (any AgentDataRecorder)?
    let task: AgentTask
    let emit: AsyncStream<AgentEvent>.Continuation

    private final class State: @unchecked Sendable {
        // Mutated only by the loop's own task.
        var outcome: AgentOutcome
        var messages: [AgentMessage] = []
        var recordedPaths: Set<String> = []
        var pendingPaths: [String] = []
        var malformed = 0
        let started = ContinuousClock.now
        init(mode: AgentToolMode) { outcome = AgentOutcome(ending: .answered, mode: mode) }
        func trace(_ kind: String, _ detail: String) {
            let elapsed = started.duration(to: .now)
            outcome.trace.append(
                AgentTraceEntry(milliseconds: Int(elapsed / .milliseconds(1)), kind: kind, detail: detail))
        }
    }

    func run() async -> AgentOutcome {
        let state = State(mode: task.mode)
        let deadline = ContinuousClock.now.advanced(by: task.limits.wallClock)
        state.messages = [
            AgentMessage(role: .system, content: AgentPrompt.system(task: task)),
            AgentMessage(role: .user, content: task.input),
        ]
        state.pendingPaths = task.context.paths
        do {
            state.outcome.ending = try await turns(state, deadline: deadline)
        }
        catch is AgentDeadlineError {
            state.outcome.ending = .limit(.time)
        }
        catch {
            state.outcome.ending =
                Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
                ? .cancelled : .failed(error.localizedDescription)
        }
        state.outcome.duration = state.started.duration(to: .now)
        state.trace("end", String(describing: state.outcome.ending))
        return state.outcome
    }

    private func turns(_ state: State, deadline: ContinuousClock.Instant) async throws -> AgentOutcome.Ending {
        let limits = task.limits
        var turn = 0
        while turn < limits.maxTurns {
            try Task.checkCancellation()
            turn += 1
            state.outcome.turns = turn
            // The last turn offers only the finish tool so a run that runs out of budget still answers.
            let budgetSpent = state.outcome.toolCalls >= limits.maxToolCalls
            let finalTurn = (turn == limits.maxTurns || budgetSpent) && !tools.finishSpecs.isEmpty && turn > 1
            if finalTurn {
                state.messages.append(
                    AgentMessage(role: .user, content: "Budget reached. Call finish now with what you have."))
            }
            emit.yield(.turnStarted(turn: turn))
            let reply = try await request(
                state, offered: finalTurn ? tools.finishSpecs : tools.specs, deadline: deadline)
            if let usage = reply.usage { state.outcome.usage = state.outcome.usage + usage }
            var calls = reply.toolCalls
            // JSON replies are the protocol in JSON mode. In native mode, accept them only when
            // every call names a known tool, so an ordinary JSON answer isn't mistaken for calls.
            if calls.isEmpty, let parsed = AgentPrompt.parseJSONCalls(reply.content, turn: turn),
                state.outcome.mode == .json || parsed.allSatisfy({ tools.tool(named: $0.name) != nil })
            {
                calls = parsed
            }
            emit.yield(.modelReplied(turn: turn, toolCalls: calls.count, usage: reply.usage))
            state.trace("reply", "turn \(turn): \(calls.count) calls, finish \(reply.finishReason ?? "none")")
            if calls.isEmpty {
                let unusable =
                    reply.finishReason == "length" || state.outcome.mode == .json
                    || reply.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                guard unusable else {
                    state.outcome.answer = reply.content
                    return .answered
                }
                state.malformed += 1
                guard state.malformed <= limits.maxMalformedReplies else { return .limit(.malformedReplies) }
                state.messages.append(AgentMessage(role: .assistant, content: reply.content))
                state.messages.append(
                    AgentMessage(
                        role: .user,
                        content: reply.finishReason == "length"
                            ? "Your reply was cut off. Reply with shorter tool calls."
                            : "Reply with tool calls as instructed."))
                continue
            }
            state.messages.append(AgentMessage(role: .assistant, content: reply.content, toolCalls: calls))
            if let ending = try await execute(calls, turn: turn, state: state, deadline: deadline) { return ending }
            if finalTurn { return budgetSpent ? .limit(.toolCalls) : .limit(.turns) }
        }
        return state.outcome.toolCalls >= limits.maxToolCalls ? .limit(.toolCalls) : .limit(.turns)
    }

    /// Sends one turn. A provider that rejects tool definitions switches the run to JSON replies once.
    private func request(_ state: State, offered: [AgentToolSpec], deadline: ContinuousClock.Instant) async throws
        -> AgentModelReply
    {
        while true {
            let mode = state.outcome.mode
            let request = AgentModelRequest(
                messages: AgentPrompt.messages(state.messages, mode: mode, tools: offered),
                tools: mode == .native ? offered : [], maxOutputTokens: task.limits.maxOutputTokens,
                bodies: AgentPrompt.bodies(task: task, hasToolResults: state.outcome.toolCalls > 0),
                purpose: task.name)
            do {
                let model = model
                let reply = try await Self.withDeadline(deadline) { try await model.respond(request) }
                if let flow = reply.dataFlow {
                    let fresh = state.pendingPaths.filter { state.recordedPaths.insert($0).inserted }
                    recorder?.record(flow, newPaths: fresh)
                }
                state.pendingPaths = []
                return reply
            }
            catch AgentModelError.toolsRejected(let code, let detail) where mode == .native {
                state.trace("fallback", "tools rejected with HTTP \(code): \(detail) Using JSON replies.")
                state.outcome.mode = .json
            }
        }
    }

    /// Runs one turn's calls. Returns an ending when the finish tool succeeded.
    private func execute(_ calls: [AgentToolCall], turn: Int, state: State, deadline: ContinuousClock.Instant)
        async throws -> AgentOutcome.Ending?
    {
        let limits = task.limits
        struct Prepared: Sendable {
            let call: AgentToolCall
            let activity: AgentToolActivity
            let tool: (any AgentTool)?
            let arguments: AgentJSON?
            let skipped: String?
        }
        var prepared: [Prepared] = []
        for (index, call) in calls.enumerated() {
            let tool = tools.tool(named: call.name)
            let parsed =
                call.arguments.trimmingCharacters(in: .whitespaces).isEmpty
                ? AgentJSON.object([:]) : AgentJSON.parse(call.arguments)
            let arguments = parsed?.objectValue != nil ? parsed : nil
            var skipped: String?
            if tool == nil {
                skipped = "Unknown tool \(call.name). Use one of: \(tools.specs.map(\.name).joined(separator: ", "))."
            }
            else if arguments == nil {
                skipped = "Arguments must be a JSON object."
            }
            // Finish stays available after the budget is spent: it is how a budget-limited run answers.
            else if state.outcome.toolCalls >= limits.maxToolCalls, tool?.capability != .finish {
                skipped = "Tool call limit reached. Call finish."
            }
            // Malformed calls count too, so a confused model can't loop without limit.
            if state.outcome.toolCalls < limits.maxToolCalls { state.outcome.toolCalls += 1 }
            if let tool, skipped == nil { state.outcome.toolCounts[tool.name, default: 0] += 1 }
            let activity = AgentToolActivity(
                id: "\(turn).\(index)", turn: turn, name: call.name,
                summary: tool.flatMap { tool in arguments.map(tool.summarize) } ?? call.name,
                arguments: arguments ?? .null)
            prepared.append(
                Prepared(call: call, activity: activity, tool: tool, arguments: arguments, skipped: skipped))
        }

        // Finish must come alone: a finish sent with other calls hasn't seen their results,
        // so those calls run and finish is asked for again.
        let others = prepared.contains { $0.tool?.capability != .finish }
        if others {
            prepared = prepared.map {
                $0.tool?.capability == .finish && $0.skipped == nil
                    ? Prepared(
                        call: $0.call, activity: $0.activity, tool: $0.tool, arguments: $0.arguments,
                        skipped: "Call finish alone, after reading the other results.")
                    : $0
            }
        }
        if let finish = prepared.first(where: { $0.tool?.capability == .finish && $0.skipped == nil }),
            let tool = finish.tool, let arguments = finish.arguments
        {
            emit.yield(.toolStarted(finish.activity))
            let result = await Self.invoke(tool, arguments)
            emit.yield(.toolFinished(finish.activity, result))
            if !result.isError {
                state.outcome.result = result.payload
                return .finished
            }
            prepared = prepared.map {
                $0.call.id == finish.call.id
                    ? Prepared(
                        call: $0.call, activity: $0.activity, tool: $0.tool, arguments: $0.arguments,
                        skipped: String(result.text.dropFirst("Error: ".count)))
                    : $0
            }
        }

        var results = [AgentToolResult?](repeating: nil, count: prepared.count)
        let runnable = prepared.indices.filter {
            prepared[$0].skipped == nil && prepared[$0].tool?.capability != .finish
        }
        for index in prepared.indices where !runnable.contains(index) {
            let item = prepared[index]
            emit.yield(.toolStarted(item.activity))
            let result = AgentToolResult.failure(item.skipped ?? "Call finish only by itself.")
            results[index] = result
            emit.yield(.toolFinished(item.activity, result))
        }
        let emit = emit
        let approval = tools.approval
        let items = prepared
        try await Self.withDeadline(deadline) {
            try await withThrowingTaskGroup(of: (Int, AgentToolResult).self) { group in
                var next = 0
                func add() {
                    let index = runnable[next]
                    next += 1
                    let item = items[index]
                    guard let tool = item.tool, let arguments = item.arguments else { return }
                    emit.yield(.toolStarted(item.activity))
                    group.addTask {
                        if tool.capability == .write {
                            guard await approval?.approve(tool: tool.name, arguments: arguments) == true else {
                                return (index, .failure("The person declined this change."))
                            }
                        }
                        let result = await Self.invoke(tool, arguments)
                        try Task.checkCancellation()
                        return (index, result)
                    }
                }
                while next < runnable.count && next < limits.maxConcurrentTools { add() }
                var collected: [(Int, AgentToolResult)] = []
                while let (index, result) = try await group.next() {
                    collected.append((index, result))
                    emit.yield(.toolFinished(items[index].activity, result))
                    if next < runnable.count { add() }
                }
                return collected
            }
        }.forEach { results[$0.0] = $0.1 }

        // History keeps the native shape; JSON reply mode converts it per request.
        for (index, item) in prepared.enumerated() {
            let result = results[index] ?? .failure("The tool didn't run.")
            state.trace(
                "tool",
                "\(item.activity.summary): \(result.isError ? "error" : "ok") \(result.count.map(String.init) ?? "-")")
            state.pendingPaths += result.paths
            state.messages.append(AgentMessage(role: .tool, content: result.text, toolCallID: item.call.id))
        }
        return nil
    }

    private static func invoke(_ tool: any AgentTool, _ arguments: AgentJSON) async -> AgentToolResult {
        do { return try await tool.execute(arguments) }
        catch is CancellationError { return .failure("Cancelled.") }
        catch { return .failure(error.localizedDescription) }
    }

    /// Runs the operation until the deadline, then cancels it.
    static func withDeadline<T: Sendable>(
        _ deadline: ContinuousClock.Instant, _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(until: deadline, clock: .continuous)
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let value = first else { throw AgentDeadlineError() }
            return value
        }
    }
}
