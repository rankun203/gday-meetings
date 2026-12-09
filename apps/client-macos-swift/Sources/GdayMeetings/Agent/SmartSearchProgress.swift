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
        /// A folder's contents (`list`).
        case list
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
    /// A turn row's reported usage, for its help text.
    var usage: AgentUsage? = nil
    /// The full error of a failed row whose trailing text shortens it, shown under the row.
    var error: String? = nil

    /// A request's context size, such as `8.2k tokens` or `640 tokens`.
    static func contextText(_ tokens: Int, locale: Locale = .current) -> String {
        tokenCount(tokens, locale: locale) + " tokens"
    }

    /// A token count in short form, such as `8.2k`, `33k` or `640`.
    static func tokenCount(_ tokens: Int, locale: Locale = .current) -> String {
        guard tokens >= 1000 else { return tokens.formatted(.number.locale(locale)) }
        let thousands = Double(tokens) / 1000
        let digits = thousands < 10 ? 1 : 0
        return thousands.formatted(.number.precision(.fractionLength(0...digits)).locale(locale)) + "k"
    }

    /// A row's tooltip: a failed row's full error; a turn's tokens and cost, when reported; the
    /// full text of a row that names a query or file and may be cut off. Other rows have none.
    func help(locale: Locale = .current) -> String? {
        if let error { return error }
        return switch kind {
        case .turn: usage?.tokensText(locale: locale)
        case .search, .text, .read, .keep, .list: [title, detail].compactMap { $0 }.joined(separator: " · ")
        default: nil
        }
    }

    var symbol: String {
        switch kind {
        case .turn, .write, .summary: "sparkles"
        case .search: "magnifyingglass"
        case .text: "text.quote"
        case .read, .other: "doc.text"
        case .list: "folder"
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
        return [verb + text, trailingText, error].compactMap { $0 }.joined(separator: ", ")
    }
}

/// An immutable snapshot of a Smart Search run for the main actor.
struct SmartSearchProgress: Equatable, Sendable {
    enum Phase: Equatable, Sendable { case running, finished, stopped, failed, limit }
    /// Every row: one per turn, then one per call in that turn.
    var steps: [SmartSearchStep] = []
    var turns = 0
    /// Searches sent: Quick Search queries and exact-text searches, one per row.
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
    /// The run's model and total usage, set when the run ends with usage reported.
    var usage: AgentUsage? = nil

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
        let lists = rows.filter { $0.kind == .list }.count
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

extension AgentUsage {
    /// Tokens and cost, such as `33k in (18k cached) · 842 out · $0.0041`, or `≈ $0.0041` for an
    /// estimate. Cached input shows only when reported, and cost only when known.
    func tokensText(locale: Locale = .current) -> String {
        var input = SmartSearchStep.tokenCount(inputTokens, locale: locale) + " in"
        if cachedInputTokens > 0 {
            input += " (" + SmartSearchStep.tokenCount(cachedInputTokens, locale: locale) + " cached)"
        }
        let output = SmartSearchStep.tokenCount(outputTokens, locale: locale) + " out"
        return ([input, output] + [costText(locale: locale)].compactMap { $0 }).joined(separator: " · ")
    }

    /// The run summary: the model and the reasoning effort sent, then tokens and cost, such as
    /// `gpt-6-luna · low effort · 33k in · 842 out`.
    func summaryText(locale: Locale = .current) -> String {
        ([model, effortText].compactMap { $0 } + [tokensText(locale: locale)]).joined(separator: " · ")
    }

    /// The effort sent, such as `high effort` or `reasoning off`; nil when no effort was sent.
    var effortText: String? {
        guard let reasoningEffort else { return nil }
        if reasoningEffort == ReasoningEffort.off.rawValue { return "reasoning off" }
        return (ReasoningEffort(rawValue: reasoningEffort)?.title.lowercased() ?? reasoningEffort) + " effort"
    }

    /// Cost in US dollars to two significant digits below a dollar, such as `$0.0041`, marked
    /// `≈ $0.0041` when estimated from a stored price; nil when unknown.
    func costText(locale: Locale = .current) -> String? {
        amountText(locale: locale).map { costIsEstimate ? "≈ " + $0 : $0 }
    }

    private func amountText(locale: Locale) -> String? {
        guard let cost else { return nil }
        let style = FloatingPointFormatStyle<Double>.Currency(code: "USD", locale: locale)
        return cost >= 1
            ? cost.formatted(style.precision(.fractionLength(2)))
            : cost.formatted(style.precision(.significantDigits(1...2)))
    }

    /// The run summary for VoiceOver, with whole numbers and words.
    func accessibilityText(locale: Locale = .current) -> String {
        func count(_ value: Int) -> String { value.formatted(.number.locale(locale)) }
        var parts = [model.map { "Model \($0)" }, effortText].compactMap { $0 }
        parts.append("\(count(inputTokens)) input tokens")
        if cachedInputTokens > 0 { parts.append("\(count(cachedInputTokens)) cached") }
        parts.append("\(count(outputTokens)) output tokens")
        if let cost = amountText(locale: locale) { parts.append((costIsEstimate ? "estimated cost " : "cost ") + cost) }
        return parts.joined(separator: ", ")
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
    /// One cited passage. It carries its meeting, because a point may draw on several meetings.
    struct Citation: Identifiable, Equatable, Sendable {
        let id: String
        let meetingID: UUID
        let title: String
        var date: Date? = nil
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

        /// Two citations that would show the same chip and open the same place. Summary and notes
        /// chips open the file, so meeting and kind decide; a transcript chip plays from its exact
        /// start and opens its segment, so those and the speaker decide too.
        var chipKey: String {
            switch kind {
            case .notes, .summary: "\(meetingID)|\(kind)"
            default:
                "\(meetingID)|\(kind)|\(start.map { String($0) } ?? "")|\(segmentID?.uuidString ?? "")|\(speaker?.colorKey ?? "")"
            }
        }

        /// The meeting's short date for a chip, such as `7 Dec`; the year shows outside the current one.
        func dateText(now: Date = .now, locale: Locale = .current, calendar: Calendar = .current) -> String? {
            guard let date else { return nil }
            let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
            let short = style.day().month(.abbreviated)
            return calendar.isDate(date, equalTo: now, toGranularity: .year)
                ? date.formatted(short) : date.formatted(short.year())
        }
    }
    struct Point: Identifiable, Equatable, Sendable {
        /// The point's position in the model's list, stable from the streamed draft to the final answer.
        let id: Int
        let text: String
        let citations: [Citation]
    }
    var lead: String
    var points: [Point]
    var passagesRead: Int
    var droppedCitations = 0

    /// Cited meetings in first-cited order.
    var meetingIDs: [UUID] {
        var seen: Set<UUID> = []
        return points.flatMap(\.citations).map(\.meetingID).filter { seen.insert($0).inserted }
    }

    /// Chips name their meeting's date only when the answer cites more than one meeting.
    var citesSeveralMeetings: Bool { meetingIDs.count > 1 }

    static func time(_ seconds: Double) -> String {
        let total = seconds.isFinite ? max(0, Int(min(seconds, 1e9).rounded(.down))) : 0
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let rest = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%02d:%02d", minutes, rest)
    }

    /// Copy Answer: the lead, then a bullet per point with its citations. Several meetings name
    /// their title in each citation, such as `[Title 12:34]`; one meeting is named once, as the source.
    var markdown: String {
        var lines: [String] = []
        if !lead.isEmpty { lines += [lead, ""] }
        let several = citesSeveralMeetings
        for point in points {
            let cites = point.citations.map { "[" + (several ? "\($0.title) " : "") + $0.label + "]" }
            lines.append((["- " + point.text] + cites).joined(separator: " "))
        }
        if !several, let source = points.first?.citations.first {
            let date = source.date.map { ", " + $0.formatted(date: .abbreviated, time: .omitted) } ?? ""
            lines += ["", "Source: \(source.title)\(date)"]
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
    /// The run failed before an answer; the error's description.
    case failed(String)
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
