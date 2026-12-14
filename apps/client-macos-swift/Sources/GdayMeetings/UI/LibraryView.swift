import AppKit
import SwiftUI
import UniformTypeIdentifiers

private struct LibrarySearchActionKey: FocusedValueKey {
    typealias Value = () -> Void
}

private struct NewMeetingNotesActionKey: FocusedValueKey {
    typealias Value = () -> Void
}

extension FocusedValues {
    var newMeetingNotesAction: (() -> Void)? {
        get { self[NewMeetingNotesActionKey.self] }
        set { self[NewMeetingNotesActionKey.self] = newValue }
    }
    var librarySearchAction: (() -> Void)? {
        get { self[LibrarySearchActionKey.self] }
        set { self[LibrarySearchActionKey.self] = newValue }
    }
}

/// Status takes space above the transport, keeping playback anchored when work appears.
struct LibraryBottomDock<Status: View, Transport: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let showsStatus: Bool
    let status: Status
    let transport: Transport

    init(
        showsStatus: Bool, @ViewBuilder status: () -> Status,
        @ViewBuilder transport: () -> Transport
    ) {
        self.showsStatus = showsStatus
        self.status = status()
        self.transport = transport()
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                if showsStatus {
                    status.transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .clipped()
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: showsStatus)
            transport
        }
    }
}

struct LibraryView: View {
    /// Splits after the first sentence; a single-sentence message has no body.
    static func alertParts(_ text: String?) -> (title: String, message: String) {
        let text = text ?? ""
        guard let end = text.range(of: ". ") else { return (text, "") }
        return (String(text[..<end.lowerBound]) + ".", String(text[end.upperBound...]))
    }
    @EnvironmentObject private var store: MeetingStore
    @EnvironmentObject private var playback: MeetingPlayback
    @Environment(\.openSettings) private var openSettings
    @AppStorage("settingsTab") private var settingsTab = "defaults"
    @ViewState private var destination: LibraryDestination? = .meetings
    @ViewState private var focusedTaskID: UUID?
    @ViewState private var focusedTaskRequest = UUID()
    @ViewState private var selectedMeeting: UUID?
    @ViewState private var meetingCountResult: MeetingCountResult?
    @ViewState private var selectedPeople: Set<UUID> = []
    @ViewState private var reviewingVoices = false
    @ViewState private var selectedTag: UUID?
    @ViewState private var search = ""
    @StateObject private var searchSession = LibrarySearchSession()
    @StateObject private var transcriptLayout = TranscriptLayoutService()
    @StateObject private var workspace = LibraryWorkspaceState()
    @ViewState private var openedSearchResult: SearchDisplayResult?
    @ViewState private var presentedSearchResult: SearchDisplayResult?
    @ViewState private var searchFocused = false
    @ViewState private var searchModelNotice: ServiceProvider?
    /// The Smart Search answer inspector; kept here so it survives opening a result.
    @ViewState private var answerPresented = false
    @ViewState private var promptedSearchModels: Set<String> = []
    @ViewState private var deleting: Meeting?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var detailFocus = PlaybackControlFocus()
    @StateObject private var sidebarNavigation = LibrarySidebarNavigation()
    private let listPreferences: ListWidthPreferences
    @ViewState private var mergeRequest: PeopleView.MergeRequest?
    private let sidebarControl: LibrarySidebarControl?

    init(
        sidebar: LibrarySidebarControl? = nil, selectedMeetingID: UUID? = nil,
        listPreferences: ListWidthPreferences = ListWidthPreferences()
    ) {
        self.listPreferences = listPreferences
        sidebarControl = sidebar
        _selectedMeeting = ViewState(initialValue: selectedMeetingID)
    }

    private var recordingActive: Bool {
        store.recordingID != nil || store.isStartingRecording || store.isFinalizingRecording
    }
    private func showMeeting(_ id: UUID) {
        workspace.selectMeeting(id)
        openedSearchResult = nil
        selectedMeeting = id
        destination = .meetings
    }

    private func showTag(_ id: UUID) {
        guard let tag = store.tags.first(where: { $0.id == id }) else { return }
        workspace.tags.query = ""
        workspace.tags.viewport.reset()
        workspace.tags.refresh(index: store.directoryIndex, kind: .tags, revision: store.directoryRevision)
        workspace.tags.page.reveal(id, query: "", expectedName: tag.name)
        openedSearchResult = nil
        focusedTaskID = nil
        selectedTag = id
        destination = .tags
    }

    /// Changes only when the loaded window becomes empty or nonempty, so page fetches
    /// don't re-evaluate the window root.
    private var hasNoMeetings: Bool { store.meetingList.isEmpty }

    private var createMeetingPlaceholder: some View {
        ContentUnavailableView {
            Label("Create a Meeting", systemImage: "waveform")
        } description: {
            Text("Start a recording, import audio or video, or create meeting notes.")
        } actions: {
            VStack(spacing: 8) {
                Button("New Recording…") { store.presentsRecordingSetup = true }
                    .disabled(!store.canStartRecording)
                    .buttonStyle(.borderedProminent)
                Button("Import Audio or Video…") { MeetingPanels.importAudio(store) }
                    .disabled(!canImportAudio)
                Button("New Meeting Notes", action: createMeetingNotes)
                    .disabled(!store.libraryWritable)
            }
        }
    }

    private var meetingList: some View {
        LibraryMeetingListColumn(
            selection: $selectedMeeting, deleting: $deleting, countResult: $meetingCountResult,
            viewport: workspace.meetingViewport)
    }

    private var navigationWorkspace: some View {
        LibrarySplitView(
            navigation: sidebarNavigation, preferences: listPreferences,
            showsMeetings: destination == .meetings, sidebar: librarySidebar,
            list: Group { if destination == .meetings { meetingList } },
            detail: workspaceContent.modifier(PlaybackFocusReporter(focus: detailFocus))
        )
        .sheet(isPresented: $reviewingVoices) { PeopleMatchReviewLauncher(library: store.voiceLibrary) }
    }

    private var workspaceContent: some View {
        Group {
            if destination == .meetings {
                selectedDetail
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(AppTheme.readingBackground, ignoresSafeAreaEdges: [])
            }
            else if destination == .search && searchSession.query.isEmpty {
                searchLanding
            }
            else if destination == .search {
                LibrarySearchResultsView(
                    session: searchSession,
                    open: openSearchResult, retry: retrySearch,
                    openPerson: { id in
                        workspace.people.query = ""
                        workspace.people.viewport.reset()
                        let person = store.people.first { $0.id == id }
                        if let person, !store.excludedTagIDs.isDisjoint(with: person.tagIDs) {
                            workspace.people.showExcluded = true
                        }
                        workspace.people.refresh(
                            index: store.directoryIndex, kind: .people, revision: store.directoryRevision)
                        workspace.people.page.reveal(id, query: "", expectedName: person?.name)
                        destination = .people
                        selectedPeople = [id]
                    },
                    play: openSearchResult, navigate: navigateToSearchResult, selectMatch: playSearchResult,
                    canPlay: !recordingActive, index: store.libraryIndex, answerPresented: $answerPresented,
                    searchWithQuickSearch: { submitSearch(searchSession.query, provider: .quick) },
                    openSmartSearchSettings: { openProviderSettings(.smart) },
                    downloadQuickSearchModel: { openProviderSettings(.quick) },
                    libraryRevision: store.meetingIndexRevision
                )
                .onExitCommand {
                    // Escape stops a running Smart Search; otherwise it clears the search, like the field.
                    if searchSession.isSmartSearchRunning {
                        searchSession.stopSmart()
                        return
                    }
                    endSearch()
                }
            }
            else if destination == .tasks {
                TaskQueueView(
                    voiceLibrary: store.voiceLibrary, showMeeting: showMeeting, focusedTaskID: focusedTaskID,
                    focusedTaskRequest: focusedTaskRequest,
                    sidebarExpanded: sidebarExpanded,
                    session: workspace.tasks
                )
            }
            else if destination == .agents {
                AgentsView()
            }
            else {
                // Resolve the navigation pane's safe area once before the
                // native split measures its list and detail hosting views.
                VStack(spacing: 0) {
                    if destination == .people {
                        PeopleVoiceReviewBar(library: store.voiceLibrary, reviewingVoices: $reviewingVoices)
                    }
                    GeometryReader { geometry in
                        HSplitView {
                            directoryColumn
                                .frame(minWidth: 250, idealWidth: 300, maxWidth: 360, maxHeight: .infinity)
                                .background(ListWidthPersistence(key: directoryWidthKey))
                            // Keep the native split item stable when the selected detail
                            // resets its person- or tag-scoped state.
                            VStack(spacing: 0) { selectedDetail }
                                .frame(
                                    minWidth: AppTheme.minimumDetailWidth, maxWidth: .infinity, maxHeight: .infinity
                                )
                                .background(AppTheme.readingBackground, ignoresSafeAreaEdges: [])
                        }
                        .frame(width: geometry.size.width, height: geometry.size.height)
                    }
                    .frame(minWidth: 250 + 1 + AppTheme.minimumDetailWidth)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var librarySidebar: some View {
        NativeLibrarySidebar(
            selection: Binding(
                get: { destination },
                set: { value in
                    if let value {
                        focusedTaskID = nil
                        openedSearchResult = nil
                        if value == .search {
                            showSearch()
                        }
                        else {
                            destination = value
                        }
                    }
                })
        )
    }

    private var directoryWidthKey: ListWidthPreferenceKey {
        ListWidthPreferenceKey(page: destination == .tags ? .tags : .people, sidebarExpanded: sidebarExpanded)
    }

    @ViewBuilder private var directoryColumn: some View {
        switch destination {
        case .people:
            PeopleView(selection: $selectedPeople, session: workspace.people, mergeRequest: $mergeRequest)
        case .tags: TagsView(selection: $selectedTag, session: workspace.tags)
        default: EmptyView()
        }
    }

    @ViewBuilder private var selectedDetail: some View {
        if destination == .meetings, let id = selectedMeeting {
            VStack(spacing: 0) {
                ObservedMeetingTab(selection: workspace.meetingTabs) { tab in
                    MeetingDetailView(
                        meetingID: id,
                        initialTranscriptRowID: openedSearchResult?.segmentID,
                        initialContentTab: searchContentTab,
                        usesWindowToolbar: true,
                        retainedTab: tab
                    ).id(id)
                }
            }
        }
        else if destination == .people, selectedPeople.count == 1,
            let id = selectedPeople.first,
            let person = store.people.first(where: { $0.id == id })
        {
            ContextDetailView(title: person.name, personID: id, tagID: nil, reviewingLibrary: reviewingVoices).id(id)
        }
        else if destination == .people, selectedPeople.count > 1 {
            ContentUnavailableView {
                Label("\(selectedPeople.count) People Selected", systemImage: "person.2")
            } description: {
                Text("Choose Merge to combine the selected people.")
            }
        }
        else if destination == .tags, let id = selectedTag,
            let tag = store.tags.first(where: { $0.id == id })
        {
            ContextDetailView(title: tag.name, personID: nil, tagID: id).id(id)
        }
        else {
            LibraryIndexPlaceholder(
                status: store.libraryDataStatus,
                enabled: destination == .meetings && hasNoMeetings,
                showsProgress: false
            ) { emptySelection }
        }
    }

    private var addMeetingMenu: some View {
        Menu {
            Button("New Meeting Recording…", systemImage: "record.circle") {
                store.presentsRecordingSetup = true
            }
            .disabled(!store.canStartRecording)
            Button("Import Audio or Video…", systemImage: "square.and.arrow.down") {
                MeetingPanels.importAudio(store)
            }
            .disabled(!canImportAudio)
            Button("New Meeting Notes", systemImage: "square.and.pencil", action: createMeetingNotes)
                .disabled(!store.libraryWritable)
        } label: {
            Label("Add Meeting", systemImage: "plus")
        }
        .help("Add Meeting")
    }

    private var canImportAudio: Bool {
        store.libraryWritable && !recordingActive && !store.isImportingAudio
    }

    private func createMeetingNotes() {
        let previousMeeting = selectedMeeting
        let previousDestination = destination
        Task {
            let id = await store.createMeeting(title: "Untitled Meeting")
            guard store.meeting(id: id) != nil, selectedMeeting == previousMeeting,
                destination == previousDestination
            else { return }
            showMeeting(id)
            workspace.meetingTab = 1
        }
    }

    private var recordingActionTitle: String {
        if store.isFinalizingRecording { return "Saving Recording…" }
        if store.isStartingRecording { return "Starting Recording…" }
        return store.recordingID != nil ? "Show Recording" : "New Recording…"
    }

    private var recordButton: some View {
        Button {
            if let id = store.recordingID {
                showMeeting(id)
            }
            else {
                store.presentsRecordingSetup = true
            }
        } label: {
            Label(
                recordingActionTitle,
                systemImage: store.isFinalizingRecording
                    ? "hourglass.circle.fill"
                    : recordingActive ? "waveform.circle.fill" : "record.circle.fill"
            )
            .modifier(RecordingToolbarForeground())
        }
        .labelStyle(.iconOnly).tint(.red)
        .help(recordingActionTitle)
        .disabled(
            store.isStartingRecording || store.isFinalizingRecording
                || (store.recordingID == nil && !store.canStartRecording))
    }

    private var showsMeetingTabs: Bool {
        selectedMeeting != nil
    }

    @ToolbarContentBuilder private var meetingToolbar: some ToolbarContent {
        if destination != .search && openedSearchResult != nil && (destination != .meetings || !showsMeetingTabs) {
            ToolbarItem(placement: .navigation) {
                backToSearchResultsButton
            }
        }
        if destination == .meetings {
            if showsMeetingTabs {
                ToolbarItemGroup(placement: .principal) {
                    if openedSearchResult != nil {
                        backToSearchResultsButton
                    }
                    ObservedMeetingTab(selection: workspace.meetingTabs) { MeetingContentTabs(selection: $0) }
                }
            }
            ToolbarSpacer(.flexible, placement: .primaryAction)
        }
    }

    private var backToSearchResultsButton: some View {
        Button("Back to Search Results", systemImage: "chevron.left", action: showSearch)
            .help("Back to Search Results").keyboardShortcut("[", modifiers: .command)
    }

    @ToolbarContentBuilder private var recordingToolbar: some ToolbarContent {
        // The API is back-deployed to macOS 26.1 but declared only by the Xcode 27 SDK.
        #if compiler(>=6.4)
            if #available(macOS 26.1, *) {
                ToolbarItem(placement: .primaryAction) { recordButton }
                    .visibilityPriority(.high)
            }
            else {
                ToolbarItem(placement: .primaryAction) { recordButton }
            }
        #else
            ToolbarItem(placement: .primaryAction) { recordButton }
        #endif
        ToolbarSpacer(.fixed, placement: .primaryAction)
        ToolbarItem(id: "library-search", placement: .primaryAction) {
            LibrarySearchField(
                controller: store.quickSearch, text: $search, focused: $searchFocused,
                provider: activeSearchChoice, listed: listedSearchChoices, menuItems: searchMenuItems,
                selectProvider: selectSearchProvider, openSearchSettings: { openProviderSettings(activeSearchChoice) },
                activate: activateLibrarySearch,
                submit: submitSearch)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Extend the native sidebar material behind the window controls.
            // Each hosted column gets its own unobscured area from AppKit.
            navigationWorkspace
                .ignoresSafeArea(.container, edges: .top)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle(showsSearchResults ? "Search Results" : (destination ?? .meetings).title)
                .toolbar {
                    ToolbarItem(placement: .navigation) {
                        Button(sidebarCommand.title, systemImage: "sidebar.left", action: sidebarCommand.toggle)
                            .help(sidebarCommand.title)
                    }
                    if destination == .meetings {
                        ToolbarItem(placement: .navigation) { addMeetingMenu }
                    }
                    else if destination == .people {
                        ToolbarItem {
                            Menu {
                                Button("Review Library") { reviewingVoices = true }
                                Button("Merge Selected People…") { mergeRequest = .init(personIDs: selectedPeople) }
                                    .disabled(selectedPeople.count < 2)
                            } label: {
                                Label("People Actions", systemImage: "ellipsis.circle")
                            }.labelStyle(.iconOnly).help("People Actions")
                        }
                    }
                    if let command = answerCommand {
                        ToolbarItem(placement: .primaryAction) {
                            Button(
                                command.isPresented ? "Hide Answer" : "Show Answer", systemImage: "sidebar.trailing",
                                action: command.toggle
                            )
                            .help(command.isPresented ? "Hide Answer" : "Show Answer")
                        }
                    }
                    meetingToolbar
                    recordingToolbar
                }
            // HIG Feedback: keep the activity visible while people browse other content.
            // A single persistent transport replaces scattered status and action rows.
            // https://developer.apple.com/design/human-interface-guidelines/feedback
            // Allocate actual layout height so detail overlays cannot extend beneath playback.
            TaskQueueStatusDock(voiceLibrary: store.voiceLibrary) { needsAttention in
                workspace.tasks.scope = needsAttention ? .attention : .active
                workspace.tasks.selection = nil
                workspace.tasks.selectedRow = nil
                focusedTaskID = nil
                openedSearchResult = nil
                destination = .tasks
            } transport: {
                if recordingActive
                    && (store.isStartingRecording || destination != .meetings
                        || selectedMeeting != store.recordingID)
                {
                    recordingStrip
                }
                else if playback.hasSelection && !recordingActive {
                    MeetingPlayerBar(showMeeting: showMeeting)
                }
            }
        }
        .environment(\.transcriptLayoutService, transcriptLayout)
        .toolbarBackgroundVisibility(.automatic, for: .windowToolbar)
        .sheet(isPresented: $store.presentsRecordingSetup) {
            RecordingSetupView(onStarted: showMeeting).environmentObject(store)
        }
        .sheet(item: $presentedSearchResult) { result in
            MeetingDetailSheet(
                meetingID: result.meetingID,
                initialTranscriptRowID: result.segmentID,
                initialContentTab: searchContentTab(for: result)
            ) { presentedSearchResult = nil }
        }
        .background(PlaybackSpaceKey(playback: playback, detailFocus: detailFocus))
        .focusedSceneValue(\.librarySidebarCommand, sidebarCommand)
        .focusedSceneValue(\.answerInspector, answerCommand)
        .focusedSceneValue(\.librarySearchAction, focusLibrarySearch)
        .focusedSceneValue(\.newMeetingNotesAction, createMeetingNotes)
        .environment(\.showTag, showTag)
        .environment(\.showManagedTask) { id in
            focusedTaskRequest = UUID()
            focusedTaskID = id
            openedSearchResult = nil
            destination = .tasks
        }
        .task {
            searchSession.updatePeople(store.people.map { .init(id: $0.id, name: $0.name) })
            store.searchConfigurationChanged()
        }
        .onChange(of: store.people) { previous, people in
            let records = people.map { PeopleNameRecord(id: $0.id, name: $0.name) }
            guard records != previous.map({ PeopleNameRecord(id: $0.id, name: $0.name) }) else { return }
            // Smart Search sends the library to a model; it reruns only when the person asks.
            guard searchSession.provider != .smart else {
                searchSession.updatePeople(records, refreshSearch: false)
                return
            }
            let preparesProviders = showsSearchResults && searchSession.mode != .text && !searchSession.query.isEmpty
            searchSession.updatePeople(records, refreshSearch: !preparesProviders)
            if preparesProviders { submitSearch(searchSession.query, provider: searchSession.provider) }
        }
        .onAppear {
            workspace.selectMeeting(selectedMeeting)
            sidebarControl?.connect(
                expanded: sidebarExpandedBinding, rows: sidebarExpandedBinding, toggle: toggleSidebar(reduceMotion:))
        }
        .onChange(of: selectedMeeting) { _, id in
            workspace.selectMeeting(id)
            if openedSearchResult?.meetingID != id { openedSearchResult = nil }
        }
        .onChange(of: destination) { previous, selection in
            // Recording can navigate away while the People sheet is presented.
            if selection != .people { mergeRequest = nil }
            if previous == .meetings && selection != .meetings && !sidebarExpanded {
                toggleSidebar(reduceMotion: reduceMotion)
            }
        }
        .onDisappear {
            sidebarControl?.disconnect()
            searchSession.cancel()
        }
        .onChange(of: search) { _, query in
            // Clearing the field on Search ends the search and returns to the landing screen.
            if query.isEmpty, destination == .search, !searchSession.query.isEmpty {
                endSearch()
            }
            if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                let provider = store.selectedSearchProvider
            {
                store.quickSearch.prewarm(provider)
            }
        }
        .onChange(of: showsSearchResults) { _, shown in
            // Returning to results keeps the model loaded for the next search.
            if shown, let provider = store.selectedSearchProvider,
                LocalModelManager.shared.states[(provider.quickSearch ?? .init()).selectedModel.localID]?.phase
                    == .ready
            {
                store.quickSearch.prewarm(provider)
            }
        }
        .onChange(of: store.recordingID) { _, id in if let id { showMeeting(id) } }
        .onChange(of: store.availableSearchChoices) { _, available in
            SearchProviderSwitch.shared.reconcile(listed: available)
        }
        .alert(
            "Download a Search Model",
            isPresented: Binding(
                get: { searchModelNotice != nil },
                set: { if !$0 { searchModelNotice = nil } }),
            presenting: searchModelNotice
        ) { provider in
            Button("Open Quick Search Settings") {
                searchFocused = false
                ProviderHealthStore.shared.settingsProviderID = provider.id
                settingsTab = "providers"
                openSettings()
            }
            Button("Cancel", role: .cancel) {}
        } message: { provider in
            Text(
                "Searching by meaning requires downloading \((provider.quickSearch ?? .init()).selectedModel.title). Open Quick Search settings to download the model or install it manually."
            )
        }
        // Messages lead with the problem; that sentence is the title, and what was
        // kept and technical detail follow as the smaller message text.
        .alert(
            Self.alertParts(store.errorMessage).title,
            isPresented: Binding(
                get: { store.errorMessage != nil && !store.presentsRecordingSetup },
                set: { if !$0 { store.errorMessage = nil } })
        ) {
            Button("OK") { store.errorMessage = nil }
        } message: {
            Text(Self.alertParts(store.errorMessage).message)
        }
        .alert(
            store.recordingPermissionNeeded?.title ?? "Recording Access Needed",
            isPresented: Binding(
                get: { store.recordingPermissionNeeded != nil && !store.presentsRecordingSetup },
                set: { if !$0 { store.recordingPermissionNeeded = nil } })
        ) {
            Button("Request Access Again") {
                store.recordingPermissionNeeded = nil
                store.presentsRecordingSetup = true
            }
            Button("Cancel", role: .cancel) { store.recordingPermissionNeeded = nil }
        } message: {
            Text(
                (store.recordingPermissionNeeded?.explanation ?? "")
                    + " If macOS asks you to relaunch, reopen the app before recording. macOS may not show another prompt for an existing permission decision."
            )
        }
        .alert(
            "Move “\(deleting?.title ?? "meeting")” to Trash?",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            presenting: deleting
        ) { meeting in
            Button("Move to Trash", role: .destructive) {
                deleting = nil
                Task {
                    if await store.deleteMeeting(id: meeting.id) {
                        transcriptLayout.remove(meetingID: meeting.id)
                        if selectedMeeting == meeting.id { selectedMeeting = nil }
                    }
                }
            }
            .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) { deleting = nil }
                .keyboardShortcut(.cancelAction)
        } message: { _ in
            Text("The meeting and its saved files will be moved to the Trash. You can restore them in Finder.")
        }
    }

    private var searchContentTab: MeetingContentTab? {
        searchContentTab(for: openedSearchResult)
    }

    private func searchContentTab(for result: SearchDisplayResult?) -> MeetingContentTab? {
        switch result?.passage?.kind {
        case .notes: .notes
        case .summary: .summary
        case .transcript: .transcript
        default: nil
        }
    }

    // MARK: Search providers

    /// Providers in the field's menu: those General lists, plus Smart Search, which is always
    /// present and disabled with a reason until it is set up.
    private var listedSearchChoices: [SearchProviderChoice] {
        let available = Set(store.availableSearchChoices).union([.smart])
        return SearchProviderChoice.allCases.filter(available.contains)
    }

    /// The session's switch while that provider can run, otherwise the General default.
    private var activeSearchChoice: SearchProviderChoice {
        SearchProviderSwitch.shared.active(listed: store.availableSearchChoices, default: store.defaultSearchChoice)
    }

    private var smartSearchProvider: ServiceProvider? {
        store.settings.providers.first { $0.kind == .smartSearch }
    }

    private func searchMenuItems() -> [SearchProviderMenuItem] {
        let available = store.availableSearchChoices
        return listedSearchChoices.map { choice in
            guard !available.contains(choice) else { return SearchProviderMenuItem(choice: choice) }
            return SearchProviderMenuItem(choice: choice, unavailableReason: "Requires an LLM provider")
        }
    }

    private func selectSearchProvider(_ choice: SearchProviderChoice) {
        SearchProviderSwitch.shared.choose(choice, default: store.defaultSearchChoice)
        // A query on Search Results runs again with the new provider.
        if showsSearchResults, !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            submitSearch(search, provider: choice)
        }
    }

    private func openProviderSettings(_ choice: SearchProviderChoice) {
        let id: UUID? =
            switch choice {
            case .quick: store.selectedSearchProvider?.id
            case .smart: smartSearchProvider?.id
            case .text: TextSearchProvider.id
            }
        searchFocused = false
        if let id { ProviderHealthStore.shared.settingsProviderID = id }
        settingsTab = "providers"
        openSettings()
    }

    private func submitSearch() { submitSearch(search, provider: activeSearchChoice) }

    private func submitSearch(_ submittedQuery: String, provider: SearchProviderChoice) {
        let query = submittedQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        searchSession.updatePeople(store.people.map { .init(id: $0.id, name: $0.name) })
        destination = .search
        openedSearchResult = nil
        searchFocused = false
        switch provider {
        case .quick: submitQuickSearch(query)
        case .text:
            searchSession.submit(query, index: store.libraryIndex, excludingTagIDs: store.excludedTagIDs)
        case .smart: submitSmartSearch(query)
        }
    }

    private func submitSmartSearch(_ query: String) {
        // The Quick Search provider serves Smart Search's meaning search.
        let quickProvider = store.selectedSearchProvider
        searchSession.submitSmart(
            query,
            log: store.libraryWritable
                ? store.resolvedSmartSearch().map {
                    SearchLog(directory: store.dataDirectory, providerKey: $0.providerKey, providerID: $0.providerID)
                }
                : nil
        ) { [store] query, people in
            guard let configuration = store.resolvedSmartSearch() else { throw SmartSearchSetupError() }
            let library = AgentLibrary(root: store.dataDirectory)
            // Without the Quick Search model, Smart Search still runs with exact text and reads.
            var backend: (any AgentSearchBackend)?
            if let quickProvider, var provider = try? await store.quickSearch.prepare(quickProvider) {
                provider.logsSearch = store.libraryWritable
                backend = AgentProviderSearchBackend(provider: provider, library: library)
            }
            let connection = AgentConnection(
                providerID: configuration.providerID, name: SmartSearchTask.name,
                endpoint: configuration.endpoint.absoluteString, apiKey: configuration.apiKey ?? "",
                model: configuration.model, selectedReasoningEffort: configuration.reasoningEffort,
                storesRequests: configuration.storesRequests,
                price: configuration.price)
            let environment = SmartSearchEnvironment(
                library: library, model: OpenAIAgentModelClient(connection: connection), search: backend,
                recorder: store.libraryWritable ? AgentMeetingDataRecorder(library: library) : nil,
                excludedTags: store.excludedTagIDs, limits: configuration.limits,
                time: AgentTimeContext(now: Date(), timeZone: .current))
            return SmartSearchRuntime.start(query: query, people: people, environment: environment)
        }
    }

    private func submitQuickSearch(_ query: String) {
        searchSession.submit(
            query, mode: .semantic,
            log: store.libraryWritable
                ? store.selectedSearchProvider.map {
                    SearchLog(directory: store.dataDirectory, providerKey: $0.key, providerID: $0.id)
                }
                : nil,
            excludingTagIDs: store.excludedTagIDs
        ) { [store] in
            guard let configured = store.selectedSearchProvider else { throw SearchPreparationError.noProvider }
            var provider = try await store.quickSearch.prepare(configured)
            provider.logsSearch = store.libraryWritable
            return [provider]
        }
    }

    private func retrySearch() {
        // Retry uses the provider that ran the search, shown by its status line.
        if searchSession.provider == .smart {
            search = searchSession.query
            searchSession.retry()
            return
        }
        if searchSession.usesRankedSearch {
            search = searchSession.query
            submitSearch(searchSession.query, provider: searchSession.provider)
            return
        }
        if searchSession.results.isEmpty {
            search = searchSession.query
            submitSearch(searchSession.query, provider: searchSession.provider)
        }
        else {
            searchSession.retry()
        }
    }

    private func playSearchResult(_ result: SearchDisplayResult) {
        guard !recordingActive, let start = result.playbackStart else { return }
        playback.requestPlayback(
            load: {
                guard await store.ensureMeetingLoaded(id: result.meetingID), !recordingActive else { return nil }
                return store.meeting(id: result.meetingID)
            },
            play: { meeting in
                let files = store.audioURLs(for: meeting)
                if !files.isEmpty { playback.play(meeting: meeting, files: files, at: start) }
            })
    }

    private func openSearchResult(_ result: SearchDisplayResult) {
        presentedSearchResult = result
        playSearchResult(result)
    }

    private func navigateToSearchResult(_ result: SearchDisplayResult) {
        workspace.selectMeeting(result.meetingID)
        selectedMeeting = result.meetingID
        destination = .meetings
        openedSearchResult = result
        playSearchResult(result)
    }

    private func activateLibrarySearch() {
        // Only Quick Search needs its model before the first search; Smart Search notes it in its steps.
        guard activeSearchChoice == .quick, let provider = store.selectedSearchProvider else { return }
        Task { @MainActor in
            let model = (provider.quickSearch ?? .init()).selectedModel
            let manager = LocalModelManager.shared
            let health = await manager.health(for: model.localID)
            guard store.selectedSearchProvider == provider else { return }
            if health.isReady {
                store.quickSearch.prewarm(provider)
                return
            }
            guard ![.downloading, .verifying, .preparing].contains(manager.state(for: model.localID).phase) else {
                return
            }
            let key = provider.id.uuidString + ":" + model.space
            guard promptedSearchModels.insert(key).inserted else { return }
            searchModelNotice = provider
        }
    }

    private func focusLibrarySearch() {
        searchFocused = true
    }

    // MARK: Search destination

    /// Search keeps its session while other destinations show; a query means results, none the landing screen.
    private var showsSearchResults: Bool { destination == .search && !searchSession.query.isEmpty }

    /// Returns to the kept results as they were left, without searching again.
    private func showSearch() {
        destination = .search
        if !searchSession.query.isEmpty { search = searchSession.query }
    }

    /// Stops any running search and shows the landing screen.
    private func endSearch() {
        search = ""
        searchSession.clear()
    }

    private var searchLanding: some View {
        ContentUnavailableView {
            Label("Search Your Meetings", systemImage: "magnifyingglass")
        } description: {
            Text("Type in the search field at the top right.")
        } actions: {
            Button("Find Meetings…", action: focusLibrarySearch)
        }
    }

    private var sidebarExpanded: Bool { sidebarNavigation.expanded }
    private var sidebarExpandedBinding: Binding<Bool> { $sidebarNavigation.expanded }
    private var sidebarCommand: SidebarCommand {
        SidebarCommand(title: sidebarExpanded ? "Hide Sidebar" : "Show Sidebar") {
            toggleSidebar(reduceMotion: reduceMotion)
        }
    }
    private var answerCommand: AnswerInspectorCommand? {
        guard showsSearchResults, searchSession.provider == .smart else { return nil }
        return AnswerInspectorCommand(isPresented: answerPresented) {
            answerPresented.toggle()
            SearchProviderSwitch.shared.answerHidden = !answerPresented
        }
    }
    private func toggleSidebar(reduceMotion: Bool) {
        sidebarNavigation.toggle(reduceMotion: reduceMotion)
    }

    @ViewBuilder private var emptySelection: some View {
        if destination == .people {
            ContentUnavailableView(
                "Select a Person", systemImage: "person.crop.circle",
                description: Text("Choose a person to see their meetings and profile."))
        }
        else if destination == .tags {
            ContentUnavailableView(
                "Select a Tag", systemImage: "tag", description: Text("Choose a tag to see its meetings."))
        }
        else if hasNoMeetings && !store.isLoadingMeetingPage && store.meetingPageError == nil {
            createMeetingPlaceholder
        }
        else {
            ContentUnavailableView {
                Label("G’day", systemImage: "waveform")
            } description: {
                Text("No meeting is selected.")
            } actions: {
                Button("New Recording…") { store.presentsRecordingSetup = true }
                    .disabled(!store.canStartRecording)
            }
        }
    }

    private var recordingStrip: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 14) {
                RecordingStripTitle(showMeeting: showMeeting)
                if let started = store.recordingStartedAt {
                    TimelineView(.periodic(from: .now, by: 1)) { timeline in
                        let elapsed =
                            store.isFinalizingRecording
                            ? (store.meetings.first { $0.id == store.recordingID }?.duration ?? 0)
                            : timeline.date.timeIntervalSince(started)
                        Text(playbackTime(elapsed)).font(.title3).monospacedDigit().accessibilityLabel(
                            "Recording duration \(playbackTime(elapsed))")
                    }
                }
                Spacer(minLength: 12)
                if let id = store.recordingID {
                    Button("Show Recording") { showMeeting(id) }
                    Button("Stop & Save", systemImage: "stop.fill") { Task { await store.stopRecording() } }
                        .buttonStyle(.borderedProminent).tint(.red).disabled(store.isFinalizingRecording)
                }
            }.padding(.horizontal, 20).padding(.vertical, 12)
        }.background(.bar)
    }
}

@MainActor
enum MeetingPanels {
    static func followLogs(_ store: MeetingStore) {
        Task {
            do { try await LogFollow.open() }
            catch { store.errorMessage = "Couldn’t follow logs. \(error.localizedDescription)" }
        }
    }

    /// Help → Export Logs and Settings → Data Privacy: saves the last hour of this
    /// run's capture and network entries as a text file and shows it in Finder.
    /// No audio, meeting text, or credentials are included.
    static func exportLogs(_ store: MeetingStore) {
        let start = Date().addingTimeInterval(-3600)
        Task {
            do {
                let url = try await Task.detached(priority: .userInitiated) {
                    try LogExport.export(since: start, to: LogExport.directory)
                }.value
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
            catch {
                store.errorMessage = "Couldn’t export logs. \(error.localizedDescription)"
            }
        }
    }

    static func importAudio(_ store: MeetingStore) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio, .movie] + ["opus", "ogg"].compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "Import"
        if panel.runModal() == .OK {
            let urls = panel.urls
            Task {
                do { _ = try await store.importAudioFiles(urls) }
                catch {
                    store.errorMessage = error.localizedDescription
                }
            }
        }
    }
    static func importLegacy(_ store: MeetingStore) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Import Library"
        panel.message =
            "Choose your existing Gday Meetings data folder. Meetings and audio are copied into the Swift app."
        if panel.runModal() == .OK, let url = panel.url {
            Task {
                do { _ = try await store.importLegacyLibrary(url: url) }
                catch { store.errorMessage = error.localizedDescription }
            }
        }
    }
    static func importArchive(_ store: MeetingStore) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.prompt = "Import"
        if panel.runModal() == .OK, let url = panel.url {
            Task {
                do { try await store.importArchive(url: url) }
                catch { store.errorMessage = error.localizedDescription }
            }
        }
    }
    static func export(_ meeting: Meeting, store: MeetingStore) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = MeetingArchiveExport.filename(for: meeting.title)
        let exportPanel = MeetingExportPanel(panel: panel)
        if withExtendedLifetime(exportPanel, { panel.runModal() }) == .OK, let url = panel.url {
            Task {
                do { try await store.exportMeeting(id: meeting.id, to: url) }
                catch { store.errorMessage = error.localizedDescription }
            }
        }
    }
}

/// Native toolbar tint does not always color its label. Preserve the system's
/// disabled rendering by applying a foreground only to enabled content.
private struct RecordingToolbarForeground: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled

    @ViewBuilder func body(content: Content) -> some View {
        if isEnabled {
            content.foregroundStyle(.red)
        }
        else {
            content
        }
    }
}

/// Observe progress locally so an indexing counter does not redraw the meeting list.
private struct LibraryIndexPlaceholder<Content: View>: View {
    @ObservedObject var status: LibraryDataStatus
    var enabled = true
    var showsProgress = true
    let content: Content

    init(
        status: LibraryDataStatus, enabled: Bool = true, showsProgress: Bool = true, @ViewBuilder content: () -> Content
    ) {
        self.status = status
        self.enabled = enabled
        self.showsProgress = showsProgress
        self.content = content()
    }

    var body: some View {
        if enabled && status.isBuilding {
            VStack(spacing: 12) {
                if showsProgress {
                    ProgressView().controlSize(.large)
                    Text("Building Index").font(.headline)
                    if status.isDiscovering {
                        Text("\(status.discoveredFolders.formatted()) meeting folders checked")
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                    else if status.processed > 0 {
                        Text("\(status.processed.formatted()) meetings processed")
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                    else {
                        Text("Reading meeting folders…").foregroundStyle(.secondary)
                    }
                }
                else {
                    Text("Meetings will appear as they are indexed.")
                        .foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.center)
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        else {
            content
        }
    }
}

struct MeetingCountRequest: Equatable, Sendable {
    var revision: UUID
    var query: String
    var excludedTags: Set<UUID>
    var entries: [UUID]
    var reachedEnd: Bool
}

struct MeetingCountResult {
    var request: MeetingCountRequest
    var count: Int
}

/// The meetings column reads the list window itself, so page fetches and saved-entry
/// refreshes re-evaluate this column instead of the window root.
private struct LibraryMeetingListColumn: View {
    @EnvironmentObject private var store: MeetingStore
    @EnvironmentObject private var playback: MeetingPlayback
    @AppStorage("displaySummaryTitleOnMeetings") private var displaySummaryTitleOnMeetings = true
    @Binding var selection: UUID?
    @Binding var deleting: Meeting?
    @Binding var countResult: MeetingCountResult?
    let viewport: NativeListViewport

    private var recordingActive: Bool {
        store.recordingID != nil || store.isStartingRecording || store.isFinalizingRecording
    }
    private var entries: [MeetingListEntry] { store.visibleMeetingEntries }

    private var countRequest: MeetingCountRequest {
        // Short-circuiting keeps the loading flag out of observation while more pages exist.
        .init(
            revision: store.meetingIndexRevision, query: store.meetingSearch, excludedTags: store.excludedTagIDs,
            entries: store.visibleMeetingIDs,
            reachedEnd: !store.hasMoreMeetings && !store.isLoadingMeetingPage && store.meetingPageError == nil)
    }

    private var count: Int? {
        guard let result = countResult, result.request == countRequest else { return nil }
        return result.count
    }

    var body: some View {
        ZStack {
            NativeMeetingList(
                entries: entries, selection: $selection, revealID: store.latestCreatedMeetingID,
                recordingID: store.recordingID, isFinalizing: store.isFinalizingRecording,
                playingID: playback.meetingID, isPlaying: playback.isPlaying, canPlay: !recordingActive,
                archiveStatuses: store.archiveStatuses, deletingIDs: store.deletingMeetingIDs,
                displaySummaryTitle: displaySummaryTitleOnMeetings,
                viewportChanged: { store.prefetchMeetings($0) },
                play: { id in
                    playback.requestPlayback(
                        load: {
                            guard await store.ensureMeetingLoaded(id: id), !recordingActive,
                                let meeting = store.meeting(id: id)
                            else { return nil }
                            return meeting
                        },
                        play: { meeting in
                            let files = store.audioURLs(for: meeting)
                            if !files.isEmpty { playback.play(meeting: meeting, files: files) }
                        })
                },
                reveal: { id in NSWorkspace.shared.activateFileViewerSelecting([store.directory(for: id)]) },
                export: { id in
                    Task {
                        guard await store.ensureMeetingLoaded(id: id), let meeting = store.meeting(id: id) else {
                            return
                        }
                        MeetingPanels.export(meeting, store: store)
                    }
                },
                delete: { id in
                    Task {
                        guard await store.ensureMeetingLoaded(id: id) else { return }
                        deleting = store.meeting(id: id)
                    }
                },
                retainedViewport: viewport, totalCount: count
            )
            .scrollEdgeEffectStyle(.soft, for: .top)
            .ignoresSafeArea(.container, edges: .top)
        }
        .modifier(AudioFileDrop())
        .task(id: countRequest) {
            let request = countRequest
            guard request.reachedEnd, !request.entries.isEmpty, let index = store.libraryIndex else { return }
            let count = await Task.detached(priority: .utility) {
                try? index.count(excludingTagIDs: request.excludedTags, query: request.query)
            }.value
            guard !Task.isCancelled, request == countRequest, let count else { return }
            countResult = .init(request: request, count: count)
        }
        .overlay {
            if store.isSearchingMeetings || (entries.isEmpty && store.isLoadingMeetingPage) {
                ProgressView("Loading meetings…")
            }
            else if entries.isEmpty && store.meetingPageError == nil {
                LibraryIndexPlaceholder(status: store.libraryDataStatus) {
                    ContentUnavailableView("No Meetings", systemImage: "waveform")
                }
            }
        }
        .overlay(alignment: .bottom) {
            if let error = store.meetingPageError {
                VStack(alignment: .leading, spacing: 6) {
                    AppInlineMessage(text: error, systemImage: "exclamationmark.triangle", tint: .orange)
                    Button("Try Again") { Task { await store.searchMeetingPages("") } }
                }.padding(12).background(.regularMaterial)
            }
        }
        .onChange(of: store.latestCreatedMeetingID) { _, id in
            if let id, !store.visibleMeetingIDs.contains(id) { store.resetMeetingPages() }
        }
    }
}

/// Smart Search was chosen in the field but its provider or connection isn't ready.
struct SmartSearchSetupError: LocalizedError {
    var errorDescription: String? { "Add an OpenAI-compatible LLM connection to use Smart Search." }
}
