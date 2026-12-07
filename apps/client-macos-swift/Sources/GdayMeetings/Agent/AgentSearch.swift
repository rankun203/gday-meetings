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
    var segmentID: UUID? = nil

    /// Identifies the passage within a run, so a repeated result keeps its citation label.
    var evidenceKey: String {
        if let start {
            return "\(path)@\(AgentTranscriptReader.number(start))-\(AgentTranscriptReader.number(end ?? start))"
        }
        return "\(path)#" + String(text.prefix(80))
    }

    func evidence(label: String, excerpt: String? = nil) -> AgentEvidenceEntry {
        AgentEvidenceEntry(
            label: label, meetingID: meetingID, path: path, kind: AgentEvidenceEntry.kind(path: path), start: start,
            end: end, segmentID: segmentID, excerpt: start == nil ? excerpt : nil)
    }
}

struct AgentSearchFilters: Sendable, Equatable {
    var people: Set<UUID> = []
    var excludingTags: Set<UUID> = []
    var meetings: Set<UUID> = []
    var after: Date? = nil
    var before: Date? = nil
}

/// Dense retrieval the `search` tool calls. The app adapts its Quick Search provider.
protocol AgentSearchBackend: Sendable {
    func search(_ query: String, limit: Int, filters: AgentSearchFilters) async throws -> [AgentSearchPassage]
    /// Several queries in one call, results in query order. A failed query doesn't fail the others.
    func searchBatch(_ queries: [String], limit: Int, filters: AgentSearchFilters) async throws
        -> [Result<[AgentSearchPassage], Error>]
}

extension AgentSearchBackend {
    /// Backends that can embed queries together override this.
    func searchBatch(_ queries: [String], limit: Int, filters: AgentSearchFilters) async throws
        -> [Result<[AgentSearchPassage], Error>]
    {
        try await concurrentSearch(queries, limit: limit, filters: filters)
    }

    /// One `search` per query, run concurrently.
    func concurrentSearch(_ queries: [String], limit: Int, filters: AgentSearchFilters) async throws
        -> [Result<[AgentSearchPassage], Error>]
    {
        try await withThrowingTaskGroup(of: (Int, Result<[AgentSearchPassage], Error>).self) { group in
            for (index, query) in queries.enumerated() {
                group.addTask {
                    do { return (index, .success(try await search(query, limit: limit, filters: filters))) }
                    catch is CancellationError { throw CancellationError() }
                    catch { return (index, .failure(error)) }
                }
            }
            var results = [Result<[AgentSearchPassage], Error>](repeating: .success([]), count: queries.count)
            for try await (index, result) in group { results[index] = result }
            return results
        }
    }
}

struct AgentSearchTool: AgentTool {
    let backend: any AgentSearchBackend
    var capability: AgentToolCapability { .read }
    static let maxQueries = 8

    var spec: AgentToolSpec {
        AgentToolSpec(
            name: "search",
            description:
                "Find passages by meaning across meetings. Returns passages with meeting, file, time range and score. Put several phrasings in queries: they are embedded and searched together, faster than separate calls.",
            parameters: AgentSchema.object([
                "query": AgentSchema.string("What to find, in natural language."),
                "queries": AgentSchema.strings("Several queries at once, up to 8."),
                "limit": AgentSchema.integer("Passages per query, up to 50. Default 10."),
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
        let limit = arguments.optionalInt("limit", default: 10, range: 1...50)
        let filters = try Self.filters(arguments)
        let results = try await backend.searchBatch(queries, limit: limit, filters: filters)
        var segments: [AgentTextSegment] = []
        var payload: [AgentJSON] = []
        var paths: Set<String> = []
        var total = 0
        var failures = 0
        // Labelled passages can be cited by the finish arguments; otherwise number them per query.
        let evidence = AgentRunContext.evidence
        // A passage's text is shown once while the model can see it; a repeat names it without text.
        var shown: Set<String> = []
        for (query, result) in zip(queries, results) {
            if !segments.isEmpty { segments.append(AgentTextSegment(label: nil, text: "\n")) }
            switch result {
            case .failure(let error):
                failures += 1
                segments.append(
                    AgentTextSegment(
                        label: nil,
                        text: "search \(AgentLibraryTools.quoted(query)): Error: \(error.localizedDescription)\n"))
                payload.append(["query": .string(query), "error": .string(error.localizedDescription)])
            case .success(let passages):
                total += passages.count
                paths.formUnion(passages.map(\.path))
                segments.append(
                    AgentTextSegment(
                        label: nil, text: "search \(AgentLibraryTools.quoted(query)): \(passages.count) passages\n"))
                for (index, passage) in passages.enumerated() {
                    let excerpt = Self.excerpt(passage, query: query)
                    // Another query's excerpt of the same passage is a different part of it.
                    let firstInCall = shown.insert("\(passage.evidenceKey)@\(excerpt.range)").inserted
                    var label: String? = nil
                    var showText = firstInCall
                    if let evidence {
                        // Text shows again when the conversation no longer holds it.
                        let existing = evidence.existingLabel(key: passage.evidenceKey)
                        showText =
                            firstInCall
                            && (existing.map { !evidence.isVisible($0, range: excerpt.range, text: excerpt.text) }
                                ?? true)
                        label = evidence.label(key: passage.evidenceKey) {
                            passage.evidence(label: $0, excerpt: excerpt.anchor)
                        }
                    }
                    var line = "\(label ?? String(index + 1)). \(passage.path)"
                    if let start = passage.start {
                        line += " [\(AgentText.time(start))-\(AgentText.time(passage.end ?? start))]"
                    }
                    line += " \(passage.title)"
                    if let created = passage.createdAt {
                        line += " · " + AgentText.shown(created)
                    }
                    if let score = passage.score { line += String(format: " (%.3f)", score) }
                    let text = line + "\n   " + excerpt.text + "\n"
                    if let label { evidence?.record(label, text: text, range: excerpt.range) }
                    segments.append(
                        showText
                            ? AgentTextSegment(label: label, text: text, range: excerpt.range)
                            : AgentTextSegment(
                                label: label, text: line + " (text shown before)\n", full: false, range: excerpt.range))
                }
                let encoded = (try? JSONEncoder().encode(passages)).flatMap {
                    try? JSONDecoder().decode(AgentJSON.self, from: $0)
                }
                payload.append(["query": .string(query), "passages": encoded ?? .array([])])
            }
        }
        return AgentToolResult(
            text: segments.map(\.text).joined(), summary: "\(total) passages", count: total,
            counts: ["searches": queries.count, "failed": failures], paths: paths.sorted(),
            payload: ["searches": .array(payload)], isError: failures == queries.count, segments: segments)
    }

    /// Characters of passage text shown per result.
    static let excerptLimit = 500

    /// The part of a passage to show: transcript windows from their start, and longer notes or
    /// summary passages around the place that matches most of the query's words. `anchor` is
    /// text a read can find to continue from there.
    /// The excerpt, the text a read can find it by, and its characters within the passage.
    static func excerpt(_ passage: AgentSearchPassage, query: String) -> (
        text: String, anchor: String?, range: Range<Int>
    ) {
        let characters = Array(passage.text)
        let limit = excerptLimit
        func flatten(_ part: ArraySlice<Character>) -> String {
            String(part).replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        }
        var start = 0
        if characters.count > limit, passage.start == nil {
            start = bestStart(characters, terms: terms(query), width: limit)
            // Begin at a sentence or line when one is near.
            let floor = max(0, start - 80)
            if let boundary = characters[floor..<start].lastIndex(where: { ".!?。！？\n".contains($0) }) {
                start = boundary + 1
            }
        }
        var end = min(characters.count, start + limit)
        func inWord(_ index: Int) -> Bool {
            index > 0 && index < characters.count && characters[index - 1].isLetter && characters[index].isLetter
                && characters[index].isASCII
        }
        // Never cut inside a word: move only when the cut provably splits one (a letter on both
        // sides). Text that begins at the passage start is never trimmed; its first word is real.
        if inWord(start),
            let space = characters[start..<min(end, start + 20)].firstIndex(where: \.isWhitespace)
        {
            start = space + 1
        }
        if inWord(end), let space = characters[max(start, end - 40)..<end].lastIndex(where: \.isWhitespace) {
            end = space
        }
        let text = flatten(characters[start..<end])
        return (
            (start > 0 ? "…" : "") + text + (end < characters.count ? "…" : ""),
            start > 0 ? String(text.prefix(24)) : nil,
            start..<max(end, start + 1)
        )
    }

    /// Lowercased words of a query; runs of CJK characters become overlapping pairs.
    static func terms(_ query: String) -> [[Character]] {
        var terms: Set<String> = []
        for word in query.lowercased().split(whereSeparator: { $0.isWhitespace || $0.isPunctuation }) {
            let isCJK = word.unicodeScalars.contains {
                (0x3040...0x9FFF).contains($0.value) || (0xAC00...0xD7AF).contains($0.value)
            }
            if isCJK {
                let letters = Array(word)
                if letters.count < 2 { terms.insert(String(word)) }
                for index in 0..<max(0, letters.count - 1) { terms.insert(String(letters[index...index + 1])) }
            }
            else if word.count >= 3 {
                terms.insert(String(word))
            }
        }
        return terms.map(Array.init)
    }

    /// The window start covering the most distinct terms; 0 when none occur.
    static func bestStart(_ characters: [Character], terms: [[Character]], width: Int) -> Int {
        let lowered = characters.map { $0.lowercased().first ?? $0 }
        var hits: [(position: Int, term: Int)] = []
        for (number, term) in terms.enumerated() where !term.isEmpty && term.count <= lowered.count {
            var position = 0
            while position + term.count <= lowered.count, hits.count < 2_000 {
                if lowered[position] == term[0], Array(lowered[position..<position + term.count]) == term {
                    hits.append((position, number))
                    position += term.count
                }
                else {
                    position += 1
                }
            }
        }
        guard !hits.isEmpty else { return 0 }
        hits.sort { $0.position < $1.position }
        var best = (start: 0, covered: 0)
        for (index, hit) in hits.enumerated() {
            let start = max(0, hit.position - width / 4)
            var covered: Set<Int> = []
            for other in hits[index...] {
                guard other.position < start + width else { break }
                covered.insert(other.term)
            }
            if covered.count > best.covered { best = (start, covered.count) }
        }
        return best.start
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
            // A date means that day in the run's time zone.
            let zone = AgentRunContext.time?.timeZone ?? TimeZone(identifier: "UTC")!
            guard let date = try? Date(text, strategy: Date.ISO8601FormatStyle(timeZone: zone).year().month().day())
            else {
                throw AgentToolError("Use YYYY-MM-DD for \(key).")
            }
            return date
        }
        return AgentSearchFilters(
            people: ids("people"), excludingTags: ids("excludeTags"), meetings: ids("meetings"),
            after: try date("after"), before: try date("before"))
    }
}

/// Adapts a `SearchProvider` (the Quick Search provider) to the `search` tool.
struct AgentProviderSearchBackend: AgentSearchBackend {
    let provider: any SearchProvider
    let library: AgentLibrary
    let folders: AgentMeetingFolders

    init(provider: any SearchProvider, library: AgentLibrary) {
        self.provider = provider
        self.library = library
        folders = AgentMeetingFolders(library: library)
    }

    private func request(_ query: String, limit: Int, filters: AgentSearchFilters) -> ProviderSearchRequest {
        // Date and meeting filters apply after retrieval, so ask for more when they narrow results.
        let narrowed = !filters.meetings.isEmpty || filters.after != nil || filters.before != nil
        return ProviderSearchRequest(
            query: query, mode: .semantic, limit: narrowed ? max(limit * 5, 100) : limit,
            excludingTagIDs: filters.excludingTags, ranked: true, identifiedPeople: filters.people)
    }

    func search(_ query: String, limit: Int, filters: AgentSearchFilters) async throws -> [AgentSearchPassage] {
        for try await event in provider.search(request(query, limit: limit, filters: filters)) {
            try Task.checkCancellation()
            guard event.value.isFinal else { continue }
            return passages(event.value.results, limit: limit, filters: filters)
        }
        throw SearchProviderError.incompleteResponse
    }

    func searchBatch(_ queries: [String], limit: Int, filters: AgentSearchFilters) async throws
        -> [Result<[AgentSearchPassage], Error>]
    {
        guard queries.count > 1, let batched = provider as? any BatchedSearchProvider else {
            return try await concurrentSearch(queries, limit: limit, filters: filters)
        }
        let batches = try await batched.searchBatch(queries.map { request($0, limit: limit, filters: filters) })
        return batches.map { .success(passages($0, limit: limit, filters: filters)) }
    }

    private func passages(_ results: [ProviderSearchResult], limit: Int, filters: AgentSearchFilters)
        -> [AgentSearchPassage]
    {
        var passages: [AgentSearchPassage] = []
        for result in results {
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
                    createdAt: created, segmentID: result.passage?.segmentID))
            if passages.count == limit { break }
        }
        return passages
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
/// first reached the provider in that request.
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
