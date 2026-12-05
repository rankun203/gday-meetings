import AppKit
import Foundation
import Testing

@testable import GdayMeetings

/// Asynchronous, block-incremental reading renders must equal a full render.
@MainActor struct MarkdownReadingIncrementalTests {
    private func host() -> (NSWindow, NSScrollView, MarkdownReadingTextView) {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 320), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        let scroll = NSScrollView(frame: window.contentView!.bounds)
        scroll.hasVerticalScroller = true
        let text = MarkdownReadingTextView(usingTextLayoutManager: true)
        text.frame = scroll.bounds
        text.isEditable = false
        text.isSelectable = true
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.textContainerInset = NSSize(width: 18, height: 16)
        scroll.documentView = text
        window.contentView = scroll
        return (window, scroll, text)
    }

    private func options(timestamps: Bool = false, tasks: Bool = false) -> MarkdownReadingOptions {
        MarkdownReadingOptions(
            timestamps: timestamps, emptyMessage: "Writing summary…", directory: URL(fileURLWithPath: "/tmp"),
            interactiveTasks: tasks)
    }

    /// Compares characters and attribute runs; reference-typed values compare by class and content.
    private func expectSameRendering(
        _ actual: NSAttributedString, _ expected: NSAttributedString, _ context: String
    ) {
        #expect(actual.string == expected.string, "\(context)")
        guard actual.string == expected.string else { return }
        func runs(_ source: NSAttributedString) -> [String] {
            // TextKit assigns fallback fonts lazily, so compare both after fixing.
            let text = NSMutableAttributedString(attributedString: source)
            text.fixAttributes(in: NSRange(location: 0, length: text.length))
            var result: [String] = []
            text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attributes, range, _ in
                // Source positions and font-fallback records are bookkeeping, not rendering.
                let ignored: Set = ["NSMarkdownSourcePosition", "NSOriginalFont"]
                let described = attributes.keys.map(\.rawValue).filter { !ignored.contains($0) }
                    .sorted().map { key -> String in
                        let value = attributes[NSAttributedString.Key(key)]!
                        switch value {
                        case let font as NSFont: return "\(key)=\(font.fontName) \(font.pointSize)"
                        case let block as MarkdownCopyBlock:
                            return "\(key)=\(block.source)|\(block.kind)|\(block.cells.map(\.range))"
                        case let style as NSParagraphStyle:
                            let metrics = [
                                style.headIndent, style.paragraphSpacing, style.paragraphSpacingBefore,
                                style.tailIndent,
                            ]
                            return "\(key)=\(metrics),\(style.textBlocks.count)"
                        case let attachment as NSTextAttachment: return "\(key)=attachment\(attachment.bounds)"
                        case is MarkdownInlineCopyContext: return "\(key)=context"
                        case let object as NSObject: return "\(key)=\(object.description)"
                        default: return "\(key)=\(value)"
                        }
                    }
                result.append("\(range):\(described.joined(separator: ";"))")
            }
            return result
        }
        #expect(runs(actual) == runs(expected), "\(context)")
    }

    @Test func streamingRendersOnlyTheChangedTailAndMatchesAFullRender() async {
        let (window, _, text) = host()
        defer { window.close() }
        let options = options()
        var source = "# Summary\n\n"
        let tails = [
            "- First synthetic point [00:12] with `code`.\n", "- Second point **bold** text.\n",
            "```swift\nlet value = 1\n", "print(value)\n```\n", "| Topic | Decision |\n", "| --- | --- |\n",
            "| Release | Friday |\n", "\nClosing paragraph.\n",
        ]
        var previousBlocks = 0
        for (index, tail) in tails.enumerated() {
            source += tail
            let counters = NotesWorkCounters()
            await NotesWorkCounters.$current.withValue(counters) {
                text.requestRender(source, options: options)
                await text.waitForRender()
            }
            let expected = MarkdownReadingRenderer.render(
                source, timestamps: false, emptyMessage: options.emptyMessage, directory: options.directory,
                interactiveTasks: false)
            expectSameRendering(text.textStorage!, expected, "update \(index)")
            let blocks = NotesReadingDocument(source).blocks.count
            // Completed blocks are reused; only the last block and new blocks render.
            #expect(counters[.renderedBlocks] <= max(1, blocks - previousBlocks + 1), "update \(index)")
            previousBlocks = blocks
        }
    }

    @Test func requestsDuringARenderCoalesceAndTheLatestSourceWins() async {
        let (window, _, text) = host()
        defer { window.close() }
        let options = options()
        let counters = NotesWorkCounters()
        await NotesWorkCounters.$current.withValue(counters) {
            for index in 1...10 {
                text.requestRender(
                    "# Summary\n\n" + (1...index).map { "- Point \($0)" }.joined(separator: "\n"), options: options)
            }
            await text.waitForRender()
        }
        let latest = "# Summary\n\n" + (1...10).map { "- Point \($0)" }.joined(separator: "\n")
        #expect(text.source == latest)
        #expect(counters[.readingRenders] == 2)
        expectSameRendering(
            text.textStorage!,
            MarkdownReadingRenderer.render(
                latest, timestamps: false, emptyMessage: options.emptyMessage, directory: options.directory,
                interactiveTasks: false), "latest")
    }

    @Test func resultsForReplacedOptionsOrStorageNeverApply() async {
        let (window, _, text) = host()
        defer { window.close() }
        let timed = "First <!-- gday:t=0:12 -->\n\n- [ ] Task <!-- gday:t=0:30 -->"
        text.requestRender(timed, options: options(timestamps: false, tasks: true))
        // Options change before the first render returns: its result is stale.
        text.requestRender(timed, options: options(timestamps: true, tasks: true))
        await text.waitForRender()
        #expect(text.timestamps)
        expectSameRendering(
            text.textStorage!,
            MarkdownReadingRenderer.render(
                timed, timestamps: true, emptyMessage: "Writing summary…", directory: URL(fileURLWithPath: "/tmp"),
                interactiveTasks: true), "options")
        // Storage replaced by another owner while a render runs: the render restarts from that storage.
        text.requestRender(timed + "\nAfter", options: options(timestamps: true, tasks: true))
        text.textStorage!.setAttributedString(NSAttributedString(string: "External"))
        text.refreshTaskRanges()
        await text.waitForRender()
        expectSameRendering(
            text.textStorage!,
            MarkdownReadingRenderer.render(
                timed + "\nAfter", timestamps: true, emptyMessage: "Writing summary…",
                directory: URL(fileURLWithPath: "/tmp"), interactiveTasks: true), "storage")
    }

    @Test func appendingKeepsTheSelectionAndScrollPositionBeforeTheTail() async {
        let (window, scroll, text) = host()
        defer { window.close() }
        let options = options()
        var source = (0..<80).map { "Paragraph \($0) of synthetic summary text." }.joined(separator: "\n\n")
        text.requestRender(source, options: options)
        await text.waitForRender()
        window.contentView?.layoutSubtreeIfNeeded()
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 400))
        let selected = (text.string as NSString).range(of: "Paragraph 12 of")
        text.setSelectedRange(selected)
        let origin = scroll.contentView.bounds.origin
        for index in 0..<5 {
            source += "\n\nAppended paragraph \(index)."
            text.requestRender(source, options: options)
            await text.waitForRender()
            #expect(text.selectedRange() == selected)
            #expect(abs(scroll.contentView.bounds.origin.y - origin.y) < 1)
        }
    }

    @Test func emptyAndTaskToggleTransitionsMatchAFullRender() async {
        let (window, _, text) = host()
        defer { window.close() }
        let options = options(tasks: true)
        text.requestRender("", options: options)
        await text.waitForRender()
        #expect(text.string == "Writing summary…")
        let source = "- [ ] First task\n- [ ] Second task\n\n```\nexample\n```"
        text.requestRender(source, options: options)
        await text.waitForRender()
        let toggled = MarkdownReadingRenderer.togglingTask(in: source, line: 1)
        let counters = NotesWorkCounters()
        NotesWorkCounters.$current.withValue(counters) { text.requestRender(toggled, options: options) }
        // The toggle applies synchronously and renders one block.
        #expect(text.source == toggled)
        #expect(counters[.renderedBlocks] == 1)
        expectSameRendering(
            text.textStorage!,
            MarkdownReadingRenderer.render(
                toggled, timestamps: false, emptyMessage: options.emptyMessage, directory: options.directory,
                interactiveTasks: true), "toggle")
        // Later streaming still reuses blocks from the toggled state.
        text.requestRender(toggled + "\n\nTail", options: options)
        await text.waitForRender()
        expectSameRendering(
            text.textStorage!,
            MarkdownReadingRenderer.render(
                toggled + "\n\nTail", timestamps: false, emptyMessage: options.emptyMessage,
                directory: options.directory, interactiveTasks: true), "after toggle")
        text.requestRender("", options: options)
        await text.waitForRender()
        #expect(text.string == "Writing summary…")
    }

    @Test func imagesReserveTheirSizeAndFillAfterTheTextIsShown() async throws {
        let (window, _, text) = host()
        defer { window.close() }
        let root = try NotesImageTests().directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = try NotesImageStore.write(NotesImageTests().png(), filename: "diagram.png", directory: root)
        let options = MarkdownReadingOptions(
            timestamps: false, emptyMessage: "", directory: root, interactiveTasks: false)
        let source = "Before\n\n![Diagram](\(path))\n\nAfter"
        let counters = NotesWorkCounters()
        await NotesWorkCounters.$current.withValue(counters) {
            text.requestRender(source, options: options)
            await text.waitForRender()
        }
        let location = (text.string as NSString).range(of: "\u{FFFC}").location
        let attachment = try #require(
            text.textStorage!.attribute(.attachment, at: location, effectiveRange: nil) as? NSTextAttachment)
        let reserved = attachment.bounds
        #expect(reserved.width > 0)
        await text.waitForThumbnails()
        #expect(attachment.image?.size.width ?? 0 > 0)
        #expect(attachment.bounds == reserved)
        let expected = MarkdownReadingRenderer.render(
            source, timestamps: false, emptyMessage: "", directory: root, interactiveTasks: false)
        let full = try #require(expected.attribute(.attachment, at: location, effectiveRange: nil) as? NSTextAttachment)
        #expect(full.bounds == attachment.bounds)
    }

    @Test func codeBlockGeometryIsQueriedOnlyForVisibleBlocks() async {
        let (window, _, text) = host()
        defer { window.close() }
        let source = (0..<30).map { "Paragraph \($0)\n\n```\ncode \($0)\n```" }.joined(separator: "\n\n")
        text.requestRender(source, options: options())
        await text.waitForRender()
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let counters = NotesWorkCounters()
        NotesWorkCounters.$current.withValue(counters) { _ = text.codeRegions() }
        #expect(counters[.codeBlockGeometryQueries] > 0)
        #expect(counters[.codeBlockGeometryQueries] < 30)
    }

    @Test func blankAndUnfinishedFenceUpdatesMatchAFullRender() async {
        let (window, _, text) = host()
        defer { window.close() }
        let options = options()
        var source = "Intro"
        for tail in ["\n\n```\nvalue", "\n    ", "\n", "\n  indented", "\n\n", "\n```", "\n\nAfter", "\n   "] {
            source += tail
            text.requestRender(source, options: options)
            await text.waitForRender()
            expectSameRendering(
                text.textStorage!,
                MarkdownReadingRenderer.render(
                    source, timestamps: false, emptyMessage: options.emptyMessage, directory: options.directory,
                    interactiveTasks: false), "after \(tail.debugDescription)")
        }
    }

    @Test func pendingRendersBlockTaskChangesBuiltFromOlderContent() async throws {
        let (window, _, text) = host()
        defer { window.close() }
        var published: [String] = []
        text.configuration = NativeMarkdownReadingView(
            markdown: "", showsTimestamps: false, emptyMessage: "", directory: URL(fileURLWithPath: "/tmp"),
            changed: { published.append($0) }, play: { _ in })
        let options = options(tasks: true)
        let older = "- [ ] First task\n- [ ] Second task"
        text.requestRender(older, options: options)
        await text.waitForRender()
        window.contentView?.layoutSubtreeIfNeeded()
        let actions = try #require(text.accessibilityCustomActions())
        #expect(!actions.isEmpty)
        // An external update arrives; until it is shown, task changes would rebuild the older text.
        let newer = "Added by another window\n\n- [ ] First task\n- [ ] Second task"
        text.requestRender(newer, options: options)
        #expect(actions.first?.handler?() == false)
        _ = text.textView(text, clickedOnLink: URL(string: "gday-task://0")!, at: 0)
        #expect(!text.toggleTask(line: 0))
        #expect(published.isEmpty)
        await text.waitForRender()
        #expect(text.source == newer)
        window.contentView?.layoutSubtreeIfNeeded()
        let line = try #require(
            NotesReadingDocument(newer).blocks.first {
                if case .list = $0.content {
                    true
                }
                else {
                    false
                }
            }?.id)
        #expect(text.toggleTask(line: line))
        #expect(published == [MarkdownReadingRenderer.togglingTask(in: newer, line: line)])
    }

    @Test func supersededInteractiveResultsAreNeverShown() async {
        let (window, _, text) = host()
        defer { window.close() }
        let options = options(tasks: true)
        let counters = NotesWorkCounters()
        await NotesWorkCounters.$current.withValue(counters) {
            text.requestRender("- [ ] Older task", options: options)
            text.requestRender("- [ ] Newer task", options: options)
            await text.waitForRender()
        }
        #expect(text.source == "- [ ] Newer task")
        // The first result was superseded before it returned, so only the latest applied.
        #expect(counters[.readingRenders] == 1)
        #expect(text.string.contains("Newer task"))
    }

    @Test func undecodableAndRemovedImagesShowTheirTextAndRetryAfterTheFileChanges() async throws {
        let root = try NotesImageTests().directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixtures = NotesImageTests()
        let options = MarkdownReadingOptions(
            timestamps: false, emptyMessage: "", directory: root, interactiveTasks: false)

        // Pixels that fail to decode although the header was readable.
        let broken = try NotesImageStore.write(fixtures.png(), filename: "broken.png", directory: root)
        let (window, _, text) = host()
        defer { window.close() }
        text.loadThumbnail = { _ in nil }
        let source = "Before\n\n![Broken diagram](\(broken))\n\nAfter"
        text.requestRender(source, options: options)
        await text.waitForRender()
        await text.waitForThumbnails()
        await text.waitForRender()
        #expect(text.string.contains("Broken diagram"))
        #expect(!text.string.contains("\u{FFFC}"))
        // A new version of the file is decoded again on the next render.
        text.loadThumbnail = { await MarkdownReadingThumbnails.thumbnail(for: $0) }
        let url = try NotesAssets.safeURL(relativePath: broken, directory: root)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: url.path)
        text.requestRender(source + "\n\nMore", options: options)
        await text.waitForRender()
        await text.waitForThumbnails()
        let location = (text.string as NSString).range(of: "\u{FFFC}").location
        #expect(location != NSNotFound)
        if location != NSNotFound {
            let attachment =
                text.textStorage!.attribute(.attachment, at: location, effectiveRange: nil) as? NSTextAttachment
            #expect(attachment?.image?.size.width ?? 0 > 0)
        }

        // A file removed after its size was read.
        let removed = try NotesImageStore.write(fixtures.png(), filename: "removed.png", directory: root)
        let (secondWindow, _, second) = host()
        defer { secondWindow.close() }
        second.loadThumbnail = { url in
            try? FileManager.default.removeItem(at: url)
            return await MarkdownReadingThumbnails.thumbnail(for: url)
        }
        second.requestRender("![](\(removed))", options: options)
        await second.waitForRender()
        await second.waitForThumbnails()
        await second.waitForRender()
        #expect(second.string.contains("Image unavailable"))
    }

    @Test func aThumbnailFailureDuringARenderStillShowsTheFallback() async throws {
        let root = try NotesImageTests().directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = try NotesImageStore.write(NotesImageTests().png(), filename: "late.png", directory: root)
        let options = MarkdownReadingOptions(
            timestamps: false, emptyMessage: "", directory: root, interactiveTasks: false)
        let (window, _, text) = host()
        defer { window.close() }
        // The decoder waits until released, then fails.
        let (released, release) = AsyncStream<Void>.makeStream()
        text.loadThumbnail = { _ in
            for await _ in released { break }
            return nil
        }
        let source = "![Late diagram](\(path))"
        text.requestRender(source, options: options)
        await text.waitForRender()
        #expect(text.string.contains("\u{FFFC}"))
        // A long append starts a render that reuses the placeholder block.
        let paragraphs = (0..<10_000).map { "Paragraph \($0) of synthetic text." }
        let appended = source + "\n\n" + paragraphs.joined(separator: "\n\n")
        text.requestRender(appended, options: options)
        // The decode fails before that render returns.
        release.yield()
        await text.waitForThumbnails()
        #expect(text.source == source, "the render returned before the decode failed")
        await text.waitForRender()
        #expect(text.source == appended)
        #expect(text.string.hasPrefix("Late diagram"))
        #expect(!text.string.contains("\u{FFFC}"))
    }
}
