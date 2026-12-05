import Foundation

/// Markdown stays the source of truth. Only valid, namespaced timeline comments
/// are hidden; damaged markers and unrelated HTML are ordinary editable text.
///
/// Edits stay local: line offsets are prefix sums, block classification is kept
/// per line, and normalization revisits only lines whose block state can change.
struct NotesDocument: Equatable {
    struct PhraseMarker: Equatable {
        var offset: Int
        var time: TimeInterval
        var raw: String
    }
    struct Line: Equatable {
        var text: String
        var prefix = ""
        var suffix = ""
        var time: TimeInterval?
        var newline = ""
        var markers: [PhraseMarker] = []
        var markdown: String {
            var result = ""
            appendMarkdown(to: &result)
            return result
        }
        func appendMarkdown(to result: inout String) {
            guard !markers.isEmpty else {
                result += prefix
                result += text
                result += suffix
                result += newline
                return
            }
            let source = text as NSString
            result += prefix
            var cursor = 0
            for marker in markers {
                let end = min(source.length, max(cursor, marker.offset))
                result += source.substring(with: NSRange(location: cursor, length: end - cursor))
                result += marker.raw
                cursor = end
            }
            result += source.substring(from: cursor)
            result += newline
        }
        var hasContent: Bool { NotesDocument.hasContent(text) }
        fileprivate var length: Int { text.utf16.count + newline.utf16.count }
        fileprivate var retainedBytes: Int {
            MemoryLayout<Self>.stride + text.utf8.count + prefix.utf8.count + suffix.utf8.count
                + markers.reduce(0) { $0 + MemoryLayout<PhraseMarker>.stride + $1.raw.utf8.count }
        }
    }

    /// The minimal line window that restores the document state before an edit.
    struct Change {
        fileprivate var start: Int
        fileprivate var count: Int
        fileprivate var saved: Saved
        fileprivate var normalized: Bool

        /// The prior lines, kept whole or as the difference from the lines that
        /// replaced them. Undo applies changes in reverse order, so a difference
        /// always meets the exact lines it was computed against.
        fileprivate enum Saved {
            case lines([Line])
            case delta(WindowDelta)
        }

        fileprivate init(start: Int, count: Int, lines: [Line], normalized: Bool) {
            self.start = start
            self.count = count
            self.saved = .lines(lines)
            self.normalized = normalized
        }

        /// Approximate memory retained by this change, for Undo accounting.
        var retainedBytes: Int {
            switch saved {
            case .lines(let lines): lines.reduce(0) { $0 + $1.retainedBytes }
            case .delta(let delta): delta.retainedBytes
            }
        }

        /// Replaces long prior text with its difference from the current
        /// window, so Undo memory follows the edit size, including edits that
        /// split or join lines.
        fileprivate func compacted(against lines: [Line]) -> Self {
            guard case .lines(let prior) = saved,
                let delta = WindowDelta(old: prior, new: lines[start..<(start + count)])
            else { return self }
            var result = self
            result.saved = .delta(delta)
            return result
        }

        /// The prior lines of a change that has not been compacted yet.
        fileprivate var priorLines: [Line] {
            guard case .lines(let lines) = saved else { preconditionFailure("Compacted change") }
            return lines
        }

        fileprivate func restoredLines(from lines: [Line]) -> [Line] {
            switch saved {
            case .lines(let prior): prior
            case .delta(let delta): delta.restore(from: lines[start..<(start + count)])
            }
        }
    }

    /// Prior lines relative to the lines that replaced them: the changed span
    /// of their joined text, plus each prior line's length and metadata.
    fileprivate struct WindowDelta {
        /// Shorter text is cheaper to keep whole.
        static let minimumLength = 256
        enum Markers {
            case unchanged
            /// The current line's markers from `index` on, moved by `offset` UTF-16 units.
            case shifted(index: Int, offset: Int)
            case replaced([PhraseMarker])
        }
        struct Metadata {
            var textLength: Int
            /// The prior line without its text and markers.
            var line: Line
            /// Relative to the current line at the same position.
            var markers: Markers
        }
        var head: Int
        var tail: Int
        var middle: String
        var lines: [Metadata]

        private static func units(_ lines: some Collection<Line>) -> [UInt16] {
            var result: [UInt16] = []
            result.reserveCapacity(lines.reduce(0) { $0 + $1.length })
            for line in lines {
                result += line.text.utf16
                result += line.newline.utf16
            }
            return result
        }

        init?(old: [Line], new: ArraySlice<Line>) {
            guard old.reduce(0, { $0 + $1.length }) >= Self.minimumLength else { return nil }
            let before = Self.units(old)
            let after = Self.units(new)
            let shared = min(before.count, after.count)
            var head = 0
            while head < shared, before[head] == after[head] { head += 1 }
            // Boundaries never split a surrogate pair, so each part decodes losslessly.
            if head < before.count, head > 0, UTF16.isTrailSurrogate(before[head]) { head -= 1 }
            var tail = 0
            while tail < shared - head, before[before.count - 1 - tail] == after[after.count - 1 - tail] { tail += 1 }
            if tail > 0, tail < before.count, UTF16.isTrailSurrogate(before[before.count - tail]) { tail -= 1 }
            self.head = head
            self.tail = tail
            middle = String(decoding: before[head..<(before.count - tail)], as: UTF16.self)
            let current = Array(new)
            lines = old.enumerated().map { index, line in
                var metadata = line
                metadata.text = ""
                metadata.markers = []
                let markers: Markers
                if index < current.count {
                    markers = Self.markers(old: line.markers, new: current[index].markers)
                }
                else {
                    markers = .replaced(line.markers)
                }
                return Metadata(textLength: line.text.utf16.count, line: metadata, markers: markers)
            }
        }

        private static func markers(old: [PhraseMarker], new: [PhraseMarker]) -> Markers {
            if old == new { return .unchanged }
            guard old.count == new.count,
                zip(old, new).allSatisfy({ $0.time == $1.time && $0.raw == $1.raw })
            else { return .replaced(old) }
            guard let index = old.indices.first(where: { old[$0].offset != new[$0].offset }) else { return .unchanged }
            let offset = old[index].offset - new[index].offset
            guard old.indices[index...].allSatisfy({ old[$0].offset - new[$0].offset == offset }) else {
                return .replaced(old)
            }
            return .shifted(index: index, offset: offset)
        }

        func restore(from window: ArraySlice<Line>) -> [Line] {
            let current = Array(window)
            let units = Self.units(current)
            let joined = Array(units[..<head]) + Array(middle.utf16) + Array(units[(units.count - tail)...])
            var cursor = 0
            return lines.enumerated().map { index, saved in
                var line = saved.line
                line.text = String(decoding: joined[cursor..<(cursor + saved.textLength)], as: UTF16.self)
                cursor += saved.textLength + line.newline.utf16.count
                switch saved.markers {
                case .unchanged: line.markers = current[index].markers
                case .replaced(let value): line.markers = value
                case .shifted(let start, let offset):
                    line.markers = current[index].markers
                    for position in start..<line.markers.count { line.markers[position].offset += offset }
                }
                return line
            }
        }

        var retainedBytes: Int {
            lines.reduce(MemoryLayout<Self>.stride + middle.utf8.count) { total, saved in
                var bytes = total + MemoryLayout<Metadata>.stride + saved.line.retainedBytes
                if case .replaced(let value) = saved.markers {
                    bytes += value.reduce(0) { $0 + MemoryLayout<PhraseMarker>.stride + $1.raw.utf8.count }
                }
                return bytes
            }
        }
    }

    private enum Role: UInt8 { case plain, opening, inside }
    private struct BlockState: Equatable {
        var role: Role = .plain
        /// Fence token and table state after this line.
        var fence: String?
        var table = false
        func continues(_ other: Self) -> Bool { fence == other.fence && table == other.table }
    }

    private(set) var lines: [Line]
    /// UTF-16 start of each line, followed by the document length.
    private var starts: [Int] = [0]
    private var blocks: [BlockState] = []
    /// A loaded document is normalized by its first edit, as a whole, once.
    private var normalized = false
    private(set) var latestTime: TimeInterval = 0

    private static let marker = try! NSRegularExpression(
        pattern: #"( ?<!-- gday:t=((?:\d+:)?\d{1,2}:\d{2}(?:\.\d+)?) -->)"#)
    private static let emptyListItem = try! NSRegularExpression(pattern: #"^\s*(?:[-+*]|\d+\.)(?: \[[ xX]\])? $"#)
    private static let tableSeparator = try! NSRegularExpression(pattern: #"^\s*\|?\s*:?-{3,}:?\s*\|"#)

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.lines == rhs.lines }

    init(_ markdown: String) {
        let parts = markdown.components(separatedBy: "\n")
        lines = []
        lines.reserveCapacity(parts.count)
        var fence: String?
        for index in parts.indices {
            let newline = index < parts.count - 1 ? "\n" : ""
            var text = parts[index]
            let ending = text.hasSuffix("\r") && !newline.isEmpty ? "\r\n" : newline
            if ending == "\r\n" { text.removeLast() }
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            let fenceToken = Self.fenceToken(trimmed)
            let isCode = fence != nil
            if let token = fence, Self.closesFence(trimmed, token: token) {
                fence = nil
            }
            else if fence == nil, let fenceToken {
                fence = fenceToken
            }
            // Most lines carry no timeline comment; skip regex and code-span work for them.
            guard !isCode, text.contains("<!-- gday:t=") else {
                lines.append(Line(text: text, newline: ending))
                continue
            }
            let range = NSRange(text.startIndex..., in: text)
            let codeRanges = NotesAssets.codeRanges(in: text)
            let matches = Self.marker.matches(in: text, range: range).filter { match in
                !codeRanges.contains { NSIntersectionRange($0, match.range).length > 0 }
            }
            var visible = ""
            var markers: [PhraseMarker] = []
            var cursor = text.startIndex
            for match in matches {
                guard let timeRange = Range(match.range(at: 2), in: text),
                    let markerRange = Range(match.range(at: 1), in: text),
                    let time = Self.seconds(String(text[timeRange]))
                else { continue }
                visible += text[cursor..<markerRange.lowerBound]
                markers.append(PhraseMarker(offset: visible.utf16.count, time: time, raw: String(text[markerRange])))
                cursor = markerRange.upperBound
            }
            visible += text[cursor...]
            if markers.count == 1, let only = markers.first, only.offset == visible.utf16.count {
                lines.append(Line(text: visible, suffix: only.raw, time: only.time, newline: ending))
            }
            else {
                lines.append(Line(text: visible, time: markers.first?.time, newline: ending, markers: markers))
            }
        }

        // A standalone block marker is represented on its following opening
        // line, without exposing an extra blank line in the editor.
        var merged: [Line] = []
        merged.reserveCapacity(lines.count)
        var index = 0
        while index < lines.count {
            if index + 1 < lines.count, lines[index].text.isEmpty, lines[index].time != nil,
                Self.isFence(lines[index + 1].text) || Self.isTableStart(lines, index + 1)
            {
                var opening = lines[index + 1]
                opening.prefix = lines[index].markdown
                opening.time = lines[index].time
                merged.append(opening)
                index += 2
            }
            else {
                merged.append(lines[index])
                index += 1
            }
        }
        lines = merged
        rebuildDerivedState()
    }

    var markdown: String {
        NotesWorkCounters.record(.markdownSerializations)
        NotesWorkCounters.record(.lineVisits, lines.count)
        var result = ""
        result.reserveCapacity(length + lines.count * 4)
        for line in lines { line.appendMarkdown(to: &result) }
        return result
    }
    var text: String {
        NotesWorkCounters.record(.textSerializations)
        NotesWorkCounters.record(.lineVisits, lines.count)
        var result = ""
        result.reserveCapacity(length)
        for line in lines {
            result += line.text
            result += line.newline
        }
        return result
    }
    /// Visible UTF-16 length.
    var length: Int { starts[lines.count] }
    var citedText: String {
        lines.map { line in
            if !line.markers.isEmpty {
                let text = line.text as NSString
                var cursor = 0
                var result = ""
                for marker in line.markers {
                    let end = min(text.length, max(cursor, marker.offset))
                    result +=
                        "[\(Self.timestamp(marker.time))] "
                        + text.substring(with: NSRange(location: cursor, length: end - cursor))
                    cursor = end
                }
                return result + text.substring(from: cursor) + line.newline
            }
            return (line.time.map { "[\(Self.timestamp($0))]" + (line.prefix.isEmpty ? " " : "\n") } ?? "") + line.text
                + line.newline
        }.joined()
    }
    static func seconds(_ timestamp: String) -> TimeInterval? {
        let rawPieces = timestamp.split(separator: ":", omittingEmptySubsequences: false)
        let pieces = rawPieces.compactMap { Double($0) }
        guard rawPieces.count == pieces.count, (2...3).contains(pieces.count),
            pieces.allSatisfy({ $0.isFinite && $0 >= 0 }),
            pieces.last! < 60, pieces.count == 2 || pieces[1] < 60
        else { return nil }
        let result = pieces.reduce(0) { $0 * 60 + $1 }
        return result <= 1_000_000_000_000 ? result : nil
    }
    static func timestamp(_ time: TimeInterval) -> String {
        let safeTime = time.isFinite ? min(1_000_000_000_000, max(0, time)) : 0
        let tenths = Int((safeTime * 10).rounded())
        let seconds = tenths / 10
        let base =
            seconds >= 3600
            ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            : String(format: "%d:%02d", seconds / 60, seconds % 60)
        return tenths % 10 == 0 ? base : "\(base).\(tenths % 10)"
    }
    static func displayTimestamp(_ time: TimeInterval) -> String {
        let seconds = Int(time.isFinite ? min(1_000_000_000_000, max(0, time)) : 0)
        return String(
            format: "%02lld:%02lld:%02lld", Int64(seconds / 3600), Int64(seconds / 60 % 60), Int64(seconds % 60))
    }
    static func playbackStart(_ time: TimeInterval) -> TimeInterval { max(0, time - 3) }
    static func clock(recording: TimeInterval?, playback: TimeInterval?) -> TimeInterval? {
        let time = recording ?? playback
        return time.flatMap { $0.isFinite && $0 >= 0 && $0 <= 1_000_000_000_000 ? $0 : nil }
    }
    private static func hasContent(_ text: String) -> Bool {
        let content = emptyListItem.stringByReplacingMatches(
            in: text, range: NSRange(location: 0, length: text.utf16.count), withTemplate: "")
        return !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    func lineIndex(at location: Int) -> Int {
        // The first line whose end lies after the location; the last line otherwise.
        var lower = 0
        var upper = lines.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if location < starts[middle + 1] {
                upper = middle
            }
            else {
                lower = middle + 1
            }
        }
        return min(lower, max(0, lines.count - 1))
    }
    func range(of index: Int) -> NSRange {
        NSRange(location: starts[index], length: lines[index].text.utf16.count)
    }
    /// UTF-16 start of a line; `lines.count` gives the document length.
    func start(of index: Int) -> Int { starts[index] }
    /// Shares the prefix sums with layout queries without copying them.
    var lineStarts: [Int] { starts }

    /// Resolve all block timestamps in one pass when reading a complete document.
    var lineTimes: [TimeInterval?] {
        var scan = TimedBlockScan()
        return lines.indices.map { lines[scan.line(at: $0, in: lines)].time }
    }

    /// The line carrying the timestamp for `line`: its fenced block or table
    /// opener, found by walking back over that block only.
    func timedLine(for line: Int) -> Int {
        let index = min(line, lines.count - 1)
        guard index > 0 else { return max(0, index) }
        if blocks[index - 1].fence != nil {
            var opener = index - 1
            while opener > 0, blocks[opener - 1].fence != nil { opener -= 1 }
            return opener
        }
        if blocks[index].role == .opening || !lines[index].text.contains("|") { return index }
        // A row containing a pipe keeps the block of the previous line.
        var previous = index - 1
        while previous >= 0 {
            NotesWorkCounters.record(.lineVisits)
            if previous > 0, blocks[previous - 1].fence != nil { return index }
            if blocks[previous].role == .opening { return previous }
            if !lines[previous].text.contains("|") { return index }
            previous -= 1
        }
        return index
    }

    private struct TimedBlockScan {
        var block: Int?
        var fence: String?

        mutating func line(at index: Int, in lines: [Line]) -> Int {
            let text = lines[index].text.trimmingCharacters(in: .whitespaces)
            if let token = fence {
                // The closing fence still belongs to the block it closes.
                let result = block ?? index
                if NotesDocument.closesFence(text, token: token) {
                    fence = nil
                    block = nil
                }
                return result
            }
            if let token = NotesDocument.fenceToken(text) {
                fence = token
                block = index
            }
            else if NotesDocument.isTableStart(lines, index) {
                block = index
            }
            else if !text.contains("|") {
                block = nil
            }
            return block ?? index
        }
    }
    func time(atLine line: Int) -> TimeInterval? { lines[timedLine(for: line)].time }
    func time(at location: Int) -> TimeInterval? {
        let line = lineIndex(at: location)
        let relative = location - range(of: line).location
        guard !lines[line].markers.isEmpty else { return time(atLine: line) }
        if let marker = lines[line].markers.first(where: { relative < $0.offset }) { return marker.time }
        return relative == lines[line].text.utf16.count && lines[line].markers.last?.offset == relative
            ? lines[line].markers.last?.time : nil
    }
    /// Visible text of a closed line range, including line endings.
    private func visibleText(_ range: ClosedRange<Int>) -> String {
        var result = ""
        result.reserveCapacity(starts[range.upperBound + 1] - starts[range.lowerBound])
        for index in range {
            result += lines[index].text
            result += lines[index].newline
        }
        return result
    }
    /// Copies visible text while clipping each phrase boundary to the selection.
    func slice(_ selection: NSRange) -> Self {
        guard selection.location >= 0, NSMaxRange(selection) <= length else { return Self("") }
        let first = lineIndex(at: selection.location)
        let segment = visibleText(first...lineIndex(at: NSMaxRange(selection))) as NSString
        var result = Self(
            segment.substring(with: NSRange(location: selection.location - starts[first], length: selection.length)))
        // Clipboard metadata matches the per-edit full normalization this used
        // to run: lines written before the last timestamp assignment are
        // normalized as a whole; clipped phrase lines written after it keep
        // their markers. Writes are raw, then normalized once.
        var assignedTime = false
        var rawAfterLastTime: [(index: Int, line: Line)] = []
        for index in result.lines.indices where result.lines[index].hasContent {
            let absolute = selection.location + result.range(of: index).location
            let oldIndex = lineIndex(at: absolute)
            let relative = absolute - range(of: oldIndex).location
            let end = relative + result.lines[index].text.utf16.count
            let original = lines[oldIndex]
            if original.markers.isEmpty {
                result.writeTime(time(at: absolute), line: result.timedLine(for: index))
                assignedTime = true
                rawAfterLastTime.removeAll()
            }
            else {
                var previous = 0
                var clipped: [PhraseMarker] = []
                for marker in original.markers {
                    if marker.offset > relative && previous < end {
                        var copy = marker
                        copy.offset = min(end, marker.offset) - relative
                        clipped.append(copy)
                    }
                    previous = marker.offset
                }
                result.lines[index].markers = clipped
                result.lines[index].time = clipped.first?.time
                result.lines[index].suffix = ""
                rawAfterLastTime.append((index, result.lines[index]))
            }
        }
        if assignedTime {
            result.normalizeAll()
            for (index, line) in rawAfterLastTime { result.lines[index] = line }
        }
        // The slice is a new document: its first edit normalizes it as a whole.
        result.normalized = false
        result.latestTime = result.lines.reduce(0) { max($0, $1.time ?? 0) }
        return result
    }

    /// Apply private clipboard times after NSTextView has inserted its visible
    /// text, keeping native undo responsible for the actual text mutation.
    @discardableResult mutating func applyCopiedTimes(_ copied: Self, at location: Int) -> Change? {
        guard location >= 0, location + copied.length <= length else { return nil }
        let window = lineIndex(at: location)...lineIndex(at: location + copied.length)
        let change =
            normalized
            ? Change(start: window.lowerBound, count: window.count, lines: Array(lines[window]), normalized: true)
            : Change(start: 0, count: lines.count, lines: lines, normalized: false)
        for index in copied.lines.indices where copied.lines[index].hasContent {
            let start = location + copied.range(of: index).location
            let end = start + copied.lines[index].text.utf16.count
            let target = lineIndex(at: start)
            let base = range(of: target).location
            let lower = start - base
            let upper = end - base
            let beforeTime = lower > 0 ? time(at: start - 1) : nil
            var existing = lines[target].markers
            if existing.isEmpty, let time = lines[target].time {
                existing = [
                    PhraseMarker(
                        offset: lines[target].text.utf16.count, time: time,
                        raw: " <!-- gday:t=\(Self.timestamp(time)) -->")
                ]
            }
            existing.removeAll { $0.offset > lower && $0.offset <= upper }
            if let beforeTime, !existing.contains(where: { $0.offset == lower }) {
                existing.append(
                    PhraseMarker(
                        offset: lower, time: beforeTime,
                        raw: " <!-- gday:t=\(Self.timestamp(beforeTime)) -->"))
            }
            var inserted = copied.lines[index].markers
            if inserted.isEmpty, let time = copied.time(atLine: index) {
                inserted = [
                    PhraseMarker(
                        offset: copied.lines[index].text.utf16.count, time: time,
                        raw: " <!-- gday:t=\(Self.timestamp(time)) -->")
                ]
            }
            existing += inserted.map { marker in
                var value = marker
                value.offset += lower
                return value
            }
            lines[target].markers = existing.filter { $0.offset > 0 }.sorted { $0.offset < $1.offset }
            lines[target].time = lines[target].markers.first?.time
            lines[target].suffix = ""
            lines[target].prefix = ""
        }
        if normalized {
            normalizeMetadata(window)
        }
        else {
            normalizeAll()
        }
        refreshLatestTime(removing: change.priorLines, adding: lines[change.start..<(change.start + change.count)])
        return change.compacted(against: lines)
    }
    @discardableResult mutating func setTime(_ time: TimeInterval?, line: Int) -> Change? {
        guard lines.indices.contains(line) else { return nil }
        let line = timedLine(for: line)
        let change =
            normalized
            ? Change(start: line, count: 1, lines: [lines[line]], normalized: true)
            : Change(start: 0, count: lines.count, lines: lines, normalized: false)
        writeTime(time, line: line)
        if normalized {
            normalizeMetadata(line...line)
        }
        else {
            normalizeAll()
        }
        refreshLatestTime(removing: change.priorLines, adding: lines[change.start..<(change.start + change.count)])
        return change.compacted(against: lines)
    }
    /// Assigns a line's timestamp without normalizing or updating derived state.
    private mutating func writeTime(_ time: TimeInterval?, line: Int) {
        lines[line].time = time
        lines[line].markers = []
        lines[line].prefix = ""
        lines[line].suffix = time.map { " <!-- gday:t=\(Self.timestamp($0)) -->" } ?? ""
    }
    /// Edits are in displayed UTF-16 coordinates, as required by NSTextView.
    /// Existing nonempty line fragments keep their time; a new line gets its
    /// clock only when it receives text. Splitting a line inherits both halves.
    @discardableResult mutating func replace(
        _ range: NSRange, with inserted: String, clock: TimeInterval?, phraseClock: TimeInterval? = nil
    ) -> Change? {
        guard range.location <= length, NSMaxRange(range) <= length else { return nil }
        let start = lineIndex(at: range.location)
        let end = lineIndex(at: NSMaxRange(range))
        let startRange = self.range(of: start)
        let endRange = self.range(of: end)
        let segment = visibleText(start...end) as NSString
        let segmentStart = starts[start]
        let prefix = segment.substring(
            with: NSRange(location: 0, length: range.location - segmentStart))
        let tailStart = min(NSMaxRange(range), NSMaxRange(endRange))
        let tail = segment.substring(
            with: NSRange(location: tailStart - segmentStart, length: NSMaxRange(endRange) - tailStart))
        let pieces = (prefix + inserted + tail).components(separatedBy: "\n")
        let original = lines[start]
        let newPhrase = phraseClock.flatMap { time -> TimeInterval? in
            guard range.length == 0, range.location == NSMaxRange(startRange), original.hasContent,
                original.time != nil,
                !inserted.isEmpty, !inserted.contains("\n"), timedLine(for: start) == start,
                !Self.isFence(original.text), !Self.isTableStart(lines, start),
                time.isFinite, time >= 0, time <= 1_000_000_000_000
            else { return nil }
            return time
        }
        var phraseMarkers: [(Int, PhraseMarker)] = []
        for index in start...end {
            let base = self.range(of: index).location
            var markers = lines[index].markers
            if index == start, newPhrase != nil, markers.isEmpty, let time = original.time {
                markers = [PhraseMarker(offset: original.text.utf16.count, time: time, raw: original.suffix)]
            }
            var previousOffset = 0
            for marker in markers {
                let position = base + marker.offset
                let phraseStart = base + previousOffset
                previousOffset = marker.offset
                if inserted.isEmpty, range.length > 0,
                    range.location <= phraseStart, NSMaxRange(range) >= position
                {
                    continue
                }
                let mapped: Int
                if position < range.location || (newPhrase != nil && position == range.location) {
                    mapped = position
                }
                else if position <= NSMaxRange(range) {
                    mapped = range.location + inserted.utf16.count
                }
                else {
                    mapped = position + inserted.utf16.count - range.length
                }
                phraseMarkers.append((mapped, marker))
            }
        }
        if let time = newPhrase {
            phraseMarkers.append(
                (
                    range.location + inserted.utf16.count,
                    PhraseMarker(offset: 0, time: time, raw: " <!-- gday:t=\(Self.timestamp(time)) -->")
                ))
        }
        var replacement: [Line] = []
        replacement.reserveCapacity(pieces.count)
        for (index, piece) in pieces.enumerated() {
            var line = Line(text: piece, newline: index == pieces.count - 1 ? lines[end].newline : "\n")
            let inherited = index == 0 || (index == pieces.count - 1 && !tail.isEmpty && start == end)
            if Self.hasContent(piece) {
                line.time = inherited && original.hasContent ? original.time : clock
                line.prefix = inherited ? original.prefix : ""
                line.suffix =
                    inherited && original.hasContent
                    ? original.suffix : line.time.map { " <!-- gday:t=\(Self.timestamp($0)) -->" } ?? ""
                if inherited && !original.markers.isEmpty {
                    line.time = index == 0 ? original.time : time(at: range.location)
                    line.suffix = line.time.map { " <!-- gday:t=\(Self.timestamp($0)) -->" } ?? ""
                }
            }
            replacement.append(line)
        }
        let wasNormalized = normalized
        let fullSnapshot = wasNormalized ? nil : lines
        let previous = start > 0 ? lines[start - 1] : nil
        let replaced = Array(lines[start...end])
        replaceLines(start...end, with: replacement)
        for (position, var marker) in phraseMarkers {
            let line = lineIndex(at: position)
            guard lines[line].hasContent else { continue }
            marker.offset = min(lines[line].text.utf16.count, max(0, position - self.range(of: line).location))
            lines[line].markers.append(marker)
            lines[line].suffix = ""
            lines[line].time = lines[line].markers.first?.time
        }
        let change: Change
        if let fullSnapshot {
            reclassify(from: start, through: start + replacement.count - 1)
            normalizeAll()
            change = Change(start: 0, count: lines.count, lines: fullSnapshot, normalized: false)
        }
        else {
            let window = normalizeReplacement(start: start, count: replacement.count)
            var restored = window.before && previous != nil ? [previous!] : []
            restored += replaced
            restored += window.tail
            change = Change(
                start: window.before ? start - 1 : start, count: window.count, lines: restored, normalized: true)
        }
        refreshLatestTime(removing: change.priorLines, adding: lines[change.start..<(change.start + change.count)])
        return change.compacted(against: lines)
    }

    /// Restores the window recorded by a change and returns the change that
    /// re-applies the current state. Changes must be reverted in reverse order.
    mutating func revert(_ change: Change) -> Change? {
        guard change.start >= 0, change.start + change.count <= lines.count else { return nil }
        let window = change.start..<(change.start + change.count)
        let restored = change.restoredLines(from: lines)
        let inverse = Change(
            start: change.start, count: restored.count, lines: Array(lines[window]), normalized: normalized)
        if change.count > 0 || !restored.isEmpty {
            replaceLines(window, with: restored)
            reclassify(from: change.start, through: change.start + restored.count - 1)
        }
        normalized = change.normalized
        refreshLatestTime(
            removing: inverse.priorLines, adding: lines[inverse.start..<(inverse.start + inverse.count)])
        return inverse.compacted(against: lines)
    }

    // MARK: - Derived state

    private mutating func rebuildDerivedState() {
        NotesWorkCounters.record(.lineVisits, lines.count)
        starts = [0]
        starts.reserveCapacity(lines.count + 1)
        var offset = 0
        var latest: TimeInterval = 0
        for line in lines {
            offset += line.length
            starts.append(offset)
            latest = max(latest, line.time ?? 0)
        }
        latestTime = latest
        blocks = Array(repeating: BlockState(), count: lines.count)
        reclassify(from: 0, through: lines.count - 1)
    }

    /// Replaces lines and keeps offsets current. Block states for new lines are
    /// placeholders until the caller reclassifies or normalizes them.
    private mutating func replaceLines<R: RangeExpression>(_ range: R, with replacement: [Line]) where R.Bound == Int {
        let range = range.relative(to: lines)
        let oldLength = starts[range.upperBound] - starts[range.lowerBound]
        var offset = starts[range.lowerBound]
        var newStarts: [Int] = []
        newStarts.reserveCapacity(replacement.count)
        for line in replacement {
            newStarts.append(offset)
            offset += line.length
        }
        let delta = offset - starts[range.lowerBound] - oldLength
        lines.replaceSubrange(range, with: replacement)
        starts.replaceSubrange(range, with: newStarts)
        if delta != 0 {
            for index in (range.lowerBound + replacement.count)..<starts.count { starts[index] += delta }
        }
        blocks.replaceSubrange(range, with: repeatElement(BlockState(), count: replacement.count))
    }

    private func state(before index: Int) -> BlockState { index > 0 ? blocks[index - 1] : BlockState() }

    /// Classifies one line from the state before it; mirrors block normalization.
    private func classify(_ index: Int, after previous: BlockState) -> BlockState {
        let trimmed = lines[index].text.trimmingCharacters(in: .whitespaces)
        var next = previous
        if previous.fence == nil && (Self.isFence(trimmed) || Self.isTableStart(lines, index)) {
            next.role = .opening
            if let token = Self.fenceToken(trimmed) {
                next.fence = token
            }
            else {
                next.table = true
            }
        }
        else if previous.fence != nil || (previous.table && trimmed.contains("|")) {
            next.role = .inside
            if let token = previous.fence, Self.closesFence(trimmed, token: token) { next.fence = nil }
        }
        else {
            next.role = .plain
            next.table = false
        }
        return next
    }

    /// Recomputes block states after text changes in `first...last`, continuing
    /// only until a later line's state matches its previous state.
    @discardableResult private mutating func reclassify(
        from first: Int, through last: Int, visit: (inout Self, Int, BlockState) -> Void = { _, _, _ in }
    ) -> Int {
        guard !lines.isEmpty else { return -1 }
        // A table start depends on the following line.
        var index = max(0, first - 1)
        var previous = state(before: index)
        while index < lines.count {
            NotesWorkCounters.record(.lineVisits)
            let next = classify(index, after: previous)
            let converged = index > last && next.continues(blocks[index]) && next.role == blocks[index].role
            visit(&self, index, next)
            blocks[index] = next
            if converged { return index }
            previous = next
            index += 1
        }
        return lines.count - 1
    }

    private mutating func normalizeLine(_ index: Int, role: Role) {
        switch role {
        case .opening:
            if !lines[index].markers.isEmpty, let time = lines[index].markers.first?.time {
                lines[index].prefix = "<!-- gday:t=\(Self.timestamp(time)) -->\n"
                lines[index].time = time
                lines[index].markers = []
                lines[index].suffix = ""
            }
            if !lines[index].suffix.isEmpty {
                lines[index].prefix =
                    lines[index].suffix.trimmingCharacters(in: .whitespaces)
                    + (lines[index].newline.isEmpty ? "\n" : lines[index].newline)
                lines[index].suffix = ""
            }
        case .inside:
            if lines[index].time != nil || !lines[index].markers.isEmpty || !lines[index].suffix.isEmpty
                || !lines[index].prefix.isEmpty
            {
                lines[index].time = nil
                lines[index].markers = []
                lines[index].suffix = ""
                lines[index].prefix = ""
            }
        case .plain:
            break
        }
    }

    /// Normalizes metadata on lines whose text, and so block role, is unchanged.
    private mutating func normalizeMetadata(_ window: ClosedRange<Int>) {
        NotesWorkCounters.record(.normalizedLines, window.count)
        for index in window { normalizeLine(index, role: blocks[index].role) }
    }

    private mutating func normalizeAll() {
        NotesWorkCounters.record(.lineVisits, lines.count)
        NotesWorkCounters.record(.normalizedLines, lines.count)
        for index in lines.indices { normalizeLine(index, role: blocks[index].role) }
        normalized = true
    }

    /// Normalizes the replaced lines and any following lines whose block state
    /// changed. Returns the touched window and the prior values of trailing lines.
    private mutating func normalizeReplacement(start: Int, count: Int) -> (before: Bool, count: Int, tail: [Line]) {
        var tail: [Line] = []
        var visited = 0
        let last = start + count - 1
        let stop = reclassify(from: start, through: last) { document, index, state in
            visited += 1
            if index > last { tail.append(document.lines[index]) }
            document.normalizeLine(index, role: state.role)
        }
        NotesWorkCounters.record(.normalizedLines, visited)
        let before = start > 0
        return (before, max(stop, last) - (before ? start - 1 : start) + 1, tail)
    }

    private mutating func refreshLatestTime(removing removed: [Line], adding added: ArraySlice<Line>) {
        let removedMaximum = removed.reduce(0) { max($0, $1.time ?? 0) }
        let addedMaximum = added.reduce(0) { max($0, $1.time ?? 0) }
        if removedMaximum >= latestTime, addedMaximum < removedMaximum {
            NotesWorkCounters.record(.lineVisits, lines.count)
            latestTime = lines.reduce(0) { max($0, $1.time ?? 0) }
        }
        else {
            latestTime = max(latestTime, addedMaximum)
        }
    }

    private static func fenceToken(_ text: String) -> String? {
        let value = text.trimmingCharacters(in: .whitespaces)
        guard let first = value.first, first == "`" || first == "~" else { return nil }
        let token = String(value.prefix { $0 == first })
        return token.count >= 3 ? token : nil
    }
    private static func closesFence(_ text: String, token: String) -> Bool {
        guard let closing = fenceToken(text), closing.first == token.first, closing.count >= token.count else {
            return false
        }
        return text.trimmingCharacters(in: .whitespaces).dropFirst(closing.count).trimmingCharacters(in: .whitespaces)
            .isEmpty
    }
    private static func isFence(_ text: String) -> Bool { fenceToken(text) != nil }
    private static func isTableStart(_ lines: [Line], _ index: Int) -> Bool {
        guard index + 1 < lines.count, lines[index].text.contains("|") else { return false }
        let next = lines[index + 1].text
        return tableSeparator.firstMatch(in: next, range: NSRange(location: 0, length: next.utf16.count)) != nil
    }
}
