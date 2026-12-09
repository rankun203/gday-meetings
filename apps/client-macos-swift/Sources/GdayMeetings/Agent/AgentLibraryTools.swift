import Darwin
import Foundation

/// The standard read-only tools over the whole library. They are generic: any file a
/// format reader understands is reachable through `read`, and new formats need only a reader.
enum AgentLibraryTools {
    static func standard(
        library: AgentLibrary, formats: AgentFormats = .standard, search: (any AgentSearchBackend)? = nil
    ) -> [any AgentTool] {
        var tools: [any AgentTool] = [
            AgentListTool(library: library, formats: formats),
            AgentReadTool(library: library, formats: formats),
            AgentFindTool(library: library, formats: formats),
            AgentGrepTool(library: library, formats: formats),
        ]
        if let search { tools.append(AgentSearchTool(backend: search)) }
        return tools
    }

    static func size(_ bytes: Int64) -> String {
        bytes < 1024 ? "\(bytes) B" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func cursor(_ arguments: AgentJSON) -> Int { max(0, Int(arguments["cursor"]?.stringValue ?? "") ?? 0) }

    static func quoted(_ text: String) -> String { "“" + String(text.prefix(60)) + "”" }
}

struct AgentListTool: AgentTool {
    let library: AgentLibrary
    let formats: AgentFormats
    var capability: AgentToolCapability { .read }
    var spec: AgentToolSpec {
        AgentToolSpec(
            name: "list",
            description:
                "List a folder like ls. Meeting folders show title, date and duration; people and tags show names.",
            parameters: AgentSchema.object([
                "path": AgentSchema.string("Folder; default is the library folder."),
                "depth": AgentSchema.integer("Levels to include, 1-3. Default 1."),
                "limit": AgentSchema.integer("Entries per page, up to 1000. Default 200."),
                "cursor": AgentSchema.string("Cursor from the previous page."),
            ]))
    }

    func summarize(_ arguments: AgentJSON) -> String {
        "list " + (arguments["path"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? "library")
    }

    func execute(_ arguments: AgentJSON) async throws -> AgentToolResult {
        let start = try library.entry(arguments["path"]?.stringValue ?? "")
        let depth = arguments.optionalInt("depth", default: 1, range: 1...3)
        let limit = arguments.optionalInt("limit", default: 200, range: 1...1000)
        let offset = AgentLibraryTools.cursor(arguments)
        var page: [(AgentEntry, Int)] = []
        var total = 0
        try library.walk(start, maxDepth: depth) { entry, level in
            if total >= offset && page.count < limit { page.append((entry, level)) }
            total += 1
            // Count beyond the page to report a total, within a bound.
            return total < offset + limit + 10_000
        }
        var lines: [String] = []
        var sources: [String] = []
        // Output is bounded in characters like read and grep; the cursor continues from there.
        var characters = 0
        var shown = 0
        for (entry, level) in page {
            let indent = String(repeating: "  ", count: level - 1)
            var line = indent + (level == 1 ? entry.name : entry.path)
            if entry.isDirectory {
                line += "/"
            }
            else {
                line += "  \(formats.reader(for: entry).kind)  \(AgentLibraryTools.size(entry.size))"
            }
            let description = formats.describe(entry, library: library)
            if let description { line += "  " + description.text }
            if shown > 0, characters + line.count + 1 > AgentReadTool.totalLimit { break }
            if let description { sources.append(description.source) }
            characters += line.count + 1
            lines.append(line)
            shown += 1
        }
        let next = offset + shown
        var header = "\(start.path.isEmpty ? "Library" : start.path + "/"): entries \(offset + 1)-\(next) of \(total)"
        if page.isEmpty { header = "\(start.path.isEmpty ? "Library" : start.path + "/"): no entries" }
        if next < total {
            header += ". More: cursor \"\(next)\"; or narrow with search filters, grep, or a deeper path"
        }
        return AgentToolResult(
            text: header + "\n" + lines.joined(separator: "\n"), summary: "\(shown) entries", count: shown,
            counts: ["total": total], paths: sources)
    }
}

struct AgentReadTool: AgentTool {
    let library: AgentLibrary
    let formats: AgentFormats
    var capability: AgentToolCapability { .read }
    /// Characters one call returns across all its items.
    static let totalLimit = 36_000
    var spec: AgentToolSpec {
        let selector = AgentSelector.schema
        return AgentToolSpec(
            name: "read",
            description:
                "Read a piece of a library file; the header says where it sits and how to read earlier or later. Transcripts return rows with speakers; audio returns the transcript of a time range. Read several files in one call with items.",
            parameters: AgentSchema.object([
                "path": AgentSchema.string("File to read; optional with an around label."),
                "selector": selector,
                "items": [
                    "type": "array", "description": "Several reads at once, up to 12.",
                    // The full selector description is sent once, above; repeating it costs every request.
                    "items": AgentSchema.object([
                        "path": AgentSchema.string("File."),
                        "selector": ["type": "object", "description": "Same as selector above."],
                    ]),
                ],
            ]))
    }

    private func items(_ arguments: AgentJSON) -> [AgentJSON] {
        if let items = arguments["items"]?.arrayValue, !items.isEmpty { return Array(items.prefix(12)) }
        return [arguments]
    }

    func summarize(_ arguments: AgentJSON) -> String {
        let items = items(arguments)
        if items.count == 1, case .around(.label(let label), _, _)? = try? AgentSelector.parse(items[0]["selector"]) {
            return "read \(label)"
        }
        guard items.count == 1, let path = items[0]["path"]?.stringValue else { return "read \(items.count) files" }
        let name = (path as NSString).lastPathComponent
        let meeting = AgentText.meetingFolder(path).map { ($0 as NSString).lastPathComponent + "/" } ?? ""
        switch try? AgentSelector.parse(items[0]["selector"]) {
        case .time(let start, let end)?: return "read \(meeting)\(name) \(AgentText.time(start))-\(AgentText.time(end))"
        case let selector?: return "read \(meeting)\(name) \(selector.kind)"
        default: return "read \(meeting)\(name)"
        }
    }

    func execute(_ arguments: AgentJSON) async throws -> AgentToolResult {
        let items = items(arguments)
        let context = AgentReadContext(
            library: library, formats: formats,
            limit: min(AgentPiece.maximumSize, max(AgentPiece.defaultSize, Self.totalLimit / max(1, items.count))))
        var sections: [String] = []
        var segments: [AgentTextSegment] = []
        var paths: [String] = []
        var payloads: [AgentJSON] = []
        var count = 0
        var failures = 0
        for item in items {
            try Task.checkCancellation()
            if !segments.isEmpty { segments.append(AgentTextSegment(label: nil, text: "\n\n")) }
            do {
                var selector = try AgentSelector.parse(item["selector"])
                var path = item["path"]?.stringValue
                // A label names a passage from this run; it resolves to its file and position.
                if case .around(.label(let label), let before, let after)? = selector {
                    guard let passage = AgentRunContext.evidence?.entry(label) else {
                        throw AgentToolError("No passage \(label) in this run.")
                    }
                    path = passage.path
                    selector = .around(passage.anchor, before: before, after: after)
                }
                guard let path, !path.isEmpty else { throw AgentToolError("Missing path.") }
                let entry = try library.entry(path)
                guard !entry.isDirectory else { throw AgentToolError("\(entry.path) is a folder. Use list.") }
                let output = try formats.reader(for: entry).read(entry, selector: selector, context: context)
                sections.append(output.text)
                segments += output.segments ?? [AgentTextSegment(label: nil, text: output.text)]
                paths += output.paths
                count += output.count ?? 0
                if let payload = output.payload { payloads.append(payload) }
            }
            catch let error as CancellationError {
                throw error
            }
            catch {
                failures += 1
                sections.append("Error: " + error.localizedDescription)
                segments.append(AgentTextSegment(label: nil, text: "Error: " + error.localizedDescription))
            }
        }
        let allFailed = failures == items.count
        let result = AgentToolResult(
            text: sections.joined(separator: "\n\n"),
            summary: allFailed ? "Couldn’t read" : items.count == 1 ? "\(count) lines" : "\(items.count) files",
            count: count, counts: ["files": items.count - failures], paths: Array(Set(paths)).sorted(),
            payload: payloads.isEmpty ? nil : .array(payloads), isError: allFailed,
            segments: segments.contains { $0.label != nil } ? segments : nil)
        // Joined segments must equal the text the model sees.
        assert(result.segments.map { $0.map(\.text).joined() == result.text } ?? true)
        return result
    }
}

struct AgentFindTool: AgentTool {
    let library: AgentLibrary
    let formats: AgentFormats
    var capability: AgentToolCapability { .read }
    var spec: AgentToolSpec {
        AgentToolSpec(
            name: "find",
            description: "Find files and folders by name pattern and kind, recursively.",
            parameters: AgentSchema.object([
                "path": AgentSchema.string("Folder to search; default is the library folder."),
                "name": AgentSchema.string(
                    "Glob for the name, such as metadata.json or *.md. A pattern with / matches the path."),
                "kind": AgentSchema.string(
                    "folder, file, or a format: transcript, audio, json, markdown, text."),
                "limit": AgentSchema.integer("Results per page, up to 2000. Default 300."),
                "cursor": AgentSchema.string("Cursor from the previous page."),
            ]))
    }

    func summarize(_ arguments: AgentJSON) -> String {
        "find "
            + [arguments["name"]?.stringValue, arguments["kind"]?.stringValue, arguments["path"]?.stringValue]
            .compactMap { $0 }.joined(separator: " ")
    }

    func execute(_ arguments: AgentJSON) async throws -> AgentToolResult {
        let start = try library.entry(arguments["path"]?.stringValue ?? "")
        let pattern = arguments["name"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        let kind = arguments["kind"]?.stringValue?.lowercased()
        let limit = arguments.optionalInt("limit", default: 300, range: 1...2000)
        let offset = AgentLibraryTools.cursor(arguments)
        var lines: [String] = []
        var total = 0
        try library.walk(start, maxDepth: 12) { entry, _ in
            if let pattern {
                let subject = pattern.contains("/") ? entry.path : entry.name
                guard fnmatch(pattern, subject, FNM_CASEFOLD) == 0 else { return true }
            }
            let entryKind = entry.isDirectory ? "folder" : formats.reader(for: entry).kind
            if let kind {
                guard
                    kind == entryKind || (kind == "file" && !entry.isDirectory)
                        || (kind == "directory" && entry.isDirectory)
                else { return true }
            }
            if total >= offset && lines.count < limit {
                lines.append(
                    entry.isDirectory
                        ? entry.path + "/" : "\(entry.path)  \(entryKind)  \(AgentLibraryTools.size(entry.size))")
            }
            total += 1
            return total < offset + limit + 10_000
        }
        let next = offset + lines.count
        var header = lines.isEmpty ? "No matches." : "Matches \(offset + 1)-\(next) of \(total)"
        if next < total { header += ". More: cursor \"\(next)\"" }
        return AgentToolResult(
            text: header + "\n" + lines.joined(separator: "\n"), summary: "\(total) found", count: total)
    }
}

struct AgentGrepTool: AgentTool {
    let library: AgentLibrary
    let formats: AgentFormats
    /// One call's wall-clock budget. A library-wide search over long transcripts stops here and
    /// returns what it found, so it can't consume the run's time limit.
    var timeLimit: Duration = .seconds(20)
    var capability: AgentToolCapability { .read }
    /// Output tokens per call, about one search query's 10–15 passages. Grep output stays in
    /// every later request, so each token here is paid again on every remaining turn. It is fixed:
    /// given a size parameter, models asked for 1.5–3.5 times this in almost every call. More
    /// comes from the cursor or a narrower search.
    static let tokens = 2_000
    /// Bytes one matching line may use, so a long line can't take the whole budget.
    static let lineLimit = 600
    /// Matching lines counted before the scan stops, newest meetings first: the earlier default
    /// line limit, so a scan costs what it did. Counting every match of a common term reads the
    /// whole library: at 1,000, the slowest quarter of recorded calls took 6–14 seconds instead
    /// of 1–6. A fixed number keeps the scan, and so the order cursors page through, the same
    /// on every call.
    static let countLimit = 200

    var spec: AgentToolSpec {
        AgentToolSpec(
            name: "grep",
            description:
                "Find exact text in files, like rg. Transcript matches show time and speaker. Case-insensitive unless caseSensitive.",
            parameters: AgentSchema.object(
                [
                    "pattern": AgentSchema.string(
                        "Text to find; separate alternatives with |, such as Dana|Priya. A regular expression when regex is true."
                    ),
                    "path": AgentSchema.string("File or folder to search; default is the library folder."),
                    "name": AgentSchema.string("Glob limiting file names, such as transcript.jsonl or *.md."),
                    "regex": AgentSchema.boolean("Treat pattern as a regular expression."),
                    "caseSensitive": AgentSchema.boolean("Match case."),
                    "cursor": AgentSchema.string("Cursor from the previous page."),
                ], required: ["pattern"]))
    }

    /// The pattern and whatever else tells two calls apart, such as `grep “budget” *.md in notes.md`.
    func summarize(_ arguments: AgentJSON) -> String {
        var parts = ["grep " + AgentLibraryTools.quoted(arguments["pattern"]?.stringValue ?? "")]
        if let name = arguments["name"]?.stringValue, !name.isEmpty { parts.append(name) }
        if let path = arguments["path"]?.stringValue?.trimmingCharacters(in: CharacterSet(charactersIn: "/ .")),
            !path.isEmpty
        {
            parts.append("in " + (path as NSString).lastPathComponent)
        }
        if arguments["regex"]?.boolValue == true { parts.append("regex") }
        if arguments["caseSensitive"]?.boolValue == true { parts.append("match case") }
        let cursor = AgentLibraryTools.cursor(arguments)
        if cursor > 0 { parts.append("from \(cursor + 1)") }
        return parts.joined(separator: " ")
    }

    func execute(_ arguments: AgentJSON) async throws -> AgentToolResult {
        let pattern = try arguments.requiredString("pattern")
        let start = try library.entry(arguments["path"]?.stringValue ?? "")
        let glob = arguments["name"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        let regex = arguments["regex"]?.boolValue == true
        let caseSensitive = arguments["caseSensitive"]?.boolValue ?? false
        let matcher = try AgentGrepMatcher(pattern: pattern, regex: regex, caseSensitive: caseSensitive)
        let offset = AgentLibraryTools.cursor(arguments)
        let search = { @Sendable in
            try await self.search(start, glob: glob, matcher: matcher, offset: offset)
        }
        guard let evidence = AgentRunContext.evidence else { return try await search() }
        // An identical call in this run, even a concurrent one, reuses the first scan instead of
        // reading the library again. It returns the whole output: the loop may have cut the
        // first one to fit the context, and the tool can't tell what reached the model.
        let key = ["grep", pattern, start.path, glob ?? "", "\(regex)", "\(caseSensitive)", "\(offset)"]
            .joined(separator: "\u{1F}")
        var (result, repeated) = try await evidence.shared(key, search)
        if repeated { result.counts["repeated"] = 1 }
        return result
    }

    /// One file's matching lines, after the secret rule.
    private struct FileMatches {
        let entry: AgentEntry
        let structural: Bool
        let lines: [Int]
    }

    /// One block's matches in a meeting folder, or in a file outside meetings, in sequence order.
    private struct Group {
        let key: String
        var items: [(file: Int, line: Int)] = []
        var created: Date? = nil
        var label: String? = nil
    }

    private func search(
        _ start: AgentEntry, glob: String?, matcher: AgentGrepMatcher, offset: Int
    ) async throws -> AgentToolResult {
        let deadline = ContinuousClock.now + timeLimit
        let shouldStop = { Task.isCancelled || ContinuousClock.now >= deadline }
        var files: [AgentEntry] = []
        if start.isDirectory {
            try library.walk(start, maxDepth: 12) { entry, _ in
                if !entry.isDirectory, glob.map({ fnmatch($0, entry.name, FNM_CASEFOLD) == 0 }) ?? true {
                    files.append(entry)
                }
                return true
            }
        }
        else {
            files = [start]
        }

        // Matches form one sequence: files newest first (meeting folder names begin with their
        // date), lines in file order. Counting stops at a fixed number, within the time limit, and
        // a cursor past it counts the next block of that size. A block therefore holds the same
        // matches on every call, and its order depends on nothing else.
        let block = offset / Self.countLimit
        let cap = (block + 1) * Self.countLimit
        var found: [FileMatches] = []
        var sequence: [(file: Int, line: Int)] = []
        var searched = 0
        var stoppedEarly = false
        var capped = false
        for entry in files.reversed() {
            guard sequence.count < cap else {
                capped = true
                break
            }
            try Task.checkCancellation()
            guard !shouldStop() else {
                stoppedEarly = true
                break
            }
            searched += 1
            // Matching runs on the file as stored; only the lines shown are redacted. A file
            // re-rendered by structural redaction is searched in its redacted form instead.
            let structural = library.isStructurallyRedacted(entry)
            guard !(formats.reader(for: entry) is AgentAudioReader), entry.size <= AgentLibrary.textLimit,
                let text = try? (structural ? library.text(entry) : library.unredactedText(entry))
            else { continue }
            let scan = matches(
                in: text, structural: structural, matcher: matcher, wanted: cap - sequence.count,
                shouldStop: shouldStop)
            try Task.checkCancellation()
            if !scan.lines.isEmpty {
                sequence += scan.lines.map { (found.count, $0) }
                found.append(FileMatches(entry: entry, structural: structural, lines: scan.lines))
            }
            if scan.more { capped = true }
            if scan.stopped { stoppedEarly = true }
            if scan.more || scan.stopped { break }
        }
        let total = sequence.count

        // Lines are reread only for the files a page shows.
        var texts: [Int: [Substring]] = [:]
        var rendered: [Int: [Int: String]] = [:]
        func shown(_ file: Int, _ index: Int) -> String {
            if let line = rendered[file]?[index] { return line }
            let match = found[file]
            if texts[file] == nil {
                let text =
                    (try? (match.structural ? library.text(match.entry) : library.unredactedText(match.entry))) ?? ""
                texts[file] = text.split(separator: "\n", omittingEmptySubsequences: false)
            }
            let raw = texts[file].flatMap { $0.indices.contains(index) ? String($0[index]) : nil } ?? ""
            let line = match.structural ? raw : AgentSecrets.redactText(raw)
            let text = formats.reader(for: match.entry).renderLine(line[...])
            let result = "  \(index + 1): " + Self.excerpt(text, around: matcher.firstMatch(in: text))
            rendered[file, default: [:]][index] = result
            return result
        }
        // The header is written last; its room is kept from the start.
        let room = Self.tokens * AgentLoop.bytesPerToken - 300

        // Every match counted and everything fits: files in path order, as before.
        if offset == 0 && !capped {
            var used = 0
            var fits = true
            outer: for (file, match) in found.enumerated() {
                used += match.entry.path.utf8.count + 1
                for index in match.lines {
                    used += shown(file, index).utf8.count + 1
                    if used > room {
                        fits = false
                        break outer
                    }
                }
            }
            if fits {
                let blocks = found.indices.reversed().map { file in
                    ([found[file].entry.path] + found[file].lines.map { shown(file, $0) }).joined(separator: "\n")
                }
                var header = total == 0 ? "No matches." : "\(total) matching lines in \(found.count) files"
                header += stopNote(stoppedEarly, searched: searched, of: files.count)
                return AgentToolResult(
                    text: header + "\n" + blocks.joined(separator: "\n"), summary: "\(total) matches", count: total,
                    counts: ["files": found.count, "shown": total],
                    paths: found.reversed().map(\.entry.path))
            }
        }

        // This block's matches by meeting, most first, then most recent.
        let first = block * Self.countLimit
        let members = Array(sequence[min(first, total)..<total])
        var groups: [Group] = []
        var groupIndex: [String: Int] = [:]
        for item in members {
            let key = AgentText.meetingFolder(found[item.file].entry.path) ?? found[item.file].entry.path
            if groupIndex[key] == nil {
                groupIndex[key] = groups.count
                groups.append(Group(key: key))
            }
            groups[groupIndex[key]!].items.append(item)
        }
        var sources: [String] = []
        if groups.count > 1 {
            for index in groups.indices where AgentText.meetingFolder(groups[index].key) == groups[index].key {
                guard let (json, source) = AgentMeetingFolderDescriber.metadata(groups[index].key, library: library)
                else { continue }
                groups[index].created = AgentMeetingFolderDescriber.created(json)
                groups[index].label = json["title"]?.stringValue
                sources.append(source)
            }
        }
        groups.sort {
            if $0.items.count != $1.items.count { return $0.items.count > $1.items.count }
            if $0.created != $1.created { return ($0.created ?? .distantPast) > ($1.created ?? .distantPast) }
            return $0.key < $1.key
        }

        // The overview leads the first page and uses at most half of it.
        var overview: [String] = []
        var used = 0
        if offset == 0 && groups.count > 1 {
            overview.append("Matches by meeting, most first:")
            used += overview[0].utf8.count + 1
            var listed = 0
            for group in groups {
                var line =
                    "  \(group.key)\(group.key == AgentText.meetingFolder(group.key) ? "/" : "")  \(group.items.count)"
                if let label = group.label, !label.isEmpty { line += "  " + label }
                if let created = group.created { line += " · " + AgentText.shown(created) }
                guard used + line.utf8.count + 1 <= room / 2 else { break }
                overview.append(line)
                used += line.utf8.count + 1
                listed += 1
            }
            if listed < groups.count {
                let rest = groups[listed...].reduce(0) { $0 + $1.items.count }
                overview.append("  \(groups.count - listed) more with \(rest) matches")
                used += overview[overview.count - 1].utf8.count + 1
            }
            overview.append("Lines:")
            used += 7
        }
        else {
            sources = []
        }

        // Lines spread across meetings: the first match of each meeting in rank order, then the
        // second, and so on. A cursor is a position in this order; a page ends with its block.
        var order: [(file: Int, line: Int)] = []
        var active = Array(groups.indices)
        var round = 0
        while !active.isEmpty {
            active.removeAll { round >= groups[$0].items.count }
            for group in active { order.append(groups[group].items[round]) }
            round += 1
        }
        var selected: [(file: Int, line: Int)] = []
        var onPage: Set<Int> = []
        for item in order.dropFirst(offset - first) {
            let cost =
                shown(item.file, item.line).utf8.count + 1
                + (onPage.contains(item.file) ? 0 : found[item.file].entry.path.utf8.count + 1)
            if !selected.isEmpty, used + cost > room { break }
            used += cost
            selected.append(item)
            onPage.insert(item.file)
        }
        var rank: [Int: Int] = [:]
        for (position, group) in groups.enumerated() {
            for item in group.items where rank[item.file] == nil { rank[item.file] = position }
        }
        var blocks: [String] = []
        var paths: [String] = []
        for file in onPage.sorted(by: { (rank[$0] ?? 0, -$0) < (rank[$1] ?? 0, -$1) }) {
            let lines = selected.filter { $0.file == file }.map(\.line).sorted()
            blocks.append(([found[file].entry.path] + lines.map { shown(file, $0) }).joined(separator: "\n"))
            paths.append(found[file].entry.path)
        }

        let next = offset + selected.count
        var header = "\(total) matching lines in \(found.count) files"
        if capped {
            header =
                "At least \(total) matching lines in \(found.count) files; counting stopped in the newest \(searched) of \(files.count) files"
        }
        if selected.isEmpty {
            header += "; none after cursor \(offset)"
        }
        else {
            header += "; lines \(offset + 1)-\(next) shown"
        }
        // While counting stopped early, more may follow the counted block.
        if next < total || (capped && !selected.isEmpty) {
            header += ". More: cursor \"\(next)\", or narrow pattern, path or name"
        }
        header += stopNote(stoppedEarly, searched: searched, of: files.count)
        let text = ([header] + overview + blocks).joined(separator: "\n")
        return AgentToolResult(
            text: text, summary: "\(total) matches", count: total,
            counts: ["files": found.count, "shown": selected.count], paths: paths + sources)
    }

    /// One file's matching lines in file order, after the secret rule, up to `wanted`; `more`
    /// says that further matching lines remain. Lines are requested in a bounded number, so a
    /// long transcript stops at the count limit too; lines the secret rule drops are made up by
    /// requesting more, which keeps the sequence the same whatever the limit.
    private func matches(
        in text: String, structural: Bool, matcher: AgentGrepMatcher, wanted: Int, shouldStop: () -> Bool
    ) -> (lines: [Int], more: Bool, stopped: Bool) {
        var request = wanted + 1
        var all: [Substring]? = nil
        // Each line's secret verdict is computed once, however many times the file is rescanned.
        var verdicts: [Int: Bool] = [:]
        while true {
            let scan = matcher.matchingLines(in: text, limit: request, shouldStop: shouldStop)
            var kept: [Int] = []
            if !scan.lines.isEmpty && !structural {
                if all == nil { all = text.split(separator: "\n", omittingEmptySubsequences: false) }
                for (position, index) in scan.lines.enumerated() where index < all!.count {
                    // Redaction runs several expressions per line, so it checks the deadline too.
                    if position % 256 == 255, shouldStop() {
                        return (Array(kept.prefix(wanted)), false, true)
                    }
                    // A match inside a redacted secret doesn't count, so grep can't probe secret values.
                    let counts =
                        verdicts[index]
                        ?? {
                            let verdict = matcher.matches(AgentSecrets.redactText(String(all![index])))
                            verdicts[index] = verdict
                            return verdict
                        }()
                    if counts { kept.append(index) }
                }
            }
            else {
                kept = scan.lines
            }
            if scan.stopped { return (Array(kept.prefix(wanted)), false, true) }
            if kept.count > wanted { return (Array(kept.prefix(wanted)), true, false) }
            // Fewer lines than requested: the file has no more.
            if scan.lines.count < request { return (kept, false, false) }
            // The request at least doubles, so a run of dropped lines costs a few rescans, not one per line.
            request = max(request * 2, request + wanted + 1 - kept.count)
        }
    }

    private func stopNote(_ stopped: Bool, searched: Int, of files: Int) -> String {
        guard stopped else { return "" }
        return
            ". Stopped after \(timeLimit.components.seconds) seconds with \(searched) of \(files) files searched; narrow path or name to search the rest"
    }

    /// A line within `lineLimit` bytes, around the first match when the line is longer.
    static func excerpt(_ line: String, around match: String.Index?, limit: Int = lineLimit) -> String {
        guard line.utf8.count > limit else { return line }
        var start = line.startIndex
        if let match {
            // A quarter of the room shows what leads up to the match.
            var before = 0
            start = match
            while start > line.startIndex {
                let previous = line.index(before: start)
                before += line[previous].utf8.count
                if before > limit / 4 { break }
                start = previous
            }
        }
        var end = start
        var used = 0
        while end < line.endIndex {
            let size = line[end].utf8.count
            if used + size > limit { break }
            used += size
            end = line.index(after: end)
        }
        return (start > line.startIndex ? "…" : "") + line[start..<end] + (end < line.endIndex ? "…" : "")
    }
}
