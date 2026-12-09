import Foundation
import OSLog

struct AgentLimits: Sendable, Equatable {
    /// Turns and tool calls are safety nets; context size and time are the working limits.
    var maxTurns = 24
    var maxToolCalls = 128
    var wallClock: Duration = .seconds(90)
    /// Output tokens per model turn, a safety net: a twenty-fifth of the context limit (4,000 at
    /// the default), so a finish turn fits a complete cited answer. Billing follows what the
    /// model writes, so the cap costs only the context it reserves.
    var maxOutputTokens: Int {
        get { outputTokens ?? max(1_500, maxTotalTokens / 25) }
        set { outputTokens = newValue }
    }
    private var outputTokens: Int?
    /// Tool calls from one turn run concurrently up to this many at a time.
    var maxConcurrentTools = 6
    /// Unusable replies, such as unparseable JSON, tolerated before the run stops.
    var maxMalformedReplies = 2
    /// Times one turn's request is sent again after a transient failure, such as HTTP 503.
    var maxRetries = 2
    /// The first retry's wait, doubling after; a provider's `Retry-After` replaces it.
    var retryDelay: Duration = .seconds(1)
    /// Context size: the tokens of one request, its input plus the output cap. Never summed across
    /// turns; passages that weren't kept leave the context, so a run can go deeper.
    var maxTotalTokens = 100_000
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
    /// Label passages that tools return (`p1`, `p2`, …) so the finish arguments can cite them.
    /// The labels are recorded in `AgentRun.evidence`.
    var labelsPassages = false
    /// Passages a turn returns stay in full for one more turn, where the model keeps what it
    /// needs with a commit tool; the rest are then replaced by their labels. Needs `labelsPassages`.
    var stagesPassages = false
    /// The clock and time zone for dates tools show; nil leaves plain UTC dates.
    var time: AgentTimeContext? = nil
}

enum AgentLimitKind: String, Sendable, Equatable {
    case turns, toolCalls, time, tokens, malformedReplies

    /// The limit's name for status text, such as "Context limit".
    var title: String {
        switch self {
        case .turns: "Turn limit"
        case .toolCalls: "Tool call limit"
        case .time: "Time limit"
        case .tokens: "Context limit"
        case .malformedReplies: "Reply limit"
        }
    }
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
    var usage = AgentUsage.zero
    var duration: Duration = .zero
    var mode: AgentToolMode = .native
    var trace: [AgentTraceEntry] = []
    /// What each request's context held, one per model turn.
    var contexts: [AgentContextProfile] = []
}

/// One request's context: reported sizes and what filled it, by part.
struct AgentContextProfile: Sendable, Equatable {
    var turn: Int
    /// Reported by the provider; nil when the reply had no usage.
    var inputTokens: Int?
    var cachedTokens: Int?
    var outputTokens: Int?
    /// The loop's estimate before sending, which the context limit checks.
    var estimatedTokens: Int
    /// UTF-8 bytes per part: `instructions`, `tools`, `input`, `calls`, `results.<tool>`, `notes`.
    var bytes: [String: Int]

    var foundation: [String: Any] {
        [
            "turn": turn, "inputTokens": inputTokens ?? NSNull(), "cachedTokens": cachedTokens ?? NSNull(),
            "outputTokens": outputTokens ?? NSNull(), "estimatedTokens": estimatedTokens, "bytes": bytes,
        ]
    }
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
    /// A tool call's name arrived while the reply still streams, such as `finish` before its arguments.
    case modelCalling(turn: Int, tool: String)
    /// A streaming tool's arguments so far, usually incomplete JSON, such as an answer being written.
    case modelWriting(turn: Int, tool: String, arguments: String)
    case modelReplied(turn: Int, toolCalls: Int, usage: AgentUsage?)
    /// The turn's request failed transiently and is sent again; anything it streamed is discarded.
    case modelRetrying(turn: Int)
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
    /// The passages tools labelled, when the task asked for labels.
    var evidence: AgentEvidence? = nil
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
        let evidence = task.labelsPassages ? AgentEvidence(commitsRequired: task.stagesPassages) : nil
        let run = Task.detached(priority: .userInitiated) {
            continuation.yield(.started(runID: id))
            // Tool calls run in child tasks, which inherit the run's context.
            let outcome = await AgentRunContext.$evidence.withValue(evidence) {
                await AgentRunContext.$time.withValue(task.time) { await loop.run() }
            }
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
        return AgentRun(id: id, events: events, outcome: run, evidence: evidence)
    }

    func cancel() { current?.cancel() }
}

private struct AgentDeadlineError: Error {}

/// Holds the receipt a client reports while its request fails, for the loop to record.
private final class AgentTransferReceipt: @unchecked Sendable {
    private let lock = NSLock()
    private var flow: DataFlow?
    func set(_ flow: DataFlow) { lock.withLock { self.flow = flow } }
    var value: DataFlow? { lock.withLock { flow } }
}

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
        /// The last request's input tokens and the size of the conversation it sent, so the next
        /// request's input is estimated as that plus what was appended since.
        var lastInputTokens = 0
        var lastRequestBytes = 0
        /// A plain-text reply was answered with a request to call finish.
        var askedForFinish = false
        /// Tool results with labelled passages, by message index, until they are compacted.
        var staged: [(message: Int, turn: Int, segments: [AgentTextSegment])] = []
        /// Kept passages whose text stayed in compacted results.
        var retained: [String: [AgentPassagePart]] = [:]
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
            let cancelled = Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
            state.outcome.ending = cancelled ? .cancelled : .failed(error.localizedDescription)
            if !cancelled {
                NetworkLog.logger.error(
                    "\(task.name, privacy: .public) failed on turn \(state.outcome.turns): \(AgentRetry.kind(error), privacy: .public)"
                )
            }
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
            compactStaged(state, turn: turn)
            // The last turn offers only the finish tool so a run that reaches a limit still answers.
            let budgetSpent = state.outcome.toolCalls >= limits.maxToolCalls
            // The context limit bounds each request: its estimated input plus the output cap.
            // An ordinary turn leaves headroom for its results, so the next turn can still finish.
            let context = estimatedInput(state) + limits.maxOutputTokens
            guard context <= limits.maxTotalTokens else { return .limit(.tokens) }
            let contextFull = context > limits.maxTotalTokens - Self.contextHeadroom(limits)
            // A finish turn needs a few seconds to write the answer.
            let timeShort = ContinuousClock.now.duration(to: deadline) < Self.finishTime(limits)
            let finalTurn =
                (turn == limits.maxTurns || budgetSpent || contextFull || timeShort) && !tools.finishSpecs.isEmpty
                && turn > 1
            if contextFull, !finalTurn { return .limit(.tokens) }
            if finalTurn {
                state.messages.append(
                    AgentMessage(role: .user, content: "Budget reached. Call finish now with what you have."))
            }
            else {
                appendBudget(state, turn: turn, deadline: deadline)
            }
            emit.yield(.turnStarted(turn: turn))
            let offered = finalTurn ? tools.finishSpecs : tools.specs
            var profile = AgentContextProfile(
                turn: turn, estimatedTokens: estimatedInput(state), bytes: Self.contextBytes(state.messages, offered))
            let reply: AgentModelReply
            do { reply = try await request(state, turn: turn, offered: offered, deadline: deadline) }
            catch {
                // A failed, timed-out or stopped request may still be billed, and its usage is
                // unknown, so the run's cost is too.
                state.outcome.usage.cost = nil
                throw error
            }
            state.lastRequestBytes = conversationBytes(state)
            profile.inputTokens = reply.usage?.inputTokens
            profile.cachedTokens = reply.usage?.cachedInputTokens
            profile.outputTokens = reply.usage?.outputTokens
            state.outcome.contexts.append(profile)
            state.trace(
                "context",
                "turn \(turn): input \(profile.inputTokens.map(String.init) ?? "?") (cached \(profile.cachedTokens.map(String.init) ?? "?")), estimate \(profile.estimatedTokens); "
                    + profile.bytes.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
            if let usage = reply.usage {
                state.outcome.usage = state.outcome.usage + usage
                state.lastInputTokens = usage.inputTokens
            }
            else {
                // No usage reported: estimate the request by size, erring high. The run's cost is now unknown.
                state.outcome.usage.cost = nil
                state.lastInputTokens = Self.tokens(bytes: state.lastRequestBytes + Self.specBytes(tools.specs))
            }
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
                    // A task with a finish tool expects its answer there; ask once while turns
                    // remain. A second plain reply is kept as the answer.
                    if !tools.finishSpecs.isEmpty, !finalTurn, turn < limits.maxTurns, !state.askedForFinish {
                        state.askedForFinish = true
                        state.messages.append(
                            AgentMessage(role: .assistant, content: reply.content, reasoning: reply.reasoning))
                        state.messages.append(AgentMessage(role: .user, content: "Call finish with your answer."))
                        continue
                    }
                    state.outcome.answer = reply.content
                    return .answered
                }
                state.malformed += 1
                guard state.malformed <= limits.maxMalformedReplies else { return .limit(.malformedReplies) }
                state.messages.append(
                    AgentMessage(role: .assistant, content: reply.content, reasoning: reply.reasoning))
                state.messages.append(
                    AgentMessage(
                        role: .user,
                        content: reply.finishReason == "length"
                            ? "Your reply was cut off. Reply with shorter tool calls."
                            : "Reply with tool calls as instructed."))
                continue
            }
            state.messages.append(
                AgentMessage(role: .assistant, content: reply.content, toolCalls: calls, reasoning: reply.reasoning))
            // The finish tool may repair its arguments instead of asking again when no turn remains.
            let lastChance = finalTurn || turn == limits.maxTurns
            if let ending = try await execute(
                calls, turn: turn, lastChance: lastChance, state: state, deadline: deadline)
            {
                return ending
            }
            if finalTurn {
                return budgetSpent
                    ? .limit(.toolCalls) : contextFull ? .limit(.tokens) : timeShort ? .limit(.time) : .limit(.turns)
            }
        }
        return state.outcome.toolCalls >= limits.maxToolCalls ? .limit(.toolCalls) : .limit(.turns)
    }

    /// Before turn `turn`, results from turns before the previous one keep only committed
    /// passages; the model had the previous turn to keep what it needs.
    private func compactStaged(_ state: State, turn: Int) {
        guard task.stagesPassages, let evidence = AgentRunContext.evidence else { return }
        let due = state.staged.filter { $0.turn < turn - 1 }
        guard !due.isEmpty else { return }
        state.staged.removeAll { $0.turn < turn - 1 }
        for item in due where state.messages.indices.contains(item.message) {
            state.messages[item.message].content = AgentTextSegment.compacted(
                item.segments, keeping: evidence.isCommitted)
            for segment in Self.shown(item.segments) where evidence.isCommitted(segment.label ?? "") {
                state.retained[segment.label ?? "", default: []].append(segment.part)
            }
        }
        updateVisible(state)
    }

    /// Tells the run's evidence which passages the conversation holds in full now.
    private func updateVisible(_ state: State) {
        var shown = state.retained
        for segment in state.staged.flatMap({ Self.shown($0.segments) }) {
            shown[segment.label ?? "", default: []].append(segment.part)
        }
        AgentRunContext.evidence?.setVisible(shown)
    }

    /// Labelled segments that show text, leaving out mentions such as "text shown before".
    private static func shown(_ segments: [AgentTextSegment]) -> [AgentTextSegment] {
        segments.filter { $0.label != nil && $0.full && !$0.text.isEmpty }
    }

    /// Bytes per context part, to find what fills a request.
    static func contextBytes(_ messages: [AgentMessage], _ offered: [AgentToolSpec]) -> [String: Int] {
        var bytes: [String: Int] = ["tools": specBytes(offered)]
        var toolNames: [String: String] = [:]
        var sawInput = false
        for message in messages {
            let size = message.content.utf8.count
            switch message.role {
            case .system: bytes["instructions", default: 0] += size
            case .user:
                bytes[sawInput ? "notes" : "input", default: 0] += size
                sawInput = true
            case .assistant:
                for call in message.toolCalls { toolNames[call.id] = call.name }
                bytes["calls", default: 0] +=
                    size + message.toolCalls.reduce(0) { $0 + $1.name.utf8.count + $1.arguments.utf8.count }
            case .tool:
                bytes["results." + (message.toolCallID.flatMap { toolNames[$0] } ?? "other"), default: 0] += size
            }
        }
        return bytes
    }

    /// Tokens kept beyond the output cap for the finish turn's own messages, such as the budget note.
    static let finishMargin = 300
    static let bytesPerToken = 3

    /// Replaces passage parts that `shown` covers with a mention, such as
    /// `p3. <path> … (text shown before)`. A part not yet shown keeps its text.
    static func namingRepeats(_ result: AgentToolResult, shown: [String: [AgentPassagePart]]) -> AgentToolResult {
        guard let segments = result.segments, segments.contains(where: { $0.full && $0.isCovered(by: shown) })
        else { return result }
        var named = result
        named.segments = segments.map { segment in
            guard let label = segment.label, segment.full, segment.isCovered(by: shown) else { return segment }
            // A passage's first line names it when the text follows on later lines; otherwise its label does.
            let lines = segment.text.split(separator: "\n", maxSplits: 1)
            let name = lines.count > 1 ? String(lines[0]) : label
            return AgentTextSegment(
                label: label, text: name + " (text shown before)\n", full: false, range: segment.range)
        }
        named.text = named.segments?.map(\.text).joined() ?? result.text
        return named
    }

    /// The note on a result cut after another cut result in the same turn.
    static let shortCutNote = "[Cut to fit the context limit.]"

    /// Cuts a result to at most `bytes`, note included, at whole segments or lines. The first cut
    /// result in a turn says how to narrow; later ones get the short note, or nothing when even
    /// that doesn't fit. Returns whether it cut.
    static func fit(_ result: AgentToolResult, bytes: Int, detailed: Bool) -> (AgentToolResult, cut: Bool) {
        guard result.text.utf8.count > bytes else { return (result, false) }
        let long = { (left: Int) in
            "[Cut to fit the context limit: \(left) characters left out. Narrow the request: fewer queries, a smaller range, or a folder path.]"
        }
        // The count of left-out characters never has more digits than the whole result's.
        var note = detailed ? long(result.text.count) : shortCutNote
        if note.utf8.count + 1 > bytes { note = shortCutNote.utf8.count + 1 <= bytes ? shortCutNote : "" }
        let budget = max(0, bytes - note.utf8.count - 1)
        var parts =
            result.segments
            ?? result.text.split(separator: "\n", omittingEmptySubsequences: false).map {
                AgentTextSegment(label: nil, text: $0 + "\n")
            }
        var used = 0
        parts = Array(
            parts.prefix { part in
                used += part.text.utf8.count
                return used <= budget
            })
        let kept = parts.map(\.text).joined()
        if !note.isEmpty {
            if detailed && note != shortCutNote { note = long(result.text.count - kept.count) }
            parts.append(AgentTextSegment(label: nil, text: (kept.isEmpty || kept.hasSuffix("\n") ? "" : "\n") + note))
        }
        var fitted = result
        fitted.text = parts.map(\.text).joined()
        if result.segments != nil { fitted.segments = parts }
        return (fitted, true)
    }

    /// Room an ordinary turn leaves for its tool results: a quarter of the context limit.
    static func contextHeadroom(_ limits: AgentLimits) -> Int { limits.maxTotalTokens / 4 }

    /// Time kept for a finish turn: 15 seconds, or a sixth of a short time limit.
    static func finishTime(_ limits: AgentLimits) -> Duration { min(.seconds(15), limits.wallClock / 6) }

    /// Bytes per token, chosen low so estimates err high: English averages about 4, CJK about 3.
    private static func tokens(bytes: Int) -> Int { (bytes + bytesPerToken - 1) / bytesPerToken }

    private static func specBytes(_ specs: [AgentToolSpec]) -> Int {
        specs.reduce(0) { $0 + $1.name.utf8.count + $1.description.utf8.count + $1.parameters.text.utf8.count }
    }

    private func conversationBytes(_ state: State) -> Int {
        state.messages.reduce(0) { total, message in
            total + message.content.utf8.count + message.toolCalls.reduce(0) { $0 + $1.arguments.utf8.count + 32 }
        }
    }

    /// The next request's input: the last request's reported input plus everything appended since,
    /// such as the reply and tool results; before any reply, the whole conversation by size.
    private func estimatedInput(_ state: State) -> Int {
        let bytes = conversationBytes(state)
        guard state.lastInputTokens > 0 else { return Self.tokens(bytes: bytes + Self.specBytes(tools.specs)) }
        let change = bytes - state.lastRequestBytes
        // Compaction shrinks the conversation; count removed text at 4 bytes per token so the
        // estimate still errs high.
        return change >= 0
            ? state.lastInputTokens + Self.tokens(bytes: change) : max(0, state.lastInputTokens + change / 4)
    }

    /// Tells the model what remains, at the end of the newest message: earlier messages never
    /// change, so the cached request prefix stays byte-identical.
    private func appendBudget(_ state: State, turn: Int, deadline: ContinuousClock.Instant) {
        guard let last = state.messages.indices.last else { return }
        let limits = task.limits
        let seconds = max(0, Int(ContinuousClock.now.duration(to: deadline) / .seconds(1)))
        let context = estimatedInput(state) + limits.maxOutputTokens
        let calls = max(0, limits.maxToolCalls - state.outcome.toolCalls)
        // In runs that keep passages, how many are kept so far, so keeping isn't left to the end.
        var kept = ""
        if task.stagesPassages, let count = AgentRunContext.evidence?.commits.count {
            kept = " Kept \(count) \(count == 1 ? "passage" : "passages") so far."
        }
        state.messages[last].content +=
            "\n\n[Budget: context \(context) of \(limits.maxTotalTokens) tokens; \(seconds) seconds left.\(kept) Safety limits: turn \(turn) of \(limits.maxTurns), \(calls) tool calls left.]"
    }

    /// Sends one turn. A provider that rejects tool definitions switches the run to JSON replies once.
    private func request(
        _ state: State, turn: Int, offered: [AgentToolSpec], deadline: ContinuousClock.Instant
    ) async throws -> AgentModelReply {
        let emit = emit
        let streamed = Set(offered.map(\.name).filter { tools.tool(named: $0)?.streamsArguments == true })
        var onArguments: (@Sendable (Int, String, String) -> Void)?
        if !streamed.isEmpty {
            onArguments = { (_: Int, name: String, arguments: String) in
                guard streamed.contains(name) else { return }
                let event = AgentEvent.modelWriting(turn: turn, tool: name, arguments: arguments)
                emit.yield(event)
            }
        }
        var retries = 0
        while true {
            // A backoff can resume late; a stopped or expired run sends nothing more.
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw AgentDeadlineError() }
            let mode = state.outcome.mode
            let unfinished = AgentTransferReceipt()
            let request = AgentModelRequest(
                messages: AgentPrompt.messages(state.messages, mode: mode, tools: offered),
                tools: mode == .native ? offered : [], maxOutputTokens: task.limits.maxOutputTokens,
                bodies: AgentPrompt.bodies(task: task, hasToolResults: state.outcome.toolCalls > 0),
                purpose: task.name, onToolCall: { emit.yield(.modelCalling(turn: turn, tool: $0)) },
                onToolArguments: onArguments,
                onUnfinishedTransfer: { unfinished.set($0) })
            do {
                let model = model
                let reply = try await Self.withDeadline(deadline) { try await model.respond(request) }
                if let flow = reply.dataFlow { record(flow, state: state) }
                state.pendingPaths = []
                return reply
            }
            catch {
                // A failed, timed-out or stopped request may already have carried meeting content.
                if let flow = unfinished.value {
                    record(flow, state: state)
                    state.pendingPaths = []
                }
                if case AgentModelError.toolsRejected(let code, let detail) = error, mode == .native {
                    state.trace("fallback", "tools rejected with HTTP \(code): \(detail) Using JSON replies.")
                    state.outcome.mode = .json
                    continue
                }
                // A transient failure sends the same request again, so earlier turns' work stays.
                // Nothing from the failed attempt joined the conversation, and no tool ran.
                guard retries < task.limits.maxRetries, !Task.isCancelled, AgentRetry.isTransient(error) else {
                    throw error
                }
                retries += 1
                let wait = AgentRetry.delay(after: error, retry: retries, base: task.limits.retryDelay)
                // Never wait past the run's deadline; the failure is more useful than a time limit.
                guard ContinuousClock.now.advanced(by: wait) < deadline else { throw error }
                // A reply that started streaming may be billed, and its usage is unknown.
                if AgentRetry.mayHaveBilled(error) { state.outcome.usage.cost = nil }
                let waited = Int(wait / .milliseconds(1))
                state.trace("retry", "turn \(turn): \(AgentRetry.kind(error)); retry \(retries) after \(waited) ms")
                NetworkLog.logger.notice(
                    "\(task.name, privacy: .public) turn \(turn): \(AgentRetry.kind(error), privacy: .public); retry \(retries) after \(waited) ms"
                )
                emit.yield(.modelRetrying(turn: turn))
                try await Task.sleep(for: wait)
            }
        }
    }

    /// Records the files whose content reached the provider for the first time in this request.
    private func record(_ flow: DataFlow, state: State) {
        let fresh = state.pendingPaths.filter { state.recordedPaths.insert($0).inserted }
        recorder?.record(flow, newPaths: fresh)
    }

    /// Runs one turn's calls. Returns an ending when the finish tool succeeded.
    private func execute(
        _ calls: [AgentToolCall], turn: Int, lastChance: Bool, state: State, deadline: ContinuousClock.Instant
    ) async throws -> AgentOutcome.Ending? {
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
            let result =
                if let finishTool = tool as? AgentFinishTool {
                    await Self.invoke { try await finishTool.finish(arguments, lastChance: lastChance) }
                }
                else {
                    await Self.invoke(tool, arguments)
                }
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

        // The turn's results together, cut notes included, leave room for a finish turn under the
        // context limit. Kept passages come first, then the rest in call order; each result keeps
        // room for every later one's note. A passage shown in full earlier in the turn is named again.
        let finishRoom = limits.maxOutputTokens + Self.finishMargin
        var room = max(0, limits.maxTotalTokens - finishRoom - estimatedInput(state)) * Self.bytesPerToken
        var cutBefore = false
        var shownThisTurn: [String: [AgentPassagePart]] = [:]
        var fitted: [Int: AgentToolResult] = [:]
        let first = prepared.indices.filter { results[$0]?.fitsFirst == true }
        let order = first + prepared.indices.filter { !first.contains($0) }
        for (position, index) in order.enumerated() {
            let later = (order.count - position - 1) * (Self.shortCutNote.utf8.count + 1)
            let unique = Self.namingRepeats(results[index] ?? .failure("The tool didn't run."), shown: shownThisTurn)
            let (result, cut) = Self.fit(unique, bytes: max(0, room - later), detailed: !cutBefore)
            cutBefore = cutBefore || cut
            room -= result.text.utf8.count
            for segment in Self.shown(result.segments ?? []) {
                shownThisTurn[segment.label ?? "", default: []].append(segment.part)
            }
            fitted[index] = result
        }
        // History keeps the native shape; JSON reply mode converts it per request.
        for (index, item) in prepared.enumerated() {
            guard let result = fitted[index] else { continue }
            state.trace(
                "tool",
                "\(item.activity.summary): \(result.isError ? "error" : "ok") \(result.count.map(String.init) ?? "-")")
            state.pendingPaths += result.paths
            // Visibility follows the fitted results, so a passage cut here shows again when kept.
            if let segments = result.segments, segments.contains(where: { $0.label != nil }) {
                state.staged.append((state.messages.count, turn, segments))
            }
            state.messages.append(AgentMessage(role: .tool, content: result.text, toolCallID: item.call.id))
        }
        updateVisible(state)
        return nil
    }

    private static func invoke(_ tool: any AgentTool, _ arguments: AgentJSON) async -> AgentToolResult {
        await invoke { try await tool.execute(arguments) }
    }

    private static func invoke(_ operation: () async throws -> AgentToolResult) async -> AgentToolResult {
        do { return try await operation() }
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
