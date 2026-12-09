import AppKit
import SwiftUI

// MARK: Status line and steps

/// The Smart Search status line. Only this view and the step list read live progress,
/// so count changes never re-evaluate the results table.
struct SmartSearchStatus: View {
    let model: SmartSearchModel
    let completion: SearchCompletionSummary?
    let failure: String?
    let isRunning: Bool
    let stop: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let progress = model.progress
        HStack(spacing: 8) {
            if isRunning {
                Text(runningText(progress)).font(.headline)
                    .contentTransition(reduceMotion ? .identity : .numericText())
                ProgressView().controlSize(.small)
                Button("Stop", action: stop).controlSize(.small)
                    .help("Stop Smart Search and show the results found so far")
            }
            else if failure != nil {
                Text(
                    "Couldn’t finish Smart Search after \(SearchCompletionSummary.usage(turns: progress.turns, searches: progress.searches))."
                ).font(.headline)
            }
            else if let completion {
                Text(completion.text()).font(.headline)
            }
        }
    }

    private func runningText(_ progress: SmartSearchProgress) -> String {
        guard progress.turns > 0 else { return "Searching…" }
        return
            "Searching… \(progress.turns) \(progress.turns == 1 ? "turn" : "turns") · \(progress.searches) \(progress.searches == 1 ? "search" : "searches")"
    }
}

struct SmartSearchSteps: View {
    @Bindable var model: SmartSearchModel
    let downloadQuickSearchModel: () -> Void

    var body: some View {
        let progress = model.progress
        VStack(alignment: .leading, spacing: 6) {
            if progress.phase == .running {
                SmartSearchStepList(steps: progress.visibleSteps)
            }
            else if !progress.steps.isEmpty {
                DisclosureGroup(isExpanded: $model.stepsExpanded) {
                    SmartSearchExpandedSteps(steps: progress.expandedSteps, usage: progress.usage).padding(.top, 2)
                } label: {
                    Text(model.stepsExpanded ? "Hide Steps" : "Show Steps").foregroundStyle(.secondary)
                }
                .disclosureGroupStyle(AppDisclosureStyle())
            }
            if progress.needsQuickSearchModel {
                HStack(spacing: 8) {
                    Text("Searching by meaning needs the Quick Search model.").foregroundStyle(.secondary)
                    Button("Download…", action: downloadQuickSearchModel)
                }.font(.callout)
            }
        }
    }
}

private struct SmartSearchStepList: View {
    let steps: [SmartSearchStep]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(steps) { step in
                SmartSearchStepRow(step: step)
                    .transition(reduceMotion ? .opacity : .push(from: .bottom).combined(with: .opacity))
            }
        }
        .padding(.leading, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Search Steps")
    }
}

/// Every step of a finished run, in a scroll area of bounded height so a long run never pushes
/// the results out of the window. Rows are laid out lazily, so resizing lays out only visible rows.
/// The run's model, tokens and cost end the list.
private struct SmartSearchExpandedSteps: View {
    let steps: [SmartSearchStep]
    let usage: AgentUsage?
    static let maxHeight: CGFloat = 260
    /// A row and its spacing, to fit the area to a short run.
    static let rowHeight: CGFloat = 23

    /// A failed row's error adds up to two lines under it.
    static let errorHeight: CGFloat = 34

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 6) {
                ForEach(steps) { SmartSearchStepRow(step: $0) }
                if let usage { SmartSearchRunDetailsRow(usage: usage) }
            }
            .padding(.leading, 4)
            .padding(.trailing, 12)
        }
        .frame(height: min(Self.maxHeight, contentHeight))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Search Steps")
    }

    private var contentHeight: CGFloat {
        let rows = CGFloat(steps.count + (usage == nil ? 0 : 1)) * Self.rowHeight
        return rows + CGFloat(steps.filter { $0.error != nil }.count) * Self.errorHeight
    }
}

/// The status and symbol columns of step rows, with their spacing, so secondary lines align with titles.
private let stepTitleInset: CGFloat = 16 + 8 + 18 + 8

private struct SmartSearchStepRow: View {
    let step: SmartSearchStep
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                status.frame(width: 16, height: 16)
                Image(systemName: step.symbol).foregroundStyle(.secondary).frame(width: 18)
                HStack(spacing: 0) {
                    Text(step.title).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                    if let detail = step.detail {
                        Text(" · " + detail).lineLimit(1).truncationMode(.tail)
                    }
                }
                Spacer(minLength: 12)
                if let trailing = step.trailingText {
                    Text(trailing).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                        .contentTransition(reduceMotion ? .identity : .numericText())
                }
            }
            // The whole line, including the trailing reason, shows the tooltip: a turn's tokens and
            // cost, the full text of a query or file the row may cut off, or a failed row's error.
            .contentShape(Rectangle())
            .help(step.help() ?? "")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(step.accessibilityText)
            if let error = step.error {
                // Visible and selectable, so the error can be read and copied without a tooltip.
                Text(error).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
                    .padding(.leading, stepTitleInset)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityHidden(true)
            }
        }
        .font(.body)
    }

    @ViewBuilder private var status: some View {
        if step.state == .running {
            ProgressView().controlSize(.mini).transition(.opacity)
        }
        else {
            Image(systemName: symbol).foregroundStyle(tint)
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                .transition(.opacity)
        }
    }

    private var symbol: String {
        switch step.state {
        case .running, .done: "checkmark.circle.fill"
        case .failed: "exclamationmark.circle.fill"
        case .stopped: "minus.circle"
        }
    }

    private var tint: Color {
        switch step.state {
        case .running, .done: .green
        case .failed: .orange
        case .stopped: .secondary
        }
    }
}

/// The model a run used, its tokens and, when known for the whole run, its cost: plain
/// secondary text aligned with step titles.
private struct SmartSearchRunDetailsRow: View {
    let usage: AgentUsage

    var body: some View {
        Text(usage.summaryText()).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            .truncationMode(.middle)
            .padding(.leading, stepTitleInset)
            .frame(maxWidth: .infinity, minHeight: 16, alignment: .leading)
            .font(.body)
            .accessibilityLabel(usage.accessibilityText())
    }
}

/// The answer's lead in one row, for windows too narrow for the inspector.
struct SmartSearchAnswerSummaryRow: View {
    let model: SmartSearchModel
    let show: () -> Void

    var body: some View {
        if let answer = model.answer.shownAnswer {
            HStack(spacing: 8) {
                Image(systemName: "sparkles").foregroundStyle(.secondary).accessibilityHidden(true)
                Text(answer.lead.isEmpty ? (answer.points.first?.text ?? "") : answer.lead)
                    .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 8)
                Button("Show Answer", action: show)
            }.font(.callout)
        }
    }
}

// MARK: Answer inspector

struct SmartSearchAnswerView: View {
    let model: SmartSearchModel
    /// Meetings no longer in the library; their citations are disabled.
    var missingMeetings: Set<UUID> = []
    /// Titles extracted from meeting summaries, shown first in citation tooltips.
    var summaryTitles: [UUID: String] = [:]
    let open: (SearchDisplayResult) -> Void
    let play: (SearchDisplayResult) -> Void
    let navigate: (SearchDisplayResult) -> Void
    let retry: () -> Void
    let searchWithQuickSearch: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label("Answer", systemImage: "sparkles").font(.headline)
                Spacer()
                Button {
                    guard let answer = model.answer.shownAnswer else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(answer.markdown, forType: .string)
                } label: {
                    Label("Copy Answer", systemImage: "doc.on.doc")
                }
                .labelStyle(.iconOnly).buttonStyle(.borderless)
                .modifier(ActionHover(cornerRadius: 4))
                .help("Copy Answer")
                .disabled(!canCopy)
            }
            .padding(AppTheme.contentInset)
            Divider()
            // Every state fills the space below the header; an empty state that sizes to fit
            // would let the column center the header with it.
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Answer")
    }

    /// A draft still changes; copy what is final or what an early end kept.
    private var canCopy: Bool {
        switch model.answer {
        case .ready, .incomplete: true
        default: false
        }
    }

    @ViewBuilder private var content: some View {
        switch model.answer {
        case .idle, .searching:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Searching…").foregroundStyle(.secondary)
            }
            .padding(AppTheme.contentInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        case .writing:
            VStack(alignment: .leading, spacing: 10) {
                Text("Writing answer…").foregroundStyle(.secondary)
                // Static placeholder lines: no shimmer in any mode.
                Text("A short lead sentence about the meetings found.")
                Text("A few words from a passage")
                Text("A few more words")
                Text("A few words from another passage")
            }
            .redacted(reason: .placeholder)
            .padding(AppTheme.contentInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Writing answer")
        case .draft(let answer), .ready(let answer), .incomplete(let answer, _):
            // One scroll view for every answer state keeps point identity, so the final answer
            // replaces the draft in place instead of swapping views.
            ScrollView {
                SmartSearchAnswerContent(
                    answer: answer, state: answerState, missingMeetings: missingMeetings,
                    summaryTitles: summaryTitles, open: open, play: play, navigate: navigate
                )
                .padding(AppTheme.contentInset)
            }
            .transition(.opacity)
        case .noAnswer:
            ContentUnavailableView {
                Label("No answer found.", systemImage: "sparkles")
            } description: {
                Text("Try different words, or search with Quick Search.")
            } actions: {
                Button("Search with Quick Search", action: searchWithQuickSearch)
            }
        case .stopped:
            message("Stopped before an answer was written.")
        case .limit(let kind):
            message("\(kind.title) reached before an answer was written.")
        case .failed(let message):
            ContentUnavailableView {
                Label("Couldn’t write an answer.", systemImage: "exclamationmark.circle")
            } description: {
                Text(message).textSelection(.enabled)
            } actions: {
                Button("Try Again", action: retry)
            }
        }
    }

    private var answerState: SmartSearchAnswerContent.State {
        switch model.answer {
        case .draft: .draft
        case .incomplete(_, let ending):
            switch ending {
            case .stopped: .incomplete("Stopped before the answer was finished.")
            case .limit(let kind): .incomplete("\(kind.title) reached before the answer was finished.")
            case .failed(let message): .incomplete("Smart Search couldn’t finish the answer. " + message)
            default: .incomplete("Smart Search couldn’t finish the answer.")
            }
        default: .final
        }
    }

    private func message(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary)
            .padding(AppTheme.contentInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct SmartSearchAnswerContent: View {
    enum State: Equatable {
        case draft, final
        case incomplete(String)
    }
    let answer: SmartSearchAnswer
    var state: State = .final
    let missingMeetings: Set<UUID>
    var summaryTitles: [UUID: String] = [:]
    let open: (SearchDisplayResult) -> Void
    let play: (SearchDisplayResult) -> Void
    let navigate: (SearchDisplayResult) -> Void

    private var several: Bool { answer.citesSeveralMeetings }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if case .incomplete(let note) = state {
                Label(note, systemImage: "exclamationmark.circle")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if !answer.lead.isEmpty {
                SmartSearchMarkdownText(markdown: answer.lead)
            }
            // A compact list: each item's chips carry its meetings, so items need no headings.
            VStack(alignment: .leading, spacing: 10) {
                ForEach(answer.points) { point in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("•").foregroundStyle(.secondary).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            SmartSearchMarkdownText(markdown: point.text)
                            SmartSearchFlowLayout(spacing: 6) {
                                ForEach(point.citations) { citation in
                                    SmartSearchCitationButton(
                                        citation: citation, showsDate: several,
                                        missing: missingMeetings.contains(citation.meetingID),
                                        meetingName: summaryTitles[citation.meetingID] ?? citation.title, open: open,
                                        play: play, navigate: navigate
                                    )
                                    .transition(.opacity)
                                }
                            }
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                if state == .draft {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("Still searching. This answer may change.")
                    }
                }
                Text(
                    "Based on \(answer.passagesRead.formatted()) \(answer.passagesRead == 1 ? "passage" : "passages") that Smart Search read."
                )
                if answer.droppedCitations == 1 {
                    Text("1 citation was removed because it didn’t match a passage that was read.")
                }
                else if answer.droppedCitations > 1 {
                    Text(
                        "\(answer.droppedCitations) citations were removed because they didn’t match passages that were read."
                    )
                }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SmartSearchCitationButton: View {
    let citation: SmartSearchAnswer.Citation
    /// The answer cites several meetings, so the chip names its meeting's date.
    let showsDate: Bool
    let missing: Bool
    /// The title extracted from the meeting's summary, or the meeting title.
    let meetingName: String
    let open: (SearchDisplayResult) -> Void
    let play: (SearchDisplayResult) -> Void
    let navigate: (SearchDisplayResult) -> Void

    private var timed: Bool { citation.kind == .transcript && citation.start != nil }

    /// Opens like a result row: the meeting dialog at the passage, playing from its start.
    private var result: SearchDisplayResult {
        SearchDisplayResult(
            id: "citation:" + citation.id, meetingID: citation.meetingID, title: citation.title, excerpt: "",
            createdAt: citation.date,
            passage: LibrarySearchResult(
                id: 0, meetingID: citation.meetingID, title: citation.title, createdAt: citation.date ?? .distantPast,
                kind: citation.kind, segmentID: citation.segmentID, start: citation.start, excerpt: "",
                end: citation.end),
            audio: nil)
    }

    var body: some View {
        Button {
            open(result)
        } label: {
            HStack(spacing: 5) {
                if showsDate, let date = citation.dateText() { Text(date + " ·") }
                Image(systemName: timed ? "play.fill" : "doc.text").font(.system(size: 9, weight: .semibold))
                Text(citation.label).monospacedDigit()
                if let speaker = citation.speaker { SmartSearchSpeakerChip(speaker: speaker) }
            }
            .font(.callout)
            // A citation is short; it keeps its full width and the flow layout wraps it instead.
            .fixedSize()
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(.quaternary.opacity(0.6), in: Capsule())
            .contentShape(Capsule())
        }
        // The chip fills itself, so hover feedback draws over it; corner radius matches the capsule.
        .buttonStyle(ActionButtonStyle(cornerRadius: 12, overContent: true))
        .foregroundStyle(missing ? Color.secondary : Color.accentColor)
        .disabled(missing)
        .help(missing ? "This meeting is no longer in the library." : helpText)
        .contextMenu {
            if timed { Button("Play from \(citation.label)") { play(result) } }
            Button("Show in Meetings") { navigate(result) }
        }
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(timed ? "Opens the meeting and plays from this point." : "Opens the meeting.")
    }

    /// Leads with the meeting, then the action, such as `Budget Review — Play from 02:49, Sam speaking`.
    private var helpText: String {
        let speaker = citation.speaker.map { ", \($0.name) speaking" } ?? ""
        let action = timed ? "Play from \(citation.label)\(speaker)" : "Open \(citation.label.lowercased())"
        return "\(meetingName) — \(action)"
    }

    private var accessibilityLabel: String {
        // When chips show dates, the spoken label names the date too, so recurring meetings with
        // the same title stay distinct.
        var meeting = meetingName
        if showsDate, let date = citation.date { meeting += ", " + date.formatted(date: .long, time: .omitted) }
        guard timed, let start = citation.start else { return "\(meeting), open \(citation.label.lowercased())" }
        let spoken = Duration.seconds(start).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
        let speaker = citation.speaker.map { ", \($0.name) speaking" } ?? ""
        return "\(meeting), play from \(spoken)\(speaker)"
    }
}

/// The transcript's speaker chip: the same deterministic color, border and name.
private struct SmartSearchSpeakerChip: View {
    let speaker: SmartSearchAnswer.Speaker
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let tint = TranscriptSpeakerPalette.color(for: speaker.colorKey)
        Text(speaker.name).font(.caption).lineLimit(1)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .foregroundStyle(Color(nsColor: TranscriptSpeakerPalette.foreground(for: tint)))
            .background(Color(nsColor: TranscriptSpeakerPalette.fill(for: tint)), in: RoundedRectangle(cornerRadius: 5))
            .overlay(
                RoundedRectangle(cornerRadius: 5).strokeBorder(
                    Color(
                        nsColor: TranscriptSpeakerPalette.outline(for: tint, increasedContrast: contrast == .increased)
                    )))
    }
}

/// Wraps citation buttons onto as many lines as the inspector width needs.
struct SmartSearchFlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let needed = row.indices.isEmpty ? size.width : row.width + spacing + size.width
            if needed > width, !row.indices.isEmpty {
                rows.append(row)
                row = Row()
            }
            row.width = row.indices.isEmpty ? size.width : row.width + spacing + size.width
            row.height = max(row.height, size.height)
            row.indices.append(index)
        }
        if !row.indices.isEmpty { rows.append(row) }
        return rows
    }
}

// MARK: Commands

/// Show Answer / Hide Answer for the View menu.
struct AnswerInspectorCommand {
    let isPresented: Bool
    let toggle: () -> Void
}

private struct AnswerInspectorCommandKey: FocusedValueKey {
    typealias Value = AnswerInspectorCommand
}

extension FocusedValues {
    var answerInspector: AnswerInspectorCommand? {
        get { self[AnswerInspectorCommandKey.self] }
        set { self[AnswerInspectorCommandKey.self] = newValue }
    }
}

/// Answer text through the app's Markdown reading renderer, so answers read like summaries.
/// Renders only when its text changes: while an answer streams, only the growing point renders.
struct SmartSearchMarkdownText: NSViewRepresentable {
    let markdown: String

    final class Coordinator {
        var source: String?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(labelWithAttributedString: NSAttributedString())
        field.isSelectable = true
        // Keeps the rendered attributes when the person selects text.
        field.allowsEditingTextAttributes = true
        field.lineBreakMode = .byWordWrapping
        field.maximumNumberOfLines = 0
        field.cell?.wraps = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        guard context.coordinator.source != markdown else { return }
        context.coordinator.source = markdown
        field.attributedStringValue = Self.render(markdown)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView field: NSTextField, context: Context) -> CGSize? {
        let width = max(1, proposal.width ?? 320)
        let size = field.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: ceil(size?.height ?? 0))
    }

    static func render(_ markdown: String) -> NSAttributedString {
        let rendered = MarkdownReadingRenderer.render(
            markdown, timestamps: false, emptyMessage: "", directory: FileManager.default.temporaryDirectory,
            interactiveTasks: false)
        // Block spacing belongs between documents' paragraphs, not after a one-paragraph answer.
        let text = NSMutableAttributedString(attributedString: rendered)
        while text.string.last?.isNewline == true {
            text.deleteCharacters(in: NSRange(location: text.length - 1, length: 1))
        }
        return text
    }
}
