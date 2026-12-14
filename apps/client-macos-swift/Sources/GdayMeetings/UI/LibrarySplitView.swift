import AppKit
import SwiftUI

/// Own the three native columns so a sidebar toggle and the user's preferred list
/// width can change in the same layout pass. The window owns its toolbar and dock.
struct LibrarySplitView<Sidebar: View, ListContent: View, Detail: View>: NSViewControllerRepresentable {
    let navigation: LibrarySidebarNavigation
    let preferences: ListWidthPreferences
    let showsMeetings: Bool
    let sidebar: Sidebar
    let list: ListContent
    let detail: Detail

    func makeNSViewController(context: Context) -> LibrarySplitController {
        let controller = LibrarySplitController()
        updateContent(controller, context: context)
        controller.configure(navigation: navigation, preferences: preferences, showsMeetings: showsMeetings)
        return controller
    }

    func updateNSViewController(_ controller: LibrarySplitController, context: Context) {
        updateContent(controller, context: context)
        controller.showMeetings(showsMeetings)
    }

    private func updateContent(_ controller: LibrarySplitController, context: Context) {
        controller.reduceMotion = context.environment.accessibilityReduceMotion
        controller.sidebarHost.rootView = AnyView(sidebar.environment(\.self, context.environment))
        controller.listHost.rootView = AnyView(list.environment(\.self, context.environment))
        controller.detailHost.rootView = AnyView(detail.environment(\.self, context.environment))
    }

    static func dismantleNSViewController(_ controller: LibrarySplitController, coordinator: ()) {
        controller.disconnect()
    }
}

@MainActor
final class LibrarySplitController: NSSplitViewController {
    let sidebarHost = NSHostingController(rootView: AnyView(EmptyView()))
    let listHost = NSHostingController(rootView: AnyView(EmptyView()))
    let detailHost = NSHostingController(rootView: AnyView(EmptyView()))
    private lazy var sidebar = NSSplitViewItem(sidebarWithViewController: sidebarHost)
    private lazy var list = NSSplitViewItem(contentListWithViewController: listHost)
    private lazy var detail = NSSplitViewItem(viewController: detailHost)
    private static let sidebarWidthKey = "library.sidebarWidth"
    private static let sidebarMinimum: CGFloat = 180
    private var transition: NSLayoutConstraint?
    private var openOffset: CGFloat = 0
    private var listFrame: CGRect { splitView.arrangedSubviews[1].frame }
    private var restorePending = false
    private var preferences = ListWidthPreferences()
    private weak var navigation: LibrarySidebarNavigation?
    private var visibilityObservation: NSKeyValueObservation?
    var reduceMotion = false

    func configure(navigation: LibrarySidebarNavigation, preferences: ListWidthPreferences, showsMeetings: Bool) {
        self.navigation = navigation
        self.preferences = preferences
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        for host in [sidebarHost, listHost, detailHost] {
            host.sizingOptions = []
        }
        sidebar.maximumThickness = 240
        // Seed the initial collapsed column with its last dragged width. Native
        // split autosave would also restore visibility and the other columns.
        let saved = preferences.defaults.double(forKey: Self.sidebarWidthKey)
        sidebar.minimumThickness = min(sidebar.maximumThickness, max(Self.sidebarMinimum, saved > 0 ? saved : 200))
        sidebar.holdingPriority = .init(260)
        sidebar.canCollapseFromWindowResize = false
        sidebar.collapseBehavior = .useConstraints
        list.minimumThickness = 250
        list.maximumThickness = 360
        list.holdingPriority = .init(255)
        list.collapseBehavior = .useConstraints
        detail.minimumThickness = AppTheme.minimumDetailWidth
        splitViewItems = [sidebar, list, detail]
        sidebar.isCollapsed = true
        list.isCollapsed = !showsMeetings
        restorePending = showsMeetings
        navigation.controller = self
        visibilityObservation = sidebar.observe(\.isCollapsed, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.visibilityChanged() }
        }
    }

    private func stopTransition() {
        transition?.isActive = false
        transition = nil
    }

    func disconnect() {
        stopTransition()
        visibilityObservation = nil
        if navigation?.controller === self { navigation?.controller = nil }
    }

    func showMeetings(_ show: Bool) {
        guard list.isCollapsed == show else { return }
        stopTransition()
        list.isCollapsed = !show
        restorePending = show
        view.needsLayout = true
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        guard view.window != nil, splitView.bounds.width > 0 else { return }
        guard restorePending else { return }
        restorePending = false
        restoreWidth()
    }

    private func restoreWidth() {
        guard !list.isCollapsed else { return }
        // The hosting view is inside AppKit's column. Divider coordinates
        // belong to the split, even when a child view's origin is zero.
        let requested = listFrame.minX + preferredWidth(expanded: !sidebar.isCollapsed)
        splitView.setPosition(min(requested, availableWidth), ofDividerAt: 1)
    }

    private var availableWidth: CGFloat {
        splitView.bounds.width - detail.minimumThickness - splitView.dividerThickness
    }

    private func preferredWidth(expanded: Bool) -> CGFloat {
        let key = ListWidthPreferenceKey(page: .meetings, sidebarExpanded: expanded)
        return min(list.maximumThickness, max(list.minimumThickness, preferences.preferredWidth(for: key)))
    }

    override func toggleSidebar(_ sender: Any?) {
        toggle(reduceMotion: reduceMotion)
    }

    func toggle(reduceMotion: Bool) {
        if reduceMotion {
            sidebar.isCollapsed.toggle()
        }
        else {
            sidebar.animator().isCollapsed.toggle()
        }
    }

    private func visibilityChanged() {
        let expand = !sidebar.isCollapsed
        // Once revealed, the sidebar is free to shrink or be dragged again.
        if expand { sidebar.minimumThickness = Self.sidebarMinimum }
        navigation?.expanded = expand
        // Link the list width to the space revealed by the sidebar. A second
        // animation can drift by a frame, especially during a reversal.
        if !list.isCollapsed && transition == nil {
            let current = listFrame
            let sidebarWidth = max(sidebar.minimumThickness, sidebarHost.view.frame.width)
            let travel = expand ? min(sidebarWidth, availableWidth - list.minimumThickness) : current.minX
            openOffset = travel
            let open = expand ? min(preferredWidth(expanded: true), availableWidth - travel) : current.width
            let closed = expand ? current.width : preferredWidth(expanded: false)
            let offset = splitView.leadingAnchor.anchorWithOffset(to: listHost.view.leadingAnchor)
            let width = listHost.view.widthAnchor.constraint(
                equalTo: offset, multiplier: (max(list.minimumThickness, open) - closed) / max(1, travel),
                constant: closed)
            width.priority = .init(500)
            width.isActive = true
            transition = width
        }
    }

    private var reachedTarget: Bool {
        let target = sidebar.isCollapsed ? 0 : min(openOffset, availableWidth - list.minimumThickness)
        return abs(listFrame.minX - target) <= 0.5
    }

    override func splitViewDidResizeSubviews(_ notification: Notification) {
        super.splitViewDidResizeSubviews(notification)

        // A list drag sets a new width. A sidebar drag can itself toggle the
        // column, so keep the linked width until AppKit finishes that layout.
        let sidebarDrag = ListWidthPreferences.isUserDividerResize(notification.userInfo)
        if ListWidthPreferences.isUserDividerResize(notification.userInfo, divider: 1) {
            stopTransition()
        }
        else if let transition, sidebarDrag || reachedTarget {
            // Let AppKit finish collapsing the column before releasing its width.
            // A reversal or destination change can supersede this layout pass.
            Task { @MainActor [weak self, weak transition] in
                guard let self, let transition, self.transition === transition,
                    sidebarDrag || self.reachedTarget
                else { return }
                // Restoring the list divider can otherwise shrink the hidden
                // sidebar to its minimum and change the next reveal.
                if self.sidebar.isCollapsed {
                    self.sidebar.minimumThickness = max(
                        Self.sidebarMinimum, min(self.sidebar.maximumThickness, self.openOffset))
                }
                self.stopTransition()
                self.restoreWidth()
            }
        }
        if sidebarDrag && !sidebar.isCollapsed {
            preferences.defaults.set(sidebarHost.view.frame.width, forKey: Self.sidebarWidthKey)
        }
        guard !list.isCollapsed else { return }
        let key = ListWidthPreferenceKey(page: .meetings, sidebarExpanded: !sidebar.isCollapsed)
        preferences.record(width: listFrame.width, for: key, userInfo: notification.userInfo, divider: 1)
    }
}
