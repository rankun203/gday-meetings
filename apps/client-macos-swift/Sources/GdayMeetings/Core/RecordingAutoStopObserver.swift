import AppKit
import Foundation

/// Why a recording stopped without the person selecting Stop & Save.
enum RecordingAutoStopReason: Equatable {
    case screenLocked
    case systemSleep

    var message: String {
        switch self {
        case .screenLocked: "Recording stopped when the screen locked."
        case .systemSleep: "Recording stopped when the Mac went to sleep."
        }
    }
}

/// Reports screen lock and system sleep. Display sleep alone is ignored: capture keeps
/// running, and a display sleep that locks the screen posts the lock notification.
final class RecordingAutoStopObserver {
    /// macOS posts this distributed notification when the login session locks, including a
    /// screen saver or display sleep that requires a password. It has no public constant.
    static let screenLocked = Notification.Name("com.apple.screenIsLocked")

    private var observations: [(NotificationCenter, NSObjectProtocol)] = []

    @MainActor init(
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        sessionCenter: NotificationCenter = DistributedNotificationCenter.default(),
        onEvent: @escaping @MainActor (RecordingAutoStopReason) -> Void
    ) {
        // Both observations deliver on the main queue.
        observations.append(
            (
                sessionCenter,
                sessionCenter.addObserver(forName: Self.screenLocked, object: nil, queue: .main) { _ in
                    MainActor.assumeIsolated { onEvent(.screenLocked) }
                }
            ))
        observations.append(
            (
                workspaceCenter,
                workspaceCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) {
                    _ in MainActor.assumeIsolated { onEvent(.systemSleep) }
                }
            ))
    }

    deinit {
        for (center, token) in observations { center.removeObserver(token) }
    }
}
