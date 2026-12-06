import Foundation

/// One passage a tool showed the model, under a short label such as `p12`.
/// Holds locations only; the text stays in the tool result.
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

/// The passages shown to the model during one run, so a task can check what it cites.
/// Tools label passages as they return them; the same passage keeps its label.
final class AgentEvidence: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: AgentEvidenceEntry] = [:]
    private var labels: [String: String] = [:]
    private var order: [String] = []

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

    var count: Int { lock.withLock { order.count } }
    var all: [AgentEvidenceEntry] { lock.withLock { order.compactMap { entries[$0] } } }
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
