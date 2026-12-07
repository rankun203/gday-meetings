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
                    "limit": AgentSchema.integer("Matching lines to return, up to 1000. Default 200."),
                ], required: ["pattern"]))
    }

    func summarize(_ arguments: AgentJSON) -> String {
        "grep " + AgentLibraryTools.quoted(arguments["pattern"]?.stringValue ?? "")
    }

    func execute(_ arguments: AgentJSON) async throws -> AgentToolResult {
        let pattern = try arguments.requiredString("pattern")
        let start = try library.entry(arguments["path"]?.stringValue ?? "")
        let glob = arguments["name"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        let limit = arguments.optionalInt("limit", default: 200, range: 1...1000)
        let matcher = try AgentGrepMatcher(
            pattern: pattern, regex: arguments["regex"]?.boolValue == true,
            caseSensitive: arguments["caseSensitive"]?.boolValue ?? false)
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
        var output: [String] = []
        var paths: [String] = []
        var matched = 0
        var truncated = false
        var searched = 0
        var stoppedEarly = false
        // Output shares the read tool's per-call cap, so one grep can't fill the token budget.
        var characters = 0
        var omitted: (count: Int, path: String, line: Int)? = nil
        for entry in files {
            try Task.checkCancellation()
            guard !shouldStop() else {
                stoppedEarly = true
                break
            }
            searched += 1
            let reader = formats.reader(for: entry)
            // Matching runs on the file as stored; only the lines shown are redacted. A file
            // re-rendered by structural redaction is searched in its redacted form instead.
            let structural = library.isStructurallyRedacted(entry)
            guard !(reader is AgentAudioReader), entry.size <= AgentLibrary.textLimit,
                let text = try? (structural ? library.text(entry) : library.unredactedText(entry))
            else { continue }
            // One extra line tells whether the limit cut the results.
            let found = matcher.matchingLines(in: text, limit: limit - matched + 1, shouldStop: shouldStop)
            try Task.checkCancellation()
            if !found.lines.isEmpty {
                let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
                var fileLines: [String] = []
                characters += entry.path.count + 1
                for (position, index) in found.lines.enumerated() where index < lines.count {
                    guard matched < limit else {
                        truncated = true
                        break
                    }
                    let line = structural ? String(lines[index]) : AgentSecrets.redactText(String(lines[index]))
                    // A match inside a redacted secret doesn't count, so grep can't probe secret values.
                    guard structural || matcher.matches(line) else { continue }
                    matched += 1
                    var rendered = reader.renderLine(line[...])
                    if rendered.count > 400 { rendered = String(rendered.prefix(400)) + "…" }
                    let shown = "  \(index + 1): \(rendered)"
                    guard characters + shown.count < AgentReadTool.totalLimit else {
                        matched -= 1
                        omitted = (found.lines.count - position, entry.path, index + 1)
                        break
                    }
                    characters += shown.count + 1
                    fileLines.append(shown)
                }
                if !fileLines.isEmpty {
                    output.append(entry.path + "\n" + fileLines.joined(separator: "\n"))
                    paths.append(entry.path)
                }
            }
            if found.stopped {
                stoppedEarly = true
                break
            }
            if truncated || omitted != nil { break }
        }
        var header = matched == 0 ? "No matches." : "\(matched) matching lines in \(paths.count) files"
        if let omitted {
            header +=
                ". Output limit reached; at least \(omitted.count) more matches from \(omitted.path) line \(omitted.line) on were left out. Narrow pattern, path or name, or read around that line"
            truncated = false
        }
        if truncated { header += ". Limit reached; narrow path or name, or raise limit" }
        if stoppedEarly {
            header +=
                ". Stopped after \(timeLimit.components.seconds) seconds with \(searched) of \(files.count) files searched; narrow path or name to search the rest"
        }
        return AgentToolResult(
            text: header + "\n" + output.joined(separator: "\n"), summary: "\(matched) matches", count: matched,
            counts: ["files": paths.count], paths: paths)
    }
}
