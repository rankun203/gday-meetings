import AppKit
import SwiftUI
import Testing

@testable import GdayMeetings

/// Hover feedback must be visible and must not resize or move controls.
/// Renders production controls with synthetic values; PNGs go to the
/// temporary directory's `hover-states` folder for visual review.
@MainActor struct HoverFeedbackTests {
    private static let output = FileManager.default.temporaryDirectory.appendingPathComponent("hover-states")

    private static let samples: [(String, AnyView)] = [
        (
            "tag-chip",
            AnyView(
                TagAssociationChip(
                    id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, name: "Sample Tag",
                    removalHelp: "Remove Sample Tag", open: {}, remove: {}))
        ),
        ("voice-sample-play", AnyView(VoiceSamplePlaybackControl(playing: false, available: true) {})),
        ("transcript-timestamp", AnyView(TranscriptRow(start: 754, seek: {}) { EmptyView() }.fixedSize())),
        (
            "live-transcript-info",
            AnyView(
                LiveTranscriptHeader(
                    followsLive: true, hasRows: true, issues: ["Sample issue."], showsProviderSettings: false,
                    follow: {}, openProviders: {}
                ).frame(width: 120))
        ),
        (
            "borderless-menu",
            AnyView(
                Menu {
                    Button("Sample Action") {}
                } label: {
                    Image(systemName: "plus")
                }
                .menuStyle(.borderlessButton).fixedSize().modifier(ActionHover(cornerRadius: 4)))
        ),
        (
            "list-row",
            AnyView(
                Button {
                } label: {
                    HStack {
                        Image(systemName: "person.crop.circle").foregroundStyle(.secondary)
                        Text("Sample Person").font(.headline)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 5).padding(.horizontal, 6)
                }
                .buttonStyle(.row()).frame(width: 260))
        ),
    ]

    @Test(arguments: ["light", "dark"])
    func hoverIsVisibleWithoutChangingSize(appearance: String) throws {
        try FileManager.default.createDirectory(at: Self.output, withIntermediateDirectories: true)
        for (name, view) in Self.samples {
            let rest = try render(view, hovered: false, appearance: appearance)
            let hover = try render(view, hovered: true, appearance: appearance)
            #expect(rest.size == hover.size, "\(name) changed size on hover")
            #expect(rest.pixels != hover.pixels, "\(name) shows no hover feedback")
            try rest.png.write(to: Self.output.appendingPathComponent("\(name)-\(appearance)-rest.png"))
            try hover.png.write(to: Self.output.appendingPathComponent("\(name)-\(appearance)-hover.png"))
        }
    }

    /// Replacing `.plain` must keep the dimmed label of a disabled button.
    @Test func disabledLabelMatchesPlainStyle() throws {
        func darkest(_ style: Bool, disabled: Bool) throws -> Int {
            let button = Button("Sample Row") {}
            let view = style ? AnyView(button.buttonStyle(ActionButtonStyle())) : AnyView(button.buttonStyle(.plain))
            let image = try render(AnyView(view.disabled(disabled)), hovered: false, appearance: "light").image
            var value = 255
            for x in 0..<image.pixelsWide {
                for y in 0..<image.pixelsHigh {
                    if let color = image.colorAt(x: x, y: y)?.usingColorSpace(.genericGray) {
                        value = min(value, Int(color.whiteComponent * 255))
                    }
                }
            }
            return value
        }
        let plain = try darkest(false, disabled: true)
        let action = try darkest(true, disabled: true)
        #expect(abs(plain - action) <= 16, "plain \(plain), action \(action)")
        #expect(try darkest(true, disabled: false) < action - 40)
    }

    @Test func borderlessAppKitButtonShowsPressedFill() throws {
        for bordered in [false, true] {
            let button = HoverActionButton(title: "12:34", target: nil, action: nil)
            button.isBordered = bordered
            button.frame = NSRect(x: 0, y: 0, width: 64, height: 24)
            func pixels() throws -> Data {
                let image = try #require(button.bitmapImageRepForCachingDisplay(in: button.bounds))
                button.cacheDisplay(in: button.bounds, to: image)
                return Data(bytes: try #require(image.bitmapData), count: image.bytesPerRow * image.pixelsHigh)
            }
            let rest = try pixels()
            button.highlight(true)
            let pressed = try pixels()
            #expect(button.frame.size == NSSize(width: 64, height: 24))
            if !bordered { #expect(rest != pressed) }
        }
    }

    private struct Rendering {
        let size: CGSize
        let pixels: Data
        let png: Data
        let image: NSBitmapImageRep
    }

    private func render(_ view: AnyView, hovered: Bool, appearance: String) throws -> Rendering {
        let dark = appearance == "dark"
        let host = NSHostingView(
            rootView: view.padding(8)
                .environment(\.showsActionHover, hovered)
                .environment(\.colorScheme, dark ? .dark : .light)
                .background(Color(nsColor: .windowBackgroundColor)))
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        let pixels = Data(bytes: try #require(image.bitmapData), count: image.bytesPerRow * image.pixelsHigh)
        let png = try #require(image.representation(using: .png, properties: [:]))
        return Rendering(size: host.fittingSize, pixels: pixels, png: png, image: image)
    }
}
