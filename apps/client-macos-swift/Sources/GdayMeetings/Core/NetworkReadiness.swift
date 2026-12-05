import Foundation
import Network

/// Wi-Fi and other interfaces can need several seconds after a full wake. Network
/// requests retried before then fail again, so wake recovery waits briefly first.
enum NetworkReadiness {
    /// Returns when a usable path exists, the timeout passes, or the task is cancelled.
    static func waitUntilSatisfied(timeout: Duration) async {
        let monitor = NWPathMonitor()
        let paths = AsyncStream<Bool> { continuation in
            monitor.pathUpdateHandler = { continuation.yield($0.status == .satisfied) }
            continuation.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: DispatchQueue(label: "com.gdaymeetings.macos.network-readiness"))
        }
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await satisfied in paths where satisfied { return }
            }
            group.addTask { try? await Task.sleep(for: timeout) }
            await group.next()
            group.cancelAll()
        }
        monitor.cancel()
    }
}
