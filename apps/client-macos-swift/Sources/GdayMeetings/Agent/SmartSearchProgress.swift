import Foundation

/// One row of the Smart Search step list. Rows keep stable IDs (tool call IDs), so an
/// update changes counts in place.
struct SmartSearchStep: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// A model turn: planning, then reviewing results.
        case turn
        /// A Quick Search query.
        case search
        /// Exact text (`grep`).
        case text
        case read
        /// Passages the model kept (`commit`).
        case keep
        /// The finish turn while the answer streams.
        case write
        /// An earlier turn folded into one row.
        case summary
        /// Calls of a wide turn that don't fit the folded view.
        case more
        case other
    }
    enum State: Equatable, Sendable {
        case running, done, stopped
        case failed(String)
    }
    let id: String
    var turn: Int
    var kind: Kind
    /// Display text, such as `“budget review”` or `Planning searches`.
    var title: String
    /// Constraints after the title, such as a person or date range.
    var detail: String? = nil
    var state: State = .running
    var count: Int? = nil
    /// Unit for `count`: results for searches, passages for reads.
    var countsPassages = false

    /// A request's context size, such as `8.2k tokens` or `640 tokens`.
    static func contextText(_ tokens: Int) -> String {
        guard tokens >= 1000 else { return "\(tokens) tokens" }
        let thousands = Double(tokens) / 1000
        let digits = thousands < 10 ? 1 : 0
        return thousands.formatted(.number.precision(.fractionLength(0...digits))) + "k tokens"
    }

    var symbol: String {
        switch kind {
        case .turn, .write, .summary: "sparkles"
        case .search: "magnifyingglass"
        case .text: "text.quote"
        case .read, .other: "doc.text"
        case .keep: "checkmark.circle"
        case .more: "ellipsis"
        }
    }

    var countText: String? {
        guard let count else { return nil }
        let noun = countsPassages ? (count == 1 ? "passage" : "passages") : (count == 1 ? "result" : "results")
        return "\(count.formatted()) \(noun)"
    }

    /// The trailing text: progress, count, or the reason a row stopped.
    var trailingText: String? {
        switch state {
        case .running: kind == .search || kind == .text ? "Searching…" : nil
        case .done: countText
        case .stopped: "Stopped"
        case .failed(let reason): reason
        }
    }

    /// One phrase per row for VoiceOver, such as `Searched “budget review”, 24 results`.
    var accessibilityText: String {
        let subject = [title, detail].compactMap { $0 }.joined(separator: ", ")
        let verb: String =
            switch (kind, state) {
            case (.search, .running): "Searching "
            case (.search, _): "Searched "
            case (.text, .running): "Searching "
            case (.text, _): "Searched "
            default: ""
            }
        let text = kind == .text ? subject.replacingOccurrences(of: "Exact text", with: "exact text") : subject
        return [verb + text, trailingText].compactMap { $0 }.joined(separator: ", ")
    }
}

/// An immutable snapshot of a Smart Search run for the main actor.
struct SmartSearchProgress: Equatable, Sendable {
    enum Phase: Equatable, Sendable { case running, finished, stopped, failed, limit }
    /// Every row: one per turn, then one per call in that turn.
    var steps: [SmartSearchStep] = []
    var turns = 0
    /// Quick Search queries sent; each query row is one search.
    var searches = 0
    var phase: Phase = .running
    /// The finish turn is streaming the answer.
    var writing = false
    var passagesRead = 0
    /// Set when the search tool isn't available because the Quick Search model is missing.
    var needsQuickSearchModel = false
    /// The answer so far: a glance, or the finish answer as it streams. Citations are checked.
    var draft: SmartSearchAnswer? = nil
    /// Results found so far, ranked provisionally; the final ranking replaces them.
    var results = SmartSearchProvisionalResults()

    static let visibleRows = 6

    /// The rows shown while searching: at most `visibleRows`. Finished turns fold into summary
    /// rows, the earliest summaries combine, and a wide current turn ends in a "+N more" row.
    var visibleSteps: [SmartSearchStep] {
        var rows = steps
        while rows.count > Self.visibleRows {
            let turns = Set(rows.filter { $0.kind != .summary }.map(\.turn)).sorted()
            guard
                let turn = turns.first(where: { turn in
                    turn < self.turns
                        && rows.allSatisfy { $0.turn != turn || $0.kind == .summary || $0.state != .running }
                })
            else { break }
            let position = rows.firstIndex { $0.turn == turn && $0.kind != .summary } ?? 0
            let summary = SmartSearchStep(
                id: "turn.\(turn).summary", turn: turn, kind: .summary, title: Self.summary(turn: turn, in: steps),
                detail: steps.first { $0.id == "turn.\(turn)" }?.detail, state: .done)
            rows.removeAll { $0.turn == turn && $0.kind != .summary }
            rows.insert(summary, at: min(position, rows.count))
        }
        // Still too many: combine the two earliest summaries into one row for their turns.
        while rows.count > Self.visibleRows,
            let first = rows.firstIndex(where: { $0.kind == .summary }), rows.indices.contains(first + 1),
            rows[first + 1].kind == .summary
        {
            let start = Int(rows[first].id.split(separator: ".")[1]) ?? rows[first].turn
            let end = rows[first + 1].turn
            rows[first] = SmartSearchStep(
                id: "turn.\(start).summary", turn: end, kind: .summary,
                title: Self.summary(turns: start...end, in: steps),
                state: .done)
            rows.remove(at: first + 1)
        }
        // A wide current turn: its first calls, then one row for the rest.
        if rows.count > Self.visibleRows {
            let hidden = rows[(Self.visibleRows - 1)...]
            rows = Array(rows.prefix(Self.visibleRows - 1))
            rows.append(
                SmartSearchStep(
                    id: "more", turn: hidden.last?.turn ?? turns, kind: .more, title: "+\(hidden.count) more",
                    state: hidden.contains { $0.state == .running } ? .running : .done))
        }
        return rows
    }

    /// All rows, for Show Steps: each finished turn row names what the turn did, followed by its calls.
    var expandedSteps: [SmartSearchStep] {
        steps.map { step in
            guard step.kind == .turn, step.state != .running else { return step }
            var row = step
            row.title = Self.summary(turn: step.turn, in: steps)
            return row
        }
    }

    /// What a turn did across its calls, such as `Turn 2 · read 3 passages · kept 2`.
    static func summary(turn: Int, in steps: [SmartSearchStep]) -> String { summary(turns: turn...turn, in: steps) }

    /// What turns did across their calls, such as `Turns 1–4 · 9 searches, 90 results · kept 6`.
    static func summary(turns: ClosedRange<Int>, in steps: [SmartSearchStep]) -> String {
        let rows = steps.filter { turns.contains($0.turn) && $0.kind != .turn && $0.kind != .summary }
        func counted(_ count: Int, _ one: String, _ many: String) -> String {
            "\(count.formatted()) \(count == 1 ? one : many)"
        }
        var parts: [String] = []
        let searches = rows.filter { $0.kind == .search }
        if !searches.isEmpty {
            let results = searches.compactMap(\.count).reduce(0, +)
            parts.append(counted(searches.count, "search", "searches") + ", " + counted(results, "result", "results"))
        }
        let greps = rows.filter { $0.kind == .text }
        if !greps.isEmpty {
            let matches = greps.compactMap(\.count).reduce(0, +)
            parts.append(
                (greps.count == 1 ? "exact text" : counted(greps.count, "exact text", "exact texts")) + ", "
                    + counted(matches, "match", "matches"))
        }
        let reads = rows.filter { $0.kind == .read }
        if !reads.isEmpty {
            parts.append(
                reads.allSatisfy(\.countsPassages)
                    ? "read " + counted(reads.compactMap(\.count).reduce(0, +), "passage", "passages")
                    : "read " + counted(reads.count, "file", "files"))
        }
        let lists = rows.filter { $0.kind == .other && $0.title.hasPrefix("Listing") }.count
        if lists > 0 { parts.append("listed " + counted(lists, "folder", "folders")) }
        if rows.contains(where: { $0.title == "Showing a first answer" }) { parts.append("first answer") }
        let kept = rows.filter { $0.kind == .keep }.compactMap(\.count).reduce(0, +)
        if rows.contains(where: { $0.kind == .keep }) { parts.append("kept \(kept.formatted())") }
        if rows.contains(where: { $0.kind == .write }) { parts.append("wrote the answer") }
        if parts.isEmpty { parts.append(rows.isEmpty ? "no tools" : counted(rows.count, "step", "steps")) }
        let name = turns.count == 1 ? "Turn \(turns.lowerBound)" : "Turns \(turns.lowerBound)–\(turns.upperBound)"
        return ([name] + parts).joined(separator: " · ")
    }
}

/// Provisional results, compared by revision so snapshots stay cheap to compare.
struct SmartSearchProvisionalResults: Equatable, Sendable {
    var revision = 0
    var results: [FusedSearchResult] = []
    static func == (left: Self, right: Self) -> Bool { left.revision == right.revision }
}

/// A cited answer, resolved off the main actor with titles, dates and speakers.
struct SmartSearchAnswer: Equatable, Sendable {
    struct Speaker: Equatable, Sendable {
        let name: String
        /// `TranscriptSpeakerPalette` key: the person ID, or track and label.
        let colorKey: String
    }
    struct Citation: Identifiable, Equatable, Sendable {
        let id: String
        let meetingID: UUID
        let kind: LibrarySearchKind
        var start: Double? = nil
        var end: Double? = nil
        var segmentID: UUID? = nil
        var speaker: Speaker? = nil

        /// `12:34`, `1:02:34`, or the notes or summary name.
        var label: String {
            switch kind {
            case .notes: "Notes"
            case .summary: "Summary"
            default: start.map(SmartSearchAnswer.time) ?? "Transcript"
            }
        }
    }
    struct Point: Identifiable, Equatable, Sendable {
        /// The point's position in the model's list, stable from the streamed draft to the final answer.
        let id: Int
        let meetingID: UUID
        let title: String
        let date: Date?
        let text: String
        let citations: [Citation]
    }
    var lead: String
    var points: [Point]
    var passagesRead: Int
    var droppedCitations = 0

    static func time(_ seconds: Double) -> String {
        let total = seconds.isFinite ? max(0, Int(min(seconds, 1e9).rounded(.down))) : 0
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let rest = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%02d:%02d", minutes, rest)
    }

    /// Copy Answer: the lead, then a bullet per point with citations as `[Title 12:34]`.
    var markdown: String {
        var lines: [String] = []
        if !lead.isEmpty { lines += [lead, ""] }
        for point in points {
            let cites = point.citations.map { "[\(point.title) \($0.label)]" }.joined(separator: " ")
            lines.append("- **\(point.title)**: \(point.text)" + (cites.isEmpty ? "" : " " + cites))
        }
        return lines.joined(separator: "\n")
    }
}

/// What the answer inspector shows. Changes at transitions and when the draft grows, so the
/// inspector doesn't re-evaluate with step-list snapshots.
enum SmartSearchAnswerPhase: Equatable, Sendable {
    case idle
    case searching
    case writing(passages: Int)
    /// A provisional answer: a glance or the answer being written. Replaced by `ready`.
    case draft(SmartSearchAnswer)
    case ready(SmartSearchAnswer)
    /// The run ended early (stopped, limit or failure); the draft so far stays, marked incomplete.
    case incomplete(SmartSearchAnswer, SmartSearchResult.Ending)
    case noAnswer
    case stopped
    case limit(AgentLimitKind)
    case failed
}

extension SmartSearchAnswerPhase {
    /// The answer the inspector shows: a draft, the final answer, or what an early end kept.
    var shownAnswer: SmartSearchAnswer? {
        switch self {
        case .draft(let answer), .ready(let answer), .incomplete(let answer, _): answer
        default: nil
        }
    }
}

/// The end of a run: final results in display order and the answer.
struct SmartSearchResult: Sendable {
    enum Ending: Equatable, Sendable {
        case finished, stopped
        case failed(String)
        case limit(AgentLimitKind)
    }
    var ending: Ending
    var results: [FusedSearchResult]
    var answer: SmartSearchAnswerPhase
    var progress: SmartSearchProgress
    var outcome: AgentOutcome
}
