import AppKit
import SwiftUI

/// A row of the field's **Search With** menu.
struct SearchProviderMenuItem: Equatable {
    let choice: SearchProviderChoice
    /// Why the provider can't run now, shown on hover over an info symbol; nil when it can.
    var unavailableReason: String? = nil
}

extension SearchProviderChoice {
    var title: String {
        switch self {
        case .quick: "Quick Search"
        case .smart: "Smart Search"
        case .text: "Text Search"
        }
    }

    var symbol: String {
        switch self {
        case .quick: "bolt"
        case .smart: "sparkles"
        case .text: "text.magnifyingglass"
        }
    }
}

/// Owns the native field so loading stays inside its bounds without inspecting SwiftUI's views.
/// A provider symbol at the trailing edge switches the provider for this app session.
struct LibrarySearchField: View {
    @ObservedObject var controller: QuickSearchController
    @Binding var text: String
    @Binding var focused: Bool
    var provider: SearchProviderChoice = .quick
    /// Providers listed in the menu, for the field's accessibility actions.
    var listed: [SearchProviderChoice] = [.quick]
    /// Built when the menu opens, so availability is current without observing settings.
    var menuItems: () -> [SearchProviderMenuItem] = { [SearchProviderMenuItem(choice: .quick)] }
    var selectProvider: (SearchProviderChoice) -> Void = { _ in }
    var openSearchSettings: () -> Void = {}
    /// System uptime when a Smart Search started; the accent strip shows progress while it runs.
    var searchingSince: TimeInterval? = nil
    var activate: () -> Void
    var submit: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        NativeLibrarySearchField(
            text: $text, focused: $focused,
            loading: controller.isLoading || searchingSince != nil,
            stage: searchingSince != nil ? "Smart Search is searching." : controller.loadingStage,
            startedAt: searchingSince ?? controller.loadingStartedAt,
            // A typical Smart Search takes several seconds; the strip eases toward the end meanwhile.
            duration: searchingSince != nil ? 12 : controller.loadingDuration, ready: controller.isReady,
            reduceMotion: reduceMotion, provider: provider, listed: listed, menuItems: menuItems,
            selectProvider: selectProvider,
            openSearchSettings: openSearchSettings, activate: activate, submit: submit
        )
        .frame(minWidth: 90, idealWidth: 280, maxWidth: 360).frame(height: 28)
        .task {
            if UIPreview.enabled,
                ProcessInfo.processInfo.arguments.contains("--synthetic-search-loading")
                    || Bundle.main.object(forInfoDictionaryKey: "GdaySyntheticSearchLoading") as? Bool == true
            {
                await controller.previewLoading()
            }
        }
    }
}

private struct NativeLibrarySearchField: NSViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    let loading: Bool
    let stage: String
    let startedAt: TimeInterval
    let duration: TimeInterval
    let ready: Bool
    let reduceMotion: Bool
    let provider: SearchProviderChoice
    let listed: [SearchProviderChoice]
    let menuItems: () -> [SearchProviderMenuItem]
    let selectProvider: (SearchProviderChoice) -> Void
    let openSearchSettings: () -> Void
    let activate: () -> Void
    let submit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> LoadingSearchField {
        let field = LoadingSearchField()
        field.placeholderString = provider.title
        field.setAccessibilityLabel("Search")
        field.accessory.onOpen = { [weak coordinator = context.coordinator, weak field] in
            guard let coordinator, let field else { return }
            coordinator.showMenu(from: field)
        }
        field.sendsSearchStringImmediately = false
        field.sendsWholeSearchString = true
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.search(_:))
        field.onActivate = { [weak coordinator = context.coordinator] in coordinator?.activate() }
        field.controlSize = .regular
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        return field
    }
    func updateNSView(_ field: LoadingSearchField, context: Context) {
        context.coordinator.parent = self
        let focusChanged = context.coordinator.requestedFocus != focused
        context.coordinator.requestedFocus = focused
        if field.stringValue != text { field.stringValue = text }
        field.updateProvider(provider, reduceMotion: reduceMotion)
        field.setAccessibilityCustomActions(
            listed.filter { $0 != provider }.map { choice in
                NSAccessibilityCustomAction(name: "Search with \(choice.title)") {
                    [weak coordinator = context.coordinator] in
                    coordinator?.parent.selectProvider(choice)
                    return true
                }
            })
        field.updateLoading(loading, startedAt: startedAt, duration: duration, ready: ready, reduceMotion: reduceMotion)
        field.setAccessibilityHelp(loading ? stage : "Search meeting content")
        let isEditing = field.currentEditor() != nil
        if focused, !isEditing {
            DispatchQueue.main.async { [weak field] in
                guard let field, context.coordinator.parent.focused else { return }
                field.window?.makeFirstResponder(field)
            }
        }
        else if focusChanged, !focused, isEditing {
            field.window?.makeFirstResponder(nil)
        }
    }
    @MainActor final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: NativeLibrarySearchField
        // A native click can begin editing before its focus binding reaches SwiftUI.
        // Only an explicit binding transition should resign that new editor.
        var requestedFocus = false
        init(_ parent: NativeLibrarySearchField) { self.parent = parent }
        func activate() {
            parent.focused = true
            parent.activate()
        }
        func controlTextDidBeginEditing(_ notification: Notification) { parent.focused = true }
        func controlTextDidEndEditing(_ notification: Notification) { parent.focused = false }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            parent.text = field.stringValue
        }
        @objc func search(_ sender: NSSearchField) {
            parent.text = sender.stringValue
            if !sender.stringValue.isEmpty { parent.submit() }
        }

        /// The native **Search With** menu, below the provider symbol.
        func showMenu(from field: LoadingSearchField) {
            let menu = NSMenu(title: "Search With")
            menu.autoenablesItems = false
            let header = NSMenuItem.sectionHeader(title: "Search With")
            menu.addItem(header)
            for (index, item) in parent.menuItems().enumerated() {
                // Command-1, 2, 3 choose a provider while the menu is open.
                let entry = NSMenuItem(
                    title: item.choice.title, action: #selector(choose(_:)),
                    keyEquivalent: index < 9 ? "\(index + 1)" : "")
                entry.keyEquivalentModifierMask = .command
                entry.target = self
                entry.representedObject = item.choice.rawValue
                entry.image = NSImage(systemSymbolName: item.choice.symbol, accessibilityDescription: nil)
                entry.state = item.choice == parent.provider ? .on : .off
                entry.isEnabled = item.unavailableReason == nil
                if let reason = item.unavailableReason {
                    // Kept minimal: an info symbol after the title, with the reason on hover.
                    let title = NSMutableAttributedString(
                        string: item.choice.title + " ",
                        attributes: [
                            .foregroundColor: NSColor.disabledControlTextColor, .font: NSFont.menuFont(ofSize: 0),
                        ])
                    let symbol = NSTextAttachment()
                    symbol.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: reason)?
                        .withSymbolConfiguration(.init(pointSize: NSFont.systemFontSize(for: .small), weight: .regular))
                    title.append(NSAttributedString(attachment: symbol))
                    entry.attributedTitle = title
                    entry.toolTip = reason
                }
                menu.addItem(entry)
            }
            menu.addItem(.separator())
            let settings = NSMenuItem(title: "Search Settings…", action: #selector(openSettings), keyEquivalent: "")
            settings.target = self
            menu.addItem(settings)
            let anchor = field.accessory
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.maxY + 4), in: anchor)
        }

        @objc private func choose(_ sender: NSMenuItem) {
            guard let raw = sender.representedObject as? String, let choice = SearchProviderChoice(rawValue: raw) else {
                return
            }
            parent.selectProvider(choice)
        }

        @objc private func openSettings() { parent.openSearchSettings() }
    }
}

/// Reserves the trailing edge for the provider symbol, left of the clear button.
private final class ProviderSearchFieldCell: NSSearchFieldCell {
    static let accessoryWidth: CGFloat = 22

    override func searchTextRect(forBounds rect: NSRect) -> NSRect {
        var value = super.searchTextRect(forBounds: rect)
        value.size.width = max(0, value.width - Self.accessoryWidth)
        return value
    }

    override func cancelButtonRect(forBounds rect: NSRect) -> NSRect {
        var value = super.cancelButtonRect(forBounds: rect)
        value.origin.x -= Self.accessoryWidth
        return value
    }

    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        var value = super.drawingRect(forBounds: rect)
        value.size.width = max(0, value.width - Self.accessoryWidth)
        return value
    }
}

/// The provider symbol: a borderless button in the key view loop. The symbol changes with
/// a render-server replace transition.
final class SearchProviderAccessory: NSButton {
    var onOpen: (() -> Void)?
    private let symbol = NSImageView()
    private(set) var provider: SearchProviderChoice?

    override init(frame: NSRect) {
        super.init(frame: frame)
        title = ""
        isBordered = false
        bezelStyle = .accessoryBarAction
        setButtonType(.momentaryChange)
        imagePosition = .noImage
        focusRingType = .default
        target = self
        action = #selector(open)
        symbol.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
        symbol.contentTintColor = .secondaryLabelColor
        symbol.translatesAutoresizingMaskIntoConstraints = false
        addSubview(symbol)
        NSLayoutConstraint.activate([
            symbol.centerXAnchor.constraint(equalTo: centerXAnchor),
            symbol.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityRole(.button)
        setAccessibilityLabel("Search Provider")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }

    @objc private func open() { onOpen?() }

    override func keyDown(with event: NSEvent) {
        // Space or Return opens the menu, like a pop-up button.
        if event.charactersIgnoringModifiers == " " || event.keyCode == 36 || event.keyCode == 76 {
            onOpen?()
        }
        else {
            super.keyDown(with: event)
        }
    }

    func show(_ provider: SearchProviderChoice, reduceMotion: Bool) {
        guard provider != self.provider else { return }
        let animate = self.provider != nil && !reduceMotion
        self.provider = provider
        guard let image = NSImage(systemSymbolName: provider.symbol, accessibilityDescription: provider.title) else {
            return
        }
        if animate {
            symbol.setSymbolImage(image, contentTransition: .replace)
        }
        else {
            symbol.image = image
        }
        symbol.contentTintColor = provider == .smart ? .controlAccentColor : .secondaryLabelColor
        toolTip = "Search With: \(provider.title)"
        setAccessibilityValue(provider.title)
    }
}

private final class LoadingSearchField: NSSearchField {
    override class var cellClass: AnyClass? {
        get { ProviderSearchFieldCell.self }
        set {}
    }
    var onActivate: (() -> Void)?
    let accessory = SearchProviderAccessory(frame: .zero)

    func updateProvider(_ provider: SearchProviderChoice, reduceMotion: Bool) {
        if accessory.provider != provider { placeholderString = provider.title }
        accessory.show(provider, reduceMotion: reduceMotion)
    }
    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { DispatchQueue.main.async { [weak self] in self?.onActivate?() } }
        return accepted
    }
    private let strip = CAShapeLayer()
    private var loading = false
    private var reducedMotion = false
    private var startedAt: TimeInterval = 0
    private var duration: TimeInterval = 1
    private var progressUpdates: Task<Void, Never>?
    deinit { progressUpdates?.cancel() }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        strip.opacity = 0
        strip.lineWidth = 2
        strip.lineCap = .round
        strip.fillColor = nil
        strip.strokeEnd = 0
        layer?.addSublayer(strip)
        addSubview(accessory)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsLayout = true
    }
    override func layout() {
        super.layout()
        let width = ProviderSearchFieldCell.accessoryWidth
        accessory.frame = NSRect(x: bounds.maxX - width - 4, y: (bounds.height - 20) / 2, width: width, height: 20)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        strip.frame = bounds
        let y = isFlipped ? bounds.height - 3 : 3
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 10, y: y))
        path.addLine(to: CGPoint(x: max(10, bounds.width - 10), y: y))
        strip.path = path
        strip.strokeColor = NSColor.controlAccentColor.cgColor
        CATransaction.commit()
    }
    func updateLoading(_ value: Bool, startedAt: TimeInterval, duration: TimeInterval, ready: Bool, reduceMotion: Bool)
    {
        guard
            loading != value || reducedMotion != reduceMotion
                || (value && (self.startedAt != startedAt || self.duration != duration))
        else { return }
        let newLoad = value && (!loading || self.startedAt != startedAt)
        let previous = newLoad ? 0 : (strip.presentation()?.strokeEnd ?? strip.strokeEnd)
        let opacity = strip.presentation()?.opacity ?? strip.opacity
        loading = value
        reducedMotion = reduceMotion
        self.startedAt = startedAt
        self.duration = duration
        progressUpdates?.cancel()
        strip.removeAllAnimations()
        let elapsed = max(0, ProcessInfo.processInfo.systemUptime - startedAt)
        let fraction = min(0.95, elapsed / max(0.001, duration))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        strip.strokeEnd = value ? (reduceMotion ? fraction : 0.95) : (ready ? 1 : previous)
        strip.opacity = value ? 1 : 0
        CATransaction.commit()
        if value {
            if reduceMotion {
                progressUpdates = Task { @MainActor [weak self] in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .milliseconds(250)) }
                        catch { return }
                        guard let self else { return }
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        self.strip.strokeEnd = min(
                            0.95, max(0, ProcessInfo.processInfo.systemUptime - startedAt) / max(0.001, duration))
                        CATransaction.commit()
                    }
                }
                return
            }
            animate("opacity", from: Double(opacity), to: 1, duration: 0.18)
            animate(
                "strokeEnd", from: newLoad ? fraction : previous, to: 0.95,
                duration: max(0.1, duration * 0.95 - elapsed))
        }
        else if !reduceMotion {
            if ready { animate("strokeEnd", from: previous, to: 1, duration: 0.16) }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = opacity
            fade.toValue = 0
            fade.duration = 0.2
            fade.beginTime = strip.convertTime(CACurrentMediaTime(), from: nil) + (ready ? 0.16 : 0)
            fade.fillMode = .backwards
            strip.add(fade, forKey: "opacity")
        }
    }
    private func animate(_ key: String, from: Double, to: Double, duration: TimeInterval) {
        let animation = CABasicAnimation(keyPath: key)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = duration
        strip.add(animation, forKey: key)
    }
}
