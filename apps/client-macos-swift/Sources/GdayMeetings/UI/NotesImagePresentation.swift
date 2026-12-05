import AppKit
import QuickLookUI

/// Decorations preserve the editor's Markdown and native UTF-16 selection ranges.
@MainActor final class NotesImagePresentation: NSObject {
    weak var text: NotesTextView?
    var views: [NotesImageView] = []
    /// The references and width the current decorations were built for.
    private var signature: (references: [NotesImageReference], width: CGFloat)?
    private var references: [NotesImageReference] = []
    private var referencesDirty = true
    private let parseReferences: (String) -> [NotesImageReference]
    private var pendingEdits: [(NSRange, Int)] = []
    private var proposedEdit: (range: NSRange, replacement: String, affectsReferences: Bool)?
    private static let spacingKey = NSAttributedString.Key("GdayNotesImageSpacing")
    private var prepared: [String: NotesPreparedImage] = [:]
    private var preparationTask: Task<Void, Never>?
    private var preparationKey: String?
    private var preparationReady = false
    private var preparationInFlight = false
    private var preparationGeneration: UInt64 = 0
    func waitForPreparation() async {
        // Native layout can change the requested width while preparation yields.
        // Wait for the replacement as well, rather than just the canceled request.
        while let task = preparationTask {
            let generation = preparationGeneration
            await task.value
            if generation == preparationGeneration { return }
        }
    }

    init(text: NotesTextView, parseReferences: @escaping (String) -> [NotesImageReference] = NotesImageReference.parse)
    {
        self.text = text
        self.parseReferences = parseReferences
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(storageDidProcessEditing(_:)),
            name: NSTextStorage.didProcessEditingNotification, object: text.textStorage)
    }
    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func storageDidProcessEditing(_ notification: Notification) {
        guard let storage = notification.object as? NSTextStorage,
            storage.editedMask.contains(.editedCharacters)
        else { return }
        // A processed range can be the union of several character and attribute
        // edits. Rebase only a matching native edit; otherwise reconcile parsed
        // references without treating that union as deleted text.
        defer { proposedEdit = nil }
        guard let proposedEdit else {
            referencesDirty = true
            return
        }
        // Attribute fixing widens the processed range to whole paragraphs, so
        // accept a wider range only when it stays within the edited paragraph.
        let processed = storage.editedRange
        let replacement = NSRange(location: proposedEdit.range.location, length: proposedEdit.replacement.utf16.count)
        let string = storage.string as NSString
        guard NSMaxRange(replacement) <= string.length,
            storage.changeInLength == replacement.length - proposedEdit.range.length,
            processed.location <= replacement.location, NSMaxRange(processed) >= NSMaxRange(replacement),
            NSIntersectionRange(processed, string.paragraphRange(for: replacement)) == processed,
            string.substring(with: replacement) == proposedEdit.replacement
        else {
            referencesDirty = true
            return
        }
        let replacesDocument =
            proposedEdit.range.location == 0
            && proposedEdit.range.length == storage.length - storage.changeInLength
        let unchangedImage = views.contains {
            $0.reference.range == proposedEdit.range && $0.reference.markdown == proposedEdit.replacement
        }
        if !proposedEdit.affectsReferences && !replacesDocument && !unchangedImage {
            // Text away from image and code-fence lines only moves the references.
            rebase(after: proposedEdit.range, replacementLength: replacement.length)
            return
        }
        referencesDirty = true
        if !replacesDocument && !unchangedImage {
            pendingEdits.append((proposedEdit.range, replacement.length))
        }
    }

    private func rebase(after range: NSRange, replacementLength: Int) {
        let delta = replacementLength - range.length
        guard delta != 0 else { return }
        let decorated = signature?.references == references
        for index in references.indices where references[index].range.location >= NSMaxRange(range) {
            references[index].range.location += delta
        }
        for view in views where view.reference.range.location >= NSMaxRange(range) {
            view.reference.range.location += delta
        }
        // Paragraph spacing moves with its characters, so shifted decorations stay current.
        if decorated { signature?.references = references }
    }

    /// Whether an edit can create, remove, or change an image reference or the
    /// code fences that exclude one. Image references occupy a whole line.
    private static func mayAffectReferences(in source: NSString, range: NSRange, replacement: String) -> Bool {
        guard NSMaxRange(range) <= source.length else { return true }
        // Line breaks and fence characters change block structure.
        let structural = CharacterSet(charactersIn: "\n\r\u{0B}\u{0C}\u{85}\u{2028}\u{2029}`~")
        if replacement.rangeOfCharacter(from: structural) != nil
            || source.rangeOfCharacter(from: structural, options: [], range: range).location != NSNotFound
        {
            return true
        }
        let line = source.lineRange(for: range)
        let before = source.substring(with: line) as NSString
        let relative = NSRange(location: range.location - line.location, length: range.length)
        let after = before.replacingCharacters(in: relative, with: replacement)
        func referenceLike(_ text: String) -> Bool {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            return text.contains("![") || text.contains("<a") || trimmed.first == "`" || trimmed.first == "~"
        }
        return referenceLike(before as String) || referenceLike(after)
    }

    func prepare(refreshAssets: Bool = true) {
        guard let text, let directory = text.editor?.directory, let storage = text.textStorage else { return }
        let width = max(40, text.bounds.width - text.textContainerInset.width * 2 - 10)
        reconcileRanges()
        let requested = references
        let assetKey = references.map(\.markdown).joined(separator: "\n") + "@\(width)"
        if preparationKey != assetKey || (refreshAssets && !preparationInFlight) {
            NotesWorkCounters.record(.imagePreparationRequests)
            preparationGeneration &+= 1
            preparationInFlight = true
            preparationKey = assetKey
            preparationReady = false
            preparationTask?.cancel()
            preparationTask = Task { [weak self] in
                let result = await NotesImagePreparation.shared.prepare(requested, width: width, directory: directory)
                guard let self, !Task.isCancelled, self.preparationKey == assetKey else { return }
                let changed = self.prepared.mapValues(\.version) != result.mapValues(\.version)
                self.prepared = result
                self.preparationInFlight = false
                self.preparationReady = true
                if changed { self.signature = nil }
                self.prepare(refreshAssets: false)
            }
            return
        }
        guard preparationReady, signature?.references != references || signature?.width != width else { return }
        signature = (references, width)
        if let content = text.textLayoutManager?.textContentManager {
            content.performEditingTransaction {
                updateDecorations(text: text, storage: storage, directory: directory, width: width)
            }
        }
        else {
            updateDecorations(text: text, storage: storage, directory: directory, width: width)
        }
    }
    private func updateDecorations(text: NotesTextView, storage: NSTextStorage, directory: URL, width: CGFloat) {
        storage.beginEditing()
        defer {
            storage.endEditing()
            text.needsLayout = true
        }
        var available = views
        var updated: [NotesImageView] = []
        var desiredSpacing: [(NSRange, CGFloat)] = []
        for reference in references {
            if let prepared = prepared[reference.markdown] {
                let original = prepared.original
                let size = prepared.size
                let cacheKey = reference.markdown + "@\(size)" + prepared.version
                let reusable = available.first { $0.reference == reference }
                let image =
                    (reusable?.assetKey == cacheKey ? reusable?.image : nil)
                    ?? NSImage(cgImage: prepared.image, size: size)
                desiredSpacing.append(
                    ((text.string as NSString).paragraphRange(for: reference.range), size.height + 16))
                let view: NotesImageView
                if let index = available.firstIndex(where: { $0.reference == reference }) {
                    view = available.remove(at: index)
                }
                else {
                    view = NotesImageView(frame: NSRect(origin: .zero, size: size))
                    view.isHidden = true
                    text.addSubview(view)
                }
                view.frame.size = size
                view.image = image
                view.assetKey = cacheKey
                view.reference = reference
                view.original = original
                view.text = text
                view.setAccessibilityElement(true)
                view.setAccessibilityRole(.image)
                view.setAccessibilityLabel(reference.alt.isEmpty ? "Image in notes" : reference.alt)
                updated.append(view)
            }
        }
        available.forEach { $0.removeFromSuperview() }
        views = updated
        var stale: [NSRange] = []
        storage.enumerateAttribute(Self.spacingKey, in: NSRange(location: 0, length: storage.length)) {
            value, range, _ in
            guard value != nil else { return }
            if !desiredSpacing.contains(where: { $0.0 == range && ($0.1 == (value as? CGFloat)) }) {
                stale.append(range)
            }
        }
        for range in stale {
            storage.removeAttribute(Self.spacingKey, range: range)
            storage.addAttribute(.paragraphStyle, value: NSParagraphStyle.default, range: range)
        }
        for (range, height) in desiredSpacing where range.length > 0 {
            let existing = storage.attribute(Self.spacingKey, at: range.location, effectiveRange: nil) as? CGFloat
            guard existing != height else { continue }
            let paragraph = NSMutableParagraphStyle()
            paragraph.paragraphSpacing = height
            storage.addAttributes([.paragraphStyle: paragraph, Self.spacingKey: height], range: range)
        }
    }
    // Rebase surviving decorations immediately after edits, without touching
    // text storage or invalidating layout. Unrelated typing keeps them visible.
    func willChange(_ range: NSRange, replacement: String) {
        let affects = text?.textStorage.map {
            Self.mayAffectReferences(in: $0.string as NSString, range: range, replacement: replacement)
        }
        proposedEdit = (range, replacement, affects ?? true)
    }
    private func applyPendingEdits() {
        for (range, replacementLength) in pendingEdits {
            let delta = replacementLength - range.length
            views = views.filter { view in
                let image = view.reference.range
                if NSMaxRange(range) <= image.location {
                    view.reference.range.location += delta
                }
                else if range.location <= image.location && NSMaxRange(range) >= NSMaxRange(image) {
                    view.removeFromSuperview()
                    return false
                }
                return true
            }
        }
        pendingEdits.removeAll(keepingCapacity: true)
    }
    func didChangeText() {
        reconcileRanges()
        pendingEdits.removeAll(keepingCapacity: true)
    }
    func reconcileRanges() {
        guard let text, referencesDirty else { return }
        referencesDirty = false
        applyPendingEdits()
        references = parseReferences(text.string)
        var unmatched = references
        views = views.filter { view in
            let index =
                unmatched.firstIndex {
                    $0.range.location == view.reference.range.location && $0.originalPath == view.reference.originalPath
                } ?? unmatched.firstIndex { $0.markdown == view.reference.markdown }
                ?? unmatched.firstIndex { $0.originalPath == view.reference.originalPath }
            guard let index else {
                view.removeFromSuperview()
                return false
            }
            view.reference = unmatched.remove(at: index)
            return true
        }
    }
    func layout() {
        guard let text, let manager = text.textLayoutManager, let content = manager.textContentManager else { return }
        reconcileRanges()
        for view in views {
            guard
                let location = content.location(
                    content.documentRange.location, offsetBy: view.reference.range.location),
                let fragment = manager.textLayoutFragment(for: location)
            else {
                view.isHidden = true
                continue
            }
            view.isHidden = false
            // Paragraph spacing belongs after the final wrapped line of the image syntax.
            let lines = fragment.textLineFragments.filter { $0.characterRange.length > 0 }
            let bottom = lines.map { $0.typographicBounds.maxY }.max() ?? 20
            view.frame.origin = CGPoint(
                x: text.textContainerOrigin.x + 5,
                y: text.textContainerOrigin.y + fragment.layoutFragmentFrame.minY + bottom + 8)
        }
    }
    func setImageCursor(at point: NSPoint) -> Bool {
        guard let text else { return false }
        for view in views where !view.isHidden {
            let local = view.convert(point, from: text)
            if let cursor = view.cursor(at: local) {
                cursor.set()
                return true
            }
        }
        return false
    }
    func invalidate() {
        signature = nil
        preparationKey = nil
        preparationInFlight = false
        preparationTask?.cancel()
        prepared.removeAll()
        referencesDirty = true
        proposedEdit = nil
        pendingEdits.removeAll(keepingCapacity: true)
    }
}

@MainActor final class NotesImageView: NSView {
    weak var text: NotesTextView?
    var image: NSImage?
    var assetKey = ""
    var reference = NotesImageReference(
        range: .init(location: 0, length: 0), originalPath: "", displayPath: "", alt: "")
    var original: URL?
    private var previewWindow: NSWindowController?
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        image?.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
    var resizeHandle: NSRect {
        let width = min(32, bounds.width)
        let height = min(32, bounds.height)
        return NSRect(x: bounds.maxX - width, y: bounds.maxY - height, width: width, height: height)
    }
    func cursor(at point: NSPoint) -> NSCursor? {
        guard bounds.contains(point) else { return nil }
        return text?.isEditable == true && resizeHandle.contains(point) ? Self.resizeCursor : .arrow
    }
    static let resizeCursor = NSCursor.frameResize(position: .bottomRight, directions: .all)
    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .arrow)
        guard text?.isEditable == true else { return }
        addCursorRect(
            resizeHandle,
            cursor: Self.resizeCursor)
    }
    override func cursorUpdate(with event: NSEvent) {
        cursor(at: convert(event.locationInWindow, from: nil))?.set()
    }
    override func mouseMoved(with event: NSEvent) {
        if let cursor = cursor(at: convert(event.locationInWindow, from: nil)) {
            cursor.set()
            return
        }
        super.mouseMoved(with: event)
    }
    override func mouseDown(with event: NSEvent) {
        guard let text else { return }
        if event.clickCount == 2 {
            quickLook(nil)
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        text.setSelectedRange(reference.range)
        window?.makeFirstResponder(text)
        guard text.isEditable, resizeHandle.contains(point) else { return }
        let initialWidth = Double(frame.width)
        let aspect = frame.height / frame.width
        let initialX = text.convert(event.locationInWindow, from: nil).x
        let cursor = Self.resizeCursor
        cursor.push()
        defer {
            NSCursor.pop()
            let point = convert(window?.mouseLocationOutsideOfEventStream ?? event.locationInWindow, from: nil)
            (self.cursor(at: point) ?? .iBeam).set()
        }
        var proposed = initialWidth
        let outline = NSView(frame: frame)
        outline.wantsLayer = true
        outline.layer?.borderColor = NSColor.controlAccentColor.cgColor
        outline.layer?.borderWidth = 2
        text.addSubview(outline)
        defer { outline.removeFromSuperview() }
        let maximum = max(24, Double(text.bounds.width - text.textContainerInset.width * 2 - 10))
        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp { break }
            cursor.set()
            proposed = min(
                maximum, max(24, initialWidth + Double(text.convert(next.locationInWindow, from: nil).x - initialX)))
            outline.frame.size = CGSize(width: proposed, height: proposed * aspect)
        }
        text.resizeImage(reference, width: proposed)
    }
    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        [
            NSAccessibilityCustomAction(
                name: "Quick Look",
                handler: { [weak self] in
                    self?.quickLook(nil)
                    return self != nil
                }),
            NSAccessibilityCustomAction(
                name: "Image Width",
                handler: { [weak self] in
                    guard let self, self.text?.isEditable == true else { return false }
                    self.editWidth(nil)
                    return true
                }),
            NSAccessibilityCustomAction(
                name: "Edit Description",
                handler: { [weak self] in
                    guard let self, self.text?.isEditable == true else { return false }
                    self.editDescription(nil)
                    return true
                }),
        ]
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        for (title, action) in [
            ("Quick Look", #selector(quickLook(_:))), ("Edit Description…", #selector(editDescription(_:))),
            ("Image Width…", #selector(editWidth(_:))), ("Original Size", #selector(originalSize(_:))),
            ("Copy Image", #selector(copyImage(_:))), ("Show in Finder", #selector(showInFinder(_:))),
        ] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        return menu
    }
    @objc func quickLook(_ sender: Any?) {
        guard let original else { return }
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 520),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        panel.title = original.lastPathComponent
        let preview = QLPreviewView(frame: panel.contentView!.bounds, style: .normal)!
        preview.autoresizingMask = [.width, .height]
        preview.previewItem = original as NSURL
        panel.contentView?.addSubview(preview)
        previewWindow = NSWindowController(window: panel)
        panel.center()
        previewWindow?.showWindow(nil)
    }
    @objc func showInFinder(_ sender: Any?) {
        if let original { NSWorkspace.shared.activateFileViewerSelecting([original]) }
    }
    @objc func copyImage(_ sender: Any?) {
        guard let original, let image = NSImage(contentsOf: original) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
    }
    @objc func originalSize(_ sender: Any?) { text?.resizeImage(reference, width: nil) }
    @objc func editWidth(_ sender: Any?) {
        prompt(
            title: "Image Width", value: String(Int(reference.width ?? frame.width)), placeholder: "Width in points",
            validator: { value in Double(value).map { $0.isFinite && $0 >= 1 && $0 <= 100_000 } ?? false }
        ) { [weak self] value in
            guard let self, let width = Double(value), width.isFinite, width >= 1, width <= 100_000 else { return }
            self.text?.resizeImage(self.reference, width: width)
        }
    }
    @objc func editDescription(_ sender: Any?) {
        prompt(title: "Image Description", value: reference.alt, placeholder: "Describe the image") {
            [weak self] value in
            guard let self else { return }
            var changed = self.reference
            changed.alt = value.replacingOccurrences(of: "\n", with: " ")
            self.text?.replaceImage(self.reference, with: changed)
        }
    }
    private func prompt(
        title: String, value: String, placeholder: String, validator: @escaping (String) -> Bool = { _ in true },
        apply: @escaping (String) -> Void
    ) {
        guard text?.isEditable == true, let window else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.stringValue = value
        field.placeholderString = placeholder
        field.setAccessibilityLabel(title)
        alert.accessoryView = field
        let validation = NotesImageFieldValidation(field: field, button: alert.buttons[0], validate: validator)
        field.delegate = validation
        validation.update()
        alert.beginSheetModal(for: window) { response in
            _ = validation
            if response == .alertFirstButtonReturn { apply(field.stringValue) }
        }
    }
}

@MainActor private final class NotesImageFieldValidation: NSObject, NSTextFieldDelegate {
    let field: NSTextField
    let button: NSButton
    let validate: (String) -> Bool
    init(field: NSTextField, button: NSButton, validate: @escaping (String) -> Bool) {
        self.field = field
        self.button = button
        self.validate = validate
    }
    func update() { button.isEnabled = validate(field.stringValue) }
    func controlTextDidChange(_ notification: Notification) { update() }
}
