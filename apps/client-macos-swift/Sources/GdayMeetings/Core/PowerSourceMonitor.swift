import Foundation
import IOKit.ps

/// Reports whether this Mac is running on battery. A Mac without a battery
/// reports its power adapter. Tests create a fixed monitor and call `update`.
@MainActor final class PowerSourceMonitor {
    private(set) var isOnBattery: Bool
    /// Called on the main actor after the power source changes.
    var onChange: (@MainActor () -> Void)?
    // The IOKit run-loop source refers to this object without retaining it;
    // deinit invalidates the source before the reference becomes stale.
    private nonisolated(unsafe) var source: CFRunLoopSource?

    /// Follows the system power source.
    init() {
        isOnBattery = Self.systemIsOnBattery()
        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOPowerSourceCallbackType = { context in
            guard let context else { return }
            // The source is added to the main run loop, so callbacks arrive on the main thread.
            MainActor.assumeIsolated {
                let monitor = Unmanaged<PowerSourceMonitor>.fromOpaque(context).takeUnretainedValue()
                monitor.update(isOnBattery: PowerSourceMonitor.systemIsOnBattery())
            }
        }
        if let source = IOPSNotificationCreateRunLoopSource(callback, context)?.takeRetainedValue() {
            self.source = source
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }
    }

    /// A fixed starting state that changes only through `update`.
    init(isOnBattery: Bool) {
        self.isOnBattery = isOnBattery
    }

    deinit {
        if let source { CFRunLoopSourceInvalidate(source) }
    }

    func update(isOnBattery: Bool) {
        guard isOnBattery != self.isOnBattery else { return }
        self.isOnBattery = isOnBattery
        onChange?()
    }

    nonisolated static func systemIsOnBattery() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
            let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue()
        else { return false }
        return (type as String) == kIOPMBatteryPowerKey
    }
}
