import Foundation
import Testing

@testable import GdayMeetings

private final class Deliveries: @unchecked Sendable {
    private let lock = NSLock()
    private var batches: [[Int]] = []
    func append(_ batch: [Int]) { lock.withLock { batches.append(batch) } }
    var snapshot: [[Int]] { lock.withLock { batches } }
}

@MainActor struct CoalescingMailboxTests {
    @Test func samplesCoalesceAndEventsKeepTheirOrder() {
        let mailbox = CoalescingMailbox<Int>()
        #expect(mailbox.post(1))
        #expect(!mailbox.post(2))
        #expect(!mailbox.post(3, reliable: true))
        #expect(!mailbox.post(4))
        #expect(!mailbox.post(5))
        #expect(!mailbox.post(6, reliable: true))
        #expect(!mailbox.post(7))
        // Sample 2 is older than event 3, and 4–5 are older than event 6.
        #expect(mailbox.drain() == [3, 6, 7])
        #expect(mailbox.drain().isEmpty)
        #expect(mailbox.post(8))
        #expect(mailbox.drain() == [8])
    }

    /// A 20 Hz producer during a 1 s main-actor stall yields one delivery with the
    /// newest sample, plus the error it produced, instead of 20 queued tasks.
    @Test func stalledMainActorReceivesOneDeliveryWithNewestValue() async throws {
        let mailbox = CoalescingMailbox<Int>()
        let deliveries = Deliveries()
        let finished = DispatchSemaphore(value: 0)
        let producer = Thread {
            for value in 1...20 {
                if mailbox.post(value, reliable: value == 10) {
                    Task { @MainActor in deliveries.append(mailbox.drain()) }
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
            finished.signal()
        }
        producer.start()
        // Hold the main actor for the whole production interval.
        finished.wait()
        #expect(try await waitForMainActorTestCondition { !deliveries.snapshot.isEmpty })
        #expect(deliveries.snapshot == [[10, 20]])
    }

    @Test func playbackEventsAreReliableAndClockSamplesAreNot() {
        func snapshot(error: String? = nil, ended: Bool = false) -> StreamingPlayback.Snapshot {
            .init(
                time: 1, playing: !ended, ended: ended, revision: UUID(), error: error, requiresReload: false,
                trackErrors: [:], sampledAt: 1)
        }
        #expect(!snapshot().isEvent)
        #expect(snapshot(ended: true).isEvent)
        #expect(snapshot(error: "Synthetic failure").isEvent)
    }
}
