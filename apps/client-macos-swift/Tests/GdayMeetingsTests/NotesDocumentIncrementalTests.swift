import AppKit
import Foundation
import Testing

@testable import GdayMeetings

/// Incremental editing must match the full-normalization reference on every edit.
@MainActor struct NotesDocumentIncrementalTests {
    private struct Generator {
        var state: UInt64
        mutating func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(max(1, bound)))
        }
        mutating func pick<T>(_ values: [T]) -> T { values[next(values.count)] }
    }

    private static let lineKinds = [
        "Plain synthetic note", "Item <!-- gday:t=0:12 -->", "甲 <!-- gday:t=0:12 --> 乙 <!-- gday:t=0:24 -->",
        "```swift", "```", "~~~", "    ```", "| Item | Count |", "| --- | ---: |", "| Example | 2 |", "No pipe",
        "a | b", "", "<!-- gday:t=1:00:00 -->", "- [ ] Task <!-- gday:t=0:30 -->", "# Heading <!-- gday:t=0:05 -->",
        "👩🏽‍💻 e\u{301}", "`code <!-- gday:t=0:01 -->`", "![Diagram](assets/a.png)",
    ]
    private static let insertions = [
        "x", "\n", "", "abc\ndef", "```", "| a | b |", "|---|---|", "- [ ] ", "  ", "😀", "\n\n", "\n```\n", "~~~",
        "| --- |", "<!-- gday:t=0:44 -->",
    ]

    private func randomSource(_ random: inout Generator) -> String {
        (0..<(3 + random.next(18))).map { _ in random.pick(Self.lineKinds) }
            .joined(separator: random.next(4) == 0 ? "\r\n" : "\n")
    }

    /// A composed-character boundary, as NSTextView produces.
    private func boundary(_ text: NSString, _ offset: Int) -> Int {
        guard offset < text.length else { return text.length }
        return text.rangeOfComposedCharacterSequence(at: offset).location
    }

    private func expectEquivalent(
        _ document: NotesDocument, _ reference: LegacyNotesDocument, _ context: @autoclosure () -> String
    ) {
        #expect(document.lines == reference.lines, "\(context())")
        guard document.lines == reference.lines else { return }
        #expect(document.markdown == reference.lines.map(referenceMarkdown).joined(), "\(context())")
        #expect(document.text == reference.text, "\(context())")
        #expect(document.length == reference.text.utf16.count)
        #expect(document.latestTime == reference.lines.reduce(0) { max($0, $1.time ?? 0) })
        for line in document.lines.indices {
            #expect(document.timedLine(for: line) == reference.timedLine(for: line), "line \(line) \(context())")
            #expect(document.range(of: line) == reference.range(of: line))
        }
        for offset in stride(from: -1, through: document.length + 1, by: max(1, document.length / 40)) {
            #expect(document.lineIndex(at: offset) == reference.lineIndex(at: offset))
            if offset >= 0, offset <= document.length {
                #expect(document.time(at: offset) == reference.time(at: offset), "offset \(offset) \(context())")
            }
        }
    }

    /// Independent serializer, matching the original per-line Markdown.
    private func referenceMarkdown(_ line: NotesDocument.Line) -> String {
        guard !line.markers.isEmpty else { return line.prefix + line.text + line.suffix + line.newline }
        let source = line.text as NSString
        var result = line.prefix
        var cursor = 0
        for marker in line.markers {
            let end = min(source.length, max(cursor, marker.offset))
            result += source.substring(with: NSRange(location: cursor, length: end - cursor)) + marker.raw
            cursor = end
        }
        return result + source.substring(from: cursor) + line.newline
    }

    @Test func randomizedEditsMatchFullNormalization() {
        var random = Generator(state: 0x5EED)
        for trial in 0..<60 {
            let source = randomSource(&random)
            var document = NotesDocument(source)
            var reference = LegacyNotesDocument(source)
            expectEquivalent(document, reference, "load \(trial) \(source.debugDescription)")
            for step in 0..<40 {
                let text = document.text as NSString
                let operation = random.next(10)
                var description = ""
                if operation < 8 {
                    let start = boundary(text, random.next(text.length + 1))
                    let end = boundary(text, start + random.next(min(12, text.length - start + 1)))
                    let range = NSRange(location: start, length: max(0, end - start))
                    let inserted = random.pick(Self.insertions)
                    let clock: TimeInterval? = random.next(3) == 0 ? nil : TimeInterval(random.next(4000))
                    let phrase: TimeInterval? = random.next(3) == 0 ? TimeInterval(random.next(4000)) : nil
                    description = "replace \(range) \(inserted.debugDescription) \(String(describing: clock))"
                    document.replace(range, with: inserted, clock: clock, phraseClock: phrase)
                    reference.replace(range, with: inserted, clock: clock, phraseClock: phrase)
                }
                else if operation == 8 {
                    let line = random.next(document.lines.count)
                    let time: TimeInterval? = random.next(4) == 0 ? nil : TimeInterval(random.next(4000))
                    description = "setTime \(line)"
                    document.setTime(time, line: line)
                    reference.setTime(time, line: line)
                }
                else {
                    let start = boundary(text, random.next(text.length + 1))
                    let end = boundary(text, start + random.next(min(30, text.length - start + 1)))
                    let selection = NSRange(location: start, length: max(0, end - start))
                    #expect(document.slice(selection).lines == reference.slice(selection).lines)
                    // Paste a copied slice back at the end, as the editor does.
                    let copied = document.slice(selection)
                    let location = document.length
                    description = "paste \(selection) at \(location)"
                    document.replace(NSRange(location: location, length: 0), with: copied.text, clock: nil)
                    reference.replace(NSRange(location: location, length: 0), with: copied.text, clock: nil)
                    document.applyCopiedTimes(copied, at: location)
                    reference.applyCopiedTimes(LegacyNotesDocument(lines: copied.lines), at: location)
                }
                expectEquivalent(document, reference, "trial \(trial) step \(step) \(description)")
                if document.lines != reference.lines { return }
            }
        }
    }

    @Test func revertingChangesRestoresEveryEarlierStateAndRedoes() {
        var random = Generator(state: 0xC0FFEE)
        for trial in 0..<40 {
            var document = NotesDocument(randomSource(&random))
            var snapshots = [document]
            var changes: [NotesDocument.Change] = []
            for _ in 0..<30 {
                let text = document.text as NSString
                let change: NotesDocument.Change?
                if random.next(6) == 0 {
                    change = document.setTime(TimeInterval(random.next(900)), line: random.next(document.lines.count))
                }
                else {
                    let start = boundary(text, random.next(text.length + 1))
                    let end = boundary(text, start + random.next(min(10, text.length - start + 1)))
                    change = document.replace(
                        NSRange(location: start, length: max(0, end - start)), with: random.pick(Self.insertions),
                        clock: TimeInterval(random.next(900)))
                }
                guard let change else { continue }
                changes.append(change)
                snapshots.append(document)
            }
            var inverses: [NotesDocument.Change] = []
            for (index, change) in changes.enumerated().reversed() {
                let inverse = document.revert(change)
                #expect(inverse != nil)
                inverses.append(inverse!)
                let expected = snapshots[index]
                #expect(document.lines == expected.lines, "trial \(trial) undo \(index)")
                expectEquivalent(document, LegacyNotesDocument(lines: document.lines), "undo \(trial) \(index)")
            }
            for (index, inverse) in inverses.reversed().enumerated() {
                _ = document.revert(inverse)
                #expect(document.lines == snapshots[index + 1].lines, "trial \(trial) redo \(index)")
            }
            // Editing after Undo and Redo still matches full normalization.
            var reference = LegacyNotesDocument(lines: document.lines)
            document.replace(NSRange(location: 0, length: 0), with: "| a |\n| --- |\n", clock: 7)
            reference.replace(NSRange(location: 0, length: 0), with: "| a |\n| --- |\n", clock: 7)
            #expect(document.lines == reference.lines)
        }
    }

    @Test func firstEditNormalizesDistantBlocksOnceAndUndoRestoresTheLoadedState() {
        let source =
            "Start <!-- gday:t=0:01 -->\n" + String(repeating: "Line\n", count: 50)
            + "| Item <!-- gday:t=0:30 --> |\n| --- |\n| Row <!-- gday:t=0:31 --> |"
        var document = NotesDocument(source)
        let loaded = document
        var reference = LegacyNotesDocument(source)
        let change = document.replace(NSRange(location: 0, length: 0), with: "x", clock: 3)
        reference.replace(NSRange(location: 0, length: 0), with: "x", clock: 3)
        #expect(document.lines == reference.lines)
        _ = document.revert(change!)
        #expect(document.lines == loaded.lines)
        #expect(document.markdown == source)
        // A later local edit retains only the changed lines.
        document.replace(NSRange(location: 0, length: 0), with: "x", clock: 3)
        let local = document.replace(NSRange(location: 1, length: 0), with: "y", clock: 3)
        #expect((local?.retainedBytes ?? .max) < 1_000)
    }

    @Test func editorUndoRedoMatchesNativeTextAcrossRandomEdits() throws {
        _ = NSApplication.shared
        var random = Generator(state: 0xFACE)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        let text = NotesTextView(usingTextLayoutManager: true)
        var published = ""
        text.editor = MarkdownNotesEditor(
            meetingID: UUID(), markdown: "", editable: true, clock: { 42 }, canPlay: { false }, play: { _ in },
            changed: { published = $0 }, flush: {})
        text.isEditable = true
        text.allowsUndo = true
        window.contentView = text
        window.makeFirstResponder(text)
        text.delegate = text
        text.textStorage?.delegate = text
        let source = "First <!-- gday:t=0:12 -->\n```\ncode\n```\n| A |\n| --- |\n| B |\nLast <!-- gday:t=0:40 -->"
        text.load(source)
        let undo = try #require(text.undoManager)
        undo.groupsByEvent = false
        var states = [text.document.markdown]
        for _ in 0..<40 {
            let string = text.string as NSString
            let start = boundary(string, random.next(string.length + 1))
            let end = boundary(string, start + random.next(min(6, string.length - start + 1)))
            undo.beginUndoGrouping()
            text.insertText(
                random.pick(Self.insertions), replacementRange: NSRange(location: start, length: max(0, end - start)))
            undo.endUndoGrouping()
            #expect(text.string == text.document.text)
            #expect(published == text.document.markdown)
            states.append(text.document.markdown)
        }
        for index in stride(from: states.count - 2, through: 0, by: -1) {
            undo.undo()
            #expect(text.document.markdown == states[index])
            #expect(text.string == text.document.text)
            #expect(published == states[index])
        }
        #expect(text.document.markdown == source)
        for index in 1..<states.count {
            undo.redo()
            #expect(text.document.markdown == states[index])
            #expect(text.string == text.document.text)
        }
    }

    @Test func clipboardSlicesMatchTheReferenceAndExplicitOutput() {
        // A table row with phrase markers followed by a paragraph: the paragraph's
        // timestamp assignment normalizes the table, clearing the row's markers.
        let source = """
            Intro <!-- gday:t=0:05 -->
            | Topic | Owner |
            | --- | --- |
            | Alpha <!-- gday:t=0:10 --> beta <!-- gday:t=0:20 --> | Synthetic |
            Closing paragraph <!-- gday:t=0:30 -->
            """
        let document = NotesDocument(source)
        let reference = LegacyNotesDocument(source)
        let all = NSRange(location: 0, length: document.length)
        let copied = document.slice(all)
        #expect(copied.lines == reference.slice(all).lines)
        #expect(
            copied.markdown == """
                Intro <!-- gday:t=0:05 -->
                | Topic | Owner |
                | --- | --- |
                | Alpha beta | Synthetic |
                Closing paragraph <!-- gday:t=0:30 -->
                """)
        #expect(copied.latestTime == 30)
        // Phrase markers alone still report a time.
        let phrases = NotesDocument("甲 <!-- gday:t=0:12 --> 乙 <!-- gday:t=0:24 -->")
        let phraseSlice = phrases.slice(NSRange(location: 0, length: phrases.length))
        #expect(
            phraseSlice.lines
                == LegacyNotesDocument(phrases.markdown).slice(NSRange(location: 0, length: phrases.length)).lines)
        // A line's time is its first phrase's, as in a loaded document.
        #expect(phraseSlice.latestTime == 12)
        #expect(phraseSlice.latestTime == phrases.latestTime)
        // Editing a slice normalizes it like a loaded document.
        var edited = copied
        var editedReference = LegacyNotesDocument(lines: copied.lines)
        edited.replace(NSRange(location: 0, length: 0), with: "x", clock: 3)
        editedReference.replace(NSRange(location: 0, length: 0), with: "x", clock: 3)
        expectEquivalent(edited, editedReference, "edited slice")
    }

    @Test func longParagraphUndoRetainsTheEditNotTheLine() {
        var random = Generator(state: 0x10A6)
        let words = ["synthetic", "会议", "👩🏽‍💻", "e\u{301}", "note", "📎"]
        var paragraph = "Start <!-- gday:t=0:01 --> "
        while paragraph.utf16.count < 100_000 {
            paragraph += random.pick(words) + " "
            if random.next(400) == 0 { paragraph += "<!-- gday:t=0:\(10 + random.next(49)) --> " }
        }
        var document = NotesDocument("Heading\n" + paragraph + "\nTail <!-- gday:t=0:59 -->")
        // The first edit after loading normalizes the whole document once.
        _ = document.replace(NSRange(location: 0, length: 0), with: "#", clock: 2)
        var snapshots = [document]
        var changes: [NotesDocument.Change] = []
        var typingBytes = 0
        for step in 0..<150 {
            let text = document.text as NSString
            let lineStart = document.range(of: 1).location
            let lineLength = document.lines[1].text.utf16.count
            let offset = boundary(text, lineStart + random.next(lineLength))
            let change: NotesDocument.Change?
            if step % 30 == 29 {
                // A large replacement retains the replaced text only.
                let end = boundary(text, min(lineStart + lineLength, offset + 20_000))
                let replaced = NSRange(location: offset, length: end - offset)
                change = document.replace(replaced, with: String(repeating: "x", count: 5_000), clock: 4)
                #expect((change?.retainedBytes ?? .max) < replaced.length * 3 + 4_096)
            }
            else if step % 7 == 6 {
                let end = boundary(text, offset + 1)
                change = document.replace(NSRange(location: offset, length: end - offset), with: "", clock: 4)
                typingBytes += change?.retainedBytes ?? 0
            }
            else {
                change = document.replace(
                    NSRange(location: offset, length: 0), with: random.pick(["a", "会", "😀"]), clock: 4,
                    phraseClock: random.next(10) == 0 ? TimeInterval(random.next(900)) : nil)
                typingBytes += change?.retainedBytes ?? 0
            }
            guard let change else { continue }
            changes.append(change)
            snapshots.append(document)
        }
        // About a hundred bytes per keystroke plus shifted phrase markers, never the 100 KiB line.
        #expect(typingBytes < 150 * 4_096)
        var inverses: [NotesDocument.Change] = []
        for (index, change) in changes.enumerated().reversed() {
            inverses.append(document.revert(change)!)
            #expect(document.lines == snapshots[index].lines, "undo \(index)")
            if document.lines != snapshots[index].lines { return }
        }
        for (index, inverse) in inverses.reversed().enumerated() {
            _ = document.revert(inverse)
            #expect(document.lines == snapshots[index + 1].lines, "redo \(index)")
            if document.lines != snapshots[index + 1].lines { return }
        }
        expectEquivalent(document, LegacyNotesDocument(lines: document.lines), "after redo")
    }

    /// Runs the main run loop once, as between key events, so event grouping closes the open Undo group.
    private func endEvent() { RunLoop.current.run(mode: .default, before: Date()) }

    @Test func editorUndoMatchesNativeTextWithEventGroupingAndTypingCoalescing() throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let text = NotesTextView(usingTextLayoutManager: true)
        var published = ""
        text.editor = MarkdownNotesEditor(
            meetingID: UUID(), markdown: "", editable: true, clock: { 42 }, playbackTime: { 77 }, canPlay: { true },
            play: { _ in }, changed: { published = $0 }, flush: {})
        text.isEditable = true
        text.allowsUndo = true
        window.contentView = text
        window.makeFirstResponder(text)
        text.delegate = text
        text.textStorage?.delegate = text
        text.notesPasteboard = NSPasteboard(name: .init(UUID().uuidString))
        defer { text.notesPasteboard.releaseGlobally() }
        let source = "First <!-- gday:t=0:12 -->\n\n| A |\n| --- |\n| B |\nLast"
        text.load(source)
        published = source
        let undo = try #require(text.undoManager)
        #expect(undo.groupsByEvent)
        undo.removeAllActions()
        var states = [source]
        func check(_ context: String) {
            #expect(text.string == text.document.text, "\(context)")
            #expect(published == text.document.markdown, "\(context)")
            // Timestamps survive a save and reload unchanged.
            #expect(NotesDocument(text.document.markdown).lineTimes == text.document.lineTimes, "\(context)")
        }
        func record(_ context: String) {
            endEvent()
            check(context)
            if states.last != text.document.markdown { states.append(text.document.markdown) }
        }
        // Typing at one insertion point, one event per key, as NSTextView coalesces.
        text.setSelectedRange(NSRange(location: 5, length: 0))
        for character in ["a", "b", "c"] {
            text.insertText(character, replacementRange: NSRange(location: NSNotFound, length: 0))
            record("typing \(character)")
        }
        text.setSelectedRange(NSRange(location: text.document.range(of: 1).location, length: 0))
        text.insertText("New line", replacementRange: NSRange(location: NSNotFound, length: 0))
        record("new line")
        text.setTimeToPlayback(nil)
        record("timestamp")
        text.setSelectedRange(NSRange(location: 0, length: 8))
        text.copy(nil)
        text.setSelectedRange(NSRange(location: (text.string as NSString).length, length: 0))
        text.paste(nil)
        record("paste")
        text.insertText("z", replacementRange: NSRange(location: NSNotFound, length: 0))
        record("typing after paste")
        let final = text.document.markdown
        var seen = [final]
        while undo.canUndo {
            undo.undo()
            endEvent()
            check("undo")
            seen.append(text.document.markdown)
            // Each Undo lands on a recorded state, never on a mix of two.
            #expect(states.contains(text.document.markdown), "undo to \(text.document.markdown.debugDescription)")
        }
        #expect(text.document.markdown == source)
        while undo.canRedo {
            undo.redo()
            endEvent()
            check("redo")
            #expect(states.contains(text.document.markdown))
        }
        #expect(text.document.markdown == final)
        #expect(seen.count > 2)
    }

    @Test func splittingAndJoiningALongParagraphRetainsTheEditNotTheParagraph() {
        var random = Generator(state: 0x5B11)
        let words = ["synthetic", "会议", "👩🏽‍💻", "e\u{301}", "note"]
        var paragraph = "Start <!-- gday:t=0:01 --> "
        while paragraph.utf16.count < 200_000 {
            paragraph += random.pick(words) + " "
            if random.next(500) == 0 { paragraph += "<!-- gday:t=0:\(10 + random.next(49)) --> " }
        }
        let source = "Heading\n" + paragraph + "\nTail <!-- gday:t=0:59 -->"
        var document = NotesDocument(source)
        var reference = LegacyNotesDocument(source)
        // The first edit after loading normalizes the whole document once.
        document.replace(NSRange(location: 0, length: 0), with: "#", clock: 2)
        reference.replace(NSRange(location: 0, length: 0), with: "#", clock: 2)
        var snapshots = [document]
        var changes: [NotesDocument.Change] = []
        var retained = 0
        for step in 0..<40 {
            let text = document.text as NSString
            let change: NotesDocument.Change?
            let range: NSRange
            let inserted: String
            if step.isMultiple(of: 2) {
                // Split the long line at a random character.
                let start = document.range(of: 1).location
                let offset = start + 1 + random.next(document.lines[1].text.utf16.count - 1)
                range = NSRange(location: boundary(text, offset), length: 0)
                inserted = random.next(3) == 0 ? "\n\n" : "\n"
            }
            else {
                // Join it again by deleting the line breaks after line 1.
                let end = document.range(of: 1).location + document.lines[1].text.utf16.count
                var length = 0
                while end + length < text.length, text.character(at: end + length) == 10 { length += 1 }
                range = NSRange(location: end, length: length)
                inserted = ""
            }
            change = document.replace(range, with: inserted, clock: 4)
            reference.replace(range, with: inserted, clock: 4)
            expectEquivalent(document, reference, "step \(step)")
            if document.lines != reference.lines { return }
            guard let change else { continue }
            retained += change.retainedBytes
            changes.append(change)
            snapshots.append(document)
        }
        // A few kilobytes of metadata per split or join, never the 200 KiB paragraph.
        #expect(retained < 40 * 8_192)
        var inverses: [NotesDocument.Change] = []
        for (index, change) in changes.enumerated().reversed() {
            inverses.append(document.revert(change)!)
            #expect(document.lines == snapshots[index].lines, "undo \(index)")
            expectEquivalent(document, LegacyNotesDocument(lines: document.lines), "undo \(index)")
            if document.lines != snapshots[index].lines { return }
            #expect(inverses.last!.retainedBytes < 8_192)
        }
        for (index, inverse) in inverses.reversed().enumerated() {
            _ = document.revert(inverse)
            #expect(document.lines == snapshots[index + 1].lines, "redo \(index)")
            if document.lines != snapshots[index + 1].lines { return }
        }
    }
}
