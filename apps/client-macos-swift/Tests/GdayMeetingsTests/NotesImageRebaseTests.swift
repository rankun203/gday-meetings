import AppKit
import Foundation
import Testing

@testable import GdayMeetings

@MainActor struct NotesImageRebaseTests {
    private func editor(directory: URL) -> (NSWindow, NotesTextView) {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        let text = NotesTextView(usingTextLayoutManager: true)
        text.frame = window.contentView!.bounds
        text.editor = MarkdownNotesEditor(
            meetingID: UUID(), markdown: "", editable: true, clock: { nil }, canPlay: { false }, play: { _ in },
            changed: { _ in }, flush: {}, directory: directory)
        text.isEditable = true
        window.contentView = text
        window.makeFirstResponder(text)
        text.delegate = text
        text.textStorage?.delegate = text
        return (window, text)
    }

    @Test func typingAwayFromImagesMovesReferencesWithoutReparsing() async throws {
        let root = try NotesImageTests().directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = try NotesImageStore.write(NotesImageTests().png(), filename: "diagram.png", directory: root)
        let (window, text) = editor(directory: root)
        defer { window.close() }
        text.load("Intro line\n![First](\(path))\nMiddle line\n![Second](\(path))\nEnd")
        text.prepareImageLayout()
        await text.images.waitForPreparation()
        #expect(text.images.views.count == 2)
        let counters = NotesWorkCounters()
        NotesWorkCounters.$current.withValue(counters) {
            for (offset, typed) in [(0, "x"), (2, "yz"), (0, "")] {
                text.insertText(typed, replacementRange: NSRange(location: offset, length: typed.isEmpty ? 1 : 0))
                text.prepareImageLayout()
            }
            let middle = (text.string as NSString).range(of: "Middle").location
            text.insertText("Q", replacementRange: NSRange(location: middle, length: 0))
            text.prepareImageLayout()
        }
        #expect(counters[.imageReferenceParses] == 0)
        #expect(counters[.imagePreparationRequests] == 0)
        #expect(text.images.views.map(\.reference) == NotesImageReference.parse(in: text.string))
        // Editing an image line itself re-parses its reference.
        let alt = (text.string as NSString).range(of: "First").location
        NotesWorkCounters.$current.withValue(counters) {
            text.insertText("Renamed ", replacementRange: NSRange(location: alt, length: 0))
        }
        #expect(counters[.imageReferenceParses] > 0)
        text.prepareImageLayout()
        await text.images.waitForPreparation()
        #expect(text.images.views.map(\.reference) == NotesImageReference.parse(in: text.string))
        #expect(text.images.views.first?.reference.alt == "Renamed First")
    }

    @Test func fenceAndLineBreakEditsReparseReferences() async throws {
        let root = try NotesImageTests().directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = try NotesImageStore.write(NotesImageTests().png(), filename: "diagram.png", directory: root)
        let (window, text) = editor(directory: root)
        defer { window.close() }
        text.load("Intro\n![First](\(path))\nEnd")
        text.prepareImageLayout()
        await text.images.waitForPreparation()
        #expect(text.images.views.count == 1)
        // Opening a fence above the image turns it into code.
        text.insertText("```\n", replacementRange: NSRange(location: 0, length: 0))
        text.prepareImageLayout()
        await text.images.waitForPreparation()
        #expect(NotesImageReference.parse(in: text.string).isEmpty)
        #expect(text.images.views.isEmpty)
        text.insertText("", replacementRange: NSRange(location: 0, length: 4))
        text.prepareImageLayout()
        await text.images.waitForPreparation()
        #expect(text.images.views.count == 1)
    }
}
