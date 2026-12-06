import Foundation
import Testing

@testable import GdayMeetings

/// Live evaluation of the agent core against an OpenAI-compatible model, on the synthetic
/// library from experiments/agent-search. Runs only when AGENT_EVAL_CONFIG names a config
/// file and OPENAI_API_KEY is set; otherwise it returns immediately.
/// See experiments/agent-search/README.md.
struct AgentSearchLiveEvaluation {
    struct Config: Decodable {
        struct Model: Decodable {
            let name: String
            var reasoningEffort: String?
        }
        let library: String
        let queries: String
        let output: String
        let models: [Model]
        let instructions: String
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
        let embeddingCache: String
    }

    struct QuerySet: Decodable {
        struct Query: Decodable {
            let id: String
            let query: String
        }
        let today: String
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
        let index = try await EvalSearchIndex(
            library: library, key: key, cache: URL(fileURLWithPath: config.embeddingCache))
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
        let context =
            config.skipGuide == true ? AgentContext(guide: "", paths: []) : AgentContext.load(library: library)
        for model in config.models {
            let output = URL(fileURLWithPath: config.output).appendingPathComponent(model.name)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            let connection = AgentConnection(
                providerID: UUID(), name: "OpenAI", endpoint: "https://api.openai.com/v1", apiKey: key,
                model: model.name, reasoningEffort: model.reasoningEffort)
            try await withThrowingTaskGroup(of: Void.self) { group in
                var pending = queries[...]
                func add() {
                    guard let query = pending.popFirst() else { return }
                    group.addTask {
                        let recorder = EvalRecordingModel(base: OpenAIAgentModelClient(connection: connection))
                        let tools = try AgentToolRegistry(
                            AgentLibraryTools.standard(library: library, search: index) + [finish])
                        let task = AgentTask(
                            name: "Smart search", context: context, instructions: config.instructions,
                            input: "Today is \(querySet.today).\nSearch: \(query.query)", limits: limits)
                        let started = ContinuousClock.now
                        let run = await AgentRunner(model: recorder, tools: tools).start(task)
                        var activities: [[String: Any]] = []
                        for await event in run.events {
                            if case .toolFinished(let activity, let result) = event {
                                activities.append([
                                    "turn": activity.turn, "call": activity.summary, "result": result.summary,
                                    "count": result.count ?? 0, "error": result.isError,
                                ])
                            }
                        }
                        let outcome = await run.outcome.value
                        let record: [String: Any] = [
                            "id": query.id, "query": query.query, "model": model.name,
                            "reasoningEffort": model.reasoningEffort ?? NSNull(),
                            "ending": String(describing: outcome.ending),
                            "result": outcome.result?.foundation ?? NSNull(),
                            "answer": outcome.answer ?? NSNull(), "turns": outcome.turns,
                            "toolCalls": outcome.toolCalls,
                            "toolCounts": outcome.toolCounts, "inputTokens": outcome.usage.inputTokens,
                            "outputTokens": outcome.usage.outputTokens, "cachedTokens": outcome.usage.cachedInputTokens,
                            "seconds": Double(started.duration(to: .now) / .milliseconds(1)) / 1000,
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

/// Records each turn for the raw transcript under tmp/.
final class EvalRecordingModel: AgentModelClient, @unchecked Sendable {
    let base: any AgentModelClient
    private let lock = NSLock()
    private var lastMessages: [AgentMessage] = []
    private var replies: [[String: Any]] = []
    init(base: any AgentModelClient) { self.base = base }

    func respond(_ request: AgentModelRequest) async throws -> AgentModelReply {
        lock.withLock { lastMessages = request.messages }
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

/// A stand-in for Quick Search: OpenAI embeddings (256 dimensions) fused with BM25 by
/// reciprocal rank, over 3-row transcript windows plus summaries and notes. The app's
/// search fuses its local embeddings with BM25 the same way.
actor EvalSearchIndex: AgentSearchBackend {
    struct Passage {
        let meetingID: UUID
        let folder: String
        let title: String
        let createdAt: Date
        let tagIDs: Set<UUID>
        let file: String
        let start: Double?
        let end: Double?
        let text: String
        let tokens: [String: Int]
        var vector: [Float] = []
    }
    private var passages: [Passage] = []
    private var documentFrequency: [String: Int] = [:]
    private var averageLength = 1.0
    private let key: String
    private let cache: URL
    private var vectors: [String: [Float]] = [:]

    init(library: AgentLibrary, key: String, cache: URL) async throws {
        self.key = key
        self.cache = cache
        if let data = try? Data(contentsOf: cache),
            let stored = try? JSONDecoder().decode([String: [Float]].self, from: data)
        {
            vectors = stored
        }
        try await build(library)
    }

    private func build(_ library: AgentLibrary) async throws {
        let meetings = try library.children(try library.entry(AgentLibrary.meetingsFolder))
        var people: [String: String] = [:]
        for entry in try library.children(try library.entry(AgentLibrary.peopleFolder)) {
            if let json = try library.text(entry).flatMap(AgentJSON.parse), let id = json["id"]?.stringValue {
                people[id] = json["name"]?.stringValue
            }
        }
        for meeting in meetings where meeting.isDirectory {
            func json(_ name: String) -> AgentJSON? {
                (try? library.entry(meeting.path + "/" + name)).flatMap { try? library.text($0) }.flatMap(
                    AgentJSON.parse)
            }
            guard let metadata = json("metadata.json"), let id = metadata["id"]?.stringValue.flatMap(UUID.init) else {
                continue
            }
            let title = metadata["title"]?.stringValue ?? ""
            let created = Date(timeIntervalSinceReferenceDate: metadata["createdAt"]?.doubleValue ?? 0)
            let tags = Set((metadata["tagIDs"]?.arrayValue ?? []).compactMap { $0.stringValue.flatMap(UUID.init) })
            var speakers: [String: String] = [:]
            for speaker in json("content.json")?["speakers"]?.arrayValue ?? [] {
                if let sid = speaker["id"]?.stringValue {
                    speakers[sid] =
                        speaker["personID"]?.stringValue.flatMap { people[$0] } ?? speaker["label"]?.stringValue
                }
            }
            func add(_ file: String, _ start: Double?, _ end: Double?, _ text: String) {
                passages.append(
                    Passage(
                        meetingID: id, folder: meeting.path, title: title, createdAt: created, tagIDs: tags, file: file,
                        start: start, end: end, text: text, tokens: Self.tokens(title + " " + text)))
            }
            let rows =
                ((try? library.entry(meeting.path + "/transcript.jsonl")).flatMap { try? library.text($0) } ?? "")
                .split(separator: "\n").compactMap { AgentTranscriptReader.row($0, number: 0) }
            var index = 0
            while index < rows.count {
                let window = rows[index..<min(index + 3, rows.count)]
                let text = window.map { (($0.speakerID.flatMap { speakers[$0] }) ?? $0.speaker) + ": " + $0.text }
                    .joined(separator: " ")
                add("transcript.jsonl", window.first?.start, window.last?.end, text)
                index += 2
            }
            for file in ["summary.md", "notes.md"] {
                if let text = (try? library.entry(meeting.path + "/" + file)).flatMap({ try? library.text($0) }) {
                    add(file, nil, nil, text)
                }
            }
        }
        for passage in passages { for token in passage.tokens.keys { documentFrequency[token, default: 0] += 1 } }
        averageLength =
            Double(passages.reduce(0) { $0 + $1.tokens.values.reduce(0, +) }) / Double(max(1, passages.count))
        let texts = passages.map { $0.title + " — " + $0.text }
        try await embed(texts.filter { vectors[$0] == nil })
        for index in passages.indices { passages[index].vector = vectors[texts[index]] ?? [] }
        try save()
    }

    private func save() throws {
        try JSONEncoder().encode(vectors).write(to: cache)
    }

    private func embed(_ texts: [String]) async throws {
        for start in stride(from: 0, to: texts.count, by: 128) {
            let batch = Array(texts[start..<min(start + 128, texts.count)])
            var request = URLRequest(url: URL(string: "https://api.openai.com/v1/embeddings")!)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "model": "text-embedding-3-small", "input": batch, "dimensions": 256,
            ])
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                let items = object["data"] as? [[String: Any]]
            else { throw AgentToolError("Embedding request failed.") }
            for item in items {
                guard let index = item["index"] as? Int, let vector = item["embedding"] as? [Double] else { continue }
                vectors[batch[index]] = vector.map(Float.init)
            }
        }
    }

    static func tokens(_ text: String) -> [String: Int] {
        var counts: [String: Int] = [:]
        var word = ""
        var previousCJK: Character?
        func flush() {
            if word.count > 1 || word.first?.isNumber == true { counts[word, default: 0] += 1 }
            word = ""
        }
        for character in text.lowercased() {
            if character.unicodeScalars.first.map({ (0x4E00...0x9FFF).contains($0.value) }) == true {
                flush()
                counts[String(character), default: 0] += 1
                if let previous = previousCJK { counts[String(previous) + String(character), default: 0] += 1 }
                previousCJK = character
            }
            else if character.isLetter || character.isNumber || character == "-" {
                previousCJK = nil
                word.append(character)
            }
            else {
                previousCJK = nil
                flush()
            }
        }
        flush()
        return counts
    }

    func search(_ query: String, limit: Int, filters: AgentSearchFilters) async throws -> [AgentSearchPassage] {
        if vectors[query] == nil {
            try await embed([query])
            try? save()
        }
        let queryVector = vectors[query] ?? []
        let queryTokens = Self.tokens(query)
        let total = Double(passages.count)
        var dense: [(Int, Float)] = []
        var lexical: [(Int, Double)] = []
        for (index, passage) in passages.enumerated() {
            if !filters.meetings.isEmpty, !filters.meetings.contains(passage.meetingID) { continue }
            if !filters.excludingTags.isDisjoint(with: passage.tagIDs) { continue }
            if let after = filters.after, passage.createdAt < after { continue }
            if let before = filters.before, passage.createdAt >= before { continue }
            dense.append((index, zip(queryVector, passage.vector).reduce(0) { $0 + $1.0 * $1.1 }))
            let length = Double(passage.tokens.values.reduce(0, +))
            var score = 0.0
            for (token, _) in queryTokens {
                guard let frequency = passage.tokens[token].map(Double.init) else { continue }
                let df = Double(documentFrequency[token] ?? 0)
                let idf = log(1 + (total - df + 0.5) / (df + 0.5))
                score += idf * frequency * 2.2 / (frequency + 1.2 * (0.25 + 0.75 * length / averageLength))
            }
            if score > 0 { lexical.append((index, score)) }
        }
        var fused: [Int: Double] = [:]
        for (rank, item) in dense.sorted(by: { $0.1 > $1.1 }).prefix(200).enumerated() {
            fused[item.0, default: 0] += 1 / (60 + Double(rank + 1))
        }
        for (rank, item) in lexical.sorted(by: { $0.1 > $1.1 }).prefix(200).enumerated() {
            fused[item.0, default: 0] += 1 / (60 + Double(rank + 1))
        }
        return fused.sorted { $0.value > $1.value }.prefix(limit).map { index, score in
            let passage = passages[index]
            return AgentSearchPassage(
                meetingID: passage.meetingID, title: passage.title, path: passage.folder + "/" + passage.file,
                start: passage.start, end: passage.end, score: score, text: passage.text, createdAt: passage.createdAt)
        }
    }
}
