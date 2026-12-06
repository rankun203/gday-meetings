import Foundation
import Testing

@testable import GdayMeetings

/// Automatic diarization is skipped on battery unless On Battery is turned on. The
/// fixture removes the provider after queueing, so a started task fails at once
/// without loading a model; a failure shows that diarization actually ran.
@MainActor struct DiarizationPowerSourceTests {
    private func store(root: URL, power: PowerSourceMonitor, onBattery: Bool) -> MeetingStore {
        let store = MeetingStore(voiceLibraryLoading: .immediate, dataDirectory: root, powerSource: power)
        store.isSchedulingManagedTasks = true
        store.settings.recognizeSpeakers = false
        let provider = ServiceProvider(kind: .speakerLabeling)
        store.settings.providers = [ThisMacProvider.record(), provider]
        store.settings.defaultProviders.diarization = provider.id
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
        store.settings.providers = [ThisMacProvider.record()]
        store.isSchedulingManagedTasks = false
        await store.startManagedTasks()
    }

    private func root() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    @Test func automaticDiarizationIsSkippedOnBattery() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = store(root: root, power: PowerSourceMonitor(isOnBattery: true), onBattery: false)
        let id = try await meeting(store, title: "Synthetic battery meeting")
        await store.scheduleAutomaticSpeakerLabeling(id: id)
        let taskID = try #require(store.managedTasks.first { $0.kind == .diarization }?.id)
        await startScheduling(store)
        await store.waitForManagedTask(taskID)
        let skipped = try #require(store.managedTask(id: taskID))
        #expect(skipped.state == .completed)
        #expect(skipped.progress == MeetingStore.batterySkipMessage)
        #expect(!skipped.needsAttention)
    }

    /// Skipped diarization releases the rest of the pipeline instead of holding it for power.
    @Test func pipelineContinuesPastDiarizationSkippedOnBattery() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = store(root: root, power: PowerSourceMonitor(isOnBattery: true), onBattery: false)
        store.isSchedulingManagedTasks = false
        store.settings.autoTranscribe = false
        store.settings.autoSummarize = false
        store.settings.autoExtractTodos = true
        let id = try await meeting(store, title: "Synthetic battery pipeline")
        var meeting = try #require(store.meeting(id: id))
        meeting.summary = "- [ ] Synthetic follow-up"
        #expect(await store.updateMeeting(meeting))
        let saved = try #require(await store.admitRecordingPipeline(id: id, transcribeAfter: false))
        await store.finishRecordingPipelineAdmission(taskID: saved, meetingID: id, saved: true)
        let settled = try await waitForMainActorTestCondition(timeout: .seconds(5)) {
            store.managedTasks.contains { $0.kind == .todoExtraction && $0.state == .completed }
        }
        #expect(settled)
        let diarization = try #require(store.managedTasks.first { $0.kind == .diarization && $0.pipelineID != nil })
        #expect(diarization.state == .completed)
        #expect(diarization.pipelineOutcome == .noData)
        #expect(diarization.progress == MeetingStore.batterySkipMessage)
        #expect(store.meeting(id: id)?.todos.map(\.title) == ["Synthetic follow-up"])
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

    @Test func manualDiarizationRunsOnBatteryWhileAutomaticIsSkipped() async throws {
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
        await store.waitForManagedTask(automaticID)
        #expect(store.managedTask(id: manualID)?.state == .failed)
        #expect(store.managedTask(id: automaticID)?.state == .completed)
        #expect(store.managedTask(id: automaticID)?.progress == MeetingStore.batterySkipMessage)
    }

    @Test func adapterOffDisablesThePipelineStepWhichIsNeverSkippedOnBattery() throws {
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
        #expect(MeetingStore.skipsOnBattery(try diarization(settings)))
        settings.autoDiarizeOnPowerAdapter = false
        settings.autoDiarizeOnBattery = true
        let disabled = try diarization(settings)
        #expect(disabled.pipelineOutcome == .disabled)
        #expect(!MeetingStore.skipsOnBattery(disabled))
        var manual = ManagedTaskRecord(kind: .diarization, meetingID: meeting.id, meetingTitle: meeting.title)
        manual.isAutomatic = false
        #expect(!MeetingStore.skipsOnBattery(manual))
    }
}
