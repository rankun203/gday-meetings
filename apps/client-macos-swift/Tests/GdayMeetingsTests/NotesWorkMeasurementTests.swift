import AppKit
import Foundation
import Testing

@testable import GdayMeetings

/// Deterministic work counts for one Notes keystroke and one streamed Summary update.
/// Set GDAY_NOTES_WORK_REPORT=1 to print the per-size table.
@MainActor struct NotesWorkMeasurementTests {
    static func syntheticNotes(bytes: Int) -> String {
        var result = ""
        var index = 0
        while result.utf8.count < bytes {
            switch index % 40 {
            case 10:
                result += "```swift\nlet value = \(index)\nprint(value)\n```\n"
            case 20:
                result += "| Item | Count |\n| --- | ---: |\n| Example \(index) | 2 |\n\n"
            case 30:
                result += "![Diagram \(index)](assets/diagram-\(index % 4).png)\n"
            default:
                result +=
                    "- Synthetic item \(index) with a short note. <!-- gday:t=0:\(String(format: "%02d", index % 60)) -->\n"
            }
            index += 1
        }
        return result
    }

    struct EditorSample {
        var counts: [NotesWork: Int]
        var lines: Int
    }

    static let kinds: [NotesWork] = [
        .lineVisits, .markdownSerializations, .textSerializations, .normalizedLines, .regexCompilations,
        .imageReferenceParses, .undoRetainedBytes,
    ]

    func measureKeystrokes(bytes: Int, position: (Int) -> Int, keystrokes: Int = 10) -> EditorSample {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 500), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        let text = NotesTextView(usingTextLayoutManager: true)
        var published = ""
        var editor = MarkdownNotesEditor(
            meetingID: UUID(), markdown: "", editable: true, clock: { 30 }, canPlay: { false }, play: { _ in },
            changed: { published = $0 }, edited: {}, flush: {})
        let source = Self.syntheticNotes(bytes: bytes)
        editor.markdown = source
        text.editor = editor
        text.isEditable = true
        text.allowsUndo = true
        text.frame = window.contentView!.bounds
        window.contentView = text
        window.makeFirstResponder(text)
        text.delegate = text
        text.textStorage?.delegate = text
        text.load(source)
        text.layoutSubtreeIfNeeded()
        published = source
        let undo = text.undoManager!
        undo.groupsByEvent = false
        // Warm one edit so one-time work (first normalization) is outside the window.
        undo.beginUndoGrouping()
        text.insertText("w", replacementRange: NSRange(location: position(text.string.utf16.count), length: 0))
        undo.endUndoGrouping()
        editor.markdown = published
        editor.update(text)
        text.layoutSubtreeIfNeeded()
        let counters = NotesWorkCounters()
        NotesWorkCounters.$current.withValue(counters) {
            for _ in 0..<keystrokes {
                let location = position(text.string.utf16.count)
                undo.beginUndoGrouping()
                text.insertText("x", replacementRange: NSRange(location: location, length: 0))
                undo.endUndoGrouping()
                editor.markdown = published
                editor.update(text)
                text.layoutSubtreeIfNeeded()
            }
        }
        var counts: [NotesWork: Int] = [:]
        for kind in Self.kinds { counts[kind] = counters[kind] / keystrokes }
        return EditorSample(counts: counts, lines: text.document.lines.count)
    }

    @Test func keystrokeWorkReport() {
        let report = ProcessInfo.processInfo.environment["GDAY_NOTES_WORK_REPORT"] == "1"
        var rows: [String] = []
        for size in [10_240, 102_400, 512_000] {
            for (name, position) in [
                ("end", { (length: Int) in length }), ("middle", { $0 / 2 }), ("beginning", { _ in 0 }),
            ] as [(String, (Int) -> Int)] {
                let sample = measureKeystrokes(bytes: size, position: position, keystrokes: report ? 10 : 2)
                rows.append(
                    "\(size / 1024) KiB \(name) lines=\(sample.lines) "
                        + Self.kinds.map { "\($0)=\(sample.counts[$0] ?? 0)" }.joined(separator: " "))
                if !report { break }
            }
            if !report { break }
        }
        if report { print("NOTES_WORK\n" + rows.joined(separator: "\n")) }
    }

    /// Streams five equal paragraphs into the reading view at each size.
    @Test func streamingRenderWorkReport() async {
        guard ProcessInfo.processInfo.environment["GDAY_NOTES_WORK_REPORT"] == "1" else { return }
        _ = NSApplication.shared
        let paragraph = "- Review the synthetic release checklist [00:12] and record the next `action`.\n"
        let options = MarkdownReadingOptions(
            timestamps: false, emptyMessage: "", directory: URL(fileURLWithPath: "/tmp"), interactiveTasks: false)
        var rows: [String] = []
        for size in [10_240, 102_400, 512_000] {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled],
                backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let scroll = NSScrollView(frame: window.contentView!.bounds)
            let text = MarkdownReadingTextView(usingTextLayoutManager: true)
            text.frame = scroll.bounds
            text.textContainer?.widthTracksTextView = true
            scroll.documentView = text
            window.contentView = scroll
            let base = "# Summary\n\n" + String(repeating: paragraph, count: size / paragraph.utf8.count)
            text.requestRender(base, options: options)
            await text.waitForRender()
            let counters = NotesWorkCounters()
            await NotesWorkCounters.$current.withValue(counters) {
                for update in 0..<5 {
                    text.requestRender(base + String(repeating: paragraph, count: update + 1), options: options)
                    await text.waitForRender()
                }
            }
            rows.append(
                "\(size / 1024) KiB renders=\(counters[.readingRenders] / 5) blocks=\(counters[.renderedBlocks] / 5) regex=\(counters[.regexCompilations] / 5)"
            )
            window.close()
        }
        print("READING_WORK\n" + rows.joined(separator: "\n"))
    }
}

extension NotesWorkMeasurementTests {
    /// The app's editor defers serialization to the save; typing visits only the edited lines.
    @Test func typingDefersMarkdownSerializationToTheSave() throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 500), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let source = Self.syntheticNotes(bytes: 102_400)
        var published: [String] = []
        var edits = 0
        var editor = MarkdownNotesEditor(
            meetingID: UUID(), markdown: source, editable: true, clock: { 30 }, canPlay: { false }, play: { _ in },
            changed: { published.append($0) }, edited: { edits += 1 }, flush: {})
        let text = NotesTextView(usingTextLayoutManager: true)
        text.editor = editor
        text.isEditable = true
        text.allowsUndo = true
        text.frame = window.contentView!.bounds
        window.contentView = text
        window.makeFirstResponder(text)
        text.delegate = text
        text.textStorage?.delegate = text
        text.load(source)
        text.layoutSubtreeIfNeeded()
        // Warm one edit so one-time work (first normalization) is outside the window.
        text.insertText("w", replacementRange: NSRange(location: text.string.utf16.count / 2, length: 0))
        text.publishIfEdited()
        let base = try #require(published.last)
        editor.markdown = base
        editor.update(text)
        published = []
        edits = 0
        let counters = NotesWorkCounters()
        NotesWorkCounters.$current.withValue(counters) {
            for offset in 0..<5 {
                text.insertText("x", replacementRange: NSRange(location: 2000 + offset, length: 0))
                // SwiftUI re-renders with the unchanged draft; that must not reload over the keystrokes.
                editor.markdown = base
                editor.update(text)
            }
        }
        #expect(edits == 5)
        #expect(published.isEmpty)
        #expect(counters[.markdownSerializations] == 0)
        #expect(counters[.lineVisits] < 100, "lineVisits=\(counters[.lineVisits])")
        #expect(text.string.contains("xxxxx"))
        text.publishIfEdited()
        text.publishIfEdited()
        #expect(published.count == 1)
        #expect(published.last == text.document.markdown)
        #expect(published.last?.contains("xxxxx") == true)
    }

    /// Records how native typing undo groups interact with document metadata undo.
    @Test func separatelyGroupedTypingUndoProbe() throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 300), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        let text = NotesTextView(usingTextLayoutManager: true)
        text.editor = MarkdownNotesEditor(
            meetingID: UUID(), markdown: "", editable: true, clock: { 5 }, canPlay: { false }, play: { _ in },
            changed: { _ in }, flush: {})
        text.isEditable = true
        text.allowsUndo = true
        window.contentView = text
        window.makeFirstResponder(text)
        text.delegate = text
        text.load("Start <!-- gday:t=0:01 -->\n")
        let undo = try #require(text.undoManager)
        undo.groupsByEvent = false
        for character in ["a", "b", "c"] {
            undo.beginUndoGrouping()
            text.insertText(character, replacementRange: NSRange(location: text.string.utf16.count, length: 0))
            undo.endUndoGrouping()
        }
        var steps: [String] = []
        while undo.canUndo {
            undo.undo()
            steps.append("\(text.string.debugDescription)|\(text.document.text.debugDescription)")
        }
        print("UNDO_PROBE " + steps.joined(separator: " ; "))
        #expect(text.string == text.document.text)
    }
}
