import AppKit
import Combine
import SwiftUI

/// Limits request construction as well as the background queue. Geometry comes
/// from the native table; choosing rows never measures their text.
enum TranscriptMeasurementViewport {
    static func order(
        visible: NSRange, nearby: NSRange, rowCount: Int, forward: Bool, limit: Int = 128
    ) -> [Int] {
        guard rowCount > 0, limit > 0, visible.location != NSNotFound else { return [] }
        let start = min(rowCount, max(0, visible.location))
        let end = start + min(rowCount - start, max(1, visible.length))
        guard start < end else { return [] }
        let lower = nearby.location == NSNotFound ? start : min(start, max(0, nearby.location))
        let upper =
            nearby.location == NSNotFound
            ? end : max(end, min(rowCount, nearby.location + nearby.length))
        var result: [Int] = []
        result.reserveCapacity(min(limit, rowCount))
        for index in start..<end {
            guard result.count < limit else { return result }
            result.append(index)
        }
        func appendBefore() {
            var index = start
            while index > lower, result.count < limit {
                index -= 1
                result.append(index)
            }
        }
        func appendAfter() {
            var index = end
            while index < upper, result.count < limit {
                result.append(index)
                index += 1
            }
        }
        if forward {
            appendAfter()
            appendBefore()
        }
        else {
            appendBefore()
            appendAfter()
        }
        return result
    }
}

struct TranscriptDisplayRow: Identifiable, Equatable {
    let id: UUID
    let start: Double
    let end: Double
    let speaker: String
    let speakerID: UUID?
    let text: String
    var personID: UUID? = nil
    var speakerColorIndex: Int? = nil
    var speakerColorKey: String? = nil
    var isProvisional = false
    var provisionalTextRanges: [NSRange]? = nil
    var recentWordRanges: [NSRange] = []
    var accessibilityHelp: String? = nil
    var source: LiveAudioSource? = nil
    var isSourcePlaceholder = false
    var transcriptAssociationTier: VoiceTranscriptAssociation.Tier? = nil
    var constituents: [TranscriptDisplayRow] = []
    var constituentTextRanges: [NSRange] = []
    var speakerSourceRowID: UUID?
    var hasUnattributedWords = false
    var canonicalRows: [TranscriptDisplayRow] { constituents.isEmpty ? [self] : constituents }
    func containsSourceRow(_ id: UUID?) -> Bool {
        guard let id else { return false }
        return self.id == id || constituents.contains { $0.id == id }
    }
    func sourceRow(atUTF16 offset: Int) -> TranscriptDisplayRow {
        guard !constituents.isEmpty else { return self }
        let index = constituentTextRanges.lastIndex { $0.location <= offset } ?? 0
        return constituents[min(index, constituents.count - 1)]
    }
    let textRevision: UInt64
    init(
        id: UUID, start: Double, end: Double, speaker: String, speakerID: UUID?, text: String,
        personID: UUID? = nil, speakerColorIndex: Int? = nil, speakerColorKey: String? = nil,
        isProvisional: Bool = false, provisionalTextRanges: [NSRange]? = nil,
        recentWordRanges: [NSRange] = [], accessibilityHelp: String? = nil, isSourcePlaceholder: Bool = false,
        source: LiveAudioSource? = nil, transcriptAssociationTier: VoiceTranscriptAssociation.Tier? = nil
    ) {
        self.id = id
        self.start = start
        self.end = end
        self.speaker = speaker
        self.speakerID = speakerID
        self.text = text
        self.personID = personID
        self.speakerColorIndex = speakerColorIndex
        self.speakerColorKey = speakerColorKey
        self.isProvisional = isProvisional
        self.provisionalTextRanges = provisionalTextRanges
        self.recentWordRanges = recentWordRanges
        self.accessibilityHelp = accessibilityHelp
        self.isSourcePlaceholder = isSourcePlaceholder
        self.source = source
        self.transcriptAssociationTier = transcriptAssociationTier
        // Compute once when a row is constructed, never during a height lookup.
        self.textRevision = text.utf8.reduce(UInt64(14_695_981_039_346_656_037)) {
            ($0 ^ UInt64($1)) &* 1_099_511_628_211
        }
    }
    var canAssignPerson: Bool { speakerID != nil && !isSourcePlaceholder }
    // Identity uncertainty is independent of an acoustically unresolved passage.
    var hasTentativePerson: Bool { personID != nil && transcriptAssociationTier == .tentative }
    var speakerAssignmentHelp: String? {
        guard personID != nil, canAssignPerson else { return nil }
        switch transcriptAssociationTier {
        case .tentative: return "Tentative match. Assign a person to correct it."
        case .automatic: return "Automatically matched. Assign a person to correct it."
        case nil: return "Assigned person."
        }
    }
}

/// One selected transcript, reusable native rows, and the window's shared field
/// editor. Scrolling performs no store lookups, file reads, or SwiftUI row builds.
struct NativeTranscriptView: NSViewRepresentable {
    var rows: [TranscriptDisplayRow]
    var layoutService: TranscriptLayoutService? = nil
    /// Advance whenever `rows` (or live rows) change. Saved rows are compared only when it
    /// changes, so updates from unrelated state skip the O(rows) pass.
    var generation: Int
    var showsSpeakers: Bool
    var showsSources = false
    var editable: Bool
    var canPlay: Bool
    var playback: MeetingPlayback? = nil
    var meetingID: UUID? = nil
    var transcriptSourceID: UUID? = nil
    var sourceRowIDs: Set<UUID>? = nil
    /// A review link positions the transcript without selecting or starting audio.
    var initialRowID: UUID? = nil
    var liveRows: LiveTranscriptStreamDisplayCache? = nil
    var captureSave: ((UUID) -> (String) -> Void)? = nil
    /// nil retains saved-transcript playback following.
    var followsLive: Bool? = nil
    var pauseLiveFollowing: (() -> Void)? = nil
    var play: (Double) -> Void
    var save: (UUID, String) -> Void
    var speakerPicker: (TranscriptSpeakerPickerContext, UUID, @escaping () -> Void) -> AnyView

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> TranscriptNativeScrollView {
        let scroll = TranscriptNativeScrollView()
        scroll.viewportChanged = { [weak coordinator = context.coordinator] in coordinator?.widthChanged() }
        scroll.willConceal = { [weak coordinator = context.coordinator] in coordinator?.conceal() }
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let table = TranscriptNativeTable()
        scroll.willScroll = { [weak table, weak coordinator = context.coordinator] in
            table?.delayHover()
            coordinator?.userScrolled()
        }
        scroll.trackingChanged = { [weak coordinator = context.coordinator] in
            coordinator?.scrollerTrackingChanged($0)
        }
        table.autoresizingMask = [.width]
        table.headerView = nil
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.intercellSpacing = .zero
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.allowsMultipleSelection = false
        table.allowsTypeSelect = false
        table.usesAutomaticRowHeights = false
        table.setAccessibilityLabel("Transcript")
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("transcript"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.delegate = context.coordinator
        table.dataSource = context.coordinator
        table.target = context.coordinator
        table.action = #selector(Coordinator.clicked(_:))
        table.doubleAction = #selector(Coordinator.doubleClicked(_:))
        context.coordinator.table = table
        table.widthChanged = { [weak coordinator = context.coordinator] in coordinator?.widthChanged() }
        table.editSelected = { [weak coordinator = context.coordinator] in
            guard let coordinator else { return }
            coordinator.edit(row: coordinator.table?.selectedRow ?? -1)
        }
        table.userInteracted = { [weak coordinator = context.coordinator] in coordinator?.userSelected() }
        scroll.documentView = table
        return scroll
    }
    func updateNSView(_ scroll: TranscriptNativeScrollView, context: Context) {
        // Hiding commits an open edit and closes the speaker picker, as removal did.
        scroll.requestHidden(context.environment.meetingContentHidden)
        context.coordinator.update(self)
    }
    static func dismantleNSView(_ scroll: TranscriptNativeScrollView, coordinator: Coordinator) {
        scroll.cancelRequestedHidden()
        coordinator.tearDown()
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate,
        NSPopoverDelegate
    {
        var parent: NativeTranscriptView
        weak var table: TranscriptNativeTable?
        var generation: Int?
        var rows: [TranscriptDisplayRow] = []
        let heights: TranscriptLayoutService
        private let pageID = UUID()
        private let fallbackMeetingID = UUID()
        private var knownSourceRowIDs: Set<UUID> = []
        private var measurementKeys: [TranscriptMeasurementKey] = []
        private var rowIndices: [UUID: Int] = [:]
        private var navigationAnchorID: UUID?
        private var scrollerTracking = false
        private var duplicateAppliedHeights: [Int: CGFloat] = [:]
        private var duplicateRowIndices: [UUID: [Int]] = [:]
        private var appliedHeights: [UUID: CGFloat] = [:]
        private var clipObserver: NSObjectProtocol?
        private var measurementWork: DispatchWorkItem?
        private var measurementOrigin: CGFloat?
        private var measurementForward = true
        var popover: NSPopover?
        private var playbackSubscription: AnyCancellable?
        private var lastSeekRevision: UInt64?
        private var needsInitialPosition = true
        private var speakerColors: [String: Int] = [:]
        private var layoutWork: DispatchWorkItem?
        private var settledWidth: CGFloat?
        private var settledScale: CGFloat?
        private var followTimer: Timer?
        var isFollowing: Bool { followTimer != nil }
        var hasNavigationAnchor: Bool { navigationAnchorID != nil }
        private var followStarted: TimeInterval = 0
        private var followStart: CGFloat = 0
        private var followTarget: CGFloat = 0
        private var userScrollUntil: TimeInterval = 0
        private var pointerFollowUntil: TimeInterval = 0
        private var pointerFollowWork: DispatchWorkItem?
        private struct PointerClickTarget {
            let displayedID: UUID
            let sourceID: UUID
            let assigning: Bool
            let expires: TimeInterval
        }
        private var pointerClickTarget: PointerClickTarget?
        private weak var observedPlayback: MeetingPlayback?
        private var playbackOrder: [(start: Double, end: Double, row: Int)] = []
        private var playbackMaxEnds: [Double] = []
        private(set) var activeRows: Set<Int> = []
        private(set) var activeRow: Int?
        private var editedID: UUID?
        private weak var editedCell: TranscriptNativeCell?
        private let editSession = TranscriptEditSession()
        private var deferredLiveUpdate: NativeTranscriptView?
        private var liveFollowPaused = false
        private var liveFrozenCount = 0
        private var liveResetRevision: Int?

        init(_ parent: NativeTranscriptView) {
            self.parent = parent
            self.heights = parent.layoutService ?? TranscriptLayoutService()
            super.init()
        }
        private var expandedPassageIDs: Set<UUID> = []
        private var appliedExpandedPassageIDs: Set<UUID> = []
        /// Whole-row passes (expansion and comparison) performed by `update`; tests read it.
        private(set) var rowPasses = 0
        func update(_ incoming: NativeTranscriptView) {
            var value = incoming
            if parent.meetingID != value.meetingID || parent.transcriptSourceID != value.transcriptSourceID {
                expandedPassageIDs.removeAll()
            }
            if parent.meetingID != value.meetingID { speakerColors = [:] }
            let sourceChanged =
                parent.meetingID != value.meetingID
                || parent.transcriptSourceID != value.transcriptSourceID || generation == nil
            let presentationChanged =
                parent.showsSpeakers != value.showsSpeakers || parent.showsSources != value.showsSources
                || parent.editable != value.editable || parent.canPlay != value.canPlay
            let changed: Bool
            if value.liveRows != nil {
                changed = sourceChanged || presentationChanged || generation != value.generation
            }
            else {
                // The owner advances `generation` whenever it replaces saved rows, so unrelated
                // SwiftUI updates skip the O(rows) expansion and comparison. A new generation
                // with equal rows still changes nothing, which keeps an edit in progress open.
                let expansionChanged = expandedPassageIDs != appliedExpandedPassageIDs
                let rowsMayDiffer =
                    sourceChanged || presentationChanged || expansionChanged
                    || generation != value.generation
                if rowsMayDiffer && !expandedPassageIDs.isEmpty {
                    rowPasses += 1
                    value.rows = value.rows.flatMap { row in
                        row.constituents.contains(where: { expandedPassageIDs.contains($0.id) })
                            ? row.canonicalRows : [row]
                    }
                }
                if sourceChanged || presentationChanged || expansionChanged {
                    changed = true
                }
                else if generation != value.generation {
                    rowPasses += 1
                    changed = rows != value.rows
                    // Equal rows under a new generation: remember it so later updates skip the comparison.
                    if !changed, table != nil { generation = value.generation }
                }
                else {
                    changed = false
                }
            }
            let followChanged = parent.followsLive != value.followsLive
            let navigationChanged = parent.initialRowID != value.initialRowID
            if navigationChanged {
                needsInitialPosition = true
                userScrollUntil = 0
            }
            if followChanged, value.followsLive == true { liveFollowPaused = false }
            if !sourceChanged, value.followsLive != nil, editedID != nil || popover?.isShown == true {
                deferredLiveUpdate = value
                return
            }
            parent = value
            if navigationChanged {
                table?.enumerateAvailableRowViews { view, index in
                    (view as? TranscriptNativeRowView)?.isReviewTarget =
                        self.rows.indices.contains(index) && self.rows[index].containsSourceRow(value.initialRowID)
                }
            }
            deferredLiveUpdate = nil
            guard changed, let table else {
                observePlayback()
                refreshPlayback()
                if followChanged || navigationChanged { scheduleLayout() }
                return
            }
            // Capture old geometry before replacing rows or consulting cached heights.
            let scroll = table.enclosingScrollView
            let readingRow = scroll.map { table.row(at: NSPoint(x: 0, y: $0.contentView.bounds.minY)) } ?? -1
            let readingID = rows.indices.contains(readingRow) ? rows[readingRow].id : nil
            let readingOffset =
                readingRow >= 0 ? (scroll?.contentView.bounds.minY ?? 0) - table.rect(ofRow: readingRow).minY : 0
            cancelFollow(cancelDeferred: sourceChanged)
            if sourceChanged {
                pointerClickTarget = nil
                pointerFollowUntil = 0
                measurementOrigin = nil
                measurementForward = true
                deferredLiveUpdate = nil
                liveFollowPaused = false
                needsInitialPosition = true
                navigationAnchorID = nil
                duplicateAppliedHeights = [:]
                userScrollUntil = 0
                popover?.close()
            }
            let selectedIndex = table.selectedRow
            let selection = rows.indices.contains(selectedIndex) ? rows[selectedIndex].id : nil
            finishEdit()
            // Unchanged cells survive a partial reload. Clear the previous
            // highlight while its index still refers to the old row set.
            updatePlayback(meetingID: nil, time: 0, follows: false)
            let update: TranscriptRowUpdate
            var selectionBoundary = 0
            var removedLiveIDs: Set<UUID> = []
            let liveReset = value.liveRows.map { liveResetRevision != $0.resetRevision } ?? false
            if let live = value.liveRows {
                let boundary = sourceChanged || presentationChanged || liveReset ? 0 : min(liveFrozenCount, rows.count)
                selectionBoundary = boundary
                let previousTail = Array(rows[boundary...])
                let nextTail = live.rows(from: boundary)
                removedLiveIDs = Set(previousTail.map(\.id)).subtracting(nextTail.map(\.id))
                if boundary > 0 {
                    for row in previousTail {
                        for sourceID in row.canonicalRows.map(\.id) {
                            if let index = rowIndices[sourceID], index >= boundary {
                                rowIndices.removeValue(forKey: sourceID)
                            }
                        }
                        if let duplicates = duplicateRowIndices[row.id] {
                            let retained = duplicates.filter { $0 < boundary }
                            if retained.isEmpty {
                                duplicateRowIndices.removeValue(forKey: row.id)
                            }
                            else {
                                duplicateRowIndices[row.id] = retained
                            }
                        }
                    }
                }
                registerSpeakerColors(nextTail)
                update = TranscriptRowUpdate(previous: previousTail, current: nextTail, offset: boundary)
                rows.replaceSubrange(boundary..., with: nextTail)
                liveFrozenCount = live.frozenCount
                liveResetRevision = live.resetRevision
                playbackOrder.removeAll(keepingCapacity: true)
                playbackMaxEnds.removeAll(keepingCapacity: true)
            }
            else {
                registerSpeakerColors(value.rows)
                update = TranscriptRowUpdate(previous: rows, current: value.rows)
                rows = value.rows
                var intervals: [(start: Double, end: Double, row: Int)] = []
                for (index, row) in rows.enumerated() {
                    for source in row.canonicalRows {
                        guard source.start.isFinite, source.end.isFinite, source.end > source.start else { continue }
                        intervals.append((start: source.start, end: source.end, row: index))
                    }
                }
                intervals.sort { left, right in
                    if left.start == right.start { return left.row < right.row }
                    return left.start < right.start
                }
                playbackOrder = intervals
                var maximumEnd = -Double.infinity
                playbackMaxEnds = playbackOrder.map { interval in
                    maximumEnd = max(maximumEnd, interval.end)
                    return maximumEnd
                }

            }
            if value.liveRows == nil {
                let authoritativeIDs = value.sourceRowIDs ?? Set(rows.map(\.id))
                if !sourceChanged { removedLiveIDs.formUnion(knownSourceRowIDs.subtracting(authoritativeIDs)) }
                knownSourceRowIDs = authoritativeIDs
            }
            for id in removedLiveIDs { appliedHeights.removeValue(forKey: id) }
            let scale = table.window?.backingScaleFactor ?? 1
            let width = TranscriptTextMeasurement.normalizedTextWidth(
                table.tableColumns.first?.width ?? table.bounds.width, showsSpeakers: parent.showsSpeakers,
                showsSources: parent.showsSources, scale: scale
            )
            let widthChanged = settledWidth != width || settledScale != scale
            rebuildMeasurementKeys(from: value.liveRows != nil && !widthChanged ? selectionBoundary : 0)
            if !removedLiveIDs.isEmpty {
                heights.invalidate(meetingID: parent.meetingID ?? fallbackMeetingID, removing: removedLiveIDs)
            }
            if sourceChanged || heights.isAvailable(to: pageID) { activateMeasurements() }
            generation = value.generation
            appliedExpandedPassageIDs = expandedPassageIDs
            activeRow = nil
            activeRows.removeAll(keepingCapacity: true)
            withoutLayoutAnimation {
                // The initial reload uses current keys. Partial updates also need
                // every row's geometry invalidated when the column changed first.
                settledWidth = width
                settledScale = scale
                if sourceChanged || presentationChanged || liveReset {
                    table.reloadData()
                }
                else {
                    table.beginUpdates()
                    if !update.removed.isEmpty { table.removeRows(at: update.removed, withAnimation: []) }
                    if !update.inserted.isEmpty { table.insertRows(at: update.inserted, withAnimation: []) }
                    table.endUpdates()
                    if widthChanged {
                        table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rows.count))
                    }
                    if !update.changed.isEmpty {
                        table.reloadData(
                            forRowIndexes: update.changed,
                            columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns))
                        table.noteHeightOfRows(withIndexesChanged: update.changed)
                    }
                }
            }
            if !sourceChanged, !navigationChanged, let scroll, let readingID,
                let index = rowIndices[readingID], !(parent.followsLive == true && !liveFollowPaused)
            {
                let y = min(
                    max(0, table.rect(ofRow: index).minY + readingOffset),
                    max(0, table.bounds.height - scroll.contentView.bounds.height))
                scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            observePlayback()
            refreshPlayback()
            scheduleLayout()
            scheduleMeasurements()
            if let selection {
                let index =
                    rows.indices.contains(selectedIndex) && rows[selectedIndex].id == selection
                    ? selectedIndex : rows[selectionBoundary...].firstIndex(where: { $0.id == selection })
                if let index { table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false) }
            }
        }
        private func observePlayback() {
            guard observedPlayback !== parent.playback else { return }
            playbackSubscription = nil
            lastSeekRevision = nil
            observedPlayback = parent.playback
            guard let playback = parent.playback else { return }
            playbackSubscription = playback.progress.$snapshot.sink { [weak self] snapshot in
                guard let self else { return }
                let sought = self.lastSeekRevision.map { $0 != snapshot.seekRevision } ?? false
                self.lastSeekRevision = snapshot.seekRevision
                if snapshot.scrubTime != nil { self.cancelFollow() }
                self.updatePlayback(
                    meetingID: snapshot.meetingID, time: snapshot.displayedTime,
                    follows: snapshot.scrubTime == nil && !sought)
                if sought && !self.needsInitialPosition { self.followActiveRow(force: true) }
            }
        }
        private func refreshPlayback() {
            let snapshot = parent.playback?.progress.snapshot
            updatePlayback(meetingID: snapshot?.meetingID, time: snapshot?.displayedTime ?? 0, follows: false)
        }
        func updatePlayback(meetingID: UUID?, time: Double, follows: Bool = true) {
            var next: Int?
            var nextRows: Set<Int> = []
            if let meetingID, meetingID == parent.meetingID, time.isFinite {
                var low = 0
                var high = playbackOrder.count
                while low < high {
                    let middle = (low + high) / 2
                    if playbackOrder[middle].start <= time {
                        low = middle + 1
                    }
                    else {
                        high = middle
                    }
                }
                // Earlier intervals can outlast later starts, even within the same
                // source. Stop only when every preceding interval has ended.
                while low > 0 && playbackMaxEnds[low - 1] > time {
                    low -= 1
                    let interval = playbackOrder[low]
                    if time < interval.end {
                        nextRows.insert(interval.row)
                        if next == nil { next = interval.row }
                    }
                }
            }
            guard nextRows != activeRows else { return }
            let changedRows = activeRows.symmetricDifference(nextRows)
            activeRows = nextRows
            activeRow = next
            if next == nil { cancelFollow() }
            for row in changedRows {
                if let view = table?.rowView(atRow: row, makeIfNecessary: false) as? TranscriptNativeRowView {
                    view.isPlaybackRow = nextRows.contains(row)
                }
                (table?.view(atColumn: 0, row: row, makeIfNecessary: false) as? TranscriptNativeCell)?.isPlaybackRow =
                    nextRows.contains(row)
            }
            if follows { followActiveRow(force: false) }
        }
        func conceal() {
            finishEdit()
            popover?.close()
        }
        func tearDown() {
            pointerClickTarget = nil
            deferredLiveUpdate = nil
            finishEdit()
            popover?.close()
            cancelFollow()
            layoutWork?.cancel()
            layoutWork = nil
            playbackSubscription = nil
            measurementWork?.cancel()
            measurementWork = nil
            if let clipObserver { NotificationCenter.default.removeObserver(clipObserver) }
            clipObserver = nil
            heights.deactivate(pageID)
        }
        func userScrolled() {
            pointerClickTarget = nil
            navigationAnchorID = nil
            pauseLiveFollow()
            userScrollUntil = ProcessInfo.processInfo.systemUptime + 4
            cancelFollow()
        }
        func scrollerTrackingChanged(_ tracking: Bool) {
            scrollerTracking = tracking
            if !tracking { scheduleMeasurements() }
        }
        func userSelected() {
            navigationAnchorID = nil
            // Keep the row under the pointer stable while AppKit determines
            // whether this interaction is a double click. Audio starts at once.
            pointerFollowUntil = ProcessInfo.processInfo.systemUptime + NSEvent.doubleClickInterval
            cancelFollow()
            guard parent.followsLive != nil else { return }
            pauseLiveFollow()
        }
        private func pauseLiveFollow() {
            guard parent.followsLive != nil else { return }
            liveFollowPaused = true
            parent.pauseLiveFollowing?()
        }
        func cancelFollow(cancelDeferred: Bool = true) {
            followTimer?.invalidate()
            followTimer = nil
            if cancelDeferred {
                pointerFollowWork?.cancel()
                pointerFollowWork = nil
            }
        }
        private func deferPointerFollow(force: Bool) {
            guard pointerFollowWork == nil else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pointerFollowWork = nil
                self.followActiveRow(force: force)
            }
            pointerFollowWork = work
            let delay = max(0.01, pointerFollowUntil - ProcessInfo.processInfo.systemUptime)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
        private func followActiveRow(force: Bool, animated: Bool = true) {
            guard parent.followsLive == nil else { return }
            guard !needsInitialPosition else { return }
            guard ProcessInfo.processInfo.systemUptime >= pointerFollowUntil,
                table?.handlingPointerSelection != true
            else {
                deferPointerFollow(force: force)
                return
            }
            guard editedID == nil, popover?.isShown != true,
                force || ProcessInfo.processInfo.systemUptime >= userScrollUntil,
                let row = activeRow, let table, row < table.numberOfRows,
                let scroll = table.enclosingScrollView
            else { return }
            let clip = scroll.contentView
            let rowTop = table.rect(ofRow: row).minY
            let target = min(
                max(0, rowTop - clip.bounds.height * 0.3), max(0, table.bounds.height - clip.bounds.height))
            guard abs(target - clip.bounds.minY) > (force ? 1 : 40) else { return }
            navigationAnchorID = rows[row].id
            cancelFollow()
            if !animated || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                clip.scroll(to: NSPoint(x: clip.bounds.minX, y: target))
                scroll.reflectScrolledClipView(clip)
                return
            }
            followStart = clip.bounds.minY
            followTarget = target
            followStarted = ProcessInfo.processInfo.systemUptime
            let timer = Timer(
                timeInterval: 1.0 / 120.0, target: self, selector: #selector(advanceFollow), userInfo: nil,
                repeats: true)
            followTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
        @objc private func advanceFollow() {
            guard let scroll = table?.enclosingScrollView else {
                cancelFollow()
                return
            }
            let fraction = min(1, max(0, (ProcessInfo.processInfo.systemUptime - followStarted) / 0.25))
            let eased = 1 - pow(1 - fraction, 3)
            let clip = scroll.contentView
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: followStart + (followTarget - followStart) * eased))
            scroll.reflectScrolledClipView(clip)
            if fraction >= 1 { cancelFollow() }
        }
        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            // Native table styles inset columns. Keys use the actual cell width,
            // not the wider scroll document, so wrapped final lines stay visible.
            guard measurementKeys.indices.contains(row) else { return 28 }
            let estimate =
                duplicateRowIndices[rows[row].id] == nil
                ? appliedHeights[rows[row].id] : duplicateAppliedHeights[row]
            let height = heights.height(for: measurementKeys[row]) ?? estimate ?? 44
            appliedHeights[rows[row].id] = height
            if duplicateRowIndices[rows[row].id] != nil { duplicateAppliedHeights[row] = height }
            return height
        }
        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let identifier = NSUserInterfaceItemIdentifier("transcript-row")
            let view =
                tableView.makeView(withIdentifier: identifier, owner: nil) as? TranscriptNativeRowView
                ?? TranscriptNativeRowView()
            view.identifier = identifier
            view.isPlaybackRow = activeRows.contains(row)
            view.isReviewTarget = rows[row].containsSourceRow(parent.initialRowID)
            return view
        }
        func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) {
            (rowView as? TranscriptNativeRowView)?.isPlaybackRow = activeRows.contains(row)
            (rowView as? TranscriptNativeRowView)?.isReviewTarget = rows[row].containsSourceRow(parent.initialRowID)
        }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let id = NSUserInterfaceItemIdentifier("transcript-cell")
            let cell =
                tableView.makeView(withIdentifier: id, owner: nil) as? TranscriptNativeCell ?? TranscriptNativeCell()
            cell.identifier = id
            let value = rows[row]
            configure(cell, for: value)
            return cell
        }
        func configure(_ cell: TranscriptNativeCell, for value: TranscriptDisplayRow) {
            // A field editor must commit to its captured segment before this
            // reusable cell is rebound to a different row.
            if cell === editedCell && cell.rowID != value.id { finishEdit() }
            cell.configure(colored(value), showsSpeakers: parent.showsSpeakers, showsSources: parent.showsSources)
            cell.isPlaybackRow = activeRows.contains { rows[$0].id == value.id }
            cell.allowsEditing = parent.editable
            cell.body.delegate = self
            cell.play = parent.canPlay ? { [weak self] in self?.parent.play(value.start) } : nil
            cell.editText = { [weak self] in self?.edit(id: value.id) }
            cell.contextMenuEdit = { [weak self, weak cell] event in
                guard let self, let cell else { return nil }
                let point = cell.body.convert(event.locationInWindow, from: nil)
                let target = self.sourceRow(value, cell: cell, point: point)
                return { [weak self] in self?.edit(id: target.id) }
            }
            cell.userInteracted = { [weak self] in self?.userSelected() }
            cell.assignSpeaker =
                parent.editable && value.canAssignPerson
                ? { [weak self, weak cell] in
                    guard let self, let cell else { return }
                    self.showSpeaker(value, cell: cell)
                } : nil
        }
        private func registerSpeakerColors(_ rows: [TranscriptDisplayRow]) {
            for row in rows {
                if let slot = row.speakerColorIndex {
                    speakerColors[row.speakerColorKey ?? row.speakerID?.uuidString ?? row.speaker] = slot
                }
            }
            speakerColors = TranscriptSpeakerPalette.indices(
                for: rows.filter { $0.speakerColorIndex == nil }.map {
                    $0.speakerColorKey ?? $0.speakerID?.uuidString ?? $0.speaker
                }, preserving: speakerColors)
        }
        private func colored(_ row: TranscriptDisplayRow) -> TranscriptDisplayRow {
            var result = row
            if result.speakerColorIndex == nil {
                result.speakerColorIndex =
                    speakerColors[row.speakerColorKey ?? row.speakerID?.uuidString ?? row.speaker]
            }
            return result
        }
        func widthChanged() {
            measurementOrigin = nil
            cancelFollow()
            scheduleLayout()
        }
        private func scheduleLayout() {
            layoutWork?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.settleLayout() }
            layoutWork = work
            DispatchQueue.main.async(execute: work)
        }
        private func withoutLayoutAnimation(_ action: () -> Void) {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                context.allowsImplicitAnimation = false
                action()
            }
        }
        func settleLayout() {
            // Reloading an AppKit table detaches its shared field editor. Live
            // updates are coalesced until the person finishes their edit.
            guard editedID == nil, parent.followsLive == nil || popover?.isShown != true else { return }
            guard let table, let scroll = table.enclosingScrollView,
                scroll.contentView.bounds.width > 1, scroll.contentView.bounds.height > 1
            else { return }
            layoutWork?.cancel()
            layoutWork = nil
            cancelFollow(cancelDeferred: false)
            let visibleRow = table.row(at: NSPoint(x: 0, y: scroll.contentView.bounds.minY))
            let offset = visibleRow >= 0 ? scroll.contentView.bounds.minY - table.rect(ofRow: visibleRow).minY : 0
            withoutLayoutAnimation {
                // Columns can settle to a new width while document bounds stay unchanged.
                let scale = table.window?.backingScaleFactor ?? 1
                let width = TranscriptTextMeasurement.normalizedTextWidth(
                    table.tableColumns.first?.width ?? table.bounds.width, showsSpeakers: parent.showsSpeakers,
                    showsSources: parent.showsSources,
                    scale: scale)
                if settledWidth != width || settledScale != scale {
                    // Invalidate geometry without rebuilding unchanged cells.
                    // The surrounding context disables implicit row animation.
                    rebuildMeasurementKeys(indexesChanged: false)
                    table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rows.count))
                    settledWidth = width
                    settledScale = scale
                }
                if parent.followsLive == true, !liveFollowPaused {
                    needsInitialPosition = false
                    scroll.contentView.scroll(
                        to: NSPoint(
                            x: 0, y: max(0, table.bounds.height - scroll.contentView.bounds.height)))
                }
                else if needsInitialPosition {
                    // Saved rows can arrive after the first layout. Keep an
                    // explicit navigation request pending until its row exists.
                    if let initialRowID = parent.initialRowID,
                        !rows.contains(where: { $0.containsSourceRow(initialRowID) })
                    {
                        return
                    }
                    needsInitialPosition = false
                    if let initialRowID = parent.initialRowID,
                        let row = rows.firstIndex(where: { $0.containsSourceRow(initialRowID) })
                    {
                        let target = min(
                            max(0, table.rect(ofRow: row).minY - scroll.contentView.bounds.height * 0.3),
                            max(0, table.bounds.height - scroll.contentView.bounds.height))
                        navigationAnchorID = initialRowID
                        scroll.contentView.scroll(to: NSPoint(x: 0, y: target))
                        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                        userScrollUntil = ProcessInfo.processInfo.systemUptime + 4
                    }
                    else if let activeRow {
                        navigationAnchorID = rows[activeRow].id
                        followActiveRow(force: true, animated: false)
                    }
                    else {
                        scroll.contentView.scroll(to: .zero)
                    }
                }
                else if rows.indices.contains(visibleRow) {
                    let target = max(
                        0,
                        min(
                            table.rect(ofRow: visibleRow).minY + offset,
                            table.bounds.height - scroll.contentView.bounds.height))
                    scroll.contentView.scroll(to: NSPoint(x: 0, y: target))
                }
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            scheduleMeasurements()
        }
        private func rebuildMeasurementKeys(from boundary: Int = 0, indexesChanged: Bool = true) {
            guard let table else {
                measurementKeys = []
                return
            }
            let width = TranscriptTextMeasurement.normalizedTextWidth(
                table.tableColumns.first?.width ?? table.bounds.width, showsSpeakers: parent.showsSpeakers,
                showsSources: parent.showsSources,
                scale: table.window?.backingScaleFactor ?? 1)
            let boundary = min(boundary, rows.count, measurementKeys.count)
            if indexesChanged {
                duplicateAppliedHeights = duplicateAppliedHeights.filter { $0.key < boundary }
            }
            if boundary == 0 && indexesChanged {
                rowIndices.removeAll(keepingCapacity: true)
                duplicateRowIndices.removeAll(keepingCapacity: true)
            }
            measurementKeys.replaceSubrange(
                boundary...,
                with: rows[boundary...].enumerated().map {
                    let index = boundary + $0.offset
                    let row = $0.element
                    if indexesChanged {
                        for source in row.constituents.dropFirst() { rowIndices[source.id] = index }
                        if rowIndices[row.id] == nil {
                            rowIndices[row.id] = index
                        }
                        else {
                            duplicateRowIndices[row.id, default: []].append(index)
                        }
                    }
                    return TranscriptMeasurementKey(
                        meetingID: parent.meetingID ?? fallbackMeetingID, rowID: row.id,
                        textRevision: row.textRevision, effectiveWidth: width, typographyVersion: 1,
                        layoutVersion: (parent.showsSpeakers ? 2 : 1) + (parent.showsSources ? 2 : 0))
                })
        }
        private func activateMeasurements() {
            heights.activate(pageID, retry: { [weak self] in self?.scheduleMeasurements() }) {
                // Coalesce pending worker notifications through the next measurement request.
                // The request reads current keys, so obsolete widths never publish.
                [weak self] _ in self?.scheduleMeasurements()
            }
        }
        private func scheduleMeasurements() {
            guard let clip = table?.enclosingScrollView?.contentView else { return }
            if clipObserver == nil {
                clip.postsBoundsChangedNotifications = true
                clipObserver = NotificationCenter.default.addObserver(
                    forName: NSView.boundsDidChangeNotification, object: clip, queue: .main
                ) { [weak self] _ in MainActor.assumeIsolated { self?.scheduleMeasurements() } }
            }
            guard measurementWork == nil else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.measurementWork = nil
                self.requestVisibleMeasurements()
            }
            measurementWork = work
            DispatchQueue.main.async(execute: work)
        }
        func requestVisibleMeasurements() {
            guard heights.isAvailable(to: pageID) else { return }
            activateMeasurements()
            guard let table, !rows.isEmpty, measurementKeys.count == rows.count else { return }
            let origin = table.visibleRect.minY
            if let measurementOrigin, abs(origin - measurementOrigin) > 1 {
                measurementForward = origin > measurementOrigin
            }
            var visible = table.rows(in: table.visibleRect)
            guard visible.location != NSNotFound else { return }
            var order = measurementOrder(in: table)
            publishMeasurements(Set(order.map { measurementKeys[$0] }))
            visible = table.rows(in: table.visibleRect)
            guard visible.location != NSNotFound else { return }
            let start = min(rows.count, visible.location)
            let end = min(rows.count, start + max(1, visible.length))
            order = measurementOrder(in: table)
            // Anchoring during publication is not a change in scroll direction.
            measurementOrigin = table.visibleRect.minY
            if let anchor = navigationAnchorID, let index = rowIndices[anchor], (start..<end).contains(index),
                editedID == nil, !scrollerTracking, parent.followsLive == nil || popover?.isShown != true,
                (start..<end).allSatisfy({ row in
                    guard let height = heights.height(for: measurementKeys[row]) else { return false }
                    return height
                        == (duplicateRowIndices[rows[row].id] == nil
                            ? appliedHeights[rows[row].id] : duplicateAppliedHeights[row])
                })
            {
                navigationAnchorID = nil
            }
            heights.request(
                order.map { TranscriptMeasurementInput(key: measurementKeys[$0], text: rows[$0].text) },
                owner: pageID)
        }
        private func measurementOrder(in table: NSTableView) -> [Int] {
            let viewport = table.visibleRect
            let before: CGFloat = measurementForward ? 1 : 2
            let expanded = NSRect(
                x: viewport.minX, y: max(0, viewport.minY - viewport.height * before),
                width: viewport.width,
                height: viewport.height * (measurementForward ? 3 : 2)
                    + min(viewport.minY, viewport.height * before))
            return TranscriptMeasurementViewport.order(
                visible: table.rows(in: viewport), nearby: table.rows(in: expanded),
                rowCount: rows.count, forward: measurementForward)
        }
        private func publishMeasurements(_ keys: Set<TranscriptMeasurementKey>) {
            guard let table, let scroll = table.enclosingScrollView, editedID == nil, !scrollerTracking,
                parent.followsLive == nil || popover?.isShown != true
            else { return }
            // The current key includes meeting, revision, width, and typography.
            var changed = IndexSet()
            for key in keys {
                let indices = rowIndices[key.rowID].map { [$0] } ?? []
                for index in indices + (duplicateRowIndices[key.rowID] ?? []) {
                    let applied =
                        duplicateRowIndices[key.rowID] == nil
                        ? appliedHeights[key.rowID] : duplicateAppliedHeights[index]
                    guard measurementKeys[index] == key, let height = heights.height(for: key), height != applied
                    else { continue }
                    changed.insert(index)
                }
            }
            guard !changed.isEmpty else { return }
            let signposter = TranscriptLayoutMetrics.signposter
            let state = signposter.beginInterval("Transcript height publication", id: signposter.makeSignpostID())
            defer { signposter.endInterval("Transcript height publication", state) }
            let first = table.row(at: NSPoint(x: 0, y: scroll.contentView.bounds.minY))
            let wasFollowing = followTimer != nil
            let visible = table.rows(in: table.visibleRect)
            var navigationRow = navigationAnchorID.flatMap { rowIndices[$0] }
            if let row = navigationRow, !wasFollowing,
                visible.location == NSNotFound || !NSLocationInRange(row, visible)
            {
                navigationAnchorID = nil
                navigationRow = nil
            }
            let anchorIndex = navigationRow ?? first
            let anchor = rows.indices.contains(anchorIndex) ? rows[anchorIndex].id : nil
            let offset = anchorIndex >= 0 ? scroll.contentView.bounds.minY - table.rect(ofRow: anchorIndex).minY : 0
            cancelFollow(cancelDeferred: false)
            withoutLayoutAnimation {
                table.noteHeightOfRows(withIndexesChanged: changed)
                for index in changed {
                    let height = heights.height(for: measurementKeys[index])
                    appliedHeights[rows[index].id] = height
                    if duplicateRowIndices[rows[index].id] != nil { duplicateAppliedHeights[index] = height }
                }
                if parent.followsLive == true, !liveFollowPaused {
                    scroll.contentView.scroll(
                        to: NSPoint(x: 0, y: max(0, table.bounds.height - scroll.contentView.bounds.height)))
                }
                else if let anchor, let index = rowIndices[anchor] {
                    let y = min(
                        max(0, table.rect(ofRow: index).minY + offset),
                        max(0, table.bounds.height - scroll.contentView.bounds.height))
                    scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
                }
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            // Finish an interrupted seek using corrected geometry. Replaying the
            // old animation target can otherwise strand a paused seek offscreen.
            if wasFollowing {
                navigationAnchorID = activeRow.map { rows[$0].id }
                followActiveRow(force: true, animated: false)
            }
            scheduleMeasurements()
        }
        private func clickedSourceRow(_ row: TranscriptDisplayRow, table: NSTableView, row index: Int)
            -> TranscriptDisplayRow
        {
            guard !row.constituents.isEmpty, let event = NSApp.currentEvent,
                let cell = table.view(atColumn: 0, row: index, makeIfNecessary: false) as? TranscriptNativeCell
            else { return row.canonicalRows[0] }
            let point = cell.body.convert(event.locationInWindow, from: nil)
            return sourceRow(row, cell: cell, point: point)
        }
        private func sourceRow(_ row: TranscriptDisplayRow, cell: TranscriptNativeCell, point: NSPoint)
            -> TranscriptDisplayRow
        {
            guard !row.constituents.isEmpty, cell.body.bounds.contains(point) else { return row.canonicalRows[0] }
            let storage = NSTextStorage(
                string: row.text, attributes: [.font: cell.body.font ?? NSFont.systemFont(ofSize: 13)])
            let layout = NSLayoutManager()
            let container = NSTextContainer(size: cell.body.bounds.size)
            container.lineFragmentPadding = 0
            storage.addLayoutManager(layout)
            layout.addTextContainer(container)
            let glyph = layout.glyphIndex(for: point, in: container)
            guard glyph < layout.numberOfGlyphs else { return row.canonicalRows.last! }
            let offset = layout.characterIndexForGlyph(at: glyph)
            return row.sourceRow(atUTF16: offset)
        }

        @objc func clicked(_ sender: NSTableView) {
            guard rows.indices.contains(sender.clickedRow) else { return }
            userSelected()
            let value = rows[sender.clickedRow]
            let target = clickedSourceRow(value, table: sender, row: sender.clickedRow)
            let cell = sender.view(atColumn: 0, row: sender.clickedRow, makeIfNecessary: false) as? TranscriptNativeCell
            let assigning =
                cell.map { cell in
                    let point = NSApp.currentEvent.map { cell.convert($0.locationInWindow, from: nil) } ?? .zero
                    return parent.showsSpeakers && cell.badge.frame.contains(point)
                } ?? false
            pointerClickTarget = PointerClickTarget(
                displayedID: value.id, sourceID: target.id, assigning: assigning, expires: pointerFollowUntil)
            if parent.canPlay { parent.play(target.start) }
        }
        @objc func doubleClicked(_ sender: NSTableView) {
            let captured = pointerClickTarget.flatMap {
                (NSApp.currentEvent?.clickCount ?? 0) >= 2 || ProcessInfo.processInfo.systemUptime <= $0.expires
                    ? $0 : nil
            }
            pointerClickTarget = nil
            let row: Int
            if let captured {
                guard let capturedRow = rows.firstIndex(where: { $0.id == captured.displayedID }),
                    rows[capturedRow].containsSourceRow(captured.sourceID)
                else { return }
                row = capturedRow
            }
            else {
                row = sender.clickedRow
            }
            guard rows.indices.contains(row),
                let cell = (table ?? sender).view(atColumn: 0, row: row, makeIfNecessary: true) as? TranscriptNativeCell
            else { return }
            let point = NSApp.currentEvent.map { cell.convert($0.locationInWindow, from: nil) } ?? .zero
            let value = rows[row]
            let assigning = captured?.assigning ?? (parent.showsSpeakers && cell.badge.frame.contains(point))
            let sourceID = captured?.sourceID ?? clickedSourceRow(value, table: sender, row: row).id
            // NSTableView finishes its mouse tracking after this action returns.
            // Activate the editor after that phase so the table cannot reclaim it.
            DispatchQueue.main.async { [weak self, weak cell] in
                guard let self, let cell, cell.rowID == value.id else { return }
                if assigning {
                    self.showSpeaker(value, cell: cell)
                }
                else {
                    self.edit(id: sourceID)
                }
            }
        }
        func showSpeaker(
            _ row: TranscriptDisplayRow, cell: TranscriptNativeCell, context: TranscriptSpeakerPickerContext? = nil
        ) {
            guard parent.editable else { return }
            let context = context ?? TranscriptSpeakerPickerContext(displayedRow: row)
            if !row.constituents.isEmpty {
                let speakerRowID = row.speakerSourceRowID ?? row.id
                expand(row)
                DispatchQueue.main.async { [weak self] in
                    guard let self, let index = self.rows.firstIndex(where: { $0.id == speakerRowID }),
                        let cell = self.table?.view(atColumn: 0, row: index, makeIfNecessary: true)
                            as? TranscriptNativeCell
                    else { return }
                    self.showSpeaker(self.rows[index], cell: cell, context: context)
                }
                return
            }
            // A queued activation can arrive after the tab was hidden.
            guard parent.editable, row.canAssignPerson, let speakerID = row.speakerID,
                !cell.isHiddenOrHasHiddenAncestor
            else { return }
            pauseLiveFollow()
            finishEdit()
            cancelFollow()
            popover?.close()
            let popover = NSPopover()
            popover.behavior = .transient
            popover.delegate = self
            popover.contentViewController = NSHostingController(
                rootView: parent.speakerPicker(context, speakerID) { [weak popover] in popover?.close() })
            self.popover = popover
            popover.show(relativeTo: cell.badge.bounds, of: cell.badge, preferredEdge: .maxY)
        }
        func popoverDidClose(_ notification: Notification) {
            applyDeferredLiveUpdate()
            scheduleLayout()
        }
        private func expand(_ row: TranscriptDisplayRow) {
            expandedPassageIDs.formUnion(row.constituents.map(\.id))
            update(parent)
        }
        func edit(id: UUID) {
            guard let index = rows.firstIndex(where: { $0.containsSourceRow(id) }) else { return }
            if !rows[index].constituents.isEmpty {
                expand(rows[index])
                DispatchQueue.main.async { [weak self] in self?.edit(id: id) }
                return
            }
            edit(row: index)
        }
        func edit(row: Int) {
            guard parent.editable, rows.indices.contains(row), let table else { return }
            if !rows[row].constituents.isEmpty {
                edit(id: rows[row].id)
                return
            }
            finishEdit()
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            table.scrollRowToVisible(row)
            guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) as? TranscriptNativeCell else {
                return
            }
            let value = rows[row]
            beginEdit(cell, value: value)
        }
        func beginEdit(_ cell: TranscriptNativeCell, value: TranscriptDisplayRow) {
            // A queued activation can arrive after the tab was hidden.
            guard !cell.isHiddenOrHasHiddenAncestor else { return }
            navigationAnchorID = nil
            pauseLiveFollow()
            cancelFollow()
            finishEdit()
            editedID = value.id
            editedCell = cell
            let save = parent.save
            let capturedSave = parent.captureSave?(value.id)
            editSession.begin(text: value.text) { text in
                if let capturedSave {
                    capturedSave(text)
                }
                else {
                    save(value.id, text)
                }
            }
            cell.body.isEditable = true
            cell.body.isSelectable = true
            cell.body.stringValue = editSession.draft
            cell.body.selectText(nil)
        }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField, field === editedCell?.body else { return }
            editSession.draft = (field.currentEditor() as? NSTextView)?.string ?? field.stringValue
        }
        func controlTextDidEndEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTextField, field === editedCell?.body else { return }
            finishEdit()
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                finishEdit(cancel: true)
                table?.window?.makeFirstResponder(table)
                return true
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                finishEdit()
                table?.window?.makeFirstResponder(table)
                return true
            }
            return false
        }
        func finishEdit(cancel: Bool = false) {
            guard editedID != nil else { return }
            let cell = editedCell
            if let cell, cell.rowID == editedID {
                editSession.draft = (cell.body.currentEditor() as? NSTextView)?.string ?? cell.body.stringValue
            }
            editedID = nil
            editedCell = nil
            cell?.body.isEditable = false
            cell?.body.isSelectable = false
            editSession.finish(cancel: cancel)
            if cancel, let id = cell?.rowID, let row = rows.first(where: { $0.id == id }) {
                cell?.configure(colored(row), showsSpeakers: parent.showsSpeakers, showsSources: parent.showsSources)
            }
            applyDeferredLiveUpdate()
            scheduleLayout()
        }
        private func applyDeferredLiveUpdate() {
            if deferredLiveUpdate != nil {
                DispatchQueue.main.async { [weak self] in
                    guard let self, let pending = self.deferredLiveUpdate else { return }
                    self.deferredLiveUpdate = nil
                    self.update(pending)
                }
            }
        }
    }
}

@MainActor final class TranscriptNativeScrollView: MeetingContentScrollView {
    var willScroll: (() -> Void)?
    var trackingChanged: ((Bool) -> Void)?
    var viewportChanged: (() -> Void)?
    private var previousViewportSize = NSSize.zero
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        observeLiveScrolling()
    }
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        observeLiveScrolling()
    }
    deinit { NotificationCenter.default.removeObserver(self) }
    private func observeLiveScrolling() {
        // Keep AppKit's scroller drawing intact; its notifications also cover thumb dragging.
        let center = NotificationCenter.default
        center.addObserver(
            self, selector: #selector(liveScrollStarted), name: NSScrollView.willStartLiveScrollNotification,
            object: self)
        center.addObserver(
            self, selector: #selector(liveScrollChanged), name: NSScrollView.didLiveScrollNotification, object: self)
        center.addObserver(
            self, selector: #selector(liveScrollEnded), name: NSScrollView.didEndLiveScrollNotification, object: self)
    }
    @objc private func liveScrollStarted(_ notification: Notification) {
        trackingChanged?(true)
        willScroll?()
    }
    @objc private func liveScrollChanged(_ notification: Notification) { willScroll?() }
    @objc private func liveScrollEnded(_ notification: Notification) {
        willScroll?()
        trackingChanged?(false)
    }
    override func layout() {
        super.layout()
        let size = contentView.bounds.size
        guard size != previousViewportSize else { return }
        previousViewportSize = size
        viewportChanged?()
    }
    override func scrollWheel(with event: NSEvent) {
        willScroll?()
        super.scrollWheel(with: event)
    }
}

@MainActor class TranscriptNativeTable: NSTableView {
    var widthChanged: (() -> Void)?
    var editSelected: (() -> Void)?
    var userInteracted: (() -> Void)?
    private var lastWidth: CGFloat = 0
    private(set) var hoverEnabled = false
    private var hoverWork: DispatchWorkItem?
    private var hoverDeadline: TimeInterval = 0
    private(set) var keyboardSelection = false
    private(set) var handlingPointerSelection = false

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            keyboardSelection = !handlingPointerSelection
            redrawVisibleRows()
        }
        return accepted
    }
    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted {
            keyboardSelection = false
            redrawVisibleRows()
        }
        return accepted
    }
    func delayHover() {
        hoverDeadline = ProcessInfo.processInfo.systemUptime + 0.15
        if hoverEnabled {
            hoverEnabled = false
            redrawVisibleRows()
        }
        // Wheel and momentum events only extend a deadline. Do not invalidate
        // every visible row or allocate another work item for each event.
        guard hoverWork == nil else { return }
        scheduleHoverCheck(after: 0.15)
    }
    private func scheduleHoverCheck(after delay: TimeInterval) {
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.hoverWork = nil
            let remaining = self.hoverDeadline - ProcessInfo.processInfo.systemUptime
            if remaining > 0 {
                self.scheduleHoverCheck(after: remaining)
            }
            else {
                self.hoverEnabled = true
                self.redrawVisibleRows()
            }
        }
        hoverWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
    func redrawVisibleRows() {
        enumerateAvailableRowViews { row, _ in row.needsDisplay = true }
    }
    override func layout() {
        super.layout()
        let width = tableColumns.first?.width ?? bounds.width
        guard width > 0, width != lastWidth else { return }
        lastWidth = width
        DispatchQueue.main.async { [weak self] in self?.widthChanged?() }
    }
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        widthChanged?()
    }
    override func keyDown(with event: NSEvent) {
        userInteracted?()
        keyboardSelection = true
        if event.keyCode == 36 {
            editSelected?()
        }
        else {
            super.keyDown(with: event)
        }
        redrawVisibleRows()
    }
    override func mouseDown(with event: NSEvent) {
        userInteracted?()
        keyboardSelection = false
        handlingPointerSelection = true
        defer {
            handlingPointerSelection = false
            redrawVisibleRows()
        }
        super.mouseDown(with: event)
    }
}

@MainActor final class TranscriptNativeRowView: NSTableRowView {
    var isReviewTarget = false {
        didSet { if oldValue != isReviewTarget { needsDisplay = true } }
    }
    var isPlaybackRow = false {
        didSet { if oldValue != isPlaybackRow { updatePlaybackFill(animated: true) } }
    }
    private let playbackFill = CAShapeLayer()
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        playbackFill.fillColor = NSColor.clear.cgColor
        layer?.insertSublayer(playbackFill, at: 0)
    }
    required init?(coder: NSCoder) { nil }
    override func layout() {
        super.layout()
        playbackFill.frame = bounds
        playbackFill.path = CGPath(
            roundedRect: bounds.insetBy(dx: 1, dy: 1), cornerWidth: 5, cornerHeight: 5, transform: nil)
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updatePlaybackFill(animated: false)
    }
    private func updatePlaybackFill(animated: Bool) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let target = NSColor.controlAccentColor.withAlphaComponent(isPlaybackRow ? 0.12 : 0).cgColor
            let previous = playbackFill.presentation()?.fillColor ?? playbackFill.fillColor
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playbackFill.fillColor = target
            CATransaction.commit()
            if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                let animation = CABasicAnimation(keyPath: "fillColor")
                animation.fromValue = previous
                animation.toValue = target
                animation.duration = 0.18
                playbackFill.add(animation, forKey: "playbackFill")
            }
        }
        needsDisplay = true
    }
    private var tracking: NSTrackingArea?
    private var table: TranscriptNativeTable? {
        var view = superview
        while let current = view {
            if let table = current as? TranscriptNativeTable { return table }
            view = current.superview
        }
        return nil
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let tracking = NSTrackingArea(
            rect: .zero, options: [.activeInKeyWindow, .mouseEnteredAndExited, .inVisibleRect], owner: self)
        addTrackingArea(tracking)
        self.tracking = tracking
    }
    override func mouseEntered(with event: NSEvent) {
        table?.delayHover()
    }
    override func mouseExited(with event: NSEvent) {
        needsDisplay = true
    }
    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        if isSelected, let table, table.keyboardSelection, window?.firstResponder === table {
            let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 5, yRadius: 5)
            NSColor.unemphasizedSelectedContentBackgroundColor.setFill()
            outline.fill()
            NSColor.keyboardFocusIndicatorColor.setStroke()
            outline.lineWidth = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 2 : 1
            outline.stroke()
        }
        if isReviewTarget {
            NSColor.controlAccentColor.withAlphaComponent(0.7).setStroke()
            let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 5, yRadius: 5)
            outline.lineWidth = 1
            outline.stroke()
        }
        let pointerInside =
            window.map { bounds.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil)) } ?? false
        let highlight = table?.hoverEnabled == true && pointerInside
        guard highlight && !isPlaybackRow else { return }
        NSColor.labelColor.withAlphaComponent(0.065).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 5, yRadius: 5).fill()
    }
}

/// Identity hues stay independent of the quieter fill levels used by each kind of label.
enum IdentityLabelRole: CaseIterable, Sendable {
    case person, source, tag, context

    var fillOpacity: CGFloat {
        switch self {
        case .person: return 0.12
        case .source: return 0.07
        case .tag: return 0.09
        case .context: return 0.06
        }
    }
}

/// Resolve semantic colors during drawing, after reused cells join their window.
enum TranscriptSpeakerPalette {
    static func displayKey(personID: UUID?, track: String, label: String) -> String {
        if let personID { return personID.uuidString }
        let source = track.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalized: String
        switch source {
        case "mic", "microphone": normalized = "microphone"
        case "sys", "system", "system audio": normalized = "system"
        default: normalized = source
        }
        return "\(normalized):\(SpeakerLabelPresentation.display(label))"
    }

    static func displayKey(for segment: TranscriptSegment, speaker: MeetingSpeaker?) -> String {
        displayKey(
            personID: segment.allowsPersonAssociation(from: speaker) ? speaker?.personID : nil,
            track: speaker?.track ?? segment.source?.rawValue ?? "", label: segment.speaker)
    }

    static func index(for key: String) -> Int {
        let hash = key.utf8.reduce(UInt64(14_695_981_039_346_656_037)) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
        return Int(hash % 1_000_003)
    }
    static func indices(for keys: [String], preserving previous: [String: Int] = [:]) -> [String: Int] {
        var result = previous
        // Derive each slot independently so reopening a subset or adding another
        // speaker cannot change an existing identity's color.
        for key in keys where result[key] == nil { result[key] = index(for: key) }
        return result
    }

    static func fill(for tint: NSColor, role: IdentityLabelRole = .person) -> NSColor {
        tint.withAlphaComponent(role.fillOpacity)
    }

    static func outline(for tint: NSColor, tentative: Bool = false, increasedContrast: Bool) -> NSColor {
        foreground(for: tint).withAlphaComponent(increasedContrast || tentative ? 0.8 : 0.4)
    }

    static func foreground(for tint: NSColor, role: IdentityLabelRole = .person) -> NSColor {
        NSColor(name: nil) { appearance in
            var resolved = NSColor.labelColor
            appearance.performAsCurrentDrawingAppearance {
                let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                guard let source = tint.usingColorSpace(.sRGB) else { return }
                let channels = [source.redComponent, source.greenComponent, source.blueComponent]
                func luminance(_ components: [CGFloat]) -> CGFloat {
                    let linear = components.map { value in
                        value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
                    }
                    return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
                }
                let backgrounds = [
                    NSColor.windowBackgroundColor, .textBackgroundColor, .unemphasizedSelectedContentBackgroundColor,
                ].compactMap { base -> CGFloat? in
                    guard let base = base.usingColorSpace(.sRGB) else { return nil }
                    return luminance(
                        zip(channels, [base.redComponent, base.greenComponent, base.blueComponent])
                            .map { $0 * role.fillOpacity + $1 * (1 - role.fillOpacity) })
                }
                // Preserve the identity hue while adjusting its text contrast against
                // the translucent badge, including a selected transcript row.
                for step in 9...20 {
                    let fraction = CGFloat(step) / 20
                    let components = channels.map { $0 * (1 - fraction) + (isDark ? fraction : 0) }
                    let foreground = luminance(components)
                    resolved = NSColor(
                        srgbRed: components[0], green: components[1], blue: components[2], alpha: 1)
                    if backgrounds.allSatisfy({
                        (max(foreground, $0) + 0.05) / (min(foreground, $0) + 0.05) >= 4.5
                    }) {
                        break
                    }
                }
            }
            return resolved
        }
    }
    static func color(for key: String, index: Int? = nil) -> NSColor {
        let slot = max(0, index ?? self.index(for: key))
        let semantic: [NSColor] = [
            .systemTeal, .systemPink, .systemPurple, .systemOrange, .systemBlue, .systemGreen, .systemIndigo,
            .systemBrown,
        ]
        if slot < semantic.count { return semantic[slot] }
        let hue = (Double(slot - semantic.count + 1) * 0.618033988749895).truncatingRemainder(dividingBy: 1)
        return NSColor(calibratedHue: hue, saturation: 0.68, brightness: 0.78, alpha: 1)
    }
}

@MainActor final class TranscriptSpeakerBadge: NSView {
    var tint: NSColor = .secondaryLabelColor { didSet { needsDisplay = true } }
    var role: IdentityLabelRole = .person { didSet { needsDisplay = true } }
    var unresolved = false { didSet { needsDisplay = true } }
    var outlined = false { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75), xRadius: 9, yRadius: 9)
        TranscriptSpeakerPalette.fill(for: tint, role: role).setFill()
        path.fill()
        if unresolved || outlined {
            TranscriptSpeakerPalette.outline(
                for: tint, tentative: unresolved,
                increasedContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            ).setStroke()
            path.lineWidth = 1
            path.lineCapStyle = .round
            if unresolved { path.setLineDash([1, 3], count: 2, phase: 0) }
            path.stroke()
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

@MainActor final class TranscriptNativeCell: NSTableCellView {
    let time = NSTextField(labelWithString: "")
    let sourceBadge = TranscriptSpeakerBadge()
    let sourceIcon = NSImageView()
    let badge = TranscriptSpeakerBadge()
    let speaker = NSTextField(wrappingLabelWithString: "")
    let body = NSTextField()
    var rowID: UUID?
    var editText: (() -> Void)?
    /// Resolve the canonical target while the original right-click event is available.
    var contextMenuEdit: ((NSEvent) -> (() -> Void)?)? {
        didSet { menuEditAction = nil }
    }
    private var menuEditAction: (() -> Void)?
    var assignSpeaker: (() -> Void)? {
        didSet {
            speaker.setAccessibilityCustomActions(
                assignSpeaker == nil
                    ? []
                    : [
                        NSAccessibilityCustomAction(
                            name: "Assign Person", target: self, selector: #selector(accessibilityAssign))
                    ])
        }
    }
    var play: (() -> Void)? {
        didSet { updatePlaybackAccessibility() }
    }
    var allowsEditing = false
    var userInteracted: (() -> Void)?
    private var showsSpeakers = false
    private var showsSources = false
    private var speakerHeight: CGFloat = 20
    private var speakerWidth: CGFloat = 100
    var isPlaybackRow = false {
        didSet {
            time.textColor = isPlaybackRow ? .controlAccentColor : .secondaryLabelColor
            body.textColor = .labelColor
        }
    }
    override var isFlipped: Bool { true }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        time.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        time.textColor = .secondaryLabelColor
        time.alignment = .right
        speaker.font = .systemFont(ofSize: 11, weight: .medium)
        speaker.maximumNumberOfLines = 1
        speaker.lineBreakMode = .byTruncatingTail
        speaker.textColor = .secondaryLabelColor
        body.font = .systemFont(ofSize: 13)
        body.isBordered = false
        body.drawsBackground = false
        body.isEditable = false
        body.isSelectable = false
        body.cell?.wraps = true
        body.cell?.isScrollable = false
        body.maximumNumberOfLines = 0
        body.lineBreakMode = .byWordWrapping
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 4
        addSubview(sourceBadge)
        sourceBadge.addSubview(sourceIcon)
        addSubview(time)
        addSubview(badge)
        badge.addSubview(speaker)
        addSubview(body)
        body.setAccessibilityCustomActions([
            NSAccessibilityCustomAction(name: "Edit Transcript", target: self, selector: #selector(accessibilityEdit))
        ])
    }
    required init?(coder: NSCoder) { nil }
    func configure(_ row: TranscriptDisplayRow, showsSpeakers: Bool, showsSources: Bool = false) {
        rowID = row.id
        self.showsSpeakers = showsSpeakers
        self.showsSources = showsSources
        sourceBadge.isHidden = !showsSources || row.source == nil
        if let source = row.source {
            sourceBadge.role = .source
            sourceBadge.tint = TranscriptSpeakerPalette.color(
                for: TranscriptSpeakerPalette.displayKey(
                    personID: nil, track: source.rawValue, label: source == .microphone ? "mic" : "sys"))
            sourceIcon.image = NSImage(
                systemSymbolName: source == .microphone ? "mic.fill" : "speaker.wave.2.fill",
                accessibilityDescription: source.title)
            sourceIcon.contentTintColor = TranscriptSpeakerPalette.foreground(for: sourceBadge.tint, role: .source)
            sourceIcon.setAccessibilityLabel(source.title)
            sourceBadge.toolTip = source.title
        }
        time.stringValue = TranscriptRow<Text>.timestamp(row.start)
        updatePlaybackAccessibility()
        speaker.stringValue = row.speaker
        speaker.lineBreakMode = .byTruncatingTail
        let speakerHelp = [row.speakerAssignmentHelp, row.accessibilityHelp].compactMap { $0 }.joined(separator: " ")
        speaker.toolTip = speakerHelp.isEmpty ? nil : "\(row.speaker). \(speakerHelp)"
        speaker.setAccessibilityLabel(row.speaker)
        speaker.setAccessibilityValue(row.hasTentativePerson ? "Tentative match" : nil)
        speaker.setAccessibilityHelp(speakerHelp.isEmpty ? nil : speakerHelp)
        badge.toolTip = speaker.toolTip
        speakerHeight = 20
        speakerWidth = min(
            100, ceil((row.speaker as NSString).size(withAttributes: [.font: speaker.font!]).width) + 16)
        let colorKey =
            row.personID?.uuidString ?? row.speakerColorKey
            ?? TranscriptSpeakerPalette.displayKey(personID: nil, track: row.source?.rawValue ?? "", label: row.speaker)
        badge.tint = TranscriptSpeakerPalette.color(for: colorKey)
        badge.role = row.canAssignPerson || row.personID != nil ? .person : .source
        badge.outlined = row.canAssignPerson && row.personID != nil
        badge.unresolved = TranscriptSpeakerAssignmentExplanation.hasDottedOutline(for: row)
        speaker.textColor = TranscriptSpeakerPalette.foreground(for: badge.tint, role: badge.role)
        if !body.isEditable {
            let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13)]
            let text = NSMutableAttributedString(string: row.text, attributes: attributes)
            if row.isProvisional {
                for range in row.provisionalTextRanges ?? [NSRange(location: 0, length: text.length)]
                where range.location >= 0 && range.length > 0
                    && range.location <= text.length && range.length <= text.length - range.location
                {
                    text.addAttributes(
                        [
                            .underlineStyle: NSUnderlineStyle.single.rawValue,
                            .underlineColor: NSColor.tertiaryLabelColor,
                        ], range: range)
                }
            }
            if row.isProvisional {
                for (index, range) in row.recentWordRanges.enumerated()
                where range.location >= 0 && range.length > 0
                    && range.location <= text.length && range.length <= text.length - range.location
                {
                    text.addAttribute(
                        .foregroundColor,
                        value: index == row.recentWordRanges.count - 1
                            ? NSColor(Color.red) : TranscriptLiveWordColor.trailing, range: range)
                }
            }
            body.attributedStringValue = text
            body.setAccessibilityHelp(row.accessibilityHelp ?? (row.isProvisional ? "Transcription may change." : nil))
            body.toolTip = row.accessibilityHelp
        }
        badge.isHidden = !showsSpeakers || row.speaker.isEmpty
        badge.needsDisplay = true
        needsLayout = true
    }
    override func layout() {
        super.layout()
        time.frame = NSRect(x: 4, y: 5, width: 68, height: 20)
        badge.frame = NSRect(
            x: 84, y: 4, width: speakerWidth, height: min(bounds.height - 8, max(20, speakerHeight)))
        speaker.frame = badge.bounds.insetBy(dx: 6, dy: 2)
        sourceBadge.frame = NSRect(x: showsSpeakers ? 196 : 84, y: 4, width: 24, height: 20)
        sourceIcon.frame = sourceBadge.bounds.insetBy(dx: 4, dy: 3)
        let left: CGFloat = (showsSpeakers ? 196 : 84) + (showsSources ? 32 : 0)
        let width = TranscriptTextMeasurement.normalizedTextWidth(
            bounds.width, showsSpeakers: showsSpeakers, showsSources: showsSources,
            scale: window?.backingScaleFactor ?? 1)
        body.frame = NSRect(x: left, y: 4, width: width, height: max(20, bounds.height - 8))
    }
    private func updatePlaybackAccessibility() {
        time.setAccessibilityLabel(play == nil ? time.stringValue : "Play from \(time.stringValue)")
        time.setAccessibilityCustomActions(
            play == nil
                ? []
                : [
                    NSAccessibilityCustomAction(name: "Play", target: self, selector: #selector(accessibilityPlay))
                ])
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard bounds.contains(point) else { return nil }
        if body.isEditable, body.frame.contains(point) { return super.hitTest(point) }
        return self
    }
    override func mouseDown(with event: NSEvent) { enclosingTable?.mouseDown(with: event) }
    override func menu(for event: NSEvent) -> NSMenu? {
        userInteracted?()
        let menu = NSMenu()
        let copy = NSMenuItem(title: "Copy Text", action: #selector(copyText), keyEquivalent: "")
        copy.target = self
        menu.addItem(copy)
        if allowsEditing {
            menuEditAction = contextMenuEdit?(event) ?? editText
            let edit = NSMenuItem(title: "Edit Transcript", action: #selector(editFromMenu), keyEquivalent: "")
            edit.target = self
            menu.addItem(edit)
            if showsSpeakers && assignSpeaker != nil {
                let assign = NSMenuItem(
                    title: "Assign Person", action: #selector(accessibilityAssign), keyEquivalent: "")
                assign.target = self
                menu.addItem(assign)
            }
        }
        return menu
    }
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        badge.needsDisplay = true
    }
    @objc private func copyText() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(body.stringValue, forType: .string)
    }
    private var enclosingTable: NSTableView? {
        var view = superview
        while let current = view {
            if let table = current as? NSTableView { return table }
            view = current.superview
        }
        return nil
    }
    @objc private func editFromMenu() {
        let action = menuEditAction
        menuEditAction = nil
        action?()
    }
    @objc private func accessibilityEdit() -> Bool {
        editText?()
        return true
    }
    @objc private func accessibilityPlay() -> Bool {
        play?()
        return play != nil
    }
    @objc private func accessibilityAssign() -> Bool {
        assignSpeaker?()
        return assignSpeaker != nil
    }
}

/// Preserve the original live trail's public SwiftUI color mix in native text.
enum TranscriptLiveWordColor {
    static var trailing: NSColor {
        NSColor(Color.red.mix(with: .primary, by: 0.5))
    }
}

/// A revised partial may change its identity or split into several rows. Replace
/// only that suffix, leaving the preceding native cells and scroll anchor intact.
struct TranscriptRowUpdate {
    let removed: IndexSet
    let inserted: IndexSet
    let changed: IndexSet

    init(previous: [TranscriptDisplayRow], current: [TranscriptDisplayRow], offset: Int = 0) {
        var prefix = 0
        let common = min(previous.count, current.count)
        while prefix < common, previous[prefix].id == current[prefix].id { prefix += 1 }
        removed = IndexSet((offset + prefix)..<(offset + previous.count))
        inserted = IndexSet((offset + prefix)..<(offset + current.count))
        changed = IndexSet((0..<prefix).filter { previous[$0] != current[$0] }.map { offset + $0 })
    }
}
