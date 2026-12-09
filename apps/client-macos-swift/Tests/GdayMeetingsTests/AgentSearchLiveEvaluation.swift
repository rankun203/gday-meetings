import Foundation
import Testing

@testable import GdayMeetings

/// Live evaluation of the agent core against an OpenAI-compatible model, on a copy of a real
/// library searched with the app's Quick Search. Runs only when AGENT_EVAL_CONFIG names a config
/// file and OPENAI_API_KEY is set; otherwise it returns immediately.
/// See experiments/agent-search/README.md.
struct AgentSearchLiveEvaluation {
    struct Config: Decodable {
        struct Model: Decodable {
            let name: String
            /// Responses API reasoning effort, such as "low"; the app's default when absent, and the
            /// provider's own with "default". Chat Completions ignores it.
            var reasoningEffort: String?
            /// "automatic" (default), "responses" or "chatCompletions".
            var api: String?
            var endpoint: String?
        }
        let library: String
        let queries: String
        let output: String
        let models: [Model]
        /// Nil uses the app's Smart Search instructions.
        var instructions: String?
        var finishDescription: String?
        var maxTurns: Int?
        var maxToolCalls: Int?
        var maxOutputTokens: Int?
        var wallClockSeconds: Int?
        var concurrency: Int?
        var only: [String]?
        /// Ablation: run without the library's AGENTS.md.
        var skipGuide: Bool?
        /// Ablation: accept finish without checking that meeting folders exist.
        var validateFinish: Bool?
        /// "smart" runs the app's Smart Search task (items and a cited answer); otherwise candidates only.
        var task: String?
        /// Quick Search model, such as "granite-97m"; the default model when absent.
        var quickModel: String?
        /// The Quick Search index folder; the library's standard index folder when absent.
        var indexDirectory: String?
        /// "full" (default), "absolute" or "none"; see `AgentTimeContext.Style`.
        var timeContext: String?
        /// Time zone identifier for dates; else the offset in `today`, else this Mac's.
        var timeZone: String?
        /// First day of the week, 1 (Sunday) to 7; this Mac's setting when absent.
        var firstWeekday: Int?
    }

    struct QuerySet: Decodable {
        struct Query: Decodable {
            let id: String
            let query: String
        }
        /// `YYYY-MM-DD` (noon local time) or an ISO 8601 date-time; the current time when absent.
        var today: String?
        let queries: [Query]
    }

    @Test func runConfiguredEvaluation() async throws {
        guard let configPath = ProcessInfo.processInfo.environment["AGENT_EVAL_CONFIG"],
            let key = ProcessInfo.processInfo.environment["OPENAI_API_KEY"], !key.isEmpty
        else { return }
        let config = try JSONDecoder().decode(Config.self, from: Data(contentsOf: URL(fileURLWithPath: configPath)))
        let querySet = try JSONDecoder().decode(
            QuerySet.self, from: Data(contentsOf: URL(fileURLWithPath: config.queries)))
        let root = URL(fileURLWithPath: config.library)
        _ = try AgentGuides.ensure(directory: root)
        let library = AgentLibrary(root: root)
        let index = try await Self.quickSearch(config, root: root, library: library)
        let queries = querySet.queries.filter { config.only?.contains($0.id) ?? true }
        // Folder IDs are long; a mistyped one is reported so the model can correct it.
        let validateFolders: @Sendable (AgentJSON) throws -> Void = { arguments in
            let meetings = (arguments["candidates"]?.arrayValue ?? []).compactMap { $0["meeting"]?.stringValue }
            let unknown = meetings.filter { (try? library.entry($0))?.isDirectory != true }
            guard unknown.isEmpty else {
                throw AgentToolError(
                    "No such meeting folder: \(unknown.joined(separator: ", ")). Copy folder paths exactly.")
            }
        }
        let finish = AgentFinishTool(
            description: config.finishDescription
                ?? "Return the meetings that answer the search, best first. Empty when nothing matches.",
            parameters: AgentSchema.object(
                [
                    "candidates": [
                        "type": "array",
                        "items": AgentSchema.object(
                            [
                                "meeting": AgentSchema.string("Meeting folder, such as meetings/<folder>."),
                                "reason": AgentSchema.string("A few words."),
                                "start": AgentSchema.number("Seconds of the best passage, if any."),
                            ], required: ["meeting", "reason"]),
                    ]
                ], required: ["candidates"]),
            validate: config.validateFinish == false ? nil : validateFolders)
        var limits = AgentLimits()
        if let value = config.maxTurns { limits.maxTurns = value }
        if let value = config.maxToolCalls { limits.maxToolCalls = value }
        if let value = config.maxOutputTokens { limits.maxOutputTokens = value }
        if let value = config.wallClockSeconds { limits.wallClock = .seconds(value) }
        var time = AgentTimeContext(
            now: Self.date(querySet.today), timeZone: Self.timeZone(config.timeZone, today: querySet.today),
            style: config.timeContext.flatMap(AgentTimeContext.Style.init(rawValue:)) ?? .full)
        if let value = config.firstWeekday, (1...7).contains(value) { time.firstWeekday = value }
        let context =
            config.skipGuide == true ? AgentContext(guide: "", paths: []) : AgentContext.load(library: library)
        for model in config.models {
            // One folder per model, API and effort, so variants of one model don't overwrite each other.
            let folder = [model.name, model.api, model.reasoningEffort].compactMap { $0 }.joined(separator: "-")
            let output = URL(fileURLWithPath: config.output).appendingPathComponent(folder)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            let connection = AgentConnection(
                providerID: UUID(), name: "OpenAI", endpoint: model.endpoint ?? "https://api.openai.com/v1",
                apiKey: key,
                model: model.name,
                // Unset follows the app's default; "default" leaves the provider's own.
                reasoningEffort: model.reasoningEffort == "default"
                    ? nil : model.reasoningEffort ?? AgentConnection.responsesReasoningEffort,
                api: model.api.flatMap(AgentAPIPreference.init(rawValue:)) ?? .automatic)
            try await withThrowingTaskGroup(of: Void.self) { group in
                var pending = queries[...]
                func add() {
                    guard let query = pending.popFirst() else { return }
                    group.addTask {
                        let recorder = EvalRecordingModel(base: OpenAIAgentModelClient(connection: connection))
                        let smart = config.task == "smart"
                        let tools = try AgentToolRegistry(
                            smart
                                ? SmartSearchTask.tools(library: library, search: index)
                                : AgentLibraryTools.standard(library: library, search: index) + [finish])
                        // Smart Search keeps the app's finish checks and labels; instructions come from the config.
                        let task = AgentTask(
                            name: "Smart search", context: context,
                            instructions: config.instructions ?? SmartSearchTask.instructions,
                            input: SmartSearchTask.input(query: query.query, time: time), limits: limits,
                            labelsPassages: smart, stagesPassages: smart, time: time)
                        let started = ContinuousClock.now
                        func elapsed() -> Double { Double(started.duration(to: .now) / .milliseconds(1)) / 1000 }
                        let run = await AgentRunner(model: recorder, tools: tools).start(task)
                        var activities: [[String: Any]] = []
                        // Progressive milestones, as the app would show them.
                        // The first search with passages; in staged runs results appear only once passages are kept.
                        var firstSearch: Double?
                        var firstKept: Double?
                        var firstGlance: Double?
                        var firstAnswerText: Double?
                        for await event in run.events {
                            switch event {
                            case .toolFinished(let activity, let result):
                                activities.append([
                                    "turn": activity.turn, "call": activity.summary, "result": result.summary,
                                    "count": result.count ?? 0, "error": result.isError, "seconds": elapsed(),
                                ])
                                if activity.name == "search", (result.count ?? 0) > 0, firstSearch == nil {
                                    firstSearch = elapsed()
                                }
                                if activity.name == "commit", !result.isError, firstKept == nil {
                                    firstKept = elapsed()
                                }
                                if activity.name == "glance", !result.isError, firstGlance == nil {
                                    firstGlance = elapsed()
                                }
                            case .modelWriting(_, _, let arguments):
                                if firstAnswerText == nil, arguments.contains("\"text\"") {
                                    firstAnswerText = elapsed()
                                }
                            default:
                                break
                            }
                        }
                        let outcome = await run.outcome.value
                        // What the model saw under each cited label, for the faithfulness judge.
                        let shown = recorder.labelledPassages()
                        let passages: [String: Any] = Dictionary(
                            uniqueKeysWithValues: (run.evidence?.all ?? []).map { entry in
                                (
                                    entry.label,
                                    [
                                        "path": entry.path, "kind": entry.kind.rawValue,
                                        "start": entry.start ?? NSNull(),
                                        "section": entry.section ?? NSNull(), "text": shown[entry.label] ?? "",
                                    ] as [String: Any]
                                )
                            })
                        let record: [String: Any] = [
                            "passages": passages,
                            "id": query.id, "query": query.query, "model": model.name,
                            "reasoningEffort": model.reasoningEffort ?? NSNull(),
                            "ending": String(describing: outcome.ending),
                            "result": outcome.result?.foundation ?? NSNull(),
                            "answer": outcome.answer ?? NSNull(), "turns": outcome.turns,
                            "toolCalls": outcome.toolCalls,
                            "toolCounts": outcome.toolCounts, "inputTokens": outcome.usage.inputTokens,
                            "outputTokens": outcome.usage.outputTokens, "cachedTokens": outcome.usage.cachedInputTokens,
                            "seconds": elapsed(), "api": model.api ?? "automatic",
                            "firstResultSeconds": (task.stagesPassages ? firstKept : firstSearch) ?? NSNull(),
                            "firstSearchSeconds": firstSearch ?? NSNull(),
                            "kept": (run.evidence?.commits ?? []).map {
                                ["label": $0.entry.label, "path": $0.entry.path, "reason": $0.reason]
                            },
                            "contexts": outcome.contexts.map(\.foundation),
                            "firstGlanceSeconds": firstGlance ?? NSNull(),
                            "firstAnswerTextSeconds": firstAnswerText ?? NSNull(),
                            "mode": outcome.mode.rawValue, "activities": activities,
                            "transcript": recorder.transcript(),
                        ]
                        let data = try JSONSerialization.data(
                            withJSONObject: record, options: [.prettyPrinted, .sortedKeys])
                        try data.write(to: output.appendingPathComponent(query.id + ".json"))
                    }
                }
                for _ in 0..<(config.concurrency ?? 4) { add() }
                while try await group.next() != nil { add() }
            }
        }
    }
}

extension AgentSearchLiveEvaluation {
    /// The app's Quick Search over an existing library: its index, local model and batched
    /// multi-query search, exactly as Smart Search uses it. Nothing is written to the library.
    static func quickSearch(_ config: Config, root: URL, library: AgentLibrary) async throws -> any AgentSearchBackend {
        let configuration = QuickSearchConfiguration(
            semanticModel: config.quickModel.flatMap(SemanticModelID.init(rawValue:)), speakerMatchBoost: nil)
        let indexDirectory =
            config.indexDirectory.map { URL(fileURLWithPath: $0) } ?? LibraryPaths(root).index.directory
        let index = try SemanticSearchIndex(
            directory: root, indexDirectory: indexDirectory, providerKey: ProviderKey.quickSearch)
        // A manager rooted in the evaluated library, so evaluation never touches the app's own models folder.
        let manager = await MainActor.run {
            LocalModelManager(root: LibraryPaths(root).models)
        }
        var provider = SemanticSearchProvider(
            id: UUID(), configuration: configuration, directory: root, index: index,
            encoder: QueryEmbeddingCache(
                base: CoreMLSemanticEmbedding(modelID: configuration.selectedModel, manager: manager, usage: .query)))
        provider.logsSearch = false
        try await provider.prepare()
        return AgentProviderSearchBackend(provider: provider, library: library)
    }

    static func timeZone(_ identifier: String?, today: String?) -> TimeZone {
        if let identifier, let zone = TimeZone(identifier: identifier) { return zone }
        // `2026-12-06T22:00:00+08:00` carries its offset.
        if let today, today.count > 19, let sign = today.dropFirst(19).first(where: { $0 == "+" || $0 == "-" }) {
            let offset = today.split(separator: sign).last.map(String.init) ?? ""
            let parts = offset.split(separator: ":").compactMap { Int($0) }
            if parts.count == 2,
                let zone = TimeZone(secondsFromGMT: (sign == "-" ? -1 : 1) * (parts[0] * 3600 + parts[1] * 60))
            {
                return zone
            }
        }
        if today?.hasSuffix("Z") == true { return TimeZone(identifier: "UTC")! }
        return .current
    }

    static func date(_ text: String?) -> Date {
        guard let text else { return Date() }
        if let value = try? Date(text, strategy: .iso8601) { return value }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let parts = text.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return Date() }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12)) ?? Date()
    }
}

/// Records each turn for the raw transcript in the run record.
final class EvalRecordingModel: AgentModelClient, @unchecked Sendable {
    let base: any AgentModelClient
    private let lock = NSLock()
    private var lastMessages: [AgentMessage] = []
    /// Every distinct text shown under each label across all requests: a label can carry
    /// successive portions of one section, and later requests compact passages that weren't
    /// kept or refer back to text shown before, so the last request alone can lose evidence.
    private var shownPassages: [String: [String]] = [:]
    private var replies: [[String: Any]] = []
    init(base: any AgentModelClient) { self.base = base }

    func respond(_ request: AgentModelRequest) async throws -> AgentModelReply {
        let shown = Self.labelledPassages(in: request.messages)
        lock.withLock {
            lastMessages = request.messages
            for (label, text) in shown where !(shownPassages[label] ?? []).contains(text) {
                shownPassages[label, default: []].append(text)
            }
        }
        let reply = try await base.respond(request)
        lock.withLock {
            replies.append([
                "content": reply.content, "finish": reply.finishReason ?? NSNull(),
                "calls": reply.toolCalls.map { ["name": $0.name, "arguments": $0.arguments] },
                "input": reply.usage?.inputTokens ?? 0, "output": reply.usage?.outputTokens ?? 0,
            ])
        }
        return reply
    }

    /// Text under each passage label, as first shown in any request's tool results.
    func labelledPassages() -> [String: String] {
        lock.withLock { shownPassages.mapValues { $0.joined(separator: "\n…\n") } }
    }

    /// Text under each passage label in these tool results, up to the next label. Placeholders
    /// for compacted or repeated passages carry no text, so they don't count.
    static func labelledPassages(in messages: [AgentMessage]) -> [String: String] {
        // `[p4] ## Heading`, `p2. path …` or `p7 [00:30-01:05] Name: text`.
        func marker(_ line: Substring) -> String? {
            var rest = line
            if rest.first == "[" { rest = rest.dropFirst() }
            guard rest.first == "p" else { return nil }
            let digits = rest.dropFirst().prefix { $0.isNumber }
            guard !digits.isEmpty else { return nil }
            let after = rest.dropFirst(1 + digits.count)
            guard after.hasPrefix("] ") || after.hasPrefix(". ") || after.hasPrefix(" ") else { return nil }
            return "p" + digits
        }
        var found: [String: String] = [:]
        for message in messages where message.role == .tool {
            var label: String?
            var text = ""
            func close() {
                if let label, found[label] == nil { found[label] = String(text.prefix(1500)) }
            }
            for line in message.content.split(separator: "\n", omittingEmptySubsequences: false) {
                if line.contains(" not kept; commit or read") || line.hasSuffix("(text shown before)") {
                    close()
                    label = nil
                }
                else if let found = marker(line) {
                    close()
                    label = found
                    text = String(line)
                }
                else if line.hasPrefix("search ") {
                    // A new query's section ends the previous passage.
                    close()
                    label = nil
                }
                else if label != nil {
                    text += "\n" + line
                }
            }
            close()
        }
        return found
    }

    func transcript() -> [String: Any] {
        lock.withLock {
            [
                "messages": lastMessages.dropFirst().map {
                    [
                        "role": $0.role.rawValue, "content": String($0.content.prefix(4000)),
                        "calls": $0.toolCalls.map(\.name),
                    ]
                },
                "replies": replies,
            ]
        }
    }
}
