import Foundation
import Testing

@testable import GdayMeetings

struct GeneralSettingsPolicyTests {
    @Test func firstManualSelectionEnablesFeatureButLaterSwitchDoesNot() {
        var settings = AppSettings()
        settings.selectProvider(UUID(), for: .transcription)
        #expect(settings.autoTranscribe)
        settings.autoTranscribe = false
        settings.selectProvider(UUID(), for: .transcription)
        #expect(!settings.autoTranscribe)
    }
    @Test func initialAssignmentRespectsIndependentExplicitFeatureChoices() throws {
        var settings = AppSettings()
        settings.recordExplicitFeatureChoice(\.autoSummarize, enabled: false)
        settings = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        let provider = UUID()
        settings.assignInitiallyHealthyProvider(provider, capabilities: [.summarization])
        #expect(settings.defaultProviders.summarization == provider)
        #expect(!settings.recognizeSpeakers)
        #expect(!settings.autoSummarize)
        #expect(settings.autoExtractTodos)
    }

    @Test func disablingToDosDoesNotDisableInitialSummarization() {
        var settings = AppSettings()
        settings.autoExtractTodos = false
        settings.recordExplicitFeatureChoice(\.autoExtractTodos, enabled: false)
        settings.assignInitiallyHealthyProvider(UUID(), capabilities: [.summarization])
        #expect(settings.autoSummarize)
        #expect(!settings.autoExtractTodos)
    }

    @Test func firstDiarizationProviderTurnsOnPowerAdapterOnly() {
        var settings = AppSettings()
        settings.defaultProviders.diarization = nil
        settings.initializedCapabilities.remove(.diarization)
        settings.autoDiarizeOnPowerAdapter = false
        settings.autoDiarizeOnBattery = false
        settings.assignInitiallyHealthyProvider(UUID(), capabilities: [.diarization])
        #expect(settings.autoDiarizeOnPowerAdapter)
        #expect(!settings.autoDiarizeOnBattery)
    }

    /// On Power Adapter is the feature switch; On Battery only extends it and is never an explicit choice.
    @Test func powerAdapterSwitchIsTheExplicitDiarizationChoice() {
        var settings = AppSettings()
        settings.autoDiarizeOnBattery = true
        settings.recordExplicitFeatureChoice(\.autoDiarizeOnBattery, enabled: true)
        settings.autoDiarizeOnPowerAdapter = false
        settings.recordExplicitFeatureChoice(\.autoDiarizeOnPowerAdapter, enabled: false)
        settings.defaultProviders.diarization = nil
        settings.initializedCapabilities.remove(.diarization)
        settings.assignInitiallyHealthyProvider(UUID(), capabilities: [.diarization])
        #expect(!settings.automaticDiarizationEnabled)
        #expect(!settings.automaticallyDiarizesOnBattery)
        #expect(settings.autoDiarizeOnBattery)
    }

    @Test func recoveryDoesNotOverrideExplicitOffOrClear() throws {
        var settings = AppSettings()
        let provider = UUID()
        settings.assignInitiallyHealthyProvider(provider, capabilities: [.diarization])
        settings.autoDiarizeOnPowerAdapter = false
        settings.autoDiarizeOnBattery = false
        let reassigned = settings.assignInitiallyHealthyProvider(provider, capabilities: [.diarization])
        #expect(!reassigned)
        #expect(!settings.automaticDiarizationEnabled)
        settings.selectProvider(nil, for: .diarization)
        let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        var next = restored
        let restoredAssignment = next.assignInitiallyHealthyProvider(UUID(), capabilities: [.diarization])
        #expect(!restoredAssignment)
        #expect(next.defaultProviders.diarization == nil)
        #expect(!next.automaticDiarizationEnabled)
    }

    /// settings_connections.py records earlier explicit off switches in explicitlyDisabledFeatures.
    @Test func explicitOffSurvivesReloadAndFirstHealthyProvider() throws {
        var saved = AppSettings()
        saved.recordExplicitFeatureChoice(\.autoSummarize, enabled: false)
        saved.recordExplicitFeatureChoice(\.autoExtractTodos, enabled: false)
        saved.recordExplicitFeatureChoice(\.recognizeSpeakers, enabled: false)
        saved.autoExtractTodos = false
        var settings = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(saved))
        let provider = UUID()
        settings.assignInitiallyHealthyProvider(
            provider, capabilities: [.summarization, .diarization])
        #expect(settings.defaultProviders.summarization == provider)
        #expect(!settings.autoSummarize)
        #expect(!settings.autoExtractTodos)
        #expect(!settings.recognizeSpeakers)
        #expect(settings.automaticDiarizationEnabled)
    }

    @Test func freshSettingsAllowInitialSetup() throws {
        var settings = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(AppSettings()))
        settings.assignInitiallyHealthyProvider(UUID(), capabilities: [.summarization, .diarization])
        #expect(settings.autoSummarize)
        #expect(settings.automaticDiarizationEnabled)
    }

    @Test func remoteLabelingRequiresDesiredSwitchAndSelectedProvider() {
        var settings = AppSettings()
        let provider = UUID()
        settings.defaultProviders.diarization = provider
        settings.autoDiarizeOnPowerAdapter = false
        settings.autoDiarizeOnBattery = false
        #expect(!settings.shouldLabelDuringTranscription(providerID: provider))
        settings.autoDiarizeOnPowerAdapter = true
        #expect(settings.shouldLabelDuringTranscription(providerID: provider))
        #expect(!settings.shouldLabelDuringTranscription(providerID: UUID()))
    }

    @Test func standaloneLabelingPreservesManualPeopleAssignments() {
        let person = UUID()
        var assigned = MeetingSpeaker(label: "Speaker 1", track: "track0", providerName: "Local Provider")
        assigned.personID = person
        var meeting = Meeting(title: "Sample Recording")
        meeting.replaceSpeakers([assigned])
        let replacement = MeetingSpeaker(label: "Speaker 1", track: "track0", providerName: "Local Provider")
        let result = LocalDiarizationResult(modelRevision: "test", ranges: [], speakers: [replacement])
        let updated = LocalDiarizationAssignment.applying(result, to: meeting, fileCount: 1)
        #expect(updated.speakers.count == 2)
        #expect(updated.speakers.first { $0.id == assigned.id }?.personID == person)
        #expect(updated.speakers.first { $0.id == replacement.id }?.personID == nil)
        #expect(updated.personIDs.contains(person))
    }

    @Test func standaloneLabelingPreservesSpeakersWithoutTranscript() {
        let speaker = MeetingSpeaker(label: "Speaker 1", track: "track0", providerName: "Local Provider")
        let result = LocalDiarizationResult(modelRevision: "test", ranges: [], speakers: [speaker])
        let meeting = Meeting(title: "Sample Recording")
        let updated = LocalDiarizationAssignment.applying(result, to: meeting, fileCount: 1)
        #expect(updated.speakers == [speaker])
        #expect(updated.transcript.isEmpty)
    }
}
