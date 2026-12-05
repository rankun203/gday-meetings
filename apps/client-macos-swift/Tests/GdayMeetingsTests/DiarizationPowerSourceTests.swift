import Foundation
import Testing

@testable import GdayMeetings

/// Automatic diarization waits on battery unless On Battery is turned on. The
/// fixture removes the provider after queueing, so a started task fails at once
/// without loading a model; leaving `queued` shows that it started.
@MainActor struct DiarizationPowerSourceTests {
    private func store(root: URL, power: PowerSourceMonitor, onBattery: Bool) -> MeetingStore {
        let store = MeetingStore(voiceLibraryLoading: .immediate, dataDirectory: root, powerSource: power)
        store.isSchedulingManagedTasks = true
        store.settings.recognizeSpeakers = false
        let provider = ServiceProvider(kind: .speakerLabeling)
        store.settings.serviceProviders = [provider]
        store.settings.diarizationProviderID = provider.id
        store.settings.autoDiarizeOnPowerAdapter = true
        store.settings.autoDiarizeOnBattery = onBattery
        return store
    }

    private func meeting(_ store: MeetingStore, title: String) async throws -> UUID {
        var meeting = Meeting(title: title)
        meeting.audioFiles = ["microphone.wav"]
        meeting.transcript = [.init(start: 0, end: 3, text: "Synthetic speech.", source: .microphone)]
        let directory = store.directory(for: meeting.id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data([0, 1, 2, 3]).write(to: directory.appendingPathComponent("microphone.wav"))
        try await store.insertImportedMeeting(meeting)
        return meeting.id
    }

    private func startScheduling(_ store: MeetingStore) async {
        store.settings.serviceProviders = []
        store.isSchedulingManagedTasks = false
        await store.startManagedTasks()
    }

    private func root() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    @Test func automaticDiarizationWaitsOnBatteryAndStartsOnPowerAdapter() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let power = PowerSourceMonitor(isOnBattery: true)
        let store = store(root: root, power: power, onBattery: false)
        let id = try await meeting(store, title: "Synthetic battery meeting")
        await store.scheduleAutomaticSpeakerLabeling(id: id)
        let taskID = try #require(store.managedTasks.first { $0.kind == .diarization }?.id)
        await startScheduling(store)
        let waiting = try #require(store.managedTask(id: taskID))
        #expect(waiting.state == .queued)
        #expect(waiting.progress == "Waiting for power adapter")
        #expect(!waiting.needsAttention)
        power.update(isOnBattery: false)
        #expect(try await waitForMainActorTestCondition { store.managedTask(id: taskID)?.state.isActive == false })
        #expect(store.managedTask(id: taskID)?.state == .failed)
    }

    @Test func turningOnBatterySwitchReleasesWaitingTask() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = store(root: root, power: PowerSourceMonitor(isOnBattery: true), onBattery: false)
        let id = try await meeting(store, title: "Synthetic battery meeting")
        await store.scheduleAutomaticSpeakerLabeling(id: id)
        let taskID = try #require(store.managedTasks.first { $0.kind == .diarization }?.id)
        await startScheduling(store)
        #expect(store.managedTask(id: taskID)?.state == .queued)
        store.settings.autoDiarizeOnBattery = true
        #expect(try await waitForMainActorTestCondition { store.managedTask(id: taskID)?.state.isActive == false })
    }

    /// On Battery has no effect while On Power Adapter is off; the task is cancelled as when diarization is off.
    @Test(arguments: [false, true]) func adapterOffCancelsStandaloneTaskOnBattery(batterySwitch: Bool) async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = store(root: root, power: PowerSourceMonitor(isOnBattery: true), onBattery: batterySwitch)
        let id = try await meeting(store, title: "Synthetic battery meeting")
        await store.scheduleAutomaticSpeakerLabeling(id: id)
        let taskID = try #require(store.managedTasks.first { $0.kind == .diarization }?.id)
        store.settings.autoDiarizeOnPowerAdapter = false
        await startScheduling(store)
        #expect(try await waitForMainActorTestCondition { store.managedTask(id: taskID)?.state == .cancelled })
    }

    /// A power change while a scheduling pass runs is coalesced into one more pass.
    @Test func powerChangeDuringSchedulingPassStartsWaitingTask() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let power = PowerSourceMonitor(isOnBattery: true)
        let store = store(root: root, power: power, onBattery: false)
        let id = try await meeting(store, title: "Synthetic battery meeting")
        await store.scheduleAutomaticSpeakerLabeling(id: id)
        let taskID = try #require(store.managedTasks.first { $0.kind == .diarization }?.id)
        await startScheduling(store)
        #expect(store.managedTask(id: taskID)?.state == .queued)
        // Stand in for a pass that already passed diarization.
        store.isSchedulingManagedTasks = true
        power.update(isOnBattery: false)
        #expect(try await waitForMainActorTestCondition { store.managedTaskStartRequested })
        #expect(store.managedTask(id: taskID)?.state == .queued)
        store.finishManagedTaskSchedulingPass()
        #expect(try await waitForMainActorTestCondition { store.managedTask(id: taskID)?.state.isActive == false })
    }

    @Test func automaticDiarizationRunsOnBatteryWhenAllowed() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = store(root: root, power: PowerSourceMonitor(isOnBattery: true), onBattery: true)
        let id = try await meeting(store, title: "Synthetic battery meeting")
        await store.scheduleAutomaticSpeakerLabeling(id: id)
        let taskID = try #require(store.managedTasks.first { $0.kind == .diarization }?.id)
        await startScheduling(store)
        await store.waitForManagedTask(taskID)
        #expect(store.managedTask(id: taskID)?.state == .failed)
    }

    @Test func manualDiarizationRunsOnBatteryBehindWaitingAutomaticTask() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = store(root: root, power: PowerSourceMonitor(isOnBattery: true), onBattery: false)
        let automaticMeeting = try await meeting(store, title: "Synthetic automatic meeting")
        let manualMeeting = try await meeting(store, title: "Synthetic manual meeting")
        await store.scheduleAutomaticSpeakerLabeling(id: automaticMeeting)
        let automaticID = try #require(store.managedTasks.first { $0.meetingID == automaticMeeting }?.id)
        let manualID = try #require(await store.queueSpeakerLabeling(id: manualMeeting))
        #expect(store.managedTask(id: manualID)?.isAutomatic == false)
        await startScheduling(store)
        await store.waitForManagedTask(manualID)
        #expect(store.managedTask(id: manualID)?.state == .failed)
        #expect(store.managedTask(id: automaticID)?.state == .queued)
        #expect(store.managedTask(id: automaticID)?.progress == "Waiting for power adapter")
    }

    @Test func adapterOffDisablesThePipelineStepWhichNeverWaits() throws {
        var settings = AppSettings()
        let meeting = Meeting(title: "Synthetic pipeline")
        func diarization(_ settings: AppSettings) throws -> ManagedTaskRecord {
            try #require(
                RecordingPipeline.tasks(meeting: meeting, settings: settings, transcribeAfter: true)
                    .first { $0.kind == .diarization })
        }
        settings.autoDiarizeOnPowerAdapter = true
        settings.autoDiarizeOnBattery = false
        #expect(try diarization(settings).pipelineOutcome == nil)
        #expect(MeetingStore.waitsForPowerAdapter(try diarization(settings), automaticDiarizationEnabled: true))
        settings.autoDiarizeOnPowerAdapter = false
        settings.autoDiarizeOnBattery = true
        let disabled = try diarization(settings)
        #expect(disabled.pipelineOutcome == .disabled)
        #expect(!MeetingStore.waitsForPowerAdapter(disabled, automaticDiarizationEnabled: false))
    }
}
