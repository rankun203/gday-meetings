import AppKit
import Foundation
import ImageIO
import SwiftUI
import Testing
import UniformTypeIdentifiers
import os

@testable import GdayMeetings

/// Opt-in timing of meeting tab and sidebar destination switches in the real library window.
/// Reports numbers rather than asserting machine-dependent thresholds.
/// `GDAY_TAB_SWITCH_LIBRARY` points at a disposable library copy; otherwise a synthetic
/// library with one large meeting is generated. `GDAY_TAB_SWITCH_OUT` receives JSON lines.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["GDAY_PERFORMANCE"] == "1"))
struct TabSwitchLatencyTests {
    static let signposter = OSSignposter(subsystem: "com.gdaymeetings.macos", category: .pointsOfInterest)

    struct Sample: Encodable {
        var kind: String
        var target: String
        var meeting: Int
        var round: Int
        var transcriptRows: Int
        var notesBytes: Int
        var summaryBytes: Int
        /// Selection to the new content laid out and drawn.
        var readyMs: Double
        /// Selection until the window stops doing work.
        var settledMs: Double
        /// Main-thread CPU used until settled.
        var mainCPUMs: Double
        var actionMs: Double
        var layoutDisplayMs: Double
        var longestGapMs: Double
    }

    final class Output {
        let handle: FileHandle?
        init() {
            if let path = ProcessInfo.processInfo.environment["GDAY_TAB_SWITCH_OUT"] {
                FileManager.default.createFile(atPath: path, contents: nil)
                handle = FileHandle(forWritingAtPath: path)
            }
            else {
                handle = nil
            }
        }
        func write(_ sample: Sample) {
            let data = (try? JSONEncoder().encode(sample)) ?? Data()
            handle?.write(data + Data("\n".utf8))
            print(
                String(
                    format: "PERF %@ %@ m%d r%d: ready %.1f ms, settled %.1f ms, main CPU %.1f ms, longest gap %.1f ms",
                    sample.kind, sample.target, sample.meeting, sample.round, sample.readyMs, sample.settledMs,
                    sample.mainCPUMs, sample.longestGapMs))
        }
    }

    private static func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }

    /// Visible means on screen in the window: not hidden and not faded out by SwiftUI.
    private static func isShown(_ view: NSView) -> Bool {
        guard view.window != nil, !view.isHiddenOrHasHiddenAncestor, !view.visibleRect.isEmpty else { return false }
        var current: NSView? = view
        while let node = current {
            if node.alphaValue < 0.01 || (node.layer?.opacity ?? 1) < 0.01 { return false }
            current = node.superview
        }
        return true
    }

    /// Times one switch: until `ready` holds after a layout and display pass, then until quiet.
    private static func measure(
        window: NSWindow, action: () -> Void, ready: () -> Bool
    ) async -> (ready: Double, settled: Double, cpu: Double, action: Double, layout: Double, gap: Double) {
        let clock = ContinuousClock()
        let start = clock.now
        let cpu = RecordingPerformanceTests.threadCPU()
        let state = signposter.beginInterval("Tab Switch")
        action()
        let actionTime = start.duration(to: clock.now)
        var layout = Duration.zero
        var longestGap = Duration.zero
        var readyAt: Duration?
        var quietSince: Duration?
        var quietPolls = 0
        var lastPoll = clock.now
        while start.duration(to: clock.now) < .seconds(5) {
            let pollStart = clock.now
            let gap = lastPoll.duration(to: pollStart)
            longestGap = max(longestGap, gap)
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let pass = pollStart.duration(to: clock.now)
            layout += pass
            if readyAt == nil, ready() {
                readyAt = start.duration(to: clock.now)
                signposter.emitEvent("Tab Content Ready")
            }
            // Quiet: neither layout nor other main-actor work between polls.
            if readyAt != nil, pass < .microseconds(800), gap < .milliseconds(4) {
                if quietPolls == 0 { quietSince = start.duration(to: pollStart) }
                quietPolls += 1
                if quietPolls >= 8 { break }
            }
            else {
                quietPolls = 0
            }
            lastPoll = clock.now
            try? await Task.sleep(for: .milliseconds(1))
        }
        signposter.endInterval("Tab Switch", state)
        func ms(_ value: Duration) -> Double {
            Double(value.components.seconds) * 1000 + Double(value.components.attoseconds) / 1e15
        }
        return (
            ms(readyAt ?? .seconds(5)), ms(quietSince ?? .seconds(5)),
            (RecordingPerformanceTests.threadCPU() - cpu) * 1000, ms(actionTime), ms(layout), ms(longestGap)
        )
    }

    private static func png(width: Int, height: Int) throws -> Data {
        let context = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// One long meeting: 3,000 transcript rows, about 100 KB of notes and 50 KB of summary with images.
    private static func makeSyntheticLibrary(_ store: MeetingStore) async throws -> UUID {
        for index in 0..<8 {
            _ = await store.createMeeting(title: "Synthetic meeting \(index)")
        }
        let id = await store.createMeeting(title: "Synthetic long meeting")
        var meeting = try #require(store.meeting(id: id))
        let speakers = ["Speaker 1", "Speaker 2", "Speaker 3", "Speaker 4"]
        let sentence = "The team reviewed the delivery plan and agreed on owners for each open item. "
        meeting.transcript = (0..<3_000).map { index in
            TranscriptSegment(
                start: Double(index) * 4, end: Double(index) * 4 + 3.5, speaker: speakers[(index / 3) % 4],
                text: String(repeating: sentence, count: 1 + index % 4))
        }
        let directory = store.directory(for: id)
        var images: [String] = []
        for index in 0..<4 {
            images.append(
                try NotesImageStore.write(
                    try png(width: 1600, height: 900), filename: "diagram-\(index).png", directory: directory))
        }
        var notes = ""
        var summary = ""
        for section in 0..<120 {
            notes += "## Topic \(section)\n\n"
            for item in 0..<8 {
                notes += "- [\(section):\(item * 7)] Discussed item \(item) and its follow-up owner.\n"
            }
            if section % 30 == 0 { notes += "\n![Diagram](\(images[section / 30]))\n" }
            notes += "\n"
            if section < 60 {
                summary += "### Decision \(section)\n\n"
                for item in 0..<5 {
                    summary += "- **Item \(item):** owners confirmed the next step and its due date.\n"
                }
                summary += "\n"
            }
        }
        meeting.notes = notes
        meeting.summary = summary
        #expect(await store.updateMeeting(meeting))
        return id
    }

    @Test func meetingTabsAndSidebarDestinations() async throws {
        _ = NSApplication.shared
        let environment = ProcessInfo.processInfo.environment
        let synthetic = FileManager.default.temporaryDirectory.appendingPathComponent("gday-tab-switch-\(UUID())")
        defer { try? FileManager.default.removeItem(at: synthetic) }
        let directory = environment["GDAY_TAB_SWITCH_LIBRARY"].map { URL(fileURLWithPath: $0) } ?? synthetic
        let store = MeetingStore(dataDirectory: directory)
        var meetingIDs: [UUID] = []
        if environment["GDAY_TAB_SWITCH_LIBRARY"] == nil {
            meetingIDs = [try await Self.makeSyntheticLibrary(store)]
        }
        let indexed = try await waitForMainActorTestCondition(timeout: .seconds(60)) {
            !store.visibleMeetingEntries.isEmpty
        }
        #expect(indexed)
        if meetingIDs.isEmpty {
            let limit = Int(environment["GDAY_TAB_SWITCH_MEETINGS"] ?? "") ?? 20
            meetingIDs = Array(store.visibleMeetingEntries.prefix(limit).map(\.id))
        }
        let rounds = Int(environment["GDAY_TAB_SWITCH_ROUNDS"] ?? "") ?? 3
        let output = Output()
        let playback = MeetingPlayback()
        let controller = NSHostingController(
            rootView: LibraryView(selectedMeetingID: meetingIDs[0]).environmentObject(store)
                .environmentObject(playback))
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(NSSize(width: 1440, height: 860))
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { window.close() }

        func toolbarControl() -> NSSegmentedControl? {
            window.toolbar?.items.compactMap(\.view).lazy.flatMap { Self.views(NSSegmentedControl.self, in: $0) }
                .first { $0.segmentCount == 3 }
        }
        func meetingTable() -> MeetingNativeTable? {
            window.contentView.flatMap { Self.views(MeetingNativeTable.self, in: $0).first }
        }
        func sidebarTable() -> NSTableView? {
            window.contentView.flatMap { root in
                Self.views(NSTableView.self, in: root).first { $0.accessibilityLabel() == "Sidebar" }
            }
        }
        func readyCondition(tab: Int, meeting: Meeting) -> () -> Bool {
            {
                guard let root = window.contentView else { return false }
                switch tab {
                case 0:
                    if meeting.transcript.isEmpty { return true }
                    return Self.views(TranscriptNativeTable.self, in: root).contains { table in
                        guard Self.isShown(table), table.numberOfRows > 0 else { return false }
                        let visible = table.rows(in: table.visibleRect)
                        return visible.length > 0
                            && table.rowView(atRow: visible.location, makeIfNecessary: false) != nil
                    }
                default:
                    // Notes and Summary share the reading view; the shown one must hold this tab's text.
                    let expected = tab == 1 ? meeting.notes : meeting.summary
                    return Self.views(MarkdownReadingTextView.self, in: root).contains {
                        Self.isShown($0) && $0.source == expected && ($0.textStorage?.length ?? 0) > 0
                    }
                }
            }
        }
        #expect(try await waitForMainActorTestCondition(timeout: .seconds(20)) { toolbarControl() != nil })
        let tabNames = ["transcript", "notes", "summary"]
        for (index, id) in meetingIDs.enumerated() {
            if index > 0 {
                let rowIndex = try #require(store.visibleMeetingEntries.firstIndex { $0.id == id })
                let table = try #require(meetingTable())
                table.selectRowIndexes(IndexSet(integer: rowIndex), byExtendingSelection: false)
            }
            #expect(try await waitForMainActorTestCondition(timeout: .seconds(20)) { store.meeting(id: id) != nil })
            let control = try #require(toolbarControl())
            // Start every meeting on Transcript and let opening work finish.
            control.selectedSegment = 0
            _ = control.sendAction(control.action, to: control.target)
            _ = await Self.measure(window: window, action: {}, ready: { true })
            for round in 0..<rounds {
                for tab in [1, 2, 0] {
                    let meeting = try #require(store.meeting(id: id))
                    let control = try #require(toolbarControl())
                    let result = await Self.measure(
                        window: window,
                        action: {
                            control.selectedSegment = tab
                            _ = control.sendAction(control.action, to: control.target)
                        },
                        ready: readyCondition(tab: tab, meeting: meeting))
                    output.write(
                        Sample(
                            kind: "tab", target: tabNames[tab], meeting: index, round: round,
                            transcriptRows: meeting.transcript.count, notesBytes: meeting.notes.utf8.count,
                            summaryBytes: meeting.summary.utf8.count, readyMs: result.ready,
                            settledMs: result.settled, mainCPUMs: result.cpu, actionMs: result.action,
                            layoutDisplayMs: result.layout, longestGapMs: result.gap))
                }
            }
        }
        // Sidebar destinations, returning to Meetings each time.
        let sidebar = try #require(sidebarTable())
        let destinations: [LibraryDestination] = [
            .people, .meetings, .tags, .meetings, .tasks, .meetings, .agents, .meetings, .search, .meetings,
        ]
        for round in 0..<rounds {
            for destination in destinations {
                let result = await Self.measure(
                    window: window,
                    action: {
                        sidebar.selectRowIndexes(IndexSet(integer: destination.rawValue), byExtendingSelection: false)
                    },
                    ready: { true })
                output.write(
                    Sample(
                        kind: "destination", target: destination.title, meeting: 0, round: round, transcriptRows: 0,
                        notesBytes: 0, summaryBytes: 0, readyMs: result.ready, settledMs: result.settled,
                        mainCPUMs: result.cpu, actionMs: result.action, layoutDisplayMs: result.layout,
                        longestGapMs: result.gap))
            }
        }
    }
}
