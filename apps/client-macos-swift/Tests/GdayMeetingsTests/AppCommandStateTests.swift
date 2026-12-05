import Foundation
import Observation
import Testing

@testable import GdayMeetings

/// Menu commands and the main window read a snapshot refreshed one main-queue turn after
/// a store publication. These tests protect the enablement each lifecycle step must reach.
@MainActor struct AppCommandStateTests {
    private func makeStore() -> (MeetingStore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        return (MeetingStore(dataDirectory: root), root)
    }

    /// Lets the scheduled snapshot refresh run.
    private func nextTurn() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    @Test func recordingStartStopAndCancellationReachCommands() async {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let commands = store.commandState
        #expect(commands.snapshot.canStartRecording)
        #expect(!commands.snapshot.recordingActionDisabled)

        let meeting = UUID()
        store.recordingStartedAt = Date()
        store.recordingID = meeting
        await nextTurn()
        #expect(commands.snapshot.recordingID == meeting)
        #expect(!commands.snapshot.canStartRecording)
        // Stop stays available while recording.
        #expect(!commands.snapshot.recordingActionDisabled)

        store.isFinalizingRecording = true
        await nextTurn()
        #expect(commands.snapshot.recordingActionDisabled)

        store.recordingID = nil
        store.recordingStartedAt = nil
        store.isFinalizingRecording = false
        await nextTurn()
        #expect(commands.snapshot.recordingID == nil)
        #expect(commands.snapshot.canStartRecording)
        #expect(!commands.snapshot.recordingActionDisabled)

        // A start that fails or is cancelled leaves no recording and re-enables Start.
        store.recordingID = UUID()
        store.recordingID = nil
        await nextTurn()
        #expect(commands.snapshot.canStartRecording)
        #expect(!commands.snapshot.recordingActionDisabled)
    }

    @Test func quitPreparationDisablesWindowAndRecordingUntilCancelled() async {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let commands = store.commandState
        #expect(!commands.snapshot.windowDisabled)

        store.isPreparingToQuit = true
        await nextTurn()
        #expect(commands.snapshot.windowDisabled)
        #expect(!commands.snapshot.canStartRecording)
        #expect(commands.snapshot.recordingActionDisabled)

        // A failed save cancels quitting and restores input.
        store.isPreparingToQuit = false
        await nextTurn()
        #expect(!commands.snapshot.windowDisabled)
        #expect(commands.snapshot.canStartRecording)
    }

    @Test func libraryChangeDisablesWindowUntilFinishedOrFailed() async {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let commands = store.commandState

        store.isCopyingLibrary = true
        await nextTurn()
        #expect(commands.snapshot.isChangingLibrary)
        #expect(commands.snapshot.windowDisabled)

        // The copy finishes and waits for relaunch with a pending folder.
        store.pendingLibraryFolder = root.appendingPathComponent("Synthetic library")
        store.isCopyingLibrary = false
        await nextTurn()
        #expect(commands.snapshot.windowDisabled)

        // Cancelling the pending change restores input.
        store.pendingLibraryFolder = nil
        await nextTurn()
        #expect(!commands.snapshot.windowDisabled)

        // A failed copy also restores input.
        store.isCopyingLibrary = true
        await nextTurn()
        store.isCopyingLibrary = false
        await nextTurn()
        #expect(!commands.snapshot.windowDisabled)
    }

    @Test func relatedChangesInOneTurnPublishOneSnapshot() async {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let commands = store.commandState
        var changes = 0
        func track() {
            withObservationTracking {
                _ = commands.snapshot
            } onChange: {
                changes += 1
            }
        }
        track()
        store.recordingStartedAt = Date()
        store.recordingID = UUID()
        store.isFinalizingRecording = true
        // The snapshot lags by one turn, then folds the three publications together.
        #expect(commands.snapshot.recordingID == nil)
        await nextTurn()
        #expect(changes == 1)
        #expect(commands.snapshot.recordingActionDisabled)
    }
}
