import AppKit
import SwiftUI
import Testing

@testable import GdayMeetings

/// Switching back to Transcript or Summary shows the same views instead of rebuilding them.
/// A hidden tab takes no keyboard focus, and Notes still opens fresh on each visit.
@MainActor struct MeetingTabRetentionTests {
    private static func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }

    @Test func savedTranscriptAndSummaryStayMountedWhileHidden() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tab-retention-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        var meeting = Meeting(title: "Synthetic meeting")
        meeting.transcript = (0..<40).map {
            TranscriptSegment(start: Double($0) * 5, end: Double($0) * 5 + 4, speaker: "Speaker 1", text: "Line \($0)")
        }
        meeting.summary = "### Decisions\n\n- Synthetic decision"
        try MeetingFolderStorage.write(meeting, directory: directory)
        try LibraryIndex(directory: directory).rebuild()
        let store = MeetingStore(dataDirectory: directory)
        let controller = NSHostingController(
            rootView: LibraryView(selectedMeetingID: meeting.id).environmentObject(store)
                .environmentObject(MeetingPlayback()))
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(NSSize(width: 1200, height: 760))
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { window.close() }
        func root() -> NSView { window.contentView ?? NSView() }
        func control() -> NSSegmentedControl? {
            window.toolbar?.items.compactMap(\.view).lazy.flatMap { Self.views(NSSegmentedControl.self, in: $0) }
                .first { $0.segmentCount == 3 }
        }
        func select(_ tab: MeetingContentTab) throws {
            let control = try #require(control())
            control.selectedSegment = tab.rawValue
            #expect(control.sendAction(control.action, to: control.target))
        }
        func settle(_ condition: () -> Bool) async throws -> Bool {
            try await waitForMainActorTestCondition {
                window.contentView?.layoutSubtreeIfNeeded()
                return condition()
            }
        }
        func readingViews(_ source: String) -> [MarkdownReadingTextView] {
            Self.views(MarkdownReadingTextView.self, in: root()).filter { $0.source == source }
        }

        #expect(try await settle { (Self.views(TranscriptNativeTable.self, in: root()).first?.numberOfRows ?? 0) > 0 })
        let table = try #require(Self.views(TranscriptNativeTable.self, in: root()).first)
        window.makeFirstResponder(table)
        // Hiding a view that holds first responder once hung SwiftUI on macOS 27.
        try #require(window.firstResponder === table)

        try select(.summary)
        #expect(try await settle { readingViews(meeting.summary).contains { !$0.isHiddenOrHasHiddenAncestor } })
        let summary = try #require(readingViews(meeting.summary).first)
        // The transcript stays mounted but hidden, without keyboard focus.
        #expect(Self.views(TranscriptNativeTable.self, in: root()).contains { $0 === table })
        #expect(table.isHiddenOrHasHiddenAncestor)
        #expect((window.firstResponder as? NSView)?.isDescendant(of: table) != true)

        try select(.notes)
        func shownNotes() -> MarkdownReadingTextView? {
            Self.views(MarkdownReadingTextView.self, in: root()).first {
                $0 !== summary && !$0.isHiddenOrHasHiddenAncestor && $0.source != nil
            }
        }
        #expect(try await settle { shownNotes() != nil })
        let notes = try #require(shownNotes())
        #expect(summary.isHiddenOrHasHiddenAncestor)

        try select(.transcript)
        #expect(try await settle { !table.isHiddenOrHasHiddenAncestor })
        #expect(Self.views(TranscriptNativeTable.self, in: root()).count == 1)
        // Notes is rebuilt on its next visit; Summary returns as the same view.
        #expect(try await settle { notes.window == nil })
        try select(.summary)
        #expect(try await settle { !summary.isHiddenOrHasHiddenAncestor })
        #expect(readingViews(meeting.summary).count == 1)
    }
}
