import SwiftUI

/// Keep feedback above the glass so its material cannot wash out the hover tint.
struct MeetingPlaybackButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .modifier(MeetingGlassSurface())
            .modifier(MeetingPlaybackHover(pressed: configuration.isPressed))
    }
}

private struct MeetingPlaybackHover: ViewModifier {
    let pressed: Bool
    @ViewState private var hovered = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content
            .contentShape(Circle())
            .overlay {
                Circle()
                    .fill(Color.accentColor.opacity(enabled ? (pressed ? 0.28 : hovered ? 0.16 : 0) : 0))
                    .allowsHitTesting(false)
            }
            .overlay {
                if enabled && (hovered || pressed) {
                    Circle()
                        .strokeBorder(
                            Color.accentColor.opacity(contrast == .increased ? 1 : 0.55), lineWidth: 1
                        )
                        .allowsHitTesting(false)
                }
            }
            .onHover {
                hovered = $0
                if enabled { ($0 ? NSCursor.pointingHand : NSCursor.arrow).set() }
            }
    }
}

/// Interaction feedback within the existing label bounds: no padding, frames,
/// scaling, or animation that could alter layout or move adjacent controls.
/// Use for plain, icon, chip, and row buttons; bordered and toolbar controls
/// keep their native feedback.
/// https://developer.apple.com/design/human-interface-guidelines/buttons
struct ActionButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = 8
    /// Chips draw their own fill, which would hide feedback drawn behind them.
    var overContent = false
    /// Rows fill the available width so feedback covers the whole row, like list hover.
    var fillsWidth = false

    func makeBody(configuration: Configuration) -> some View {
        ActionButtonLabel(label: configuration.label)
            .frame(maxWidth: fillsWidth ? .infinity : nil, alignment: .leading)
            .contentShape(Rectangle())
            .modifier(
                ActionHover(pressed: configuration.isPressed, cornerRadius: cornerRadius, overContent: overContent))
    }
}

extension ButtonStyle where Self == ActionButtonStyle {
    /// A list or menu row: feedback spans the full row width.
    static func row(cornerRadius: CGFloat = 6) -> ActionButtonStyle {
        ActionButtonStyle(cornerRadius: cornerRadius, fillsWidth: true)
    }
}

/// Custom button styles do not dim disabled labels; match `.plain`, which
/// they replace. Opacity keeps tinted symbols recognizable.
private struct ActionButtonLabel: View {
    let label: ButtonStyleConfiguration.Label
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        label.opacity(enabled ? 1 : 0.45)
    }
}

/// Also supplements native borderless controls, menus, and custom seeking surfaces.
/// Native controls retain their own pressed and keyboard-focus treatment.
/// Changes apply without animation, which also satisfies Reduce Motion.
struct ActionHover: ViewModifier {
    var pressed = false
    var cornerRadius: CGFloat = 8
    var overContent = false
    @ViewState private var hovered = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.showsActionHover) private var forcedHover

    func body(content: Content) -> some View {
        let active = hovered || forcedHover
        let opacity = enabled ? (pressed ? 0.16 : active ? 0.08 : 0) : 0
        content
            .contentShape(Rectangle())
            .background {
                if !overContent { fill(opacity) }
            }
            .overlay {
                if overContent { fill(opacity) }
                if enabled && (active || pressed) && contrast == .increased {
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .strokeBorder(.primary, lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
            .onHover { hovered = $0 }
    }

    private func fill(_ opacity: Double) -> some View {
        RoundedRectangle(cornerRadius: cornerRadius)
            .fill(.primary.opacity(opacity))
            .allowsHitTesting(false)
    }
}

/// Shows hover feedback without a pointer so the Preview component gallery
/// and render tests can inspect production controls in that state.
private struct ShowsActionHoverKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var showsActionHover: Bool {
        get { self[ShowsActionHoverKey.self] }
        set { self[ShowsActionHoverKey.self] = newValue }
    }
}
