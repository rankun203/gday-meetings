import SwiftUI

enum MeetingContentTab: Int, CaseIterable {
    case transcript, notes, summary
}

struct MeetingDetailView: View {
    @EnvironmentObject private var store: MeetingStore
    @EnvironmentObject private var playback: MeetingPlayback
    @Environment(\.showTag) private var showTag
    let meetingID: UUID
    var initialTranscriptRowID: UUID? = nil
    var initialContentTab: MeetingContentTab? = nil
    var usesWindowToolbar = false
    var retainedTab: Binding<Int>? = nil
    @ViewState private var localTab = 0
    @ViewState private var showsDetails = false
    @ViewState private var showsSummaryHistory = false
    @ViewState private var visitedTabs: Set<Int> = []
    private var tab: Int {
        get { retainedTab?.wrappedValue ?? localTab }
        nonmutating set {
            if let retainedTab {
                retainedTab.wrappedValue = newValue
            }
            else {
                localTab = newValue
            }
        }
    }

    private var meeting: Meeting? { store.meetings.first { $0.id == meetingID } }
    private func change(_ edit: @escaping (inout Meeting) -> Void) {
        Task {
            guard var value = meeting else { return }
            edit(&value)
            await store.updateMeeting(value)
        }
    }
    private func text(_ path: WritableKeyPath<Meeting, String>) -> Binding<String> {
        Binding(get: { meeting?[keyPath: path] ?? "" }, set: { value in change { $0[keyPath: path] = value } })
    }
    @ViewState private var loadingMeeting = true
    @ViewState private var loadRequest = UUID()
    var body: some View {
        meetingBody.task(id: "\(meetingID)|\(loadRequest)") {
            loadingMeeting = true
            _ = await store.ensureMeetingLoaded(id: meetingID)
            if !Task.isCancelled { loadingMeeting = false }
        }
    }

    @ViewBuilder private var meetingBody: some View {
        if let meeting {
            detailContent(meeting)
                .modifier(AudioFileDrop(meetingID: meetingID))
                .onAppear {
                    if let initialContentTab {
                        tab = initialContentTab.rawValue
                    }
                    else if store.recordingID == meetingID {
                        tab = store.liveTranscript.enabled ? 0 : 1
                    }
                }
                .onChange(of: initialContentTab) { _, value in
                    if let value { tab = value.rawValue }
                }
                .onChange(of: initialTranscriptRowID) { _, rowID in
                    if rowID != nil { tab = 0 }
                }
                .onChange(of: store.recordingID) { _, id in
                    if id == meetingID, tab != MeetingContentTab.notes.rawValue {
                        tab = store.liveTranscript.enabled ? 0 : 1
                    }
                }
        }
        else if loadingMeeting {
            ProgressView("Loading Meeting…").frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        else {
            ContentUnavailableView {
                Label("Couldn’t Open Meeting", systemImage: "exclamationmark.triangle")
            } description: {
                Text(store.meetingPageError ?? "The meeting may have been moved or deleted.")
            } actions: {
                Button("Try Again") { loadRequest = UUID() }
            }
        }
    }

    private func detailContent(_ meeting: Meeting) -> some View {
        VStack(alignment: .leading, spacing: AppTheme.contentSpacing) {
            meetingHeader(meeting)
            VStack(alignment: .leading, spacing: store.recordingID == meetingID ? 0 : AppTheme.contentSpacing) {
                if store.recordingID == meetingID {
                    RecordingWorkspaceView(meetingID: meetingID)
                }
                if !usesWindowToolbar {
                    MeetingContentTabs(selection: Binding(get: { tab }, set: { tab = $0 }))
                }
                GeometryReader { viewport in
                    ZStack(alignment: .topLeading) {
                        ForEach(MeetingContentTab.allCases, id: \.rawValue) { candidate in
                            let shown = candidate.rawValue == tab
                            if shown || (visitedTabs.contains(candidate.rawValue) && keepsMounted(candidate)) {
                                meetingContent(meeting, tab: candidate.rawValue)
                                    .modifier(MeetingTabVisibility(shown: shown))
                            }
                        }
                    }
                    .frame(width: viewport.size.width, height: viewport.size.height, alignment: .topLeading)
                }
                .onChange(of: tab, initial: true) { _, value in visitedTabs.insert(value) }
            }
        }.padding(.horizontal, AppTheme.contentInset).padding(.top, AppTheme.contentSpacing).padding(.bottom, 16)
    }

    /// Rebuilding a saved transcript or summary costs a table and a full render on every
    /// switch, so they stay mounted once visited. Notes is rebuilt so its Read/Edit mode
    /// and editing session follow entering and leaving the tab. The live transcript is
    /// rebuilt so hidden recording updates don't run.
    private func keepsMounted(_ tab: MeetingContentTab) -> Bool {
        switch tab {
        case .transcript: store.recordingID != meetingID
        case .notes: false
        case .summary: true
        }
    }

    private func meetingHeader(_ meeting: Meeting) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                if store.recordingID != meetingID && !meeting.audioFiles.isEmpty {
                    playbackButton(meeting)
                }
                MeetingTitleView(title: text(\.title), editable: store.libraryWritable) {
                    NSWorkspace.shared.open(store.directory(for: meetingID))
                }
                .layoutPriority(1)
                Spacer(minLength: 8)
                MeetingActionsMenu(meeting: meeting).labelStyle(.iconOnly).fixedSize()
            }
            if store.recordingID != meetingID {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    meetingDate(meeting).font(.callout).foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Button {
                        showsDetails.toggle()
                    } label: {
                        Label("Details", systemImage: hasArchiveIssue ? "exclamationmark.circle" : "info.circle")
                    }
                    .buttonStyle(.borderless).modifier(ActionHover(cornerRadius: 6))
                    .help(
                        hasArchiveIssue
                            ? "Archive incomplete. Open meeting details to review."
                            : "Language, tags, and archive status"
                    )
                    .popover(isPresented: $showsDetails) {
                        VStack(alignment: .leading, spacing: 16) {
                            Text("Meeting Details").font(.headline)
                            MeetingLanguagePicker(selection: text(\.language))
                            MeetingTagsView(meetingID: meetingID)
                                .environment(\.showTag) { id in
                                    showsDetails = false
                                    showTag(id)
                                }
                            MeetingArchiveStatusView(meetingID: meetingID)
                        }
                        .padding(AppTheme.contentInset).frame(width: 360)
                    }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .layoutPriority(1)
    }

    private var hasArchiveIssue: Bool {
        if let status = store.archiveStatuses[meetingID], case .incomplete = status { return true }
        return false
    }

    private func meetingDate(_ meeting: Meeting) -> some View {
        HStack(spacing: 10) {
            Text(meeting.createdAt, format: .dateTime.month(.abbreviated).day().year().hour().minute())
            if meeting.duration > 0 && store.recordingID != meetingID {
                Text(formatTime(meeting.duration)).monospacedDigit().accessibilityLabel(
                    "Duration \(formatTime(meeting.duration))")
            }
        }
    }

    private func playbackButton(_ meeting: Meeting) -> some View {
        // HIG Playing Audio: start playback only after an intentional action.
        // Library browsing does not replace or pause the current recording.
        // https://developer.apple.com/design/human-interface-guidelines/playing-audio
        Button {
            if playback.meetingID == meetingID {
                playback.togglePlayPause()
            }
            else {
                playback.play(meeting: meeting, files: store.audioURLs(for: meeting))
            }
        } label: {
            Label(
                playbackActionTitle,
                systemImage: playback.meetingID == meetingID && playback.isPlaying ? "pause.fill" : "play.fill"
            )
            .labelStyle(.iconOnly)
            .font(.body)
            .frame(width: 28, height: 28)
        }
        .buttonStyle(MeetingPlaybackButtonStyle())
        .disabled(
            playback.isPlaybackBlocked || (playback.meetingID == meetingID && playback.isLoading)
                || meeting.audioFiles.isEmpty
        )
        .help(
            playback.isPlaybackBlocked
                ? "Playback is unavailable while recording" : "\(playbackActionTitle) this meeting")
    }

    private var playbackActionTitle: String {
        guard playback.meetingID == meetingID else { return "Play" }
        if playback.isLoading { return "Loading…" }
        if playback.isPlaying { return "Pause" }
        return "Play"
    }

    @ViewBuilder
    private func meetingContent(_ meeting: Meeting, tab: Int) -> some View {
        switch tab {
        case 0:
            if store.recordingID == meetingID {
                LiveTranscriptView(controller: store.liveTranscript)
            }
            else {
                MeetingTranscriptView(meetingID: meetingID, initialRowID: initialTranscriptRowID)
            }
        case 1:
            MeetingNotesWorkspace(meetingID: meetingID, initiallyRecording: store.recordingID == meetingID)
                .id(meetingID)
        case 2:
            VStack(alignment: .leading, spacing: AppTheme.contentSpacing) {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        Text("Summary").font(.headline).fixedSize()
                        Spacer()
                        summaryActions(meeting)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Summary").font(.headline)
                        summaryActions(meeting)
                    }
                }
                SummaryReadingView(
                    drafts: store.summaryDrafts, meetingID: meetingID, summary: meeting.summary,
                    changed: store.libraryWritable ? { value in change { $0.summary = value } } : nil
                )
                .accessibilityLabel("Summary")
                .modifier(AppContentSurface())
                .clipShape(RoundedRectangle(cornerRadius: AppTheme.cornerRadius))
            }
            .sheet(isPresented: $showsSummaryHistory) {
                SummaryHistoryView(meetingID: meetingID)
            }
        default: EmptyView()
        }
    }

    private func summaryActions(_ meeting: Meeting) -> some View {
        HStack {
            Button("Summary History…", systemImage: "clock.arrow.circlepath") {
                showsSummaryHistory = true
            }
            SummaryGenerationButton(meeting: meeting)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

}

private struct SummaryGenerationButton: View {
    @EnvironmentObject private var store: MeetingStore
    let meeting: Meeting
    @ViewState private var optionPressed = false
    @ViewState private var showsInstructions = false
    @ViewState private var instructions = ""
    @FocusState private var instructionsFocused: Bool

    private var actionTitle: String { meeting.summary.isEmpty ? "Generate Summary" : "Regenerate Summary" }
    private var unavailable: Bool {
        !store.libraryWritable || store.isJobRunning(.summary, .meeting(meeting.id))
            || (meeting.transcript.isEmpty && meeting.notes.isEmpty)
    }

    private func editInstructions() {
        guard !unavailable else { return }
        instructions = ""
        showsInstructions = true
    }

    var body: some View {
        Button(optionPressed ? actionTitle + " with Notes…" : actionTitle, systemImage: "sparkles") {
            if optionPressed || NSEvent.modifierFlags.contains(.option) {
                editInstructions()
            }
            else {
                Task { await store.queueSummary(id: meeting.id) }
            }
        }
        .onModifierKeysChanged(mask: .option) { _, modifiers in
            optionPressed = modifiers.contains(.option)
        }
        .modifier(MarkdownControlCursor())
        .disabled(unavailable)
        .help("Hold Option to add instructions for this summary.")
        .accessibilityAction(named: Text(actionTitle + " with Notes…")) { editInstructions() }
        .sheet(isPresented: $showsInstructions) {
            VStack(alignment: .leading, spacing: AppTheme.contentSpacing) {
                Text(actionTitle + " with Notes").font(.headline)
                Text("Add instructions for this summary, such as “Write the summary in English.”")
                    .foregroundStyle(.secondary)
                Text("User Instructions").font(.headline)
                TextEditor(text: $instructions)
                    .font(.body)
                    .frame(height: 140)
                    .border(.separator)
                    .accessibilityLabel("User Instructions")
                    .focused($instructionsFocused)
                Text("These instructions apply only to this request. Meeting notes stay unchanged.")
                    .font(.callout).foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Cancel") { showsInstructions = false }
                        .keyboardShortcut(.cancelAction)
                    Button(actionTitle) {
                        let requestedInstructions = instructions
                        Task {
                            if await store.queueSummary(id: meeting.id, instructions: requestedInstructions) != nil {
                                showsInstructions = false
                            }
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(unavailable || instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(AppTheme.contentInset)
            .frame(width: 480)
            .onAppear { instructionsFocused = true }
        }
    }
}

/// Only the document observes partial text; the header and library stay independent.
private struct SummaryReadingView: View {
    @ObservedObject var drafts: SummaryDraftState
    let meetingID: UUID
    let summary: String
    var changed: ((String) -> Void)?

    var body: some View {
        let draft = drafts.values[meetingID]
        MeetingMarkdownReadingView(
            meetingID: meetingID, markdown: draft ?? summary, showsTimestamps: false,
            emptyMessage: draft != nil
                ? "Writing summary…" : "No summary yet. Choose Generate Summary to create one.",
            changed: draft == nil ? changed : nil)
    }
}

/// A mounted tab that isn't selected takes no input and isn't read by VoiceOver.
/// AppKit content hides its views through `meetingContentHidden`, which also removes
/// them from the key view loop and resigns first responder.
private struct MeetingTabVisibility: ViewModifier {
    let shown: Bool
    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .allowsHitTesting(shown)
            .accessibilityHidden(!shown)
            .disabled(!shown)
            .environment(\.meetingContentHidden, !shown)
    }
}

private struct MeetingContentHiddenKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var meetingContentHidden: Bool {
        get { self[MeetingContentHiddenKey.self] }
        set { self[MeetingContentHiddenKey.self] = newValue }
    }
}

/// A scroll view that follows `meetingContentHidden` after SwiftUI finishes its update.
/// Hiding a view that holds first responder makes AppKit search the key view loop,
/// which asks the hosting view for focus candidates. Inside `updateNSView` that query
/// re-enters the view graph; on macOS 27 the graph reports a cycle and never returns.
@MainActor class MeetingContentScrollView: NSScrollView {
    private var requestedHidden: Bool?
    /// Runs before the view hides, outside the SwiftUI update.
    var willConceal: (() -> Void)?

    /// Applies the latest request on the next main-queue turn, so a quick
    /// hide-then-show leaves the view shown.
    func requestHidden(_ hidden: Bool) {
        let pending = requestedHidden != nil
        requestedHidden = hidden
        guard !pending else { return }
        DispatchQueue.main.async { [weak self] in self?.applyRequestedHidden() }
    }

    /// A dismantled view keeps no pending request, in case AppKit still holds it.
    func cancelRequestedHidden() {
        requestedHidden = nil
        willConceal = nil
    }

    private func applyRequestedHidden() {
        guard let hidden = requestedHidden else { return }
        requestedHidden = nil
        guard isHidden != hidden else { return }
        if hidden { willConceal?() }
        isHidden = hidden
    }
}

private func formatTime(_ seconds: Double) -> String {
    let value = seconds.isFinite ? max(0, Int(min(seconds, Double(Int.max / 2)))) : 0
    return String(format: "%d:%02d", value / 60, value % 60)
}

// The library owns this menu so detail replacement cannot duplicate toolbar items.
struct MeetingActionsMenu: View {
    @EnvironmentObject private var store: MeetingStore
    @ObservedObject private var server = GdayServerService.shared
    let meeting: Meeting
    @ViewState private var transcriptionConfirmation: TranscriptionConfirmation?
    @ViewState private var showsDataPrivacy = false

    var body: some View {
        Menu {
            TranscriptionActionButton(meeting: meeting, requestConfirmation: { transcriptionConfirmation = $0 })
            if meeting.transcriptionAttempt != nil {
                PendingTranscriptionActions(meeting: meeting, requestConfirmation: { transcriptionConfirmation = $0 })
            }
            Divider()
            Button("Data Privacy…", systemImage: "hand.raised") {
                showsDataPrivacy = true
            }
            Divider()
            Button("Export Meeting…", systemImage: "square.and.arrow.up") {
                MeetingPanels.export(meeting, store: store)
            }
            .disabled(store.recordingID == meeting.id || store.isJobRunning(.importAudio, .meeting(meeting.id)))
            Button("Archive to Server", systemImage: "icloud.and.arrow.up") {
                Task { await store.archiveToServer(id: meeting.id) }
            }
            .disabled(
                !server.connected || store.isJobRunning(.archive, .meeting(meeting.id))
                    || store.isJobRunning(.importAudio, .meeting(meeting.id))
                    || store.recordingID == meeting.id)
        } label: {
            Label("Meeting Actions", systemImage: "ellipsis.circle")
        }
        .help("Transcribe, review data privacy, export, or archive this meeting")
        .modifier(TranscriptionConfirmationPresenter(meeting: meeting, confirmation: $transcriptionConfirmation))
        .sheet(isPresented: $showsDataPrivacy) {
            VStack(alignment: .leading, spacing: AppTheme.contentSpacing) {
                MeetingDataPrivacyView(meetingID: meeting.id)
                HStack {
                    Spacer()
                    Button("Done") { showsDataPrivacy = false }
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(AppTheme.contentInset)
            .frame(width: 680, height: 520)
            .onExitCommand { showsDataPrivacy = false }
        }
    }
}
