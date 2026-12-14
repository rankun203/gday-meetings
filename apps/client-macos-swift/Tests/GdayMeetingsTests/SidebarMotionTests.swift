import AppKit
import SwiftUI
import Testing

@testable import GdayMeetings

/// Samples production content instead of depending on a particular split-view hierarchy.
/// Screen recordings remain the check for compositor behavior and toolbar overflow.
@MainActor
@Suite(.serialized)
struct SidebarMotionTests {
    @Test(arguments: [920.0, 1200.0])
    func listAndDetailResizeTogetherInBothDirections(width: Double) async throws {
        let fixture = try await MotionWindow.make(width: width)
        defer { fixture.close() }
        let endpoints = try await fixture.endpoints()
        for expanding in [true, false] {
            let samples = try await fixture.transition(expanding: expanding)
            try assertContinuous(samples, endpoints: endpoints, windowWidth: fixture.host.bounds.width)
            let detailPositions = samples.map(\.detail.minX)
            for (previous, current) in zip(detailPositions, detailPositions.dropFirst()) {
                #expect(
                    expanding ? current >= previous - 2 : current <= previous + 2,
                    "The detail changed direction while the sidebar was \(expanding ? "opening" : "closing")")
            }
            let settled = try #require(samples.last)
            let target = expanding ? endpoints.open : endpoints.closed
            #expect(abs(settled.list.width - target.list.width) <= 2)
            #expect(abs(settled.list.minX - target.list.minX) <= 2)
        }
        fixture.expectPreferencesUnchanged()
    }

    @Test(arguments: [false, true])
    func reversingAnOpeningTransitionKeepsTheCurrentGeometry(reopen: Bool) async throws {
        let fixture = try await MotionWindow.make(width: 1200)
        defer { fixture.close() }
        let endpoints = try await fixture.endpoints()
        var samples = [try fixture.snapshot()]
        fixture.control.toggle(reduceMotion: false)
        let moved = try await waitForMainActorTestCondition {
            guard let sample = try? fixture.snapshot() else { return false }
            samples.append(sample)
            return sample.list.minX > endpoints.closed.list.minX + 10
                && sample.list.minX < endpoints.open.list.minX - 10
        }
        try #require(moved, "The fixture must observe an in-progress transition before reversing it")
        fixture.control.toggle(reduceMotion: false)
        if reopen {
            samples += try await fixture.sample(seconds: 0.04)
            fixture.control.toggle(reduceMotion: false)
        }
        samples += try await fixture.sample(seconds: 0.7)
        try assertContinuous(samples, endpoints: endpoints, windowWidth: fixture.host.bounds.width)
        #expect(fixture.control.expanded == reopen)
        let target = reopen ? endpoints.open : endpoints.closed
        let settled = try #require(samples.last)
        #expect(abs(settled.list.minX - target.list.minX) <= 2)
        #expect(abs(settled.list.width - target.list.width) <= 2)
        #expect(fixture.meetingTable.window === fixture.window)
        #expect(fixture.transcriptTable.window === fixture.window)
        fixture.expectPreferencesUnchanged()
    }

    @Test func sidebarExtendsBehindTheToolbarAndKeepsRowsBelowIt() async throws {
        let fixture = try await MotionWindow.make(width: 920)
        defer { fixture.close() }
        let controller = try #require(fixture.controlledSplit)
        fixture.control.toggle(reduceMotion: true)
        #expect(
            try await waitForMainActorTestCondition {
                let split = controller.splitView
                guard let column = split.arrangedSubviews.first, !column.isHidden else { return false }
                let frame = column.convert(column.bounds, to: nil)
                let contentTop = fixture.window.contentLayoutRect.maxY
                let windowTop = fixture.host.convert(fixture.host.bounds, to: nil).maxY
                return windowTop > contentTop && abs(frame.maxY - windowTop) <= 1
                    && frame.maxY - column.safeAreaInsets.top <= contentTop + 1
            })
    }

    @Test func nativeAnimationUsesTheSameTransitionAndRestoredSidebarWidth() async throws {
        let fixture = try await MotionWindow.make(width: 1200, sidebarWidth: 223)
        defer { fixture.close() }
        let endpoints = try await fixture.endpoints()
        #expect(abs(endpoints.open.list.minX - endpoints.closed.list.minX - 223) <= 2)
        let controller = try #require(fixture.controlledSplit)
        let sidebar = try #require(controller.splitViewItems.first)
        for expanded in [true, false, true, false] {
            sidebar.animator().isCollapsed = !expanded
            let samples = try await fixture.sample(seconds: 0.7)
            try assertContinuous(samples, endpoints: endpoints, windowWidth: fixture.host.bounds.width)
            #expect(fixture.control.expanded == expanded)
            let target = expanded ? endpoints.open : endpoints.closed
            let settled = try #require(samples.last)
            #expect(abs(settled.list.minX - target.list.minX) <= 2)
            #expect(abs(settled.list.width - target.list.width) <= 2)
        }
        fixture.expectPreferencesUnchanged()
    }

    @Test(arguments: [false, true])
    func nativeCollapseRestoresTheCorrespondingWidth(dragging: Bool) async throws {
        let fixture = try await MotionWindow.make(width: 1200)
        defer { fixture.close() }
        let controller = try #require(fixture.controlledSplit)
        let sidebar = try #require(controller.splitViewItems.first)
        for expanded in [true, false] {
            sidebar.isCollapsed = !expanded
            if dragging {
                // AppKit also reports a user resize when a drag crosses the collapse threshold.
                controller.splitView.layoutSubtreeIfNeeded()
                NotificationCenter.default.post(
                    name: NSSplitView.didResizeSubviewsNotification, object: controller.splitView,
                    userInfo: ["NSSplitViewUserResizeKey": true, "NSSplitViewDividerIndex": 0])
            }
            #expect(
                try await waitForMainActorTestCondition {
                    guard let sample = try? fixture.snapshot() else { return false }
                    return fixture.control.expanded == expanded && abs(sample.list.width - (expanded ? 250 : 360)) <= 2
                })
        }
        fixture.expectPreferencesUnchanged()
    }

    @Test func reducedMotionRestoresEachWidthWithoutReplacingContent() async throws {
        let fixture = try await MotionWindow.make(width: 1200)
        defer { fixture.close() }
        let endpoints = try await fixture.endpoints()
        for expanding in [true, false, true, false] {
            fixture.control.toggle(reduceMotion: true)
            let expected = expanding ? endpoints.open : endpoints.closed
            #expect(
                try await waitForMainActorTestCondition {
                    guard let sample = try? fixture.snapshot() else { return false }
                    return fixture.control.expanded == expanding
                        && abs(sample.list.width - expected.list.width) <= 2
                        && abs(sample.list.minX - expected.list.minX) <= 2
                })
            #expect(fixture.meetingTable.window === fixture.window)
            #expect(fixture.transcriptTable.window === fixture.window)
        }
        fixture.expectPreferencesUnchanged()
    }

    private func assertContinuous(
        _ samples: [MotionWindow.Snapshot], endpoints: MotionWindow.Endpoints, windowWidth: CGFloat
    ) throws {
        let displacement = endpoints.open.list.minX - endpoints.closed.list.minX
        try #require(displacement > 100)
        let widthChange = endpoints.open.list.width - endpoints.closed.list.width
        try #require(widthChange < -50, "Distinct saved widths must be visible in this fixture")
        var intermediateWidths = 0
        for sample in samples {
            let progress = (sample.list.minX - endpoints.closed.list.minX) / displacement
            let expectedWidth = endpoints.closed.list.width + widthChange * progress
            #expect(
                abs(sample.list.width - expectedWidth) <= 4,
                "List width \(sample.list.width) at sidebar progress \(progress), expected \(expectedWidth)")
            #expect(sample.list.minX >= -1 && sample.list.maxX <= windowWidth + 1)
            #expect(sample.detail.minX >= -1 && sample.detail.maxX <= windowWidth + 1)
            if progress > 0.05 && progress < 0.95,
                sample.list.width < endpoints.closed.list.width - 5,
                sample.list.width > endpoints.open.list.width + 5
            {
                intermediateWidths += 1
            }
        }
        #expect(intermediateWidths > 0, "Observe the list resizing while the sidebar is in motion")
    }
}

@MainActor
private struct MotionWindow {
    struct Snapshot {
        let list: NSRect
        let detail: NSRect
    }

    struct Endpoints {
        let closed: Snapshot
        let open: Snapshot
    }

    let directory: URL
    let suite: String
    let preferences: ListWidthPreferences
    let control: LibrarySidebarControl
    let window: NSWindow
    let host: NSHostingView<AnyView>
    let meetingTable: MeetingNativeTable
    let transcriptTable: TranscriptNativeTable

    static func make(width: Double, sidebarWidth: Double? = nil) async throws -> Self {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("gday-sidebar-motion-\(UUID())")
        let suite = "SidebarMotionTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        if let sidebarWidth { defaults.set(sidebarWidth, forKey: "library.sidebarWidth") }
        defaults.set(360, forKey: ListWidthPreferenceKey(page: .meetings, sidebarExpanded: false).defaultsKey)
        defaults.set(250, forKey: ListWidthPreferenceKey(page: .meetings, sidebarExpanded: true).defaultsKey)
        let preferences = ListWidthPreferences(defaults: defaults)
        var meeting = Meeting(title: "Synthetic meeting")
        meeting.transcript = (0..<40).map { index in
            TranscriptSegment(
                start: Double(index * 5), end: Double(index * 5 + 4), speaker: "Speaker 1",
                text: "Synthetic passage \(index). The group reviewed the schedule and assigned the next steps.")
        }
        try MeetingFolderStorage.write(meeting, directory: directory)
        try LibraryIndex(directory: directory).rebuild()
        let store = MeetingStore(dataDirectory: directory)
        let control = LibrarySidebarControl()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 800),
            styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(
            rootView: AnyView(
                LibraryView(sidebar: control, selectedMeetingID: meeting.id, listPreferences: preferences)
                    .environmentObject(store).environmentObject(MeetingPlayback())))
        host.sceneBridgingOptions = [.toolbars, .title]
        window.contentView = host
        window.orderFront(nil)
        do {
            try #require(
                try await waitForMainActorTestCondition {
                    host.layoutSubtreeIfNeeded()
                    return control.isConnected
                        && descendants(MeetingNativeTable.self, in: host).contains { $0.numberOfRows > 0 }
                        && descendants(TranscriptNativeTable.self, in: host).contains { $0.numberOfRows > 0 }
                })
            return Self(
                directory: directory, suite: suite, preferences: preferences, control: control, window: window,
                host: host, meetingTable: try #require(descendants(MeetingNativeTable.self, in: host).first),
                transcriptTable: try #require(descendants(TranscriptNativeTable.self, in: host).first))
        }
        catch {
            window.close()
            control.disconnect()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    func close() {
        window.close()
        control.disconnect()
        preferences.defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }

    var controlledSplit: LibrarySplitController? {
        Self.descendants(NSSplitView.self, in: host).compactMap { $0.delegate as? LibrarySplitController }.first
    }

    func snapshot() throws -> Snapshot {
        func displayedRect(_ view: NSView) -> NSRect {
            if let layer = view.layer?.presentation(), let root = host.layer?.presentation() {
                return root.convert(layer.bounds, from: layer)
            }
            return view.convert(view.bounds, to: host)
        }
        return Snapshot(
            list: displayedRect(try #require(meetingTable.enclosingScrollView)),
            detail: displayedRect(try #require(transcriptTable.enclosingScrollView)))
    }

    func endpoints() async throws -> Endpoints {
        if control.expanded { control.toggle(reduceMotion: true) }
        _ = try await sample(seconds: 0.3)
        let closed = try snapshot()
        control.toggle(reduceMotion: true)
        _ = try await sample(seconds: 0.3)
        let open = try snapshot()
        control.toggle(reduceMotion: true)
        _ = try await sample(seconds: 0.3)
        return Endpoints(closed: closed, open: open)
    }

    func transition(expanding: Bool) async throws -> [Snapshot] {
        try #require(control.expanded != expanding)
        let initial = try snapshot()
        control.toggle(reduceMotion: false)
        return [initial] + (try await sample(seconds: 0.7))
    }

    func sample(seconds: Double) async throws -> [Snapshot] {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        var result = [Snapshot]()
        repeat {
            result.append(try snapshot())
            try await Task.sleep(for: .milliseconds(4))
        } while ContinuousClock.now < deadline
        return result
    }

    func expectPreferencesUnchanged() {
        #expect(preferences.preferredWidth(for: .init(page: .meetings, sidebarExpanded: false)) == 360)
        #expect(preferences.preferredWidth(for: .init(page: .meetings, sidebarExpanded: true)) == 250)
    }

    private static func descendants<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { descendants(type, in: $0) }
    }
}
