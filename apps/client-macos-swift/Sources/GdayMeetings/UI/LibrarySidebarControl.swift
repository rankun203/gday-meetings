import SwiftUI

/// Optional diagnostic access to the production view's existing state and action.
/// The view does not observe this object, so it adds no state publication.
@MainActor
final class LibrarySidebarControl {
    private var expandedBinding: Binding<Bool>?
    private var rowsBinding: Binding<Bool>?
    private var toggleAction: ((Bool) -> Void)?
    var isConnected: Bool { toggleAction != nil }
    var expanded: Bool { expandedBinding?.wrappedValue ?? true }
    var rowsVisible: Bool { rowsBinding?.wrappedValue ?? true }

    func connect(expanded: Binding<Bool>, rows: Binding<Bool>, toggle: @escaping (Bool) -> Void) {
        expandedBinding = expanded
        rowsBinding = rows
        toggleAction = toggle
    }
    func toggle(reduceMotion: Bool) { toggleAction?(reduceMotion) }
    func disconnect() {
        expandedBinding = nil
        rowsBinding = nil
        toggleAction = nil
    }
}

@MainActor final class LibrarySidebarNavigation: ObservableObject {
    @Published var expanded = false
    weak var controller: LibrarySplitController?

    func toggle(reduceMotion: Bool) {
        controller?.toggle(reduceMotion: reduceMotion)
    }
}

struct SidebarCommand {
    let title: String
    let toggle: () -> Void
}

private struct SidebarCommandKey: FocusedValueKey {
    typealias Value = SidebarCommand
}

extension FocusedValues {
    var librarySidebarCommand: SidebarCommand? {
        get { self[SidebarCommandKey.self] }
        set { self[SidebarCommandKey.self] = newValue }
    }
}
