import AppKit
import Foundation
import SwiftUI
import Testing

@testable import GdayMeetings

@MainActor struct NotesLazyEditorTests {
    private func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        return view.subviews.lazy.compactMap { find(type, in: $0) }.first
    }

    @Test func readingEntryMountsTheEditorOnlyAfterTheFirstSwitchToEdit() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(dataDirectory: root)
        let id = await store.createMeeting(title: "Synthetic notes")
        store.editNotes(id: id, text: "First synthetic line\nSecond line")
        #expect(await store.flushNotes())
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 450), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(
            rootView: MeetingNotesWorkspace(meetingID: id, initiallyRecording: false).environmentObject(store)
                .environmentObject(MeetingPlayback()))
        window.contentView = host
        defer { window.close() }
        func drain() async throws {
            for _ in 0..<12 {
                try await Task.sleep(for: .milliseconds(25))
                window.contentView?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
            }
        }
        try await drain()
        #expect(find(MarkdownReadingTextView.self, in: host) != nil)
        #expect(find(NotesTextView.self, in: host) == nil)

        let picker = try #require(find(NSSegmentedControl.self, in: host))
        func choose(_ segment: Int) async throws {
            picker.selectedSegment = segment
            _ = picker.sendAction(picker.action, to: picker.target)
            try await drain()
        }
        try await choose(0)
        let editor = try #require(find(NotesTextView.self, in: host))
        #expect(editor.isEditable)
        editor.setSelectedRange(NSRange(location: 6, length: 9))
        try await choose(1)
        // The editor stays mounted beneath Read, keeping its selection.
        #expect(find(NotesTextView.self, in: host) === editor)
        #expect(!editor.isEditable)
        try await choose(0)
        #expect(find(NotesTextView.self, in: host) === editor)
        #expect(editor.selectedRange() == NSRange(location: 6, length: 9))
        // Undo history survives Read and Edit switches.
        editor.insertText("Added ", replacementRange: NSRange(location: 0, length: 0))
        try await drain()
        #expect(editor.string == "Added First synthetic line\nSecond line")
        try await choose(1)
        try await choose(0)
        #expect(find(NotesTextView.self, in: host) === editor)
        #expect(editor.string == "Added First synthetic line\nSecond line")
        editor.undoManager?.undo()
        try await drain()
        #expect(editor.string == "First synthetic line\nSecond line")
        #expect(editor.document.text == editor.string)
        window.contentView = nil
        try await drain()
    }
}
