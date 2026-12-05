import Synchronization

/// Hands values from a producer thread to one consumer with at most one delivery pending.
/// A busy consumer receives the newest coalescible value once instead of a backlog.
/// Reliable values, such as errors and completion, are never dropped and keep their order.
final class CoalescingMailbox<Value: Sendable>: Sendable {
    private struct State {
        var reliable: [Value] = []
        var latest: Value?
        var pending = false
    }
    private let state = Mutex(State())

    /// Returns true when the caller must schedule one delivery that calls `drain()`.
    func post(_ value: Value, reliable: Bool = false) -> Bool {
        state.withLock { state in
            if reliable {
                // A reliable value is newer than any waiting sample, so the sample is obsolete.
                state.latest = nil
                state.reliable.append(value)
            }
            else {
                state.latest = value
            }
            guard !state.pending else { return false }
            state.pending = true
            return true
        }
    }

    /// Returns waiting values in production order and lets the next post schedule a delivery.
    func drain() -> [Value] {
        state.withLock { state in
            var values = state.reliable
            if let latest = state.latest { values.append(latest) }
            state = State()
            return values
        }
    }
}
