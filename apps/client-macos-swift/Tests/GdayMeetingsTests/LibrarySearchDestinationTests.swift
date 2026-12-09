import AppKit
import SwiftUI
import Testing

@testable import GdayMeetings

/// Search is a sidebar destination that keeps its session while other destinations show.
/// Drives a hosted library window through its own sidebar table and toolbar search field,
/// with Text Search over a synthetic library. Renders go to the temporary directory's
/// `search-destination` folder for visual review.
@MainActor
@Suite(.serialized)
struct LibrarySearchDestinationTests {
    static let output = FileManager.default.temporaryDirectory.appendingPathComponent("search-destination")

    @Test func searchingFromAnotherDestinationSelectsSearch() async throws {
        let window = try await SearchWindow.make()
        defer { window.close() }
        try await window.select(.tasks)
        #expect(window.title == "Tasks")
        try await window.submit("Synthetic")
        #expect(window.selectedDestination == .search)
        #expect(window.title == "Search Results")
    }

    @Test func returningToSearchKeepsResultsWithoutSearchingAgain() async throws {
        let window = try await SearchWindow.make()
        defer { window.close() }
        try await window.submit("Synthetic")
        let logged = try await window.searchLogLines()
        #expect(logged > 0)
        try await window.select(.meetings)
        #expect(window.title != "Search Results")
        // The field may change elsewhere; the kept search is what Search shows again.
        try await window.type("")
        try await window.select(.search)
        #expect(window.title == "Search Results")
        #expect(window.searchField?.stringValue == "Synthetic")
        #expect(try await window.searchLogLines() == logged)
    }

    @Test func clearingTheFieldOnSearchShowsTheLandingScreen() async throws {
        let window = try await SearchWindow.make()
        defer { window.close() }
        try await window.submit("Synthetic")
        try await window.type("")
        #expect(window.title == "Search")
        #expect(window.selectedDestination == .search)
        try await window.select(.meetings)
        try await window.select(.search)
        #expect(window.title == "Search")
        #expect(window.searchField?.stringValue == "")
    }

    @Test func searchWithoutASearchShowsTheLandingScreen() async throws {
        let window = try await SearchWindow.make()
        defer { window.close() }
        try await window.select(.search)
        #expect(window.title == "Search")
        #expect(window.selectedDestination == .search)
    }

    @Test func clearingStopsARunningSearch() async throws {
        let session = LibrarySearchSession(resolvePeople: { query, _ in .empty(query) })
        let prepared = SearchPreparationProbe()
        session.submit("Synthetic", mode: .semantic) {
            prepared.didStart = true
            do { try await Task.sleep(for: .seconds(60)) }
            catch {
                prepared.wasCancelled = true
                throw error
            }
            return []
        }
        #expect(session.isLoading)
        #expect(try await waitForMainActorTestCondition { prepared.didStart })
        session.clear()
        #expect(session.query.isEmpty)
        #expect(!session.isLoading)
        #expect(session.displayResults.isEmpty)
        #expect(try await waitForMainActorTestCondition { prepared.wasCancelled })
    }

    @Test(arguments: ["light", "dark"])
    func rendersSearchScreens(appearance: String) async throws {
        let dark = appearance == "dark"
        try FileManager.default.createDirectory(at: Self.output, withIntermediateDirectories: true)
        // The glass sidebar column does not draw into a cached bitmap; render the production table alone.
        let sidebar = NSHostingView(
            rootView: NativeLibrarySidebar(selection: .constant(.search)).frame(width: 220, height: 220)
                .background(Color(nsColor: .windowBackgroundColor)))
        sidebar.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        sidebar.frame = NSRect(x: 0, y: 0, width: 220, height: 220)
        try SearchWindow.write(sidebar, to: "sidebar-search-\(appearance)")

        let window = try await SearchWindow.make(dark: dark)
        defer { window.close() }
        try await window.select(.search)
        try window.render("landing-\(appearance)")
        try await window.submit("Synthetic")
        try await window.select(.meetings)
        try await window.select(.search)
        try window.render("results-restored-\(appearance)")
    }
}

@MainActor final class SearchPreparationProbe {
    var didStart = false
    var wasCancelled = false
}

@MainActor
struct SearchWindow {
    let directory: URL
    let store: MeetingStore
    let control: LibrarySidebarControl
    let window: NSWindow
    let host: NSHostingView<AnyView>

    static func make(dark: Bool = false) async throws -> SearchWindow {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("gday-search-dest-\(UUID())")
        let store = MeetingStore(dataDirectory: directory)
        for title in ["Synthetic planning", "Synthetic review"] { _ = await store.createMeeting(title: title) }
        store.settings.isTextSearchEnabled = true
        SearchProviderSwitch.shared.choose(.text, default: store.defaultSearchChoice)
        let control = LibrarySidebarControl()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 760),
            styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let host = NSHostingView(
            rootView: AnyView(
                LibraryView(sidebar: control).environmentObject(store).environmentObject(MeetingPlayback())))
        host.sceneBridgingOptions = [.toolbars, .title]
        window.contentView = host
        window.orderFront(nil)
        let fixture = SearchWindow(directory: directory, store: store, control: control, window: window, host: host)
        #expect(try await waitForMainActorTestCondition { control.isConnected })
        control.toggle(reduceMotion: true)
        await fixture.settle()
        #expect(fixture.sidebar != nil)
        return fixture
    }

    func close() {
        window.close()
        control.disconnect()
        SearchProviderSwitch.shared.reset()
        try? FileManager.default.removeItem(at: directory)
    }

    func settle() async {
        _ = await SidebarPerformanceTests.run(seconds: 0.4, rate: 0, window: window) { _ in }
    }

    static func descendants<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { descendants(type, in: $0) }
    }

    private var frameView: NSView { host.superview ?? host }
    var title: String { window.title }
    var searchField: NSSearchField? { Self.descendants(NSSearchField.self, in: frameView).first }
    var sidebar: NSTableView? {
        Self.descendants(NSTableView.self, in: host).first {
            $0.numberOfRows == LibraryDestination.allCases.count && $0.accessibilityLabel() == "Sidebar"
        }
    }
    var selectedDestination: LibraryDestination? { sidebar.flatMap { LibraryDestination(rawValue: $0.selectedRow) } }

    func select(_ destination: LibraryDestination) async throws {
        let table = try #require(sidebar)
        table.selectRowIndexes(IndexSet(integer: destination.rawValue), byExtendingSelection: false)
        await settle()
    }

    /// Edits the field as typing does, without submitting.
    func type(_ text: String) async throws {
        let field = try #require(searchField)
        field.stringValue = text
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: field)
        await settle()
    }

    /// Return in the field.
    func submit(_ text: String) async throws {
        let field = try #require(searchField)
        field.stringValue = text
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: field)
        field.sendAction(field.action, to: field.target)
        await settle()
    }

    func searchLogLines() async throws -> Int {
        await SearchLog.flush()
        let index = try #require(store.libraryIndex)
        let url = LibraryPaths(index.directory).url(.searchLog(providerKey: ProviderKey.textSearch))
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").count
    }

    func render(_ name: String) throws {
        try Self.write(frameView, to: name)
    }

    static func write(_ view: NSView, to name: String) throws {
        view.layoutSubtreeIfNeeded()
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let png = try #require(image.representation(using: .png, properties: [:]))
        try png.write(to: LibrarySearchDestinationTests.output.appendingPathComponent(name + ".png"))
    }
}
