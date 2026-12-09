import Foundation

/// One passage a tool showed the model, under a short label such as `p12`.
/// Holds its location; `AgentEvidence` holds its text.
struct AgentEvidenceEntry: Sendable, Equatable {
    enum Kind: String, Sendable, Equatable { case transcript, notes, summary, other }
    let label: String
    let meetingID: UUID?
    /// Library-relative file, such as `meetings/<folder>/transcript.jsonl`.
    let path: String
    let kind: Kind
    var start: Double? = nil
    var end: Double? = nil
    var segmentID: UUID? = nil
    /// The transcript row's speaker ID from `content.json`, when the tool knew it.
    var speakerID: String? = nil
    /// The heading of a notes or summary section.
    var section: String? = nil
    /// The start of the text a search passage showed from a notes or summary file, so a read can find it.
    var excerpt: String? = nil

    /// Where a read around this passage starts.
    var anchor: AgentAnchor {
        if let start { return .time(start) }
        if let section { return .heading(section) }
        if let excerpt { return .quote(excerpt) }
        return .line(1)
    }

    var meetingFolder: String? { AgentText.meetingFolder(path) }

    static func kind(path: String) -> Kind {
        switch (path as NSString).lastPathComponent {
        case MeetingFile.transcript.relativePath: .transcript
        case MeetingFile.notes.relativePath: .notes
        case MeetingFile.summary.relativePath: .summary
        default: .other
        }
    }
}

/// Text of part of a passage, such as one part of an oversized transcript row.
struct AgentPassagePart: Sendable, Equatable {
    /// Characters of a passage or transcript row, or lines of a Markdown file.
    let range: Range<Int>
    let text: String

    /// Whether this part holds the part at `range` showing `text`: its range contains that range,
    /// and for the same range its text contains that text too, since a capped read can show less
    /// of the same lines.
    func covers(_ range: Range<Int>, text: String?) -> Bool {
        guard self.range.contains(range) else { return false }
        guard self.range == range, let text else { return true }
        return self.text.contains(text.trimmingCharacters(in: .newlines))
    }
}

/// The passages shown to the model during one run, so a task can check what it cites.
/// Tools label passages as they return them; the same passage keeps its label.
final class AgentEvidence: @unchecked Sendable {
    private let lock = NSLock()
    /// Set in runs that stage passages: only kept passages count as evidence.
    let commitsRequired: Bool
    init(commitsRequired: Bool = false) { self.commitsRequired = commitsRequired }
    private var entries: [String: AgentEvidenceEntry] = [:]
    private var labels: [String: String] = [:]
    private var order: [String] = []
    /// Passages the model kept with `commit`, with its reason, in commit order.
    private var commitReasons: [String: String] = [:]
    private var commitOrder: [String] = []
    /// Each passage's text as tools showed it, in parts by range within the passage: an
    /// oversized row or a long section is read in parts under one label. Keeping a passage the
    /// conversation no longer holds never needs a reread.
    private var parts: [String: [AgentPassagePart]] = [:]
    /// Parts whose text the conversation holds now, as the loop retained it.
    private var visible: [String: [AgentPassagePart]] = [:]

    /// The label for the passage identified by `key`, creating it on first use.
    func label(key: String, _ make: (String) -> AgentEvidenceEntry) -> String {
        lock.withLock {
            if let label = labels[key] { return label }
            let label = "p\(order.count + 1)"
            entries[label] = make(label)
            labels[key] = label
            order.append(label)
            return label
        }
    }

    func entry(_ label: String) -> AgentEvidenceEntry? {
        lock.withLock { entries[label.trimmingCharacters(in: .whitespaces).lowercased()] }
    }

    /// The label already given to `key`, without creating one.
    func existingLabel(key: String) -> String? { lock.withLock { labels[key] } }

    /// Records a part of a passage's text a tool shows. A part an already recorded one covers,
    /// or a shorter text for the same range (such as a capped line), adds nothing; otherwise it
    /// replaces the parts its range contains.
    func record(_ label: String, text: String, range: Range<Int> = AgentTextSegment.wholePassage) {
        lock.withLock {
            let label = Self.normalized(label)
            var known = parts[label, default: []]
            guard
                !known.contains(where: {
                    $0.covers(range, text: text) || ($0.range == range && $0.text.count >= text.count)
                })
            else { return }
            known.removeAll { range.contains($0.range) }
            known.append(AgentPassagePart(range: range, text: text))
            parts[label] = known.sorted { $0.range.lowerBound < $1.range.lowerBound }
        }
    }

    /// Every recorded part of a passage, in order.
    func text(_ label: String) -> String? {
        lock.withLock { parts[Self.normalized(label)].map { $0.map(\.text).joined() } }
    }

    /// Recorded parts the conversation doesn't hold now, in order.
    func unseenParts(_ label: String) -> [AgentPassagePart] {
        let label = Self.normalized(label)
        return lock.withLock {
            (parts[label] ?? []).filter { part in
                !(visible[label] ?? []).contains { $0.covers(part.range, text: part.text) }
            }
        }
    }

    /// Whether the conversation holds this part of the passage now: the whole passage by default.
    func isVisible(_ label: String, range: Range<Int> = AgentTextSegment.wholePassage, text: String? = nil) -> Bool {
        lock.withLock { (visible[Self.normalized(label)] ?? []).contains { $0.covers(range, text: text) } }
    }

    /// Set by the loop from the tool results it retains, after fitting and compaction.
    func setVisible(_ shown: [String: [AgentPassagePart]]) {
        lock.withLock { visible = Dictionary(shown.map { (Self.normalized($0.key), $0.value) }, uniquingKeysWith: +) }
    }

    func isCommitted(_ label: String) -> Bool { lock.withLock { commitReasons[Self.normalized(label)] != nil } }

    /// Keeps a passage. Returns false when it was already kept; the first reason stays.
    @discardableResult
    func commit(_ label: String, reason: String) -> Bool {
        let label = Self.normalized(label)
        return lock.withLock {
            guard commitReasons[label] == nil else { return false }
            commitReasons[label] = reason
            commitOrder.append(label)
            return true
        }
    }

    /// Kept passages in commit order, with their reasons.
    var commits: [(entry: AgentEvidenceEntry, reason: String)] {
        lock.withLock { commitOrder.compactMap { label in entries[label].map { ($0, commitReasons[label] ?? "") } } }
    }

    private static func normalized(_ label: String) -> String {
        label.trimmingCharacters(in: .whitespaces).lowercased()
    }

    var count: Int { lock.withLock { order.count } }
    var all: [AgentEvidenceEntry] { lock.withLock { order.compactMap { entries[$0] } } }

    /// Shared tool executions in this run, by tool and normalized arguments.
    private var calls: [String: Task<AgentToolResult, any Error>] = [:]

    /// Runs `operation` once per `key` in this run. An identical call, including one running
    /// concurrently, waits for the first and gets its result with `repeated` set. The result
    /// still needs sending in full: the loop may have cut the first copy to fit the context. A
    /// failed call is forgotten so a repeat runs again.
    func shared(_ key: String, _ operation: @escaping @Sendable () async throws -> AgentToolResult) async throws
        -> (result: AgentToolResult, repeated: Bool)
    {
        let (task, first) = lock.withLock {
            if let task = calls[key] { return (task, false) }
            let task = Task { try await operation() }
            calls[key] = task
            return (task, true)
        }
        do {
            let result = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                if first { task.cancel() }
            }
            if result.isError { lock.withLock { _ = calls.removeValue(forKey: key) } }
            return (result, !first)
        }
        catch {
            lock.withLock { _ = calls.removeValue(forKey: key) }
            throw error
        }
    }
}

/// Values scoped to one agent run. Tools read them, so one registry serves every run,
/// and a future MCP server can scope them to its session instead.
enum AgentRunContext {
    /// Set when the task asks for citable passage labels.
    @TaskLocal static var evidence: AgentEvidence?
    /// The run's clock and time zone for dates that tools show. Nil outside a run.
    @TaskLocal static var time: AgentTimeContext?
}

/// The current time the agent reasons from, injected by the caller so runs and evaluations
/// are reproducible. Agent code never reads the system clock or time zone for display.
struct AgentTimeContext: Sendable, Equatable {
    enum Style: String, Sendable, Codable {
        /// Weekday, time zone and relative phrases such as "last Friday morning".
        case full
        /// Plain dates only.
        case absolute
        /// No current-time line; tools show plain dates.
        case none
    }
    var now: Date
    var timeZone: TimeZone
    var style: Style = .full
    /// The person's first day of the week (1 is Sunday, 2 is Monday), which decides whether a
    /// date reads as "last Wednesday" or "Wednesday". Defaults to the system setting.
    var firstWeekday: Int = Calendar.current.firstWeekday

    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.firstWeekday = firstWeekday
        return calendar
    }

    /// The line that opens the task input, or nil for `.none`.
    var nowLine: String? {
        switch style {
        case .full:
            let stamp = AgentText.date(now, now: now, calendar: calendar).prefix { $0 != "," }
            return "Now: \(stamp) (\(timeZone.identifier))."
        case .absolute:
            return "Today is \(AgentText.plainDate(now, calendar: calendar))."
        case .none:
            return nil
        }
    }

    /// A date as tools show it.
    func format(_ date: Date) -> String {
        style == .full
            ? AgentText.date(date, now: now, calendar: calendar) : AgentText.plainDate(date, calendar: calendar)
    }
}
