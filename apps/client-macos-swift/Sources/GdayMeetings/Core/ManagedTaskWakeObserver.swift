import AppKit
import Foundation

/// Listen on NSWorkspace's notification center; the default center does not emit sleep or wake events.
/// A dark wake (for example, with the lid closed) posts neither notification.
final class ManagedTaskWakeObserver {
    private let center: NotificationCenter
    private var tokens: [NSObjectProtocol] = []

    @MainActor init(
        center: NotificationCenter = NSWorkspace.shared.notificationCenter,
        onSleep: (@MainActor () -> Void)? = nil,
        onWake: @escaping @MainActor () -> Void
    ) {
        self.center = center
        if let onSleep {
            tokens.append(
                center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
                    Task { @MainActor in onSleep() }
                })
        }
        tokens.append(
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
                Task { @MainActor in onWake() }
            })
    }

    deinit {
        for token in tokens { center.removeObserver(token) }
    }
}
