import Darwin
import Foundation

/// Finds matching lines in whole files at library scale. A literal pattern is case-folded once per
/// file and found with a byte search; a regular expression is compiled once and runs over the whole
/// file. Both poll `shouldStop` so a deadline or cancellation ends a long scan with what it found.
struct AgentGrepMatcher: Sendable {
    let caseSensitive: Bool
    private let needles: [String]
    private let expression: NSRegularExpression?

    init(pattern: String, regex: Bool, caseSensitive: Bool) throws {
        self.caseSensitive = caseSensitive
        if regex {
            do {
                expression = try NSRegularExpression(
                    // grep matches lines, so ^ and $ mark line edges.
                    pattern: pattern,
                    options: caseSensitive ? [.anchorsMatchLines] : [.caseInsensitive, .anchorsMatchLines])
            }
            catch { throw AgentToolError("The regular expression is invalid.") }
            needles = []
        }
        else {
            expression = nil
            // Models often write `a|b` without regex; literal search treats | as alternatives.
            let alternatives = pattern.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard !alternatives.isEmpty else { throw AgentToolError("The pattern is empty.") }
            needles = alternatives.map { caseSensitive ? $0 : $0.lowercased() }
        }
    }

    /// Whether one line matches, such as a line after redaction.
    func matches(_ line: String) -> Bool {
        if let expression {
            return expression.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
        }
        let folded = caseSensitive ? line : line.lowercased()
        return needles.contains { folded.contains($0) }
    }

    /// Where the first match in one line starts, so a long line can be shown around it.
    func firstMatch(in line: String) -> String.Index? {
        if let expression {
            return expression.firstMatch(in: line, range: NSRange(line.startIndex..., in: line))
                .flatMap { Range($0.range, in: line)?.lowerBound }
        }
        let options: String.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
        return needles.compactMap { line.range(of: $0, options: options)?.lowerBound }.min()
    }

    /// Zero-based indexes of the first `limit` matching lines in file order, and whether
    /// `shouldStop` ended the scan before the end of the file.
    func matchingLines(in text: String, limit: Int, shouldStop: () -> Bool) -> (lines: [Int], stopped: Bool) {
        expression.map { regexLines($0, in: text, limit: limit, shouldStop: shouldStop) }
            ?? literalLines(in: text, limit: limit, shouldStop: shouldStop)
    }

    private func literalLines(in text: String, limit: Int, shouldStop: () -> Bool) -> (lines: [Int], stopped: Bool) {
        // Lowercasing never adds or removes newlines, so line numbers in the folded text hold.
        var folded = caseSensitive ? text : text.lowercased()
        return folded.withUTF8 { buffer in
            guard let base = buffer.baseAddress, !buffer.isEmpty else { return ([], false) }
            let count = buffer.count
            var lineStarts: Set<Int> = []
            var stopped = false
            for needle in needles {
                var bytes = Array(needle.utf8)
                var from = 0
                var found = 0
                var polls = 0
                while from < count, found < limit {
                    polls += 1
                    if polls % 256 == 0, shouldStop() {
                        stopped = true
                        break
                    }
                    guard let hit = memmem(base + from, count - from, &bytes, bytes.count) else { break }
                    let offset = base.distance(to: hit.assumingMemoryBound(to: UInt8.self))
                    var start = offset
                    while start > 0, base[start - 1] != 0x0A { start -= 1 }
                    if lineStarts.insert(start).inserted { found += 1 }
                    // Continue after this line; one hit per line is enough.
                    if let newline = memchr(base + offset, 0x0A, count - offset) {
                        from = base.distance(to: newline.assumingMemoryBound(to: UInt8.self)) + 1
                    }
                    else {
                        break
                    }
                }
                if stopped { break }
            }
            // Convert byte offsets of line starts to line indexes in one forward pass.
            var lines: [Int] = []
            var line = 0
            var position = 0
            for start in lineStarts.sorted().prefix(limit) {
                while position < start, let newline = memchr(base + position, 0x0A, start - position) {
                    line += 1
                    position = base.distance(to: newline.assumingMemoryBound(to: UInt8.self)) + 1
                }
                position = start
                lines.append(line)
            }
            return (lines, stopped)
        }
    }

    private func regexLines(
        _ expression: NSRegularExpression, in text: String, limit: Int, shouldStop: () -> Bool
    ) -> (lines: [Int], stopped: Bool) {
        var newlines: [Int] = []
        for (offset, unit) in text.utf16.enumerated() where unit == 0x0A { newlines.append(offset) }
        func line(at location: Int) -> Int {
            var low = 0
            var high = newlines.count
            while low < high {
                let middle = (low + high) / 2
                if newlines[middle] < location {
                    low = middle + 1
                }
                else {
                    high = middle
                }
            }
            return low
        }
        var lines: [Int] = []
        var stopped = false
        // Progress reports let a deadline stop a slow expression between matches.
        expression.enumerateMatches(
            in: text, options: [.reportProgress], range: NSRange(location: 0, length: (text as NSString).length)
        ) { match, _, stop in
            if shouldStop() {
                stopped = true
                stop.pointee = true
                return
            }
            guard let match else { return }
            let index = line(at: match.range.location)
            if lines.last != index { lines.append(index) }
            if lines.count >= limit { stop.pointee = true }
        }
        return (lines, stopped)
    }
}
