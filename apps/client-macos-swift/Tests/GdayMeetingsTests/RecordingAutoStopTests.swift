import AppKit
import Foundation
import Testing

@testable import GdayMeetings

/// Holds a recording start between indexing suspension and capture.
@MainActor private final class StartGate {
    private var waiter: CheckedContinuation<Void, Never>?
    var isHolding: Bool { waiter != nil }
    func hold() async { await withCheckedContinuation { waiter = $0 } }
    func release() {
        waiter?.resume()
        waiter = nil
    }
}

/// Screen lock and sleep are posted on test notification centers; no audio is captured.
@MainActor struct RecordingAutoStopTests {
    private struct Fixture {
        let store: MeetingStore
        let workspace: NotificationCenter
        let session: NotificationCenter
        let root: URL
        let meetingID: UUID
    }

    /// A store with a synthetic meeting marked as recording and no follow-up processing.
    private func recordingFixture(recording: Bool = true) async -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspace = NotificationCenter()
        let session = NotificationCenter()
        let store = MeetingStore(dataDirectory: root, workspaceNotifications: workspace, sessionNotifications: session)
        store.settings.autoTranscribe = false
        store.settings.autoDiarizeOnPowerAdapter = false
        store.settings.autoDiarizeOnBattery = false
        store.settings.recognizeSpeakers = false
        store.settings.autoSummarize = false
        store.settings.autoExtractTodos = false
        let id = await store.createMeeting(title: "Synthetic capture")
        if recording { store.recordingID = id }
        return Fixture(store: store, workspace: workspace, session: session, root: root, meetingID: id)
    }

    private func post(_ reason: RecordingAutoStopReason, in fixture: Fixture) {
        switch reason {
        case .screenLocked: fixture.session.post(name: RecordingAutoStopObserver.screenLocked, object: nil)
        case .systemSleep: fixture.workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        }
    }

    private func finalizations(_ store: MeetingStore) -> [ManagedTaskRecord] {
        store.managedTasks.filter { $0.kind == .recordingFinalization }
    }

    /// Lets queued main-actor work run so a stop that should not happen has the chance to.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(300)) }

    @Test func missingSettingsDefaultToStopping() throws {
        var settings = AppSettings()
        settings.stopRecordingOnScreenLock = false
        settings.stopRecordingOnSleep = false
        var saved = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
        #expect(saved["stopRecordingOnScreenLock"] as? Bool == false)
        #expect(saved["stopRecordingOnSleep"] as? Bool == false)
        let roundTrip = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        #expect(!roundTrip.stopRecordingOnScreenLock)
        #expect(!roundTrip.stopRecordingOnSleep)
        saved["stopRecordingOnScreenLock"] = nil
        saved["stopRecordingOnSleep"] = nil
        let older = try JSONDecoder().decode(
            AppSettings.self, from: JSONSerialization.data(withJSONObject: saved))
        #expect(older.stopRecordingOnScreenLock)
        #expect(older.stopRecordingOnSleep)
    }

    @Test(arguments: [RecordingAutoStopReason.screenLocked, .systemSleep])
    func enabledEventStopsAndSavesRecording(reason: RecordingAutoStopReason) async throws {
        let fixture = await recordingFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        post(reason, in: fixture)
        // The notice appears once Stop & Save finishes.
        try #require(try await waitForMainActorTestCondition { fixture.store.errorMessage != nil })
        #expect(fixture.store.errorMessage == reason.message)
        #expect(fixture.store.recordingID == nil)
        #expect(finalizations(fixture.store).map(\.state) == [.completed])
        #expect(fixture.store.meeting(id: fixture.meetingID) != nil)
    }

    @Test(arguments: [RecordingAutoStopReason.screenLocked, .systemSleep])
    func disabledEventKeepsRecording(reason: RecordingAutoStopReason) async throws {
        let fixture = await recordingFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        switch reason {
        case .screenLocked: fixture.store.settings.stopRecordingOnScreenLock = false
        case .systemSleep: fixture.store.settings.stopRecordingOnSleep = false
        }
        post(reason, in: fixture)
        try await settle()
        #expect(fixture.store.recordingID == fixture.meetingID)
        #expect(finalizations(fixture.store).isEmpty)
        #expect(fixture.store.errorMessage == nil)
        fixture.store.recordingID = nil
    }

    @Test func eventWithoutRecordingDoesNothing() async throws {
        let fixture = await recordingFixture(recording: false)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        post(.screenLocked, in: fixture)
        post(.systemSleep, in: fixture)
        try await settle()
        #expect(finalizations(fixture.store).isEmpty)
        #expect(fixture.store.errorMessage == nil)
    }

    /// Closing the lid can lock the screen and sleep the Mac together.
    @Test func lockThenSleepStopsOnce() async throws {
        let fixture = await recordingFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        post(.screenLocked, in: fixture)
        post(.systemSleep, in: fixture)
        try #require(try await waitForMainActorTestCondition { fixture.store.errorMessage != nil })
        try await settle()
        #expect(finalizations(fixture.store).count == 1)
        #expect(fixture.store.errorMessage == RecordingAutoStopReason.screenLocked.message)
    }

    /// A lock while a start is suspending indexing applies to that start. Starting with no
    /// sources fails before opening devices, so `recordingID` stands in for a capture that
    /// reached the recording state.
    @Test(arguments: [true, false]) func lockDuringStartStopsTheStartedRecording(reachesRecording: Bool)
        async throws
    {
        let fixture = await recordingFixture(recording: false)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let gate = StartGate()
        fixture.store.recordingStartHook = { await gate.hold() }
        let start = Task { await fixture.store.startRecording(microphoneEnabled: false, systemEnabled: false) }
        try #require(try await waitForMainActorTestCondition { gate.isHolding })
        post(.screenLocked, in: fixture)
        try await settle()
        #expect(finalizations(fixture.store).isEmpty)
        if reachesRecording { fixture.store.recordingID = fixture.meetingID }
        gate.release()
        await start.value
        let lockTitle = RecordingAutoStopReason.screenLocked.message
        if reachesRecording {
            try #require(
                try await waitForMainActorTestCondition {
                    LibraryView.alertParts(fixture.store.errorMessage).title == lockTitle
                })
            #expect(fixture.store.recordingID == nil)
            #expect(finalizations(fixture.store).count == 1)
        }
        else {
            // The failed start keeps its own message, and a later recording is unaffected.
            try await settle()
            #expect(fixture.store.errorMessage != nil)
            #expect(LibraryView.alertParts(fixture.store.errorMessage).title != lockTitle)
            #expect(finalizations(fixture.store).isEmpty)
            fixture.store.recordingID = fixture.meetingID
            try await settle()
            #expect(fixture.store.recordingID == fixture.meetingID)
            fixture.store.recordingID = nil
        }
    }

    /// A stop already saving the recording finishes on its own and shows no notice.
    @Test func eventDuringFinalizationDoesNothing() async throws {
        let fixture = await recordingFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        fixture.store.isFinalizingRecording = true
        post(.systemSleep, in: fixture)
        try await settle()
        #expect(fixture.store.recordingID == fixture.meetingID)
        #expect(finalizations(fixture.store).isEmpty)
        #expect(fixture.store.errorMessage == nil)
        fixture.store.isFinalizingRecording = false
        fixture.store.recordingID = nil
    }

    /// The notice leads an alert whose detail keeps an earlier problem.
    @Test func noticeKeepsExistingProblemAsDetail() async throws {
        let fixture = await recordingFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        fixture.store.errorMessage = "Couldn’t save meeting notes."
        await fixture.store.stopRecordingAutomatically(.screenLocked)
        #expect(fixture.store.recordingID == nil)
        let parts = LibraryView.alertParts(fixture.store.errorMessage)
        #expect(parts.title == RecordingAutoStopReason.screenLocked.message)
        #expect(parts.message == "Couldn’t save meeting notes.")
    }

    @Test func observerReportsEventsUntilReleased() {
        let workspace = NotificationCenter()
        let session = NotificationCenter()
        var reasons: [RecordingAutoStopReason] = []
        var observer: RecordingAutoStopObserver? = RecordingAutoStopObserver(
            workspaceCenter: workspace, sessionCenter: session, onEvent: { reasons.append($0) })
        session.post(name: RecordingAutoStopObserver.screenLocked, object: nil)
        workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        // Display sleep alone keeps recording.
        workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        #expect(reasons == [.screenLocked, .systemSleep])
        _ = observer
        observer = nil
        session.post(name: RecordingAutoStopObserver.screenLocked, object: nil)
        workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        #expect(reasons == [.screenLocked, .systemSleep])
    }
}
