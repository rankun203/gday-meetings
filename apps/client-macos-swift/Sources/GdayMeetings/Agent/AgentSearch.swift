import Foundation

/// A passage found by meaning, with where to read more.
struct AgentSearchPassage: Sendable, Equatable, Codable {
    let meetingID: UUID
    let title: String
    /// Library-relative file the passage came from, such as `meetings/<folder>/transcript.jsonl`.
    let path: String
    let start: Double?
    let end: Double?
    let score: Double?
    let text: String
    var createdAt: Date? = nil
}

struct AgentSearchFilters: Sendable, Equatable {
    var people: Set<UUID> = []
    var excludingTags: Set<UUID> = []
    var meetings: Set<UUID> = []
    var after: Date? = nil
    var before: Date? = nil
}

/// Dense retrieval the `search` tool calls. The app adapts its Fast search provider.
protocol AgentSearchBackend: Sendable {
    func search(_ query: String, limit: Int, filters: AgentSearchFilters) async throws -> [AgentSearchPassage]
}

struct AgentSearchTool: AgentTool {
    let backend: any AgentSearchBackend
    var capability: AgentToolCapability { .read }
    static let maxQueries = 8

    var spec: AgentToolSpec {
        AgentToolSpec(
            name: "search",
            description:
                "Find passages by meaning across meetings. Returns passages with meeting, file, time range and score. Run several phrasings at once with queries.",
            parameters: AgentSchema.object([
                "query": AgentSchema.string("What to find, in natural language."),
                "queries": AgentSchema.strings("Several queries at once, up to 8."),
                "limit": AgentSchema.integer("Passages per query, up to 50. Default 20."),
                "people": AgentSchema.strings("Person IDs whose speech to favor."),
                "excludeTags": AgentSchema.strings("Tag IDs whose meetings to skip."),
                "meetings": AgentSchema.strings("Meeting IDs or folders to search within."),
                "after": AgentSchema.string("Only meetings on or after this date, YYYY-MM-DD."),
                "before": AgentSchema.string("Only meetings before this date, YYYY-MM-DD."),
            ]))
    }

    static func queries(_ arguments: AgentJSON) -> [String] {
        var queries = arguments["queries"]?.arrayValue?.compactMap(\.stringValue) ?? []
        if let query = arguments["query"]?.stringValue { queries.insert(query, at: 0) }
        var seen: Set<String> = []
        return queries.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
            .prefix(maxQueries).map { $0 }
    }

    func summarize(_ arguments: AgentJSON) -> String {
        "search " + Self.queries(arguments).map(AgentLibraryTools.quoted).joined(separator: ", ")
    }

    func execute(_ arguments: AgentJSON) async throws -> AgentToolResult {
        let queries = Self.queries(arguments)
        guard !queries.isEmpty else { throw AgentToolError("Missing query.") }
        let limit = arguments.optionalInt("limit", default: 20, range: 1...50)
        let filters = try Self.filters(arguments)
        let backend = backend
        let results = try await withThrowingTaskGroup(of: (Int, Result<[AgentSearchPassage], Error>).self) { group in
            for (index, query) in queries.enumerated() {
                group.addTask {
                    do { return (index, .success(try await backend.search(query, limit: limit, filters: filters))) }
                    catch is CancellationError { throw CancellationError() }
                    catch { return (index, .failure(error)) }
                }
            }
            var results = [Result<[AgentSearchPassage], Error>](repeating: .success([]), count: queries.count)
            for try await (index, result) in group { results[index] = result }
            return results
        }
        var sections: [String] = []
        var payload: [AgentJSON] = []
        var paths: Set<String> = []
        var total = 0
        var failures = 0
        for (query, result) in zip(queries, results) {
            switch result {
            case .failure(let error):
                failures += 1
                sections.append("search \(AgentLibraryTools.quoted(query)): Error: \(error.localizedDescription)")
                payload.append(["query": .string(query), "error": .string(error.localizedDescription)])
            case .success(let passages):
                total += passages.count
                paths.formUnion(passages.map(\.path))
                let lines = passages.enumerated().map { index, passage in
                    var line = "\(index + 1). \(passage.path)"
                    if let start = passage.start {
                        line += " [\(AgentText.time(start))-\(AgentText.time(passage.end ?? start))]"
                    }
                    line += " \(passage.title)"
                    if let created = passage.createdAt {
                        line += " · " + created.formatted(.iso8601.year().month().day())
                    }
                    if let score = passage.score { line += String(format: " (%.3f)", score) }
                    return line + "\n   " + String(passage.text.prefix(700)).replacingOccurrences(of: "\n", with: " ")
                }
                sections.append(
                    "search \(AgentLibraryTools.quoted(query)): \(passages.count) passages\n"
                        + lines.joined(separator: "\n"))
                let encoded = (try? JSONEncoder().encode(passages)).flatMap {
                    try? JSONDecoder().decode(AgentJSON.self, from: $0)
                }
                payload.append(["query": .string(query), "passages": encoded ?? .array([])])
            }
        }
        return AgentToolResult(
            text: sections.joined(separator: "\n\n"), summary: "\(total) passages", count: total,
            counts: ["searches": queries.count, "failed": failures], paths: paths.sorted(),
            payload: ["searches": .array(payload)], isError: failures == queries.count)
    }

    /// Passages per query from a `search` result payload, for the task consumer.
    static func passages(from result: AgentToolResult) -> [(query: String, passages: [AgentSearchPassage])] {
        let decoder = JSONDecoder()
        return (result.payload?["searches"]?.arrayValue ?? []).compactMap { item in
            guard let query = item["query"]?.stringValue else { return nil }
            let passages =
                item["passages"].flatMap { try? JSONEncoder().encode($0) }
                .flatMap { try? decoder.decode([AgentSearchPassage].self, from: $0) } ?? []
            return (query, passages)
        }
    }

    static func filters(_ arguments: AgentJSON) throws -> AgentSearchFilters {
        func ids(_ key: String) -> Set<UUID> {
            Set(
                (arguments[key]?.arrayValue ?? []).compactMap(\.stringValue).compactMap { value in
                    UUID(uuidString: value)
                        ?? MeetingFolderLocation.identity((value as NSString).lastPathComponent)
                })
        }
        func date(_ key: String) throws -> Date? {
            guard let text = arguments[key]?.stringValue, !text.isEmpty else { return nil }
            guard let date = try? Date(text, strategy: .iso8601.year().month().day()) else {
                throw AgentToolError("Use YYYY-MM-DD for \(key).")
            }
            return date
        }
        return AgentSearchFilters(
            people: ids("people"), excludingTags: ids("excludeTags"), meetings: ids("meetings"),
            after: try date("after"), before: try date("before"))
    }
}

/// Adapts a `SearchProvider` (the Fast search provider) to the `search` tool.
struct AgentProviderSearchBackend: AgentSearchBackend {
    let provider: any SearchProvider
    let library: AgentLibrary
    let folders: AgentMeetingFolders

    init(provider: any SearchProvider, library: AgentLibrary) {
        self.provider = provider
        self.library = library
        folders = AgentMeetingFolders(library: library)
    }

    func search(_ query: String, limit: Int, filters: AgentSearchFilters) async throws -> [AgentSearchPassage] {
        // Date and meeting filters apply after retrieval, so ask for more when they narrow results.
        let narrowed = !filters.meetings.isEmpty || filters.after != nil || filters.before != nil
        let request = ProviderSearchRequest(
            query: query, mode: .semantic, limit: narrowed ? max(limit * 5, 100) : limit,
            excludingTagIDs: filters.excludingTags, ranked: true, identifiedPeople: filters.people)
        for try await event in provider.search(request) {
            try Task.checkCancellation()
            guard event.value.isFinal else { continue }
            var passages: [AgentSearchPassage] = []
            for result in event.value.results {
                let created = result.passage?.createdAt ?? result.createdAt
                if !filters.meetings.isEmpty, !filters.meetings.contains(result.meetingID) { continue }
                if let after = filters.after, let created, created < after { continue }
                if let before = filters.before, let created, created >= before { continue }
                guard let folder = folders.folder(for: result.meetingID) else { continue }
                let file: MeetingFile =
                    switch result.passage?.kind {
                    case .notes?: .notes
                    case .summary?: .summary
                    case .title?: .metadata
                    default: .transcript
                    }
                passages.append(
                    AgentSearchPassage(
                        meetingID: result.meetingID, title: result.title, path: folder + "/" + file.relativePath,
                        start: result.passage?.start ?? result.audio?.start,
                        end: result.passage?.end ?? result.audio.map { $0.start + $0.duration },
                        score: result.scoreBreakdown?.total, text: AgentSecrets.redactText(result.excerpt),
                        createdAt: created))
                if passages.count == limit { break }
            }
            return passages
        }
        throw SearchProviderError.incompleteResponse
    }
}

/// Meeting ID → `meetings/<folder>`, from one scan of the meetings folder, refreshed on a miss.
final class AgentMeetingFolders: @unchecked Sendable {
    private let library: AgentLibrary
    private let lock = NSLock()
    private var folders: [UUID: String] = [:]
    private var missed: Set<UUID> = []

    init(library: AgentLibrary) { self.library = library }

    func folder(for id: UUID) -> String? {
        lock.withLock {
            if let folder = folders[id] { return folder }
            // Rescan once per unknown ID: the meeting may be new since the last scan.
            guard missed.insert(id).inserted else { return nil }
            scan()
            return folders[id]
        }
    }

    private func scan() {
        guard let meetings = try? library.entry(AgentLibrary.meetingsFolder),
            let children = try? library.children(meetings)
        else { return }
        for child in children where child.isDirectory {
            if let id = MeetingFolderLocation.identity(child.name) { folders[id] = child.path }
        }
    }
}

/// Records each model request in the Data Privacy history of every meeting whose files
/// first reached the provider in that request, as context chat does for its meetings.
/// Library-wide files, such as AGENTS.md and People records, have no history to record into.
struct AgentMeetingDataRecorder: AgentDataRecorder {
    let library: AgentLibrary

    func record(_ flow: DataFlow, newPaths: [String]) {
        var byMeeting: [String: [String]] = [:]
        for path in newPaths {
            guard let folder = AgentText.meetingFolder(path) else { continue }
            byMeeting[folder, default: []].append(String(path.dropFirst(folder.count + 1)))
        }
        for (folder, files) in byMeeting {
            guard let entry = try? library.entry(folder), entry.isDirectory else { continue }
            var meetingFlow = flow
            meetingFlow.filePaths = files.sorted()
            meetingFlow.bodies = files.sorted() + [flow.purpose + " instructions"]
            do {
                try DataEventJournal.append(
                    MeetingDataEvent(action: .sent, dataFlow: meetingFlow), directory: entry.url)
            }
            catch {
                NotificationCenter.default.post(name: DataEventJournal.writeFailure, object: entry.url)
            }
        }
    }
}
