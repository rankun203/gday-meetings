import AppKit
import SwiftUI

/// AppKit counterpart of `ActionHover`: bordered buttons keep their native
/// bezel feedback; borderless ones draw the same rounded hover and pressed fill.
final class HoverActionButton: NSButton {
    private var cursorTracking: NSTrackingArea?
    private var hovered = false {
        didSet { if oldValue != hovered { needsDisplay = true } }
    }
    override var isEnabled: Bool {
        didSet {
            if oldValue != isEnabled {
                window?.invalidateCursorRects(for: self)
                needsDisplay = true
            }
        }
    }
    override func draw(_ dirtyRect: NSRect) {
        if !isBordered && isEnabled && (hovered || isHighlighted) {
            let shape = NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4)
            NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.16 : 0.08).setFill()
            shape.fill()
            if NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast {
                NSColor.labelColor.setStroke()
                NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4).stroke()
            }
        }
        super.draw(dirtyRect)
    }
    override func resetCursorRects() {
        super.resetCursorRects()
        if isEnabled { addCursorRect(visibleRect, cursor: .pointingHand) }
    }
    override func updateTrackingAreas() {
        if let cursorTracking { removeTrackingArea(cursorTracking) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
            owner: self, userInfo: nil)
        cursorTracking = area
        addTrackingArea(area)
        super.updateTrackingAreas()
        // Reused or scrolled buttons can move without an exit event.
        if let window {
            hovered = !isHidden && bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
        }
        // Scrolling changes the clipped target even when its document frame
        // stays fixed. Register the newly visible part of the button.
        window?.invalidateCursorRects(for: self)
    }
    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        hovered = true
        (isEnabled ? NSCursor.pointingHand : NSCursor.arrow).set()
    }
    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        hovered = false
    }
    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        (isEnabled ? NSCursor.pointingHand : NSCursor.arrow).set()
    }
    override func cursorUpdate(with event: NSEvent) {
        (isEnabled ? NSCursor.pointingHand : NSCursor.arrow).set()
    }
}

struct MarkdownControlCursor: ViewModifier {
    @Environment(\.isEnabled) private var enabled
    @ViewBuilder
    func body(content: Content) -> some View {
        // SwiftUI owns the region so native button and picker tracking preserve it.
        content.pointerStyle(enabled ? .link : .default)
    }
}
