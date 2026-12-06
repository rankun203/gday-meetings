import Foundation

/// Which part of a file to read. Formats support the selectors that make sense for them;
/// every text format supports `lines` and `bytes`.
enum AgentSelector: Sendable, Equatable {
    /// 1-based, inclusive.
    case lines(Int, Int)
    /// 0-based, end exclusive.
    case bytes(Int, Int)
    /// A path such as `speakers[0].label`, `$.todos`, or `/speakers/0`.
    case json(String)
    /// A Markdown section by heading text.
    case heading(String)
    /// Seconds from recording start.
    case time(Double, Double)

    var kind: String {
        switch self {
        case .lines: "lines"
        case .bytes: "bytes"
        case .json: "json"
        case .heading: "heading"
        case .time: "time"
        }
    }

    static let schema: AgentJSON = [
        "type": "object",
        "description":
            "Optional part of the file: {\"lines\":{\"start\":1,\"end\":200}}, {\"bytes\":{\"start\":0,\"end\":4096}}, {\"json\":\"speakers[0]\"}, {\"heading\":\"Decisions\"}, or {\"time\":{\"start\":60,\"end\":180}} in seconds for transcripts and audio.",
    ]

    static func parse(_ value: AgentJSON?) throws -> AgentSelector? {
        guard let value, value != .null else { return nil }
        guard let object = value.objectValue, object.count == 1, let (key, body) = object.first else {
            throw AgentToolError("A selector has exactly one of lines, bytes, json, heading, or time.")
        }
        func range() throws -> (Double, Double) {
            if let start = body["start"]?.doubleValue {
                return (start, body["end"]?.doubleValue ?? .infinity)
            }
            if let pair = body.arrayValue, pair.count == 2, let start = pair[0].doubleValue,
                let end = pair[1].doubleValue
            {
                return (start, end)
            }
            throw AgentToolError("The \(key) selector needs start and end.")
        }
        switch key {
        case "lines":
            let (start, end) = try range()
            return .lines(max(1, Int(start)), end.isFinite ? Int(end) : Int.max)
        case "bytes":
            let (start, end) = try range()
            return .bytes(max(0, Int(start)), end.isFinite ? Int(end) : Int.max)
        case "time":
            let (start, end) = try range()
            guard start.isFinite, start <= end else { throw AgentToolError("The time range is invalid.") }
            return .time(max(0, start), end)
        case "json":
            guard let path = body.stringValue else { throw AgentToolError("The json selector is a path string.") }
            return .json(path)
        case "heading":
            guard let heading = body.stringValue, !heading.isEmpty else {
                throw AgentToolError("The heading selector is the heading text.")
            }
            return .heading(heading)
        default:
            throw AgentToolError("Unknown selector \(key).")
        }
    }
}

struct AgentReadOutput: Sendable, Equatable {
    var text: String
    /// Rows, lines, or values returned.
    var count: Int? = nil
    /// Library-relative files whose content is in `text`.
    var paths: [String] = []
    var payload: AgentJSON? = nil
}

/// Reads one format. Register a reader to support a new format; no new tool is needed.
protocol AgentContentReader: Sendable {
    /// A short kind shown in listings, such as `transcript` or `audio`.
    var kind: String { get }
    func matches(_ entry: AgentEntry) -> Bool
    func read(_ entry: AgentEntry, selector: AgentSelector?, context: AgentReadContext) throws -> AgentReadOutput
    /// Renders one raw line for `grep` results, such as a transcript row as `[01:05] Speaker: text`.
    func renderLine(_ line: Substring) -> String
}

extension AgentContentReader {
    func renderLine(_ line: Substring) -> String { String(line) }
}

/// Describes an entry in a listing with a few words, such as a meeting folder's title and date.
protocol AgentEntryDescriber: Sendable {
    /// The label and the library-relative file it came from, for Data Privacy.
    func describe(_ entry: AgentEntry, library: AgentLibrary) -> (text: String, source: String)?
}

struct AgentReadContext: Sendable {
    let library: AgentLibrary
    let formats: AgentFormats
    /// Characters of output per read. Generous: input is cheaper than extra turns.
    var limit = 60_000
}

/// The format registry: readers in priority order (first match wins) and listing describers.
struct AgentFormats: Sendable {
    var readers: [any AgentContentReader]
    var describers: [any AgentEntryDescriber]

    static let standard = AgentFormats(
        readers: [
            AgentTranscriptReader(), AgentAudioReader(), AgentJSONReader(), AgentMarkdownReader(), AgentTextReader(),
        ],
        describers: [AgentMeetingFolderDescriber(), AgentNamedRecordDescriber()])

    func reader(for entry: AgentEntry) -> any AgentContentReader {
        readers.first { $0.matches(entry) } ?? AgentTextReader()
    }

    func describe(_ entry: AgentEntry, library: AgentLibrary) -> (text: String, source: String)? {
        for describer in describers {
            if let text = describer.describe(entry, library: library) { return text }
        }
        return nil
    }
}

// MARK: Shared text handling

enum AgentText {
    /// Selects lines or bytes from text, with a header naming the range.
    static func slice(_ text: String, path: String, selector: AgentSelector?, limit: Int) throws -> AgentReadOutput {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let total = text.hasSuffix("\n") ? lines.count - 1 : lines.count
        var first = 1
        var last = total
        switch selector {
        case nil: break
        case .lines(let start, let end):
            first = start
            last = min(end, total)
        default:
            throw AgentToolError("\(path) supports lines and bytes selectors.")
        }
        guard first <= max(last, 1) else { return AgentReadOutput(text: "\(path) has \(total) lines.", count: 0) }
        var body = ""
        var shown = first - 1
        for line in lines[(first - 1)..<max(first - 1, last)] {
            guard body.count + line.count < limit else { break }
            body += line + "\n"
            shown += 1
        }
        var header = "\(path) lines \(first)-\(shown) of \(total)"
        if shown < last { header += ". More: {\"lines\":{\"start\":\(shown + 1),\"end\":\(last)}}" }
        return AgentReadOutput(text: header + "\n" + body, count: shown - first + 1, paths: [path])
    }

    /// Reads a byte window without loading the whole file.
    static func bytes(_ entry: AgentEntry, start: Int, end: Int, limit: Int) throws -> AgentReadOutput {
        let end = min(end, Int(entry.size), start + limit)
        guard start < end else { return AgentReadOutput(text: "\(entry.path) has \(entry.size) bytes.", count: 0) }
        let handle = try FileHandle(forReadingFrom: entry.url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(start))
        let data = try handle.read(upToCount: end - start) ?? Data()
        guard !data.contains(0) else { throw AgentToolError("\(entry.path) is binary.") }
        // A window may split a UTF-8 sequence at either edge; decoding repairs it.
        let text = String(decoding: data, as: UTF8.self)
        return AgentReadOutput(
            text: "\(entry.path) bytes \(start)-\(end) of \(entry.size)\n" + AgentSecrets.redactText(text),
            count: data.count, paths: [entry.path])
    }

    static func time(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "end" }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let rest = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%02d:%02d", minutes, rest)
    }

    static func truncate(_ text: String, limit: Int) -> String {
        text.count <= limit ? text : String(text.prefix(limit)) + "\n[Truncated.]"
    }

    /// The meeting folder (`meetings/<folder>`) an entry belongs to, if any.
    static func meetingFolder(_ path: String) -> String? {
        let parts = path.split(separator: "/")
        guard parts.count >= 2, parts[0] == AgentLibrary.meetingsFolder else { return nil }
        return AgentLibrary.meetingsFolder + "/" + parts[1]
    }

    static func parent(_ path: String) -> String {
        (path as NSString).deletingLastPathComponent
    }

    static func join(_ directory: String, _ name: String) -> String {
        directory.isEmpty ? name : directory + "/" + name
    }
}

// MARK: Readers

/// Plain text, and a description for binary files.
struct AgentTextReader: AgentContentReader {
    var kind: String { "text" }
    func matches(_ entry: AgentEntry) -> Bool { true }
    func read(_ entry: AgentEntry, selector: AgentSelector?, context: AgentReadContext) throws -> AgentReadOutput {
        if case .bytes(let start, let end) = selector {
            return try AgentText.bytes(entry, start: start, end: end, limit: context.limit)
        }
        guard let text = try context.library.text(entry) else {
            return AgentReadOutput(text: "\(entry.path) is a binary file of \(entry.size) bytes.", count: 0)
        }
        return try AgentText.slice(text, path: entry.path, selector: selector, limit: context.limit)
    }
}

struct AgentMarkdownReader: AgentContentReader {
    var kind: String { "markdown" }
    func matches(_ entry: AgentEntry) -> Bool {
        ["md", "markdown"].contains((entry.path as NSString).pathExtension.lowercased())
    }
    func read(_ entry: AgentEntry, selector: AgentSelector?, context: AgentReadContext) throws -> AgentReadOutput {
        guard case .heading(let heading) = selector else {
            return try AgentTextReader().read(entry, selector: selector, context: context)
        }
        guard let text = try context.library.text(entry) else { throw AgentToolError("\(entry.path) is binary.") }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        func level(_ line: Substring) -> Int? {
            let hashes = line.prefix { $0 == "#" }.count
            return (1...6).contains(hashes) && line.dropFirst(hashes).first == " " ? hashes : nil
        }
        let wanted = heading.trimmingCharacters(in: CharacterSet(charactersIn: "# ")).lowercased()
        let headings = lines.indices.compactMap { index in level(lines[index]).map { (index, $0) } }
        let title = { (index: Int, level: Int) in
            lines[index].dropFirst(level).trimmingCharacters(in: .whitespaces).lowercased()
        }
        guard
            let found = headings.first(where: { title($0.0, $0.1) == wanted })
                ?? headings.first(where: { title($0.0, $0.1).contains(wanted) })
        else {
            let available = headings.prefix(40).map { String(lines[$0.0]) }.joined(separator: "\n")
            throw AgentToolError("No heading “\(heading)” in \(entry.path). Headings:\n\(available)")
        }
        let end = headings.first { $0.0 > found.0 && $0.1 <= found.1 }?.0 ?? lines.count
        return try AgentText.slice(
            text, path: entry.path, selector: .lines(found.0 + 1, end), limit: context.limit)
    }
}

struct AgentJSONReader: AgentContentReader {
    var kind: String { "json" }
    func matches(_ entry: AgentEntry) -> Bool { (entry.path as NSString).pathExtension.lowercased() == "json" }
    func read(_ entry: AgentEntry, selector: AgentSelector?, context: AgentReadContext) throws -> AgentReadOutput {
        guard case .json(let path) = selector else {
            // Raw text keeps line numbers consistent with grep.
            return try AgentTextReader().read(entry, selector: selector, context: context)
        }
        guard let text = try context.library.text(entry), let json = AgentJSON.parse(text) else {
            throw AgentToolError("\(entry.path) isn't valid JSON.")
        }
        let value = try Self.select(AgentSecrets.redact(json), path: path)
        let count = value.arrayValue?.count ?? value.objectValue?.count ?? 1
        return AgentReadOutput(
            text: "\(entry.path) \(path)\n" + AgentText.truncate(value.prettyText, limit: context.limit), count: count,
            paths: [entry.path])
    }

    /// Supports `a.b[0].c`, `$.a.b`, and JSON Pointer `/a/b/0`.
    static func select(_ root: AgentJSON, path: String) throws -> AgentJSON {
        var text = path.trimmingCharacters(in: .whitespaces)
        var tokens: [String] = []
        if text.hasPrefix("/") {
            tokens = text.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map {
                $0.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
            }
        }
        else {
            if text.hasPrefix("$") { text.removeFirst() }
            var current = ""
            var index = text.startIndex
            while index < text.endIndex {
                let character = text[index]
                if character == "." {
                    if !current.isEmpty { tokens.append(current) }
                    current = ""
                }
                else if character == "[" {
                    if !current.isEmpty { tokens.append(current) }
                    current = ""
                    guard let close = text[index...].firstIndex(of: "]") else {
                        throw AgentToolError("The JSON path is invalid.")
                    }
                    tokens.append(
                        text[text.index(after: index)..<close].trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
                    )
                    index = close
                }
                else {
                    current.append(character)
                }
                index = text.index(after: index)
            }
            if !current.isEmpty { tokens.append(current) }
        }
        var value = root
        for token in tokens where !token.isEmpty {
            switch value {
            case .object(let object):
                guard let next = object[token] else {
                    throw AgentToolError(
                        "No key \(token). Keys: \(object.keys.sorted().prefix(40).joined(separator: ", ")).")
                }
                value = next
            case .array(let array):
                guard let index = Int(token), array.indices.contains(index < 0 ? array.count + index : index) else {
                    throw AgentToolError("Index \(token) is outside 0..<\(array.count).")
                }
                value = array[index < 0 ? array.count + index : index]
            default:
                throw AgentToolError("\(token) is inside a value that has no children.")
            }
        }
        return value
    }
}

/// `transcript.jsonl`: one timed segment per line. Time selectors return overlapping rows with speakers.
struct AgentTranscriptReader: AgentContentReader {
    var kind: String { "transcript" }
    static let filename = MeetingFile.transcript.relativePath

    func matches(_ entry: AgentEntry) -> Bool { entry.name == Self.filename }

    struct Row: Sendable {
        let line: Int
        let start: Double
        let end: Double
        let speaker: String
        let speakerID: String?
        let text: String
    }

    static func row(_ line: Substring, number: Int) -> Row? {
        guard let object = AgentJSON.parse(String(line))?.objectValue, let text = object["text"]?.stringValue else {
            return nil
        }
        let start = object["start"]?.doubleValue ?? 0
        return Row(
            line: number, start: start, end: max(start, object["end"]?.doubleValue ?? start),
            speaker: object["speaker"]?.stringValue ?? "", speakerID: object["speakerID"]?.stringValue, text: text)
    }

    func renderLine(_ line: Substring) -> String {
        guard let row = Self.row(line, number: 0) else { return String(line) }
        return "[\(AgentText.time(row.start))] \(row.speaker.isEmpty ? "" : row.speaker + ": ")\(row.text)"
    }

    func read(_ entry: AgentEntry, selector: AgentSelector?, context: AgentReadContext) throws -> AgentReadOutput {
        if case .bytes = selector { return try AgentTextReader().read(entry, selector: selector, context: context) }
        guard let text = try context.library.text(entry) else { throw AgentToolError("\(entry.path) is binary.") }
        let rows = text.split(separator: "\n", omittingEmptySubsequences: false).enumerated().compactMap {
            Self.row($1, number: $0 + 1)
        }
        let selected: [Row]
        var range = "all"
        switch selector {
        case nil: selected = rows
        case .time(let start, let end):
            // A row overlaps when it ends after the range starts and starts before it ends.
            selected = rows.filter {
                $0.end > start && $0.start < end || ($0.start == $0.end && $0.start >= start && $0.start <= end)
            }
            range = "\(AgentText.time(start))-\(AgentText.time(end))"
        case .lines(let start, let end):
            selected = rows.filter { $0.line >= start && $0.line <= end }
            range = "lines \(start)-\(end == Int.max ? rows.count : end)"
        default:
            throw AgentToolError("\(entry.path) supports time, lines, and bytes selectors.")
        }
        let speakers = Self.speakerNames(meeting: AgentText.parent(entry.path), context: context)
        var body = ""
        var shown = 0
        for row in selected {
            let name = row.speakerID.flatMap { speakers.names[$0] } ?? row.speaker
            let line =
                "[\(AgentText.time(row.start))-\(AgentText.time(row.end))] \(name.isEmpty ? "" : name + ": ")\(row.text)\n"
            guard body.count + line.count <= context.limit else { break }
            body += line
            shown += 1
        }
        var header = "\(entry.path) \(range): \(shown) of \(selected.count) rows. Times are MM:SS from recording start."
        if shown < selected.count {
            let next = selected[shown].start
            let end = selector.flatMap {
                if case .time(_, let end) = $0 {
                    end
                }
                else {
                    nil
                }
            }
            header +=
                " More: {\"time\":{\"start\":\(Self.number(next)),\"end\":\(end.map(Self.number) ?? "\(Self.number(selected.last?.end ?? next))")}}"
        }
        return AgentReadOutput(
            text: header + "\n" + body, count: shown, paths: [entry.path] + (shown > 0 ? speakers.paths : []))
    }

    static func number(_ value: Double) -> String {
        value.isFinite ? (value.rounded() == value ? String(Int(value)) : String(format: "%.1f", value)) : "1e9"
    }

    /// Speaker ID → display name, through `content.json` speakers and People records.
    static func speakerNames(meeting: String, context: AgentReadContext) -> (names: [String: String], paths: [String]) {
        let contentPath = AgentText.join(meeting, MeetingFile.content.relativePath)
        guard let entry = try? context.library.entry(contentPath), let text = try? context.library.text(entry),
            let speakers = AgentJSON.parse(text)?["speakers"]?.arrayValue
        else { return ([:], []) }
        var names: [String: String] = [:]
        var paths = [contentPath]
        var people: [String: String?] = [:]
        for speaker in speakers {
            guard let id = speaker["id"]?.stringValue else { continue }
            var name = speaker["label"]?.stringValue ?? ""
            if let personID = speaker["personID"]?.stringValue, UUID(uuidString: personID) != nil {
                if people[personID] == nil {
                    let path = AgentLibrary.peopleFolder + "/" + personID + ".json"
                    let personName = (try? context.library.entry(path))
                        .flatMap { try? context.library.text($0) }
                        .flatMap { AgentJSON.parse($0)?["name"]?.stringValue }
                    people[personID] = personName
                    if personName != nil { paths.append(path) }
                }
                if let personName = people[personID] ?? nil { name = personName }
            }
            if !name.isEmpty { names[id] = name }
        }
        return (names, paths)
    }
}

/// Audio files. The model gets the transcript of a time range and a reference to the
/// audio range; raw audio is never sent.
struct AgentAudioReader: AgentContentReader {
    var kind: String { "audio" }
    static let extensions: Set<String> = [
        "opus", "ogg", "m4a", "mp4", "aac", "wav", "caf", "mp3", "flac", "aif", "aiff", "webm",
    ]
    func matches(_ entry: AgentEntry) -> Bool {
        Self.extensions.contains((entry.path as NSString).pathExtension.lowercased())
    }

    func read(_ entry: AgentEntry, selector: AgentSelector?, context: AgentReadContext) throws -> AgentReadOutput {
        let folder = AgentText.parent(entry.path)
        let transcriptPath = AgentText.join(folder, AgentTranscriptReader.filename)
        switch selector {
        case .time(let start, let end):
            let reference: AgentJSON = [
                "audio": [
                    "path": .string(entry.path), "start": .number(start), "end": end.isFinite ? .number(end) : .null,
                ]
            ]
            let header =
                "Audio \(entry.path) \(AgentText.time(start))-\(AgentText.time(end)). Audio isn't sent; transcript of this range:"
            guard let transcript = try? context.library.entry(transcriptPath) else {
                return AgentReadOutput(
                    text: header + "\nNo transcript for this audio.", count: 0, paths: [], payload: reference)
            }
            var output = try AgentTranscriptReader().read(transcript, selector: selector, context: context)
            output.text = header + "\n" + output.text
            output.payload = reference
            return output
        case nil:
            let metadataPath = AgentText.join(folder, MeetingFile.metadata.relativePath)
            let duration = (try? context.library.entry(metadataPath)).flatMap { try? context.library.text($0) }
                .flatMap { AgentJSON.parse($0)?["duration"]?.doubleValue }
            var text = "Audio \(entry.path), \(entry.size) bytes"
            if let duration { text += ", meeting duration \(AgentText.time(duration))" }
            text += ". Read a range with {\"time\":{\"start\":0,\"end\":120}} to get its transcript."
            return AgentReadOutput(text: text, count: 0, paths: duration == nil ? [] : [metadataPath])
        default:
            throw AgentToolError("Audio supports the time selector.")
        }
    }
}

// MARK: Describers

/// `meetings/<folder>`: title and date from `metadata.json`.
struct AgentMeetingFolderDescriber: AgentEntryDescriber {
    func describe(_ entry: AgentEntry, library: AgentLibrary) -> (text: String, source: String)? {
        let parts = entry.path.split(separator: "/")
        guard entry.isDirectory, parts.count == 2, parts[0] == AgentLibrary.meetingsFolder,
            let metadata = try? library.entry(AgentText.join(entry.path, MeetingFile.metadata.relativePath)),
            let text = try? library.text(metadata), let json = AgentJSON.parse(text)
        else { return nil }
        var label = json["title"]?.stringValue ?? ""
        if let created = json["createdAt"]?.doubleValue {
            let date = Date(timeIntervalSinceReferenceDate: created)
            label += " · " + date.formatted(.iso8601.year().month().day())
        }
        if let duration = json["duration"]?.doubleValue, duration > 0 { label += " · " + AgentText.time(duration) }
        // Names make tag and people questions answerable from one listing.
        let names = AgentRecordNames.shared.names(library: library)
        let tags = (json["tagIDs"]?.arrayValue ?? []).compactMap { $0.stringValue.flatMap { names.tags[$0] } }
        let people = (json["personIDs"]?.arrayValue ?? []).compactMap { $0.stringValue.flatMap { names.people[$0] } }
        if !tags.isEmpty { label += " · tags: " + tags.joined(separator: ", ") }
        if !people.isEmpty { label += " · people: " + people.joined(separator: ", ") }
        return label.isEmpty ? nil : (label, metadata.path)
    }
}

/// Person and tag names by ID, reread when either folder changes.
final class AgentRecordNames: @unchecked Sendable {
    static let shared = AgentRecordNames()
    struct Names {
        var people: [String: String] = [:]
        var tags: [String: String] = [:]
    }
    private let lock = NSLock()
    private var cached: (key: String, names: Names)?

    func names(library: AgentLibrary) -> Names {
        let folders = [AgentLibrary.peopleFolder, AgentLibrary.tagsFolder].map {
            library.root.appendingPathComponent($0)
        }
        // Adding, removing or renaming a record changes its folder's modification date.
        let key =
            library.root.path
            + folders.map {
                ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?
                    .timeIntervalSince1970).map { String($0) } ?? "-"
            }.joined(separator: "|")
        return lock.withLock {
            if let cached, cached.key == key { return cached.names }
            var names = Names()
            for (folder, isPeople) in [(AgentLibrary.peopleFolder, true), (AgentLibrary.tagsFolder, false)] {
                guard let directory = try? library.entry(folder), let entries = try? library.children(directory) else {
                    continue
                }
                for entry in entries where entry.name.hasSuffix(".json") && entry.size < 1_000_000 {
                    guard let json = (try? library.text(entry)).flatMap({ $0 }).flatMap(AgentJSON.parse),
                        let name = json["name"]?.stringValue
                    else { continue }
                    let id = json["id"]?.stringValue ?? String(entry.name.dropLast(".json".count))
                    if isPeople {
                        names.people[id] = name
                    }
                    else {
                        names.tags[id] = name
                    }
                }
            }
            cached = (key, names)
            return names
        }
    }
}

/// `people/<id>.json` and `tags/<id>.json`: the record's name.
struct AgentNamedRecordDescriber: AgentEntryDescriber {
    func describe(_ entry: AgentEntry, library: AgentLibrary) -> (text: String, source: String)? {
        let parts = entry.path.split(separator: "/")
        guard !entry.isDirectory, parts.count == 2,
            [AgentLibrary.peopleFolder, AgentLibrary.tagsFolder].contains(String(parts[0])),
            entry.path.hasSuffix(".json"), entry.size < 1_000_000,
            let text = try? library.text(entry)
        else { return nil }
        return AgentJSON.parse(text)?["name"]?.stringValue.map { ($0, entry.path) }
    }
}
