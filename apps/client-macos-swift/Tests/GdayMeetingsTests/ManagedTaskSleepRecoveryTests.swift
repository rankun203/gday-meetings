import AppKit
import Foundation
import Testing

@testable import GdayMeetings

private final class SleepResponseCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
    var value: Int { lock.withLock { count } }
}

/// Stands in for the network becoming ready after wake.
@MainActor private final class NetworkGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var timeouts: [Duration] = []
    var waiting: Int { waiters.count }
    func wait(_ timeout: Duration) async {
        timeouts.append(timeout)
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        let ready = waiters
        waiters = []
        for waiter in ready { waiter.resume() }
    }
}

/// A summary stream that ends without completion fails after its first chunk.
/// Sleep and wake are posted on a test notification center while it streams.
@MainActor struct ManagedTaskSleepRecoveryTests {
    nonisolated private static let first =
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"### Summary\\n\\n\"}}]}\n\n"
    nonisolated private static let end =
        "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"

    nonisolated private static func response(fails: Bool) -> HTTPFixture.Response {
        fails
            ? .init(
                headers: ["Content-Type": "text/event-stream"],
                bodyChunks: [Data(first.utf8), Data(": heartbeat\n\n".utf8)], chunkDelay: 0.75)
            : .init(headers: ["Content-Type": "text/event-stream"], body: first + end)
    }

    private func setup(_ store: MeetingStore, origin: String) async -> UUID {
        var provider = ServiceProvider(kind: .summarization)
        provider.endpoint = origin + "/v1"
        provider.model = "fixture"
        provider.enabledCapabilities = [.summarization]
        store.settings.providers = [ThisMacProvider.record(), provider]
        store.settings.defaultProviders.summarization = provider.id
        let id = await store.createMeeting(title: "Synthetic sleep summary")
        var meeting = store.meetings[0]
        meeting.notes = "Send the report."
        await store.updateMeeting(meeting)
        return id
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        try #require(try await waitForMainActorTestCondition(timeout: .seconds(5), condition))
    }

    /// Starts a summary, posts sleep while the first response streams, and waits for the sleep to register.
    private func startSummaryThenSleep(
        failingRequests: Set<Int>, network: NetworkGate? = nil
    ) async throws -> (MeetingStore, NotificationCenter, UUID, UUID, SleepResponseCounter, HTTPFixture) {
        let counter = SleepResponseCounter()
        let server = try HTTPFixture { _ in Self.response(fails: failingRequests.contains(counter.next())) }
        try await server.start()
        let center = NotificationCenter()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = MeetingStore(dataDirectory: root, workspaceNotifications: center)
        store.waitForNetworkAfterWake = { timeout in await network?.wait(timeout) }
        let id = await setup(store, origin: server.origin)
        let taskID = try #require(await store.queueSummary(id: id))
        try await waitUntil { store.summaryDrafts.values[id]?.isEmpty == false }
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        try await waitUntil { store.isSystemAsleep }
        return (store, center, id, taskID, counter, server)
    }

    @Test func failureDuringSleepRetriesOnWake() async throws {
        let (store, center, _, taskID, counter, server) = try await startSummaryThenSleep(failingRequests: [1])
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: store.dataDirectory)
        }
        try await waitUntil { store.managedTask(id: taskID)?.state == .failed }
        let failed = try #require(store.managedTask(id: taskID))
        #expect(failed.recovery == .automatic)
        #expect(failed.errorMessage == "Interrupted when the Mac went to sleep.")
        #expect(!failed.needsAttention)
        // A dark wake posts no wake notification, so nothing retries until a full wake.
        for _ in 0..<20 { await Task.yield() }
        #expect(counter.value == 1)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await waitUntil { store.managedTask(id: taskID)?.state == .completed }
        #expect(counter.value == 2)
    }

    @Test func wakeRetryWaitsForNetworkAndSleepCancelsTheWait() async throws {
        let network = NetworkGate()
        let (store, center, _, taskID, counter, server) = try await startSummaryThenSleep(
            failingRequests: [1], network: network)
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: store.dataDirectory)
        }
        try await waitUntil { store.managedTask(id: taskID)?.state == .failed }
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await waitUntil { network.waiting == 1 }
        #expect(network.timeouts == [.seconds(30)])
        #expect(counter.value == 1)
        // Sleeping again during the wait must not start the retry.
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        try await waitUntil { store.isSystemAsleep }
        network.release()
        try await Task.sleep(for: .milliseconds(200))
        #expect(counter.value == 1)
        #expect(store.managedTask(id: taskID)?.state == .failed)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await waitUntil { network.waiting == 1 }
        network.release()
        try await waitUntil { store.managedTask(id: taskID)?.state == .completed }
        #expect(counter.value == 2)
    }

    @Test func retryThatFailsWithoutSleepNeedsManualRetry() async throws {
        let (store, center, _, taskID, counter, server) = try await startSummaryThenSleep(failingRequests: [1, 2])
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: store.dataDirectory)
        }
        try await waitUntil { store.managedTask(id: taskID)?.state == .failed }
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await waitUntil { counter.value == 2 }
        try await waitUntil {
            store.managedTask(id: taskID).map { $0.state == .failed && $0.recovery == .manual } == true
        }
        let failed = try #require(store.managedTask(id: taskID))
        #expect(failed.errorMessage != "Interrupted when the Mac went to sleep.")
        #expect(failed.needsAttention)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await Task.sleep(for: .milliseconds(200))
        #expect(counter.value == 2)
        #expect(store.managedTask(id: taskID)?.recovery == .manual)
    }

    @Test func failureAfterWakeRecoversImmediately() async throws {
        let (store, center, _, taskID, counter, server) = try await startSummaryThenSleep(failingRequests: [1])
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: store.dataDirectory)
        }
        // Wake recovery skips the still-running task; its later failure recovers by itself.
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await waitUntil { !store.isSystemAsleep }
        #expect(store.managedTask(id: taskID)?.state == .running)
        try await waitUntil { store.managedTask(id: taskID)?.state == .completed }
        #expect(counter.value == 2)
    }

    @Test func failureWithoutSleepNeedsManualRetry() async throws {
        let counter = SleepResponseCounter()
        let server = try HTTPFixture { _ in
            _ = counter.next()
            return Self.response(fails: true)
        }
        try await server.start()
        defer { server.stop() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(dataDirectory: root, workspaceNotifications: NotificationCenter())
        let id = await setup(store, origin: server.origin)
        let taskID = try #require(await store.queueSummary(id: id))
        await store.waitForManagedTask(taskID)
        let failed = try #require(store.managedTask(id: taskID))
        #expect(failed.state == .failed)
        #expect(failed.recovery == .manual)
        #expect(failed.needsAttention)
        #expect(counter.value == 1)
    }
}
