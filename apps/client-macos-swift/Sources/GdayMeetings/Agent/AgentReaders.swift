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
    /// A piece of whole lines or rows: `before` characters ending just before the anchor and
    /// `after` characters starting at it.
    case around(AgentAnchor, before: Int, after: Int)

    var kind: String {
        switch self {
        case .lines: "lines"
        case .bytes: "bytes"
        case .json: "json"
        case .heading: "heading"
        case .time: "time"
        case .around: "around"
        }
    }

    static let schema: AgentJSON = [
        "type": "object",
        "description":
            "Optional part of the file. Without one, read returns the first piece. {\"around\":{\"line\":120,\"before\":1500,\"after\":1500}} reads characters before and after a line, time (seconds), label (such as p7) or text. Also {\"lines\":{\"start\":1,\"end\":200}}, {\"time\":{\"start\":60,\"end\":180}}, {\"heading\":\"Decisions\"}, {\"json\":\"speakers[0]\"} or {\"bytes\":{\"start\":0,\"end\":4096}}.",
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
        // Model-written numbers can be NaN or huge; Int(_:) traps on those, so clamp after checking.
        func integers(minimum: Int) throws -> (Int, Int) {
            let (start, end) = try range()
            guard start.isFinite, !end.isNaN, start <= end else { throw AgentToolError("The \(key) range is invalid.") }
            // Clamp both bounds into Int's range before converting; either may be any finite or infinite value.
            let limit = Double(Int.max / 2)
            func clamped(_ value: Double) -> Int { value >= limit ? Int.max : Int(max(value, 0)) }
            return (max(minimum, min(clamped(start), Int.max / 2)), clamped(end))
        }
        switch key {
        case "lines":
            let (start, end) = try integers(minimum: 1)
            return .lines(start, end)
        case "bytes":
            let (start, end) = try integers(minimum: 0)
            return .bytes(start, end)
        case "time":
            let (start, end) = try range()
            guard start.isFinite, !end.isNaN, start <= end else { throw AgentToolError("The time range is invalid.") }
            // Clamp into 0...1e9 seconds (about 31 years) so formatting either bound can't trap;
            // an infinite end still means the end of the recording.
            let first = min(max(start, 0), 1e9)
            return .time(first, end.isInfinite ? end : min(max(end, first), 1e9))
        case "json":
            guard let path = body.stringValue else { throw AgentToolError("The json selector is a path string.") }
            return .json(path)
        case "heading":
            guard let heading = body.stringValue, !heading.isEmpty else {
                throw AgentToolError("The heading selector is the heading text.")
            }
            return .heading(heading)
        case "around":
            return try parseAround(body)
        default:
            throw AgentToolError("Unknown selector \(key).")
        }
    }
}

extension AgentSelector {
    private static func parseAround(_ body: AgentJSON) throws -> AgentSelector {
        guard let object = body.objectValue else { throw AgentToolError("The around selector is an object.") }
        func number(_ key: String, minimum: Double) throws -> Double? {
            guard let value = object[key] else { return nil }
            guard let number = value.doubleValue, number.isFinite, number >= minimum else {
                throw AgentToolError("The around \(key) is invalid.")
            }
            return number
        }
        func text(_ key: String) throws -> String? {
            guard let value = object[key] else { return nil }
            guard let text = value.stringValue?.trimmingCharacters(in: .whitespaces), !text.isEmpty else {
                throw AgentToolError("The around \(key) is invalid.")
            }
            return text
        }
        var anchors: [AgentAnchor] = []
        if let line = try number("line", minimum: 1) {
            let offset = try number("offset", minimum: 0).map { Int(min($0, 1e9)) } ?? 0
            let number = Int(min(line, 1e9))
            anchors.append(offset > 0 ? .rowPart(line: number, offset: offset) : .line(number))
        }
        if let time = try number("time", minimum: 0) { anchors.append(.time(time)) }
        if let label = try text("label") { anchors.append(.label(label)) }
        if let phrase = try text("text") { anchors.append(.text(phrase)) }
        guard anchors.count == 1, let anchor = anchors.first else {
            throw AgentToolError("The around selector needs exactly one of line, time, label, or text.")
        }
        let before = try number("before", minimum: 0).map { Int(min($0, 1e6)) }
        let after = try number("after", minimum: 0).map { Int(min($0, 1e6)) }
        // Without sizes, show some context before the anchor and more after it.
        let sizes =
            before == nil && after == nil
            ? (AgentPiece.defaultSize / 3, AgentPiece.defaultSize * 2 / 3) : (before ?? 0, after ?? 0)
        guard sizes.0 + sizes.1 > 0 else { throw AgentToolError("The around selector needs before or after.") }
        return .around(anchor, before: sizes.0, after: sizes.1)
    }
}

/// Where an `around` piece is anchored.
enum AgentAnchor: Sendable, Equatable {
    /// 1-based line in the file, as grep and line selectors number them.
    case line(Int)
    /// A character offset within an oversized transcript row, from a continuation selector.
    case rowPart(line: Int, offset: Int)
    /// Seconds from recording start, for transcripts.
    case time(Double)
    /// A passage label from this run, such as `p7`; the read tool resolves it to a file position.
    case label(String)
    /// The first line containing this text, ignoring case.
    case text(String)
    /// A Markdown heading, resolved from a labelled section.
    case heading(String)
    /// Text quoted by a search passage; the start of the file when it isn't found.
    case quote(String)
}

/// Bounded pieces of a file in whole lines or rows, so a long transcript is never read at once.
enum AgentPiece {
    /// Characters a read returns without explicit sizes.
    static let defaultSize = 3_000
    /// Characters one read may return.
    static let maximumSize = 12_000

    /// Whole units around `anchor`: units before it up to `before` characters and units from it on
    /// up to `after`. A direction with a positive size always gets at least one unit, so seeking
    /// always moves. `breaks` marks indexes a piece should start or end at, such as paragraph starts,
    /// when that keeps most of the requested size.
    static func window(sizes: [Int], anchor: Int, before: Int, after: Int, breaks: Set<Int>? = nil) -> Range<Int> {
        guard !sizes.isEmpty else { return 0..<0 }
        let anchor = min(max(anchor, 0), sizes.count)
        var end = anchor
        var used = 0
        while end < sizes.count, after > 0, end == anchor || used + sizes[end] <= after {
            used += sizes[end]
            end += 1
        }
        var start = anchor
        var usedBefore = 0
        while start > 0, before > 0, start == anchor || usedBefore + sizes[start - 1] <= before {
            usedBefore += sizes[start - 1]
            start -= 1
        }
        if let breaks {
            if end < sizes.count, !breaks.contains(end), end - anchor > 1 {
                var kept = used
                for candidate in stride(from: end - 1, to: anchor, by: -1) {
                    kept -= sizes[candidate]
                    if breaks.contains(candidate), kept * 10 >= used * 6 {
                        end = candidate
                        break
                    }
                }
            }
            if start > 0, !breaks.contains(start), anchor - start > 1 {
                var kept = usedBefore
                for candidate in (start + 1)..<anchor {
                    kept -= sizes[candidate - 1]
                    if breaks.contains(candidate), kept * 10 >= usedBefore * 6 {
                        start = candidate
                        break
                    }
                }
            }
        }
        return start..<end
    }

    /// Scales sizes down to a read's limit, keeping their proportion.
    static func fit(before: Int, after: Int, limit: Int) -> (Int, Int) {
        let total = before + after
        guard total > limit, total > 0 else { return (before, after) }
        let scaledBefore = before * limit / total
        return (scaledBefore, limit - scaledBefore)
    }

    /// Ready-to-use selectors for the text before and after a piece.
    static func continuations(
        firstLine: Int, nextLine: Int?, hasEarlier: Bool, before: Int, after: Int, firstOffset: Int = 0,
        nextOffset: Int = 0
    ) -> String {
        func position(_ line: Int, _ offset: Int) -> String {
            offset > 0 ? "\"line\":\(line),\"offset\":\(offset)" : "\"line\":\(line)"
        }
        var text = ""
        if hasEarlier {
            text +=
                " Earlier: {\"around\":{\(position(firstLine, firstOffset)),\"before\":\(before > 0 ? before : defaultSize)}}"
        }
        if let nextLine {
            text +=
                " Later: {\"around\":{\(position(nextLine, nextOffset)),\"after\":\(after > 0 ? after : defaultSize)}}"
        }
        return text
    }
}

struct AgentReadOutput: Sendable, Equatable {
    var text: String
    /// Rows, lines, or values returned.
    var count: Int? = nil
    /// Library-relative files whose content is in `text`.
    var paths: [String] = []
    var payload: AgentJSON? = nil
    /// The first file line shown, for text pieces.
    var firstLine: Int? = nil
    /// `text` in parts when it holds labelled passages; see `AgentToolResult.segments`.
    var segments: [AgentTextSegment]? = nil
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
    /// Selects lines from text, with a header naming the range. Without a selector, or with
    /// `around`, it returns a bounded piece of whole lines that prefers paragraph edges.
    static func slice(_ text: String, path: String, selector: AgentSelector?, limit: Int) throws -> AgentReadOutput {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let total = text.hasSuffix("\n") ? lines.count - 1 : lines.count
        var first = 1
        var last = total
        switch selector {
        case nil:
            return try piece(
                lines.prefix(total), path: path, anchor: .line(1), before: 0, after: min(limit, AgentPiece.defaultSize),
                limit: limit)
        case .around(let anchor, let before, let after):
            return try piece(
                lines.prefix(total), path: path, anchor: anchor, before: before, after: after, limit: limit)
        case .lines(let start, let end):
            first = start
            last = min(end, total)
        default:
            throw AgentToolError("\(path) supports around, lines and bytes selectors.")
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
        return AgentReadOutput(text: header + "\n" + body, count: shown - first + 1, paths: [path], firstLine: first)
    }

    private static func piece(
        _ lines: ArraySlice<Substring>, path: String, anchor: AgentAnchor, before: Int, after: Int, limit: Int
    ) throws -> AgentReadOutput {
        let lines = Array(lines)
        guard !lines.isEmpty else { return AgentReadOutput(text: "\(path) is empty.", count: 0, paths: [path]) }
        let index: Int
        switch anchor {
        case .line(let line), .rowPart(let line, _):
            guard line <= lines.count else {
                return AgentReadOutput(text: "\(path) has \(lines.count) lines.", count: 0)
            }
            index = line - 1
        case .text(let phrase):
            guard let found = lines.firstIndex(where: { $0.localizedCaseInsensitiveContains(phrase) }) else {
                throw AgentToolError("No “\(phrase)” in \(path).")
            }
            index = found
        case .quote(let phrase):
            index = lines.firstIndex { $0.localizedCaseInsensitiveContains(phrase) } ?? 0
        case .heading(let title):
            let wanted = title.lowercased()
            index =
                lines.firstIndex {
                    $0.hasPrefix("#")
                        && $0.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces).lowercased() == wanted
                } ?? 0
        case .time:
            throw AgentToolError("\(path) has no times; use line or text.")
        case .label:
            throw AgentToolError("Labels are read through the read tool.")
        }
        // A piece may start at a paragraph: after a blank line or at a heading.
        var breaks: Set<Int> = [0]
        for position in 1..<lines.count
        where lines[position - 1].allSatisfy(\.isWhitespace) || lines[position].hasPrefix("#") {
            breaks.insert(position)
        }
        let (before, after) = AgentPiece.fit(before: before, after: after, limit: limit)
        let range = AgentPiece.window(
            sizes: lines.map { min($0.count, limit) + 1 }, anchor: index, before: before, after: after, breaks: breaks)
        guard !range.isEmpty else {
            return AgentReadOutput(text: "\(path) has nothing before line \(index + 1).", count: 0, paths: [path])
        }
        var body = ""
        for line in lines[range] {
            // A single line longer than a read, such as minified JSON, is cut; bytes reach the rest.
            if line.count > limit {
                body += String(line.prefix(limit)) + "… [Line continues; use a bytes selector.]\n"
            }
            else {
                body += String(line) + "\n"
            }
        }
        var header =
            "\(path) lines \(range.lowerBound + 1)-\(range.upperBound) of \(lines.count); \(range.lowerBound) before, \(lines.count - range.upperBound) after."
        header += AgentPiece.continuations(
            firstLine: range.lowerBound + 1, nextLine: range.upperBound < lines.count ? range.upperBound + 1 : nil,
            hasEarlier: range.lowerBound > 0, before: before, after: after)
        return AgentReadOutput(
            text: header + "\n" + body, count: range.count, paths: [path], firstLine: range.lowerBound + 1)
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

    /// A date in the person's time zone with a relative phrase computed here, so the model
    /// needn't do calendar arithmetic: `2026-12-04 Fri 10:00, last Friday morning`.
    static func date(_ date: Date, now: Date, calendar: Calendar) -> String {
        var calendar = calendar
        calendar.locale = Locale(identifier: "en_US_POSIX")
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .weekday], from: date)
        let weekday = calendar.weekdaySymbols[(parts.weekday ?? 1) - 1]
        let stamp = String(
            format: "%04d-%02d-%02d %@ %02d:%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0,
            String(weekday.prefix(3)), parts.hour ?? 0, parts.minute ?? 0)
        return stamp + ", " + relative(date, now: now, calendar: calendar, weekday: weekday, hour: parts.hour ?? 0)
    }

    /// `2026-12-04`, in the calendar's time zone.
    static func plainDate(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// A date as tools show it: the run's time context, or a plain UTC date outside a run.
    static func shown(_ date: Date) -> String {
        if let time = AgentRunContext.time { return time.format(date) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return plainDate(date, calendar: calendar)
    }

    private static func relative(_ date: Date, now: Date, calendar: Calendar, weekday: String, hour: Int) -> String {
        let part =
            switch hour {
            case 5..<12: "morning"
            case 12..<17: "afternoon"
            case 17..<21: "evening"
            default: "night"
            }
        let days =
            calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now))
            .day ?? 0
        let sameWeek = calendar.isDate(date, equalTo: now, toGranularity: .weekOfYear)
        let lastWeek =
            calendar.date(byAdding: .weekOfYear, value: -1, to: now).map {
                calendar.isDate(date, equalTo: $0, toGranularity: .weekOfYear)
            } ?? false
        switch days {
        case 0: return part == "night" ? "tonight" : "this \(part)"
        case 1: return part == "night" ? "last night" : "yesterday \(part)"
        case -1: return "tomorrow \(part)"
        case 2...6 where sameWeek: return "\(weekday) \(part)"
        case 2...13 where lastWeek: return "last \(weekday) \(part)"
        case 2..<14: return "a week ago"
        case 14..<60: return "\(days / 7) weeks ago"
        case 60..<365: return "\(days / 30) months ago"
        case 365...: return days < 730 ? "a year ago" : "\(days / 365) years ago"
        default: return "in \(-days) days"
        }
    }

    static func time(_ seconds: Double) -> String {
        // A model can name any number; anything past about 31 years reads as the end.
        guard seconds.isFinite, seconds < 1e9 else { return "end" }
        let total = Int(max(0, seconds).rounded(.down))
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
        var selector = selector
        // A passage quotes rendered text; its source line can differ in formatting.
        if case .around(.quote(let quote), let before, let after)? = selector,
            let text = try context.library.text(entry),
            let line = NotesReadingDocument.sourceLine(ofSearchableQuote: quote, in: text)
        {
            selector = .around(.line(line), before: before, after: after)
        }
        let output = try readSection(entry, selector: selector, context: context)
        // Meeting notes and summaries are citable by section when the run labels passages.
        guard let evidence = AgentRunContext.evidence,
            selector.map({ ["heading", "around"].contains($0.kind) }) ?? true,
            AgentEvidenceEntry.kind(path: entry.path) != .other, let folder = AgentText.meetingFolder(entry.path)
        else { return output }
        // A piece that starts inside a section labels its first lines with that section.
        var leading: String? = nil
        if let first = output.firstLine, first > 1, let text = try context.library.text(entry) {
            leading = text.split(separator: "\n", omittingEmptySubsequences: false).prefix(first - 1)
                .last { Self.headingLevel($0) != nil }
                .map { $0.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces) }
        }
        return Self.labelSections(
            output, path: entry.path, meetingID: MeetingFolderLocation.identity((folder as NSString).lastPathComponent),
            evidence: evidence, leadingSection: leading)
    }

    static func headingLevel(_ line: Substring) -> Int? {
        let hashes = line.prefix { $0 == "#" }.count
        return (1...6).contains(hashes) && line.dropFirst(hashes).first == " " ? hashes : nil
    }

    /// Prefixes each section's first line with its label, such as `[p4] ## Decisions`.
    static func labelSections(
        _ output: AgentReadOutput, path: String, meetingID: UUID?, evidence: AgentEvidence,
        leadingSection: String? = nil
    ) -> AgentReadOutput {
        var lines = output.text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var labelled = false
        // Each labelled section is one segment, from its first line to the next labelled line.
        var labelAt: [Int: String] = [:]
        for index in lines.indices.dropFirst() {
            let line = lines[index]
            let hashes = line.prefix { $0 == "#" }.count
            let heading = (1...6).contains(hashes) && line.dropFirst(hashes).first == " "
            guard heading || (!labelled && !line.trimmingCharacters(in: .whitespaces).isEmpty) else { continue }
            let section = heading ? line.dropFirst(hashes).trimmingCharacters(in: .whitespaces) : leadingSection
            let label = evidence.label(key: "\(path)#\(section ?? "")") {
                AgentEvidenceEntry(
                    label: $0, meetingID: meetingID, path: path, kind: AgentEvidenceEntry.kind(path: path),
                    section: section)
            }
            lines[index] = "[\(label)] " + line
            labelAt[index] = label
            labelled = true
        }
        var labelledOutput = output
        labelledOutput.text = lines.joined(separator: "\n")
        var segments: [AgentTextSegment] = []
        for (index, line) in lines.enumerated() {
            let text = line + (index < lines.count - 1 ? "\n" : "")
            if let label = labelAt[index] {
                segments.append(AgentTextSegment(label: label, text: text))
            }
            else if let last = segments.indices.last {
                segments[last].text += text
            }
            else {
                segments.append(AgentTextSegment(label: nil, text: text))
            }
        }
        // Each section's part is its file lines (the header is line 0), so pages and longer
        // rereads of one section are told apart.
        var line = (output.firstLine ?? 1) - 1
        for index in segments.indices {
            let newlines = segments[index].text.count { $0 == "\n" }
            let lines = newlines + (segments[index].text.hasSuffix("\n") ? 0 : 1)
            segments[index].range = line..<(line + max(1, lines))
            line += newlines
            if let label = segments[index].label {
                evidence.record(label, text: segments[index].text, range: segments[index].range)
            }
        }
        labelledOutput.segments = segments
        return labelledOutput
    }

    private func readSection(_ entry: AgentEntry, selector: AgentSelector?, context: AgentReadContext) throws
        -> AgentReadOutput
    {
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
        var id: UUID? = nil
    }

    static func row(_ line: Substring, number: Int) -> Row? {
        guard let object = AgentJSON.parse(String(line))?.objectValue, let text = object["text"]?.stringValue else {
            return nil
        }
        let start = object["start"]?.doubleValue ?? 0
        return Row(
            line: number, start: start, end: max(start, object["end"]?.doubleValue ?? start),
            speaker: object["speaker"]?.stringValue ?? "", speakerID: object["speakerID"]?.stringValue, text: text,
            id: object["id"]?.stringValue.flatMap(UUID.init))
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
        guard !rows.isEmpty else {
            return AgentReadOutput(text: "\(entry.path) has no transcript rows.", count: 0, paths: [entry.path])
        }
        let speakers = Self.speakerNames(meeting: AgentText.parent(entry.path), context: context)
        // Rows are citable when the run labels passages.
        let evidence = AgentRunContext.evidence
        let meetingID = AgentText.meetingFolder(entry.path).flatMap {
            MeetingFolderLocation.identity(($0 as NSString).lastPathComponent)
        }
        // Units are whole rows, except that a row longer than a piece is split into parts at
        // fixed character offsets, so every read stays within its cap.
        struct Unit {
            let row: Int
            let offset: Int
            var end = 1
            let text: String
        }
        var units: [Unit] = []
        var firstUnit: [Int] = []
        for (index, row) in rows.enumerated() {
            let name = row.speakerID.flatMap { speakers.names[$0] } ?? row.speaker
            let stamp = "[\(AgentText.time(row.start))-\(AgentText.time(row.end))] \(name.isEmpty ? "" : name + ": ")"
            firstUnit.append(units.count)
            guard row.text.count > AgentPiece.defaultSize else {
                units.append(Unit(row: index, offset: 0, text: stamp + row.text + "\n"))
                continue
            }
            let characters = Array(row.text)
            for offset in stride(from: 0, to: characters.count, by: AgentPiece.defaultSize) {
                let end = min(characters.count, offset + AgentPiece.defaultSize)
                let part = String(characters[offset..<end])
                let note = "(characters \(offset)-\(end) of \(characters.count)) "
                units.append(Unit(row: index, offset: offset, end: end, text: stamp + note + part + "\n"))
            }
        }
        let rendered = units.map(\.text)
        // Phrases are found in whole rows, so one that crosses a part boundary still matches; the
        // piece starts at the part holding the phrase's first character.
        func unit(containing phrase: String) -> Int? {
            for (index, row) in rows.enumerated() {
                let name = row.speakerID.flatMap { speakers.names[$0] } ?? row.speaker
                if let range = row.text.range(of: phrase, options: [.caseInsensitive, .diacriticInsensitive]) {
                    let offset = row.text.distance(from: row.text.startIndex, to: range.lowerBound)
                    return units.lastIndex { $0.row == index && $0.offset <= offset } ?? firstUnit[index]
                }
                if name.localizedCaseInsensitiveContains(phrase) { return firstUnit[index] }
            }
            return nil
        }
        // A label adds about six characters to a row.
        let sizes = rendered.map { $0.count + (evidence == nil ? 0 : 6) }
        let limit = context.limit
        var before = 0
        var after = min(limit, AgentPiece.defaultSize)
        let window: Range<Int>
        switch selector {
        case nil:
            window = AgentPiece.window(sizes: sizes, anchor: 0, before: 0, after: after)
        case .around(.rowPart(let line, let offset), let wantedBefore, let wantedAfter):
            (before, after) = AgentPiece.fit(before: wantedBefore, after: wantedAfter, limit: limit)
            let index =
                units.lastIndex { rows[$0.row].line == line && $0.offset <= offset }
                ?? rows.firstIndex { $0.line >= line }.map { firstUnit[$0] } ?? units.count - 1
            window = AgentPiece.window(sizes: sizes, anchor: index, before: before, after: after)
        case .around(let anchor, let wantedBefore, let wantedAfter):
            (before, after) = AgentPiece.fit(before: wantedBefore, after: wantedAfter, limit: limit)
            let index: Int
            switch anchor {
            case .line(let line), .rowPart(let line, _):
                guard let found = rows.firstIndex(where: { $0.line >= line }) else {
                    return AgentReadOutput(
                        text: "\(entry.path) has \(rows.count) rows, ending at line \(rows[rows.count - 1].line).",
                        count: 0)
                }
                index = firstUnit[found]
            case .time(let time):
                index = firstUnit[rows.firstIndex { $0.end > time } ?? rows.count - 1]
            case .text(let phrase):
                guard let found = unit(containing: phrase) else {
                    throw AgentToolError("No “\(phrase)” in \(entry.path).")
                }
                index = found
            case .quote(let phrase):
                index = unit(containing: phrase) ?? 0
            case .heading:
                index = 0
            case .label:
                throw AgentToolError("Labels are read through the read tool.")
            }
            window = AgentPiece.window(sizes: sizes, anchor: index, before: before, after: after)
        case .time(let start, let end):
            // A row overlaps when it ends after the range starts and starts before it ends.
            let matching = rows.indices.filter {
                let row = rows[$0]
                return row.end > start && row.start < end
                    || (row.start == row.end && row.start >= start && row.start <= end)
            }
            guard let first = matching.first, let last = matching.last else {
                return AgentReadOutput(
                    text:
                        "\(entry.path) has no rows in \(AgentText.time(start))-\(AgentText.time(end)); it ends at \(AgentText.time(rows[rows.count - 1].end)).",
                    count: 0, paths: [entry.path])
            }
            after = limit
            let piece = AgentPiece.window(sizes: sizes, anchor: firstUnit[first], before: 0, after: after)
            window = piece.lowerBound..<min(piece.upperBound, Self.unitEnd(last, firstUnit, units.count))
        case .lines(let start, let end):
            guard let first = rows.firstIndex(where: { $0.line >= start }),
                let last = rows.lastIndex(where: { $0.line <= end }), first <= last
            else {
                return AgentReadOutput(
                    text: "\(entry.path) has no rows in lines \(start)-\(end).", count: 0, paths: [entry.path])
            }
            after = limit
            let piece = AgentPiece.window(sizes: sizes, anchor: firstUnit[first], before: 0, after: after)
            window = piece.lowerBound..<min(piece.upperBound, Self.unitEnd(last, firstUnit, units.count))
        default:
            throw AgentToolError("\(entry.path) supports around, time, lines, and bytes selectors.")
        }
        guard !window.isEmpty else {
            return AgentReadOutput(text: "\(entry.path) has no rows before that point.", count: 0, paths: [entry.path])
        }
        var body = ""
        var rowSegments: [AgentTextSegment] = []
        for index in window {
            let row = rows[units[index].row]
            var line = rendered[index]
            var label: String? = nil
            if let evidence {
                let made = evidence.label(key: "\(entry.path)#L\(row.line)") {
                    AgentEvidenceEntry(
                        label: $0, meetingID: meetingID, path: entry.path, kind: .transcript, start: row.start,
                        end: row.end, segmentID: row.id, speakerID: row.speakerID)
                }
                line = made + " " + line
                label = made
            }
            body += line
            // A part of an oversized row is its characters; a whole row is the whole passage.
            let unit = units[index]
            let range = unit.offset..<max(unit.end, unit.offset + 1)
            if let label { evidence?.record(label, text: line, range: range) }
            rowSegments.append(AgentTextSegment(label: label, text: line, range: range))
        }
        // Where the piece sits in the whole transcript, so the model can decide to read on.
        let first = units[window.lowerBound]
        let last = units[window.upperBound - 1]
        let next = window.upperBound < units.count ? units[window.upperBound] : nil
        let firstRow = rows[first.row]
        let rowsAfter = rows.count - last.row - 1
        var header =
            "\(entry.path) rows \(first.row + 1)-\(last.row + 1) of \(rows.count), \(AgentText.time(firstRow.start))-\(AgentText.time(rows[last.row].end)) of \(AgentText.time(rows[rows.count - 1].end)); \(first.row) rows before, \(rowsAfter) after. Times are MM:SS from recording start."
        header += AgentPiece.continuations(
            firstLine: firstRow.line, nextLine: next.map { rows[$0.row].line }, hasEarlier: window.lowerBound > 0,
            before: before, after: after == limit ? AgentPiece.defaultSize : after, firstOffset: first.offset,
            nextOffset: next?.offset ?? 0)
        return AgentReadOutput(
            text: header + "\n" + body, count: window.count, paths: [entry.path] + speakers.paths,
            firstLine: firstRow.line, segments: [AgentTextSegment(label: nil, text: header + "\n")] + rowSegments)
    }

    /// The unit index just past row `row`.
    private static func unitEnd(_ row: Int, _ firstUnit: [Int], _ count: Int) -> Int {
        row + 1 < firstUnit.count ? firstUnit[row + 1] : count
    }

    static func number(_ value: Double) -> String {
        guard value.isFinite, abs(value) < 1e15 else { return "1e9" }
        return value.rounded() == value ? String(Int(value)) : String(format: "%.1f", value)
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
            output.segments = output.segments.map { [AgentTextSegment(label: nil, text: header + "\n")] + $0 }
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
    /// A meeting folder's parsed `metadata.json` and its library-relative path.
    static func metadata(_ folder: String, library: AgentLibrary) -> (json: AgentJSON, source: String)? {
        guard let metadata = try? library.entry(AgentText.join(folder, MeetingFile.metadata.relativePath)),
            let text = try? library.text(metadata), let json = AgentJSON.parse(text)
        else { return nil }
        return (json, metadata.path)
    }

    static func created(_ json: AgentJSON) -> Date? {
        json["createdAt"]?.doubleValue.map { Date(timeIntervalSinceReferenceDate: $0) }
    }

    func describe(_ entry: AgentEntry, library: AgentLibrary) -> (text: String, source: String)? {
        let parts = entry.path.split(separator: "/")
        guard entry.isDirectory, parts.count == 2, parts[0] == AgentLibrary.meetingsFolder,
            let (json, source) = Self.metadata(entry.path, library: library)
        else { return nil }
        var label = json["title"]?.stringValue ?? ""
        if let date = Self.created(json) {
            label += " · " + AgentText.shown(date)
        }
        if let duration = json["duration"]?.doubleValue, duration > 0 { label += " · " + AgentText.time(duration) }
        // Names make tag and people questions answerable from one listing.
        let names = AgentRecordNames.shared.names(library: library)
        let tags = (json["tagIDs"]?.arrayValue ?? []).compactMap { $0.stringValue.flatMap { names.tags[$0] } }
        let people = (json["personIDs"]?.arrayValue ?? []).compactMap { $0.stringValue.flatMap { names.people[$0] } }
        if !tags.isEmpty { label += " · tags: " + tags.joined(separator: ", ") }
        if !people.isEmpty { label += " · people: " + people.joined(separator: ", ") }
        return label.isEmpty ? nil : (label, source)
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
