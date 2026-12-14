import AppKit
import ImageIO
import QuickLookUI
import SwiftUI

/// One selectable document, rather than separately selectable SwiftUI paragraphs.
struct NativeMarkdownReadingView: NSViewRepresentable {
    let markdown: String
    let showsTimestamps: Bool
    let emptyMessage: String
    let directory: URL
    var changed: ((String) -> Void)?
    var play: (TimeInterval) -> Void

    func makeNSView(context: Context) -> MeetingContentScrollView {
        let scroll = MeetingContentScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        let text = MarkdownReadingTextView(usingTextLayoutManager: true)
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        text.textContainerInset = NSSize(width: 18, height: 16)
        text.delegate = text
        text.linkTextAttributes = [.foregroundColor: NSColor.linkColor, .cursor: NSCursor.pointingHand]
        text.setAccessibilityLabel("Markdown document")
        scroll.documentView = text
        updateNSView(scroll, context: context)
        return scroll
    }
    static func dismantleNSView(_ scroll: MeetingContentScrollView, coordinator: Coordinator) {
        scroll.cancelRequestedHidden()
    }
    func updateNSView(_ scroll: MeetingContentScrollView, context: Context) {
        guard let text = scroll.documentView as? MarkdownReadingTextView else { return }
        // A hidden view leaves the key view loop and gives up first responder.
        scroll.requestHidden(context.environment.meetingContentHidden)
        text.configuration = self
        text.requestRender(
            markdown,
            options: MarkdownReadingOptions(
                timestamps: showsTimestamps, emptyMessage: emptyMessage, directory: directory,
                interactiveTasks: changed != nil))
    }
}

struct MarkdownReadingOptions: Equatable, Sendable {
    var timestamps: Bool
    var emptyMessage: String
    var directory: URL
    var interactiveTasks: Bool
}

final class MarkdownReadingTextView: NSTextView, NSTextViewDelegate {
    var configuration: NativeMarkdownReadingView?
    var source: String?
    var timestamps = false
    var emptyMessage = ""
    var interactiveTasks = false
    var directory: URL?
    private(set) var hoverLine: Int?
    private var imagePreviewWindow: NSWindowController?
    private var tracking: NSTrackingArea?
    private var scrollObserver: NSObjectProtocol?
    private var observedOrigin: NSPoint?
    struct CodeRegion {
        let range: NSRange
        let body: String
        let frame: NSRect
    }
    private var codeRanges: [(range: NSRange, body: String)] = []
    private(set) var inlineCodeRanges: [NSRange] = []
    private var codeButtons: [Int: NSButton] = [:]
    private var requestedSource: String?
    private var requestedOptions: MarkdownReadingOptions?
    private var renderTask: Task<Void, Never>?
    /// Rendered blocks in storage order, while storage holds exactly their text.
    private var renderedBlocks: [MarkdownRenderedBlock] = []
    /// Shown blocks need rendering again although source and options are unchanged.
    private var needsRender = false
    /// Advances when shown blocks stop being reusable; a render that captured
    /// them earlier would reinstall them, so its result is discarded.
    private var blockGeneration = 0
    private var blocksDescribeStorage = false
    /// Changes whenever this view replaces its storage; renders based on an older revision are discarded.
    private var storageRevision = 0
    private var thumbnailTask: Task<Void, Never>?
    /// Decodes a thumbnail off the main actor; replaceable to exercise failures.
    var loadThumbnail: @Sendable (URL) async -> CGImage? = { await MarkdownReadingThumbnails.thumbnail(for: $0) }
    var appliedOptions: MarkdownReadingOptions? {
        directory.map {
            MarkdownReadingOptions(
                timestamps: timestamps, emptyMessage: emptyMessage, directory: $0, interactiveTasks: interactiveTasks)
        }
    }
    struct TaskRegion {
        let line: Int
        let checked: Bool
        let frame: NSRect
        let marker: NSRect
    }
    static func taskTarget(at point: NSPoint, regions: [TaskRegion], hasLink: Bool, clickCount: Int) -> TaskRegion? {
        guard !hasLink, clickCount == 1 else { return nil }
        return regions.first { $0.frame.contains(point) }
    }
    private var taskRanges: [(line: Int, checked: Bool, range: NSRange)] = []

    /// Renders the latest request off the main actor. One render runs at a time;
    /// requests that arrive meanwhile coalesce into the next render.
    func requestRender(_ markdown: String, options: MarkdownReadingOptions) {
        // Scrolling and unrelated store/player changes never parse or relayout the document.
        if requestedSource == markdown, requestedOptions == options { return }
        if renderTask == nil, source == markdown, appliedOptions == options {
            requestedSource = markdown
            requestedOptions = options
            return
        }
        requestedSource = markdown
        requestedOptions = options
        if renderTask == nil, appliedOptions == options, applyTaskToggle(markdown) { return }
        startRender()
    }

    func waitForRender() async {
        while let renderTask { await renderTask.value }
    }

    func waitForThumbnails() async {
        await thumbnailTask?.value
    }

    private func startRender() {
        guard renderTask == nil, let markdown = requestedSource, let options = requestedOptions,
            markdown != source || options != appliedOptions || needsRender
        else { return }
        let reusable = blocksDescribeStorage && options == appliedOptions ? renderedBlocks : []
        let base = storageRevision
        let generation = blockGeneration
        let fonts = MarkdownReadingFonts.shared
        renderTask = Task { [weak self] in
            let document = await MarkdownReadingRenderer.renderDocument(
                markdown, options: options, reusing: reusable, fonts: fonts)
            guard let self else { return }
            self.renderTask = nil
            // A result for other options, older storage or since-invalidated
            // blocks never applies. With
            // interactive tasks a superseded source would be editable, so only
            // the latest request applies; summaries show intermediate results.
            if !Task.isCancelled, self.storageRevision == base, self.blockGeneration == generation,
                self.requestedOptions == options,
                !options.interactiveTasks || self.requestedSource == markdown
            {
                self.apply(document, source: markdown, options: options)
            }
            self.startRender()
        }
    }

    private func apply(_ document: MarkdownRenderedDocument, source markdown: String, options: MarkdownReadingOptions) {
        guard let storage = textStorage else { return }
        let scroll = enclosingScrollView
        let position = scroll?.contentView.bounds.origin
        let selection = selectedRange()
        var replaced = NSRange(location: 0, length: storage.length)
        let replacement = NSMutableAttributedString()
        if document.blocks.isEmpty {
            replacement.append(
                NSAttributedString(
                    string: options.emptyMessage,
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.secondaryLabelColor,
                    ]))
        }
        else {
            let prefixLength = renderedBlocks.prefix(document.reusedPrefix).reduce(0) { $0 + $1.text.length }
            let suffixLength = renderedBlocks.suffix(document.reusedSuffix).reduce(0) { $0 + $1.text.length }
            replaced = NSRange(location: prefixLength, length: storage.length - prefixLength - suffixLength)
            let inserted = document.blocks[document.reusedPrefix..<(document.blocks.count - document.reusedSuffix)]
            let width = tableWidth
            for block in inserted {
                // Fit new tables before TextKit first lays them out.
                if let width, let container = textContainer {
                    _ = block.table?.fit(width, linePadding: container.lineFragmentPadding)
                }
                replacement.append(block.text)
            }
        }
        NotesWorkCounters.record(.readingRenders)
        storage.beginEditing()
        storage.replaceCharacters(in: replaced, with: replacement)
        storage.endEditing()
        storageRevision &+= 1
        renderedBlocks = document.blocks
        needsRender = false
        blocksDescribeStorage = !document.blocks.isEmpty
        source = markdown
        timestamps = options.timestamps
        emptyMessage = options.emptyMessage
        interactiveTasks = options.interactiveTasks
        directory = options.directory
        rebuildRegions(keepingButtonsBefore: replaced.location)
        if NSMaxRange(selection) <= replaced.location {
            setSelectedRange(selection)
        }
        else {
            setSelectedRange(NSRange(location: min(selection.location, storage.length), length: 0))
        }
        if let scroll, let position { scroll.contentView.scroll(to: position) }
        needsDisplay = true
        loadThumbnails()
    }

    /// The width tables span: the text container minus its line padding.
    private var tableWidth: CGFloat? {
        guard let container = textContainer, container.size.width > 0 else { return nil }
        return container.size.width - container.lineFragmentPadding * 2
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        fitTables()
    }

    /// Refits shown tables after a width change. Height-only changes, such as
    /// TextKit growing the view during layout, find every table already fitted.
    private func fitTables() {
        guard blocksDescribeStorage, let width = tableWidth, let storage = textStorage else { return }
        var offset = 0
        var edited = false
        let padding = textContainer?.lineFragmentPadding ?? 0
        for block in renderedBlocks {
            if let table = block.table, table.fit(width, linePadding: padding) {
                if !edited { storage.beginEditing() }
                edited = true
                storage.edited(
                    .editedAttributes, range: NSRange(location: offset, length: block.text.length), changeInLength: 0)
            }
            offset += block.text.length
        }
        if edited { storage.endEditing() }
    }

    /// Task, code, and inline-code ranges from the rendered blocks, without scanning storage.
    private func rebuildRegions(keepingButtonsBefore location: Int) {
        taskRanges.removeAll(keepingCapacity: true)
        codeRanges.removeAll(keepingCapacity: true)
        inlineCodeRanges.removeAll(keepingCapacity: true)
        var offset = 0
        for block in renderedBlocks {
            for task in block.tasks {
                let range = NSRange(location: offset + task.range.location, length: task.range.length)
                taskRanges.append((task.line, task.checked, range))
            }
            if let code = block.code {
                let range = NSRange(location: offset + code.range.location, length: code.range.length)
                codeRanges.append((range, code.body))
            }
            for range in block.inlineCode {
                inlineCodeRanges.append(NSRange(location: offset + range.location, length: range.length))
            }
            offset += block.text.length
        }
        let blockStarts = Set(codeRanges.map(\.range.location))
        for key in Array(codeButtons.keys) where key >= location || !blockStarts.contains(key) {
            codeButtons.removeValue(forKey: key)?.removeFromSuperview()
        }
    }

    /// Decodes image thumbnails after the text is shown, then updates each
    /// attachment in place without changing characters or selection.
    private func loadThumbnails() {
        let pending = renderedBlocks.flatMap(\.images).filter { !$0.requested }
        guard !pending.isEmpty else { return }
        for image in pending { image.requested = true }
        let previous = thumbnailTask
        let load = loadThumbnail
        thumbnailTask = Task { [weak self] in
            await previous?.value
            var failed: [MarkdownPendingImage] = []
            for image in pending {
                guard !Task.isCancelled else { return }
                guard let decoded = await load(image.url) else {
                    failed.append(image)
                    continue
                }
                guard let self else { return }
                self.fill(image, with: decoded)
            }
            self?.showFallbacks(for: failed)
        }
    }

    /// A placeholder whose file could not be decoded, or disappeared after its
    /// size was read, is rendered again; the renderer then shows its alt text.
    private func showFallbacks(for failed: [MarkdownPendingImage]) {
        let attachments = Set(failed.map { ObjectIdentifier($0.attachment) })
        guard !attachments.isEmpty else { return }
        for image in failed { MarkdownReadingThumbnails.recordFailure(image.url) }
        for index in renderedBlocks.indices
        where renderedBlocks[index].images.contains(where: { attachments.contains(ObjectIdentifier($0.attachment)) }) {
            renderedBlocks[index].reusable = false
        }
        guard renderedBlocks.contains(where: { !$0.reusable }) else { return }
        // Render the shown source again; reusable blocks are kept.
        blockGeneration &+= 1
        needsRender = true
        startRender()
    }

    private func fill(_ pending: MarkdownPendingImage, with bitmap: CGImage) {
        let image = NSImage(cgImage: bitmap, size: .zero)
        pending.attachment.image = image
        pending.attachment.bounds = MarkdownReadingRenderer.imageBounds(
            referenceWidth: pending.referenceWidth, size: image.size)
        guard let storage = textStorage, blocksDescribeStorage else { return }
        var offset = 0
        for block in renderedBlocks {
            if let image = block.images.first(where: { $0.attachment === pending.attachment }) {
                let range = NSRange(location: offset + image.location, length: 1)
                guard NSMaxRange(range) <= storage.length else { return }
                storage.beginEditing()
                storage.edited(.editedAttributes, range: range, changeInLength: 0)
                storage.endEditing()
                needsDisplay = true
                return
            }
            offset += block.text.length
        }
    }

    /// Scans storage set by a caller other than the renderer.
    func refreshTaskRanges() {
        blocksDescribeStorage = false
        renderedBlocks = []
        storageRevision &+= 1
        taskRanges.removeAll(keepingCapacity: true)
        codeRanges.removeAll(keepingCapacity: true)
        inlineCodeRanges.removeAll(keepingCapacity: true)
        guard let storage = textStorage else { return }
        storage.enumerateAttribute(.markdownTaskLine, in: NSRange(location: 0, length: storage.length)) {
            value, range, _ in
            guard let line = value as? Int else { return }
            self.taskRanges.append(
                (
                    line,
                    storage.attribute(.markdownTaskChecked, at: range.location, effectiveRange: nil) as? Bool ?? false,
                    range
                ))
        }
        storage.enumerateAttribute(.markdownCopyBlock, in: NSRange(location: 0, length: storage.length)) {
            value, range, _ in
            guard let block = value as? MarkdownCopyBlock, case .code = block.kind,
                let body = storage.attribute(.markdownCodeBody, at: range.location, effectiveRange: nil) as? String
            else { return }
            self.codeRanges.append((range, body))
        }
        storage.enumerateAttribute(.markdownInlineCode, in: NSRange(location: 0, length: storage.length)) {
            value, range, _ in
            if value as? Bool == true { self.inlineCodeRanges.append(range) }
        }
        for button in codeButtons.values { button.removeFromSuperview() }
        codeButtons.removeAll()
    }
    /// A checkbox changes decoration and copy metadata, never the displayed characters or paragraph layout.
    @discardableResult func applyTaskToggle(_ markdown: String) -> Bool {
        guard interactiveTasks, let source, let storage = textStorage else { return false }
        let oldLines = source.components(separatedBy: "\n")
        let newLines = markdown.components(separatedBy: "\n")
        guard oldLines.count == newLines.count else { return false }
        let differences = oldLines.indices.filter { oldLines[$0] != newLines[$0] }
        guard differences.count == 1, let line = differences.first,
            MarkdownReadingRenderer.togglingTask(in: source, line: line) == markdown,
            let task = taskRanges.first(where: { $0.line == line }), let options = appliedOptions
        else { return false }
        // Only the toggled block is rendered; the line comparison above
        // establishes that every other block's source is unchanged.
        let reading = NotesReadingDocument(markdown)
        guard let index = reading.blocks.firstIndex(where: { $0.id == line }) else { return false }
        let rendered = MarkdownReadingRenderer.renderBlock(
            at: index, in: reading, options: options, fonts: .shared, images: .deferred)
        var blockRange = NSRange()
        _ = storage.attribute(
            .markdownCopyBlock, at: task.range.location, longestEffectiveRange: &blockRange,
            in: NSRange(location: 0, length: storage.length))
        guard blockRange.length == rendered.text.length,
            storage.attributedSubstring(from: blockRange).string == rendered.text.string
        else { return false }
        let keys: [NSAttributedString.Key] = [
            .attachment, .strikethroughStyle, .markdownTaskChecked, .markdownCopyBlock,
        ]
        storage.beginEditing()
        for key in keys {
            storage.removeAttribute(key, range: blockRange)
            rendered.text.enumerateAttribute(key, in: NSRange(location: 0, length: rendered.text.length)) {
                value, range, _ in
                if let value {
                    storage.addAttribute(
                        key, value: value,
                        range: NSRange(location: blockRange.location + range.location, length: range.length))
                }
            }
        }
        storage.endEditing()
        self.source = markdown
        requestedSource = markdown
        if blocksDescribeStorage, let position = blockIndex(at: blockRange.location) {
            renderedBlocks[position] = rendered
            rebuildRegions(keepingButtonsBefore: storage.length)
        }
        else {
            refreshTaskRanges()
        }
        needsDisplay = true
        return true
    }

    private func blockIndex(at location: Int) -> Int? {
        var offset = 0
        for (index, block) in renderedBlocks.enumerated() {
            if offset == location { return index }
            if offset > location { return nil }
            offset += block.text.length
        }
        return nil
    }
    func taskRegions() -> [TaskRegion] {
        guard let window, !taskRanges.isEmpty else { return [] }
        let visible = visibleRect
        func rect(_ index: Int) -> NSRect {
            let screen = firstRect(forCharacterRange: NSRange(location: index, length: 1), actualRange: nil)
            return convert(window.convertFromScreen(screen), from: nil)
        }
        // Native input geometry works with either layout engine. Binary search
        // cached paragraph ranges rather than hit-testing text-container margins:
        // AppKit maps clicks in those margins to the end of the document.
        var low = 0
        var high = taskRanges.count
        while low < high {
            let middle = (low + high) / 2
            if rect(NSMaxRange(taskRanges[middle].range) - 1).maxY < visible.minY {
                low = middle + 1
            }
            else {
                high = middle
            }
        }
        var result: [TaskRegion] = []
        for task in taskRanges.dropFirst(low) {
            let leading = rect(task.range.location)
            if leading.minY > visible.maxY { break }
            let trailing = rect(NSMaxRange(task.range) - 1)
            func glyphBounds(_ index: Int, line: NSRect) -> NSRect {
                let font =
                    textStorage?.attribute(.font, at: index, effectiveRange: nil) as? NSFont
                    ?? NSFont.systemFont(ofSize: 14)
                let baseline = line.maxY + font.descender
                return NSRect(
                    x: line.minX, y: baseline - font.ascender,
                    width: line.width, height: font.ascender - font.descender)
            }
            let bodyStart = min(task.range.location + 2, NSMaxRange(task.range) - 1)
            let firstGlyph = glyphBounds(bodyStart, line: rect(bodyStart))
            let lastGlyph = glyphBounds(NSMaxRange(task.range) - 1, line: trailing)
            let frame = firstGlyph.union(lastGlyph).insetBy(dx: 0, dy: -3)
            guard frame.intersects(visible) else { continue }
            result.append(
                TaskRegion(
                    line: task.line, checked: task.checked,
                    frame: NSRect(
                        x: textContainerOrigin.x - 5, y: frame.minY,
                        width: max(0, bounds.width - textContainerOrigin.x * 2 + 10), height: max(20, frame.height)),
                    marker: NSRect(
                        x: leading.minX, y: firstGlyph.midY - 7, width: 14, height: 14)))
        }
        return result
    }
    override func copy(_ sender: Any?) {
        guard let textStorage else { return }
        let markdown = MarkdownReadingSelectionCopy.markdown(from: textStorage, selection: selectedRange())
        guard !markdown.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(markdown, forType: .string)
    }
    override func draw(_ dirtyRect: NSRect) {
        drawInlineCodeBackgrounds(in: dirtyRect)
        let code = codeRegions()
        for region in code where region.frame.intersects(dirtyRect) {
            NSColor.labelColor.withAlphaComponent(0.055).setFill()
            NSBezierPath(roundedRect: region.frame, xRadius: 8, yRadius: 8).fill()
        }
        updateCodeButtons(code)
        let regions = taskRegions()
        if let hovered = regions.first(where: { $0.line == hoverLine }) {
            NSColor.quaternaryLabelColor.withAlphaComponent(0.10).setFill()
            NSBezierPath(roundedRect: hovered.frame, xRadius: 4, yRadius: 4).fill()
        }
        super.draw(dirtyRect)
    }

    /// Document-coordinate geometry remains valid for offscreen and partially visible blocks.
    func textRangeRects(_ range: NSRange, glyphBounds: Bool = false) -> [NSRect] {
        var result: [NSRect] = []
        let font = textStorage?.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont
        func bounds(_ frame: NSRect, baseline: CGFloat) -> NSRect {
            guard glyphBounds, let font else { return frame }
            return NSRect(
                x: frame.minX, y: baseline - font.ascender,
                width: frame.width, height: font.ascender - font.descender)
        }
        if let layout = textLayoutManager, let content = layout.textContentManager,
            let start = content.location(content.documentRange.location, offsetBy: range.location),
            let end = content.location(start, offsetBy: range.length),
            let textRange = NSTextRange(location: start, end: end)
        {
            layout.ensureLayout(for: textRange)
            layout.enumerateTextSegments(in: textRange, type: .standard, options: [.rangeNotRequired]) {
                _, frame, baseline, _ in
                result.append(
                    bounds(frame, baseline: frame.minY + baseline).offsetBy(
                        dx: self.textContainerOrigin.x, dy: self.textContainerOrigin.y))
                return true
            }
        }
        else if let layout = layoutManager, let container = textContainer {
            // NSTextTable makes AppKit select its supported TextKit 1 compatibility path.
            layout.ensureLayout(for: container)
            let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            layout.enumerateEnclosingRects(
                forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container
            ) { frame, _ in
                var measured = frame
                if glyphBounds {
                    let glyph = min(
                        NSMaxRange(glyphs) - 1,
                        max(
                            glyphs.location,
                            layout.glyphIndex(for: NSPoint(x: frame.minX + 0.5, y: frame.midY), in: container)))
                    let line = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                    measured = bounds(frame, baseline: line.minY + layout.location(forGlyphAt: glyph).y)
                }
                result.append(measured.offsetBy(dx: self.textContainerOrigin.x, dy: self.textContainerOrigin.y))
            }
        }
        return result
    }

    /// Characters TextKit has laid out for the visible region, when known.
    func viewportCharacterRange() -> NSRange? {
        if let manager = textLayoutManager {
            guard let content = manager.textContentManager,
                let range = manager.textViewportLayoutController.viewportRange
            else { return nil }
            let start = content.offset(from: content.documentRange.location, to: range.location)
            return NSRange(location: start, length: content.offset(from: range.location, to: range.endLocation))
        }
        guard let layout = layoutManager, let container = textContainer else { return nil }
        let rect = visibleRect.offsetBy(dx: -textContainerOrigin.x, dy: -textContainerOrigin.y)
        return layout.characterRange(
            forGlyphRange: layout.glyphRange(forBoundingRect: rect, in: container), actualGlyphRange: nil)
    }

    func codeRegions() -> [CodeRegion] {
        var result: [CodeRegion] = []
        // Query geometry only for blocks in the viewport; asking for later
        // blocks would force layout of the document up to them.
        var candidates = codeRanges[...]
        if let viewport = viewportCharacterRange() {
            var low = 0
            var high = codeRanges.count
            while low < high {
                let middle = (low + high) / 2
                if NSMaxRange(codeRanges[middle].range) <= viewport.location {
                    low = middle + 1
                }
                else {
                    high = middle
                }
            }
            var end = low
            while end < codeRanges.count, codeRanges[end].range.location <= NSMaxRange(viewport) { end += 1 }
            candidates = codeRanges[low..<end]
        }
        NotesWorkCounters.record(.codeBlockGeometryQueries, candidates.count)
        for block in candidates {
            let range = NSRange(location: block.range.location, length: max(1, block.range.length - 1))
            let rects = textRangeRects(range)
            guard let first = rects.first else { continue }
            let extent = rects.dropFirst().reduce(first) { $0.union($1) }
            let frame = NSRect(
                x: textContainerOrigin.x, y: extent.minY - 8,
                width: max(0, bounds.width - textContainerOrigin.x * 2),
                height: max(32, extent.height + 20))
            if frame.intersects(visibleRect) {
                result.append(CodeRegion(range: block.range, body: block.body, frame: frame))
            }
        }
        return result
    }

    private func updateCodeButtons(_ regions: [CodeRegion]) {
        let visible = Set(regions.map { $0.range.location })
        for key in Array(codeButtons.keys) where !visible.contains(key) {
            codeButtons.removeValue(forKey: key)?.removeFromSuperview()
        }
        for region in regions {
            let key = region.range.location
            let button: NSButton
            if let existing = codeButtons[key] {
                button = existing
            }
            else {
                button = HoverActionButton(title: "Copy Code", target: self, action: #selector(copyCode(_:)))
                button.bezelStyle = .rounded
                button.controlSize = .small
                button.font = .systemFont(ofSize: 11)
                button.toolTip = "Copy code without Markdown fences"
                button.setAccessibilityLabel("Copy Code")
                button.setAccessibilityElement(true)
                button.setAccessibilityRole(.button)
                button.refusesFirstResponder = false
                button.tag = key
                addSubview(button)
                codeButtons[key] = button
            }
            let frame = NSRect(x: region.frame.maxX - 92, y: region.frame.minY + 4, width: 84, height: 24)
            if button.frame != frame { button.frame = frame }
        }
    }

    @objc private func copyCode(_ sender: NSButton) {
        guard let body = codeRanges.first(where: { $0.range.location == sender.tag })?.body else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(body, forType: .string)
    }
    override func accessibilityChildren() -> [Any]? {
        var children = super.accessibilityChildren() ?? []
        for button in codeButtons.values.sorted(by: { $0.tag < $1.tag })
        where !button.isHidden && button.frame.intersects(visibleRect) {
            if !children.contains(where: { ($0 as? NSView) === button }) { children.append(button) }
        }
        return children
    }
    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
            owner: self, userInfo: nil)
        tracking = area
        addTrackingArea(area)
        super.updateTrackingAreas()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
        scrollObserver = nil
        if window != nil, let clip = enclosingScrollView?.contentView {
            window?.acceptsMouseMovedEvents = true
            observedOrigin = clip.bounds.origin
            clip.postsBoundsChangedNotifications = true
            scrollObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification, object: clip, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let clip = self.enclosingScrollView?.contentView else { return }
                    if self.observedOrigin != clip.bounds.origin {
                        self.setHovered(nil)
                        for button in self.codeButtons.values { self.window?.invalidateCursorRects(for: button) }
                    }
                    self.observedOrigin = clip.bounds.origin
                }
            }
        }
    }
    private func setHovered(_ line: Int?) {
        guard hoverLine != line else { return }
        hoverLine = line
        needsDisplay = true
    }
    @discardableResult func updateHover(at point: NSPoint) -> Bool {
        // The text view's tracking area covers its button children. Give those
        // actions priority so NSTextView never replaces their hand with an I-beam.
        if let button = codeButtons.values.first(where: {
            !$0.isHidden && $0.frame.contains(point) && visibleRect.contains(point)
        }) {
            setHovered(nil)
            (button.isEnabled ? NSCursor.pointingHand : NSCursor.arrow).set()
            return true
        }
        let row = taskRegions().first { $0.frame.contains(point) }
        setHovered(row?.line)
        if row != nil {
            NSCursor.pointingHand.set()
            return true
        }
        return false
    }
    override func mouseEntered(with event: NSEvent) {
        if !updateHover(at: convert(event.locationInWindow, from: nil)) { updateTextCursor(with: event) }
    }
    override func mouseMoved(with event: NSEvent) {
        guard !updateHover(at: convert(event.locationInWindow, from: nil)) else { return }
        super.mouseMoved(with: event)
        updateTextCursor(with: event)
    }
    override func cursorUpdate(with event: NSEvent) {
        guard !updateHover(at: convert(event.locationInWindow, from: nil)) else { return }
        super.cursorUpdate(with: event)
        updateTextCursor(with: event)
    }
    private func updateTextCursor(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let index = characterIndexForInsertion(at: point)
        let linked =
            index < (textStorage?.length ?? 0)
            && textStorage?.attribute(.link, at: index, effectiveRange: nil) != nil
        (linked ? NSCursor.pointingHand : NSCursor.iBeam).set()
    }
    override func mouseExited(with event: NSEvent) {
        setHovered(nil)
        super.mouseExited(with: event)
    }
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let index = characterIndexForInsertion(at: point)
        let linked =
            index < (textStorage?.length ?? 0) && textStorage?.attribute(.link, at: index, effectiveRange: nil) != nil
        guard configuration?.changed != nil,
            event.modifierFlags.intersection([.shift, .command, .option, .control]).isEmpty,
            let row = Self.taskTarget(at: point, regions: taskRegions(), hasLink: linked, clickCount: event.clickCount),
            let next = window?.nextEvent(
                matching: [.leftMouseDragged, .leftMouseUp], until: .distantFuture, inMode: .eventTracking,
                dequeue: false), next.type == .leftMouseUp
        else {
            super.mouseDown(with: event)
            return
        }
        _ = window?.nextEvent(matching: .leftMouseUp)
        updateHover(at: point)
        toggleTask(line: row.line)
    }
    /// Task changes apply only while the shown text is the latest the caller
    /// supplied, so a pending render never lets older content overwrite it.
    @discardableResult func toggleTask(line: Int) -> Bool {
        guard let source, let changed = configuration?.changed, renderTask == nil, source == requestedSource,
            appliedOptions == requestedOptions
        else { return false }
        changed(MarkdownReadingRenderer.togglingTask(in: source, line: line))
        return true
    }
    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        guard configuration?.changed != nil else { return super.accessibilityCustomActions() }
        return taskRegions().map { row in
            NSAccessibilityCustomAction(name: row.checked ? "Mark to-do incomplete" : "Mark to-do complete") {
                [weak self] in
                self?.toggleTask(line: row.line) ?? false
            }
        }
    }
    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let url = link as? URL ?? (link as? String).flatMap(URL.init(string:)) else { return true }
        if url.scheme == "gday-time", let time = Double(url.host ?? ""), time.isFinite, time >= 0 {
            configuration?.play(time)
        }
        else if url.scheme == "gday-task", let line = Int(url.host ?? "") {
            toggleTask(line: line)
        }
        else if url.scheme == "gday-image", let configuration,
            let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: {
                $0.name == "path"
            })?.value,
            let image = try? NotesAssets.safeURL(relativePath: path, directory: configuration.directory)
        {
            showImage(image)
        }
        else if url.scheme == nil, let configuration,
            let image = try? NotesAssets.safeURL(relativePath: url.path, directory: configuration.directory)
        {
            showImage(image)
        }
        else if ["https", "http", "mailto"].contains(url.scheme?.lowercased() ?? "") {
            NSWorkspace.shared.open(url)
        }
        return true
    }
    private func showImage(_ image: URL) {
        guard NotesImageStore.isImage(image) else {
            NSSound.beep()
            return
        }
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 520),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        panel.title = image.lastPathComponent
        guard let preview = QLPreviewView(frame: panel.contentView!.bounds, style: .normal) else { return }
        preview.autoresizingMask = [.width, .height]
        preview.previewItem = image as NSURL
        panel.contentView?.addSubview(preview)
        imagePreviewWindow?.close()
        imagePreviewWindow = NSWindowController(window: panel)
        panel.center()
        imagePreviewWindow?.showWindow(nil)
    }
}

/// Rendered text for one Markdown block, with the regions the view needs,
/// relative to the block start. Immutable once built, so it can move between
/// the render task and the main actor and be reused by later renders. Table
/// column widths are the exception: the view sets them on the main actor.
struct MarkdownRenderedBlock: @unchecked Sendable {
    struct Key: Equatable {
        var source: String
        /// The parsed block, including whitespace the copy source trims.
        var content: NotesReadingDocument.Content
        var time: TimeInterval?
        var first: Bool
        var taskLine: Int?
    }
    let key: Key
    let text: NSAttributedString
    let tasks: [(line: Int, checked: Bool, range: NSRange)]
    let code: (range: NSRange, body: String)?
    let inlineCode: [NSRange]
    let images: [MarkdownPendingImage]
    var table: MarkdownTableLayout?
    /// False when an image fell back to its text; later renders check the file again.
    var reusable = true
}

struct MarkdownRenderedDocument: @unchecked Sendable {
    var blocks: [MarkdownRenderedBlock]
    /// Leading and trailing blocks taken unchanged from the previous render.
    var reusedPrefix = 0
    var reusedSuffix = 0
}

/// An image attachment shown at its final size before its thumbnail is decoded.
final class MarkdownPendingImage: @unchecked Sendable {
    let attachment: NSTextAttachment
    let url: URL
    let referenceWidth: Double?
    let location: Int
    /// Main actor only: a thumbnail request has been scheduled.
    var requested = false
    init(attachment: NSTextAttachment, url: URL, referenceWidth: Double?, location: Int) {
        self.attachment = attachment
        self.url = url
        self.referenceWidth = referenceWidth
        self.location = location
    }
}

/// Bold and italic variants of the reader's fonts, converted once on the main
/// actor so rendering can run elsewhere without the shared font manager.
struct MarkdownReadingFonts: @unchecked Sendable {
    private struct Key: Hashable {
        var name: String
        var size: CGFloat
        var trait: UInt
    }
    private var converted: [Key: NSFont] = [:]

    @MainActor static let shared: MarkdownReadingFonts = {
        var fonts = MarkdownReadingFonts()
        let bases: [NSFont] = [
            .systemFont(ofSize: 14), .boldSystemFont(ofSize: 14),
            .systemFont(ofSize: 26, weight: .semibold), .systemFont(ofSize: 21, weight: .semibold),
            .systemFont(ofSize: 17, weight: .semibold),
        ]
        for base in bases {
            let bold = fonts.store(base, .boldFontMask)
            fonts.store(base, .italicFontMask)
            fonts.store(bold, .italicFontMask)
        }
        return fonts
    }()

    @MainActor @discardableResult private mutating func store(_ font: NSFont, _ trait: NSFontTraitMask) -> NSFont {
        let result = NSFontManager.shared.convert(font, toHaveTrait: trait)
        converted[Key(name: font.fontName, size: font.pointSize, trait: trait.rawValue)] = result
        return result
    }

    func convert(_ font: NSFont, toHaveTrait trait: NSFontTraitMask) -> NSFont {
        if let result = converted[Key(name: font.fontName, size: font.pointSize, trait: trait.rawValue)] {
            return result
        }
        // The shared table covers every reader font; others convert by descriptor on any thread.
        let symbolic: NSFontDescriptor.SymbolicTraits = trait.contains(.boldFontMask) ? .bold : .italic
        let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(symbolic))
        return NSFont(descriptor: descriptor, size: font.pointSize) ?? font
    }
}

/// Reading-view thumbnails, decoded off the main actor and shared across renders.
enum MarkdownReadingThumbnails {
    private final class Entry {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }
    nonisolated(unsafe) private static let cache: NSCache<NSString, Entry> = {
        let cache = NSCache<NSString, Entry>()
        cache.countLimit = 64
        return cache
    }()
    static let maximumPixelSize = 1200

    private static func key(_ url: URL) -> NSString? {
        guard let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        else { return nil }
        return "\(url.path)|\(modified.timeIntervalSinceReferenceDate)" as NSString
    }

    /// Files whose header was readable but whose pixels were not, by version.
    nonisolated(unsafe) private static var failures: Set<String> = []
    private static let failuresLock = NSLock()

    /// Whether this version of the file already failed to decode. A changed
    /// file has a new modification date and is tried again.
    static func failed(_ url: URL) -> Bool {
        guard let key = key(url) else { return false }
        return failuresLock.withLock { failures.contains(key as String) }
    }

    static func recordFailure(_ url: URL) {
        guard let key = key(url) else { return }
        _ = failuresLock.withLock { failures.insert(key as String) }
    }

    static func cached(_ url: URL) -> CGImage? {
        key(url).flatMap { cache.object(forKey: $0)?.image }
    }

    /// The thumbnail size, read from the image header without decoding pixels.
    static func thumbnailSize(_ url: URL) -> CGSize? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
            let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
            width > 0, height > 0
        else { return nil }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let size = orientation >= 5 ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
        let scale = min(1, Double(maximumPixelSize) / max(size.width, size.height))
        return CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
    }

    static func decode(_ url: URL) -> CGImage? {
        NotesWorkCounters.record(.thumbnailDecodes)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let bitmap = CGImageSourceCreateThumbnailAtIndex(
                source, 0,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize,
                ] as CFDictionary)
        else { return nil }
        if let key = key(url) { cache.setObject(Entry(bitmap), forKey: key) }
        return bitmap
    }

    @concurrent static func thumbnail(for url: URL) async -> CGImage? {
        cached(url) ?? decode(url)
    }
}

enum MarkdownReadingRenderer {
    enum ImageLoading {
        /// Decode while rendering, for callers that need the complete text at once.
        case synchronous
        /// Reserve the final size and leave decoding to the view.
        case deferred
    }

    static func togglingTask(in source: String, line: Int) -> String {
        var document = NotesDocument(source)
        guard document.lines.indices.contains(line) else { return source }
        let text = document.lines[line].text as NSString
        guard let match = taskToggle.firstMatch(in: text as String, range: NSRange(location: 0, length: text.length))
        else { return source }
        let range = match.range(at: 1)
        let replacement = text.substring(with: range) == " " ? "x" : " "
        let global = NSRange(location: document.range(of: line).location + range.location, length: range.length)
        document.replace(global, with: replacement, clock: nil, phraseClock: nil)
        return document.markdown
    }
    private static let taskToggle = try! NSRegularExpression(pattern: #"^\s*(?:[-+*]|\d+\.)\s+\[([ xX])\]"#)
    private static let citation = try! NSRegularExpression(
        pattern: #"[\[【](\d+(?::\d{2}){1,2})(?:\s*[-–—‑]\s*\d+(?::\d{2}){1,2})?[\]】]"#)
    private static let listPrefix = try! NSRegularExpression(pattern: #"^\s*(?:[-+*]|\d+\.)\s+(?:\[[ xX]\]\s*)?"#)

    static func citationTime(_ value: String) -> TimeInterval? {
        let components = value.split(separator: ":", omittingEmptySubsequences: false)
        let parts = components.compactMap { Double($0) }
        guard parts.count == components.count, (2...3).contains(parts.count),
            parts.allSatisfy({ $0.isFinite && $0 >= 0 }),
            parts.last! < 60, parts.count == 2 || parts[1] < 60
        else { return nil }
        let total = parts.reduce(0) { $0 * 60 + $1 }
        return total.isFinite && total <= Double(Int.max / 2) ? total : nil
    }

    private static let uncheckedTask = taskImage(checked: false)
    private static let checkedTask = taskImage(checked: true)
    private static func taskImage(checked: Bool) -> NSImage {
        NSImage(size: NSSize(width: 14, height: 14), flipped: true) { bounds in
            let box = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75), xRadius: 2.5, yRadius: 2.5)
            if checked {
                NSColor.controlAccentColor.setFill()
                box.fill()
                NSColor.white.setStroke()
                let check = NSBezierPath()
                check.lineWidth = 1.6
                check.lineCapStyle = .round
                check.move(to: NSPoint(x: 3, y: 7))
                check.line(to: NSPoint(x: 6, y: 10))
                check.line(to: NSPoint(x: 11, y: 4))
                check.stroke()
            }
            else {
                NSColor.secondaryLabelColor.setStroke()
                box.lineWidth = 1.2
                box.stroke()
            }
            return true
        }
    }

    static func inline(_ source: String, font: NSFont, fonts: MarkdownReadingFonts = .init())
        -> NSMutableAttributedString
    {
        let copyContext = MarkdownInlineCopyContext(source: source)
        let parsed = copyContext.map.parsed
        // An explicit scope keeps Foundation's inline intent on every thread;
        // the default-scope lookup differs off the main thread.
        let converted =
            (try? NSAttributedString(parsed, including: \.appKit)) ?? NSAttributedString(parsed)
        let result = NSMutableAttributedString(attributedString: converted)
        let full = NSRange(location: 0, length: result.length)
        result.addAttributes(
            [.font: font, .foregroundColor: NSColor.labelColor, .markdownInlineCopy: copyContext], range: full)
        // Foundation carries inline intent; apply the native font traits explicitly.
        var offset = 0
        var codeRanges: [NSRange] = []
        for run in parsed.runs {
            let length = String(parsed[run.range].characters).utf16.count
            let range = NSRange(location: offset, length: length)
            var styled = font
            if run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true {
                styled = fonts.convert(styled, toHaveTrait: .boldFontMask)
            }
            if run.inlinePresentationIntent?.contains(.emphasized) == true {
                styled = fonts.convert(styled, toHaveTrait: .italicFontMask)
            }
            if run.inlinePresentationIntent?.contains(.code) == true {
                codeRanges.append(range)
                styled = .monospacedSystemFont(ofSize: font.pointSize * 0.9, weight: .regular)
                result.addAttribute(.markdownInlineCode, value: true, range: range)
            }
            result.addAttribute(.font, value: styled, range: range)
            offset += length
        }
        let string = result.string as NSString
        // Compute labels and adjacency before any replacements: NSTextStorage
        // can expose an NSString view backed by its changing characters.
        let citations = citation.matches(in: result.string, range: full).compactMap {
            match -> (NSRange, String, URL, Bool)? in
            guard !codeRanges.contains(where: { NSIntersectionRange($0, match.range).length > 0 }),
                result.attribute(.link, at: match.range.location, effectiveRange: nil) == nil,
                let time = citationTime(string.substring(with: match.range(at: 1))),
                let url = URL(string: "gday-time://\(Int(time))")
            else { return nil }
            let adjacent =
                NSMaxRange(match.range) < string.length
                && ["[", "【"].contains(
                    string.substring(with: NSRange(location: NSMaxRange(match.range), length: 1)))
            return (match.range, string.substring(with: match.range(at: 1)), url, adjacent)
        }
        copyContext.edits = citations.map { range, label, _, adjacent in
            .init(original: range, replacementLength: label.utf16.count + (adjacent ? 1 : 0))
        }
        for (range, label, url, adjacent) in citations.reversed() {
            var attributes = result.attributes(at: range.location, effectiveRange: nil)
            attributes[.link] = url
            let replacement = NSMutableAttributedString(string: label, attributes: attributes)
            if adjacent {
                replacement.append(
                    NSAttributedString(string: " ", attributes: [.font: font, .markdownInlineCopy: copyContext]))
            }
            result.replaceCharacters(in: range, with: replacement)
        }
        MarkdownInlineCodeAppearance.applyPadding(to: result)
        return result
    }

    /// Width follows the reference, capped at the thumbnail's natural size.
    static func imageBounds(referenceWidth: Double?, size: CGSize) -> NSRect {
        let width = min(CGFloat(referenceWidth ?? 480), size.width)
        return NSRect(x: 0, y: 0, width: width, height: width * size.height / max(1, size.width))
    }

    /// The complete document, for callers that need it synchronously.
    static func render(
        _ source: String, timestamps: Bool, emptyMessage: String, directory: URL,
        interactiveTasks: Bool
    ) -> NSAttributedString {
        let options = MarkdownReadingOptions(
            timestamps: timestamps, emptyMessage: emptyMessage, directory: directory,
            interactiveTasks: interactiveTasks)
        let document = renderBlocks(source, options: options, reusing: [], fonts: .init(), images: .synchronous)
        let result = NSMutableAttributedString()
        for block in document.blocks { result.append(block.text) }
        if result.length == 0 {
            result.append(
                NSAttributedString(
                    string: emptyMessage,
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.secondaryLabelColor,
                    ]))
        }
        return result
    }

    @concurrent static func renderDocument(
        _ source: String, options: MarkdownReadingOptions, reusing previous: [MarkdownRenderedBlock],
        fonts: MarkdownReadingFonts
    ) async -> MarkdownRenderedDocument {
        renderBlocks(source, options: options, reusing: previous, fonts: fonts, images: .deferred)
    }

    /// Renders the blocks whose keys differ from the previous render. Streaming
    /// output changes only its tail, so completed blocks are reused unchanged.
    static func renderBlocks(
        _ source: String, options: MarkdownReadingOptions, reusing previous: [MarkdownRenderedBlock],
        fonts: MarkdownReadingFonts, images: ImageLoading
    ) -> MarkdownRenderedDocument {
        let reading = NotesReadingDocument(source)
        let keys = reading.blocks.indices.map { key(at: $0, in: reading, options: options) }
        var prefix = 0
        while prefix < min(keys.count, previous.count), previous[prefix].reusable, previous[prefix].key == keys[prefix]
        {
            prefix += 1
        }
        var suffix = 0
        while suffix < min(keys.count, previous.count) - prefix,
            previous[previous.count - 1 - suffix].reusable,
            previous[previous.count - 1 - suffix].key == keys[keys.count - 1 - suffix]
        {
            suffix += 1
        }
        var blocks = Array(previous.prefix(prefix))
        blocks.reserveCapacity(keys.count)
        for index in prefix..<(keys.count - suffix) {
            blocks.append(
                renderBlock(at: index, in: reading, key: keys[index], options: options, fonts: fonts, images: images))
        }
        blocks += previous.suffix(suffix)
        return MarkdownRenderedDocument(blocks: blocks, reusedPrefix: prefix, reusedSuffix: suffix)
    }

    private static func blockLines(at index: Int, in reading: NotesReadingDocument) -> [String] {
        let blocks = reading.blocks
        let endLine = index + 1 < blocks.count ? blocks[index + 1].id : reading.lineTexts.count
        var lines = Array(reading.lineTexts[blocks[index].id..<endLine])
        while lines.last?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true { lines.removeLast() }
        return lines
    }

    private static func key(at index: Int, in reading: NotesReadingDocument, options: MarkdownReadingOptions)
        -> MarkdownRenderedBlock.Key
    {
        let block = reading.blocks[index]
        var taskLine: Int?
        if options.interactiveTasks, case .list(_, let bullet) = block.content, ["☐", "☑"].contains(bullet) {
            taskLine = block.id
        }
        return .init(
            source: blockLines(at: index, in: reading).joined(separator: "\n"), content: block.content,
            time: options.timestamps ? block.time : nil, first: index == 0, taskLine: taskLine)
    }

    static func renderBlock(
        at index: Int, in reading: NotesReadingDocument, options: MarkdownReadingOptions,
        fonts: MarkdownReadingFonts, images: ImageLoading
    ) -> MarkdownRenderedBlock {
        renderBlock(
            at: index, in: reading, key: key(at: index, in: reading, options: options), options: options,
            fonts: fonts, images: images)
    }

    private static func renderBlock(
        at blockIndex: Int, in reading: NotesReadingDocument, key: MarkdownRenderedBlock.Key,
        options: MarkdownReadingOptions, fonts: MarkdownReadingFonts, images: ImageLoading
    ) -> MarkdownRenderedBlock {
        NotesWorkCounters.record(.renderedBlocks)
        let block = reading.blocks[blockIndex]
        let blockLines = blockLines(at: blockIndex, in: reading)
        let blockSource = key.source
        let bodyFont = NSFont.systemFont(ofSize: 14)
        var copyKind = MarkdownCopyBlock.Kind.text(prefix: "")
        var codeBody: String?
        var pendingImages: [MarkdownPendingImage] = []
        var imageFellBack = false
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineHeightMultiple = 1.35
        paragraph.paragraphSpacing = 10
        var value: NSMutableAttributedString
        switch block.content {
        case .text(let text), .literal(let text): value = inline(text, font: bodyFont, fonts: fonts)
        case .heading(let text, let level):
            copyKind = .text(prefix: String(repeating: "#", count: level) + " ")
            value = inline(
                text, font: .systemFont(ofSize: level == 1 ? 26 : (level == 2 ? 21 : 17), weight: .semibold),
                fonts: fonts)
            paragraph.paragraphSpacingBefore = key.first ? 0 : 14
            paragraph.paragraphSpacing = 10
        case .list(let text, let bullet):
            let prefixRange = listPrefix.firstMatch(
                in: blockSource, range: NSRange(location: 0, length: (blockSource as NSString).length)
            ).map { (blockSource as NSString).substring(with: $0.range) }
            copyKind = .text(prefix: prefixRange ?? "- ")
            value = inline(text, font: bodyFont, fonts: fonts)
            value.insert(
                NSAttributedString(
                    string: bullet + "\t", attributes: [.font: bodyFont, .foregroundColor: NSColor.labelColor]),
                at: 0)
            let listIndent: CGFloat = bullet == "•" ? 18 : 22
            if bullet == "•" {
                value.addAttribute(
                    .font, value: NSFont.systemFont(ofSize: bodyFont.pointSize + 1),
                    range: NSRange(location: 0, length: 1))
            }
            paragraph.headIndent = listIndent
            paragraph.tabStops = [NSTextTab(textAlignment: .left, location: listIndent)]
            paragraph.paragraphSpacing = 4
            if options.interactiveTasks && ["☐", "☑"].contains(bullet) {
                let attachment = NSTextAttachment()
                attachment.image = bullet == "☑" ? checkedTask : uncheckedTask
                attachment.bounds = NSRect(x: 0, y: -2, width: 14, height: 14)
                value.replaceCharacters(
                    in: NSRange(location: 0, length: 1), with: NSAttributedString(attachment: attachment))
                value.addAttribute(.font, value: bodyFont, range: NSRange(location: 0, length: 1))
                value.addAttributes(
                    [.markdownTaskLine: block.id, .markdownTaskChecked: bullet == "☑"],
                    range: NSRange(location: 0, length: value.length))
            }
            if bullet == "☑" {
                value.addAttribute(
                    .strikethroughStyle, value: NSUnderlineStyle.single.rawValue,
                    range: NSRange(location: 2, length: max(0, value.length - 2)))
            }
        case .quote(let text):
            copyKind = .text(prefix: "> ")
            value = inline(text, font: bodyFont, fonts: fonts)
            value.insert(NSAttributedString(string: "│  ", attributes: [.font: bodyFont]), at: 0)
            value.addAttribute(
                .foregroundColor, value: NSColor.secondaryLabelColor,
                range: NSRange(location: 0, length: value.length))
            paragraph.headIndent = 18
        case .code(let text):
            codeBody = text
            let firstLine = blockLines.first ?? "```"
            let language = String(firstLine.drop(while: { $0 == "`" || $0 == "~" || $0.isWhitespace }))
            copyKind = .code(language: language)
            value = NSMutableAttributedString(
                string: text,
                attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
                    .foregroundColor: NSColor.labelColor,
                ])
            paragraph.lineHeightMultiple = 1.2
            paragraph.paragraphSpacing = 0
            paragraph.firstLineHeadIndent = 12
            paragraph.headIndent = 12
            // The copy action floats beside the code. Reserve its width
            // while wrapping so long lines cannot run behind the button.
            paragraph.tailIndent = -104
        case .divider:
            copyKind = .atomic
            value = NSMutableAttributedString(
                string: "────────────────────────",
                attributes: [
                    .foregroundColor: NSColor.separatorColor, .font: bodyFont,
                ])
        case .table(let rows, let alignments):
            let result = NSMutableAttributedString()
            var copyCells: [MarkdownCopyBlock.Cell] = []
            var columns = Array(repeating: [NSTextTableBlock](), count: alignments.count)
            var natural: [[CGFloat]] = []
            var minimum = Array(repeating: CGFloat(0), count: alignments.count)
            let table = NSTextTable()
            table.numberOfColumns = alignments.count
            table.collapsesBorders = true
            table.layoutAlgorithm = .fixedLayoutAlgorithm
            for (rowIndex, row) in rows.enumerated() {
                natural.append([])
                for (column, cell) in row.enumerated() {
                    let block = NSTextTableBlock(
                        table: table, startingRow: rowIndex, rowSpan: 1,
                        startingColumn: column, columnSpan: 1)
                    block.setWidth(6, type: .absoluteValueType, for: .padding)
                    block.setWidth(0.5, type: .absoluteValueType, for: .border)
                    block.setBorderColor(.separatorColor)
                    // Equal columns until a reading view fits them to its width.
                    block.setValue(100 / CGFloat(max(1, alignments.count)), type: .percentageValueType, for: .width)
                    columns[column].append(block)
                    if rowIndex == 0 { block.backgroundColor = .quaternaryLabelColor }
                    let style = NSMutableParagraphStyle()
                    style.textBlocks = [block]
                    style.lineHeightMultiple = 1.35
                    style.alignment =
                        alignments[column] == .trailing ? .right : (alignments[column] == .center ? .center : .left)
                    let cellFont = rowIndex == 0 ? NSFont.boldSystemFont(ofSize: 14) : bodyFont
                    let cellText = inline(cell, font: cellFont, fonts: fonts)
                    let context =
                        cellText.length > 0
                        ? cellText.attribute(.markdownInlineCopy, at: 0, effectiveRange: nil)
                            as? MarkdownInlineCopyContext : nil
                    copyCells.append(
                        .init(
                            range: NSRange(location: result.length, length: cellText.length),
                            row: rowIndex, column: column,
                            context: context ?? MarkdownInlineCopyContext(source: cell)))
                    let measured = MarkdownTableLayout.measure(cellText, source: cell, font: cellFont)
                    natural[rowIndex].append(measured.natural)
                    minimum[column] = max(minimum[column], measured.minimum)
                    cellText.append(NSAttributedString(string: "\n"))
                    cellText.addAttribute(
                        .paragraphStyle, value: style, range: NSRange(location: 0, length: cellText.length))
                    result.append(cellText)
                }
            }
            result.addAttribute(
                .markdownCopyBlock, value: MarkdownCopyBlock(source: blockSource, kind: .table, cells: copyCells),
                range: NSRange(location: 0, length: result.length))
            var rendered = finished(key: key, text: result, pendingImages: [])
            rendered.table = MarkdownTableLayout(columns: columns, natural: natural, minimum: minimum)
            return rendered
        case .image(let reference):
            copyKind = .atomic
            if let attachment = image(reference, directory: options.directory, loading: images, pending: &pendingImages)
            {
                value = attachment
            }
            else {
                value = inline(
                    reference.alt.isEmpty ? "Image unavailable" : reference.alt, font: bodyFont, fonts: fonts)
                imageFellBack = true
            }
        }
        var timestampLength = 0
        if options.timestamps, let time = block.time {
            let prefix = NSMutableAttributedString(
                string: NotesDocument.displayTimestamp(time) + "  ",
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
                    .link: URL(string: "gday-time://\(Int(time))")!,
                ])
            value.insert(prefix, at: 0)
            timestampLength = prefix.length
            if case .list = block.content {
                // The timestamp precedes the marker. A tab stop behind that
                // prefix prevents TextKit from laying out the item's text.
                let indent = paragraph.headIndent + ceil(prefix.size().width)
                paragraph.headIndent = indent
                paragraph.tabStops = [NSTextTab(textAlignment: .left, location: indent)]
            }
        }
        value.append(NSAttributedString(string: "\n"))
        value.addAttribute(
            .markdownCopyBlock, value: MarkdownCopyBlock(source: blockSource, kind: copyKind),
            range: NSRange(location: 0, length: value.length))
        value.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: value.length))
        if let codeBody {
            value.addAttribute(
                .markdownCodeBody, value: codeBody, range: NSRange(location: 0, length: value.length))
            let string = value.string as NSString
            let first = string.paragraphRange(for: NSRange(location: 0, length: 0))
            let last = string.paragraphRange(for: NSRange(location: max(0, value.length - 1), length: 0))
            let top = paragraph.mutableCopy() as! NSMutableParagraphStyle
            top.paragraphSpacingBefore = 12
            if first == last { top.paragraphSpacing = 22 }
            value.addAttribute(.paragraphStyle, value: top, range: first)
            if first != last {
                let bottom = paragraph.mutableCopy() as! NSMutableParagraphStyle
                bottom.paragraphSpacing = 22
                value.addAttribute(.paragraphStyle, value: bottom, range: last)
            }
        }
        let shifted = pendingImages.map {
            MarkdownPendingImage(
                attachment: $0.attachment, url: $0.url, referenceWidth: $0.referenceWidth,
                location: $0.location + timestampLength)
        }
        var rendered = finished(key: key, text: value, pendingImages: shifted)
        rendered.reusable = !imageFellBack
        return rendered
    }

    private static func image(
        _ reference: NotesImageReference, directory: URL, loading: ImageLoading, pending: inout [MarkdownPendingImage]
    ) -> NSMutableAttributedString? {
        guard let url = try? NotesAssets.safeURL(relativePath: reference.displayPath, directory: directory) else {
            return nil
        }
        let attachment = NSTextAttachment()
        if let bitmap = MarkdownReadingThumbnails.cached(url)
            ?? (loading == .synchronous ? MarkdownReadingThumbnails.decode(url) : nil)
        {
            let image = NSImage(cgImage: bitmap, size: .zero)
            attachment.image = image
            attachment.bounds = imageBounds(referenceWidth: reference.width, size: image.size)
        }
        else {
            guard loading == .deferred, !MarkdownReadingThumbnails.failed(url),
                let size = MarkdownReadingThumbnails.thumbnailSize(url)
            else { return nil }
            let bounds = imageBounds(referenceWidth: reference.width, size: size)
            // A transparent image of the final size keeps layout stable until the thumbnail arrives.
            attachment.image = NSImage(size: bounds.size)
            attachment.bounds = bounds
            pending.append(
                MarkdownPendingImage(attachment: attachment, url: url, referenceWidth: reference.width, location: 0))
        }
        let value = NSMutableAttributedString(attributedString: NSAttributedString(attachment: attachment))
        var link = URLComponents()
        link.scheme = "gday-image"
        link.host = "original"
        link.queryItems = [URLQueryItem(name: "path", value: reference.originalPath)]
        if let url = link.url {
            value.addAttribute(.link, value: url, range: NSRange(location: 0, length: value.length))
        }
        return value
    }

    /// Collects the block's regions with the same attribute scans the view
    /// would run over the whole document.
    private static func finished(
        key: MarkdownRenderedBlock.Key, text: NSAttributedString, pendingImages: [MarkdownPendingImage]
    ) -> MarkdownRenderedBlock {
        let full = NSRange(location: 0, length: text.length)
        var tasks: [(line: Int, checked: Bool, range: NSRange)] = []
        text.enumerateAttribute(.markdownTaskLine, in: full) { value, range, _ in
            guard let line = value as? Int else { return }
            tasks.append(
                (
                    line,
                    text.attribute(.markdownTaskChecked, at: range.location, effectiveRange: nil) as? Bool ?? false,
                    range
                ))
        }
        var code: (range: NSRange, body: String)?
        text.enumerateAttribute(.markdownCopyBlock, in: full) { value, range, _ in
            guard let block = value as? MarkdownCopyBlock, case .code = block.kind,
                let body = text.attribute(.markdownCodeBody, at: range.location, effectiveRange: nil) as? String
            else { return }
            code = (range, body)
        }
        var inlineCode: [NSRange] = []
        text.enumerateAttribute(.markdownInlineCode, in: full) { value, range, _ in
            if value as? Bool == true { inlineCode.append(range) }
        }
        return MarkdownRenderedBlock(
            key: key, text: text, tasks: tasks, code: code, inlineCode: inlineCode, images: pendingImages)
    }
}

extension NSAttributedString.Key {
    static let markdownTaskLine = NSAttributedString.Key("GdayMarkdownTaskLine")
    static let markdownTaskChecked = NSAttributedString.Key("GdayMarkdownTaskChecked")
    static let markdownCodeBody = NSAttributedString.Key("GdayMarkdownCodeBody")
}
