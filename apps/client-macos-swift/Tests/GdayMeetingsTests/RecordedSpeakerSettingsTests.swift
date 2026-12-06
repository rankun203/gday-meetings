import Foundation
import Testing

@testable import GdayMeetings

struct RecordedSpeakerSettingsTests {
    @Test func freshSettingsEnableOnlyLocalRecordedDiarization() throws {
        let settings = AppSettings()
        let provider = try #require(settings.providers.first { $0.id == settings.defaultProviders.diarization })
        #expect(settings.autoDiarizeOnPowerAdapter)
        #expect(!settings.autoDiarizeOnBattery)
        #expect(!settings.recognizeSpeakers)
        #expect(provider.kind == .speakerLabeling)
        #expect(provider.model == "community1")
        #expect(provider.kind.title == "Speaker Diarization")
        #expect(provider.enabledCapabilities == [.diarization])
        #expect(ProviderCapability.allCases.allSatisfy { $0.rawValue != "liveDiarization" })
    }

    @Test func automaticDiarizationDefaultsOnAndPersistsOff() throws {
        var settings = AppSettings()
        #expect(settings.automaticDiarizationEnabled)
        settings.autoDiarizeOnPowerAdapter = false
        settings.autoDiarizeOnBattery = false
        let data = try JSONEncoder().encode(settings)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["autoDiarizeOnPowerAdapter"] as? Bool == false)
        #expect(object["autoDiarizeOnBattery"] as? Bool == false)
        #expect(object["autoDiarize"] == nil)
        let reopened = try JSONDecoder().decode(AppSettings.self, from: data)
        #expect(!reopened.automaticDiarizationEnabled)
    }

    @Test func powerSourceDiarizationSwitchesRoundTripIndependently() throws {
        var settings = AppSettings()
        settings.autoDiarizeOnPowerAdapter = false
        settings.autoDiarizeOnBattery = true
        let reopened = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        // On Battery depends on On Power Adapter, but its saved choice is kept.
        #expect(!reopened.autoDiarizeOnPowerAdapter)
        #expect(reopened.autoDiarizeOnBattery)
        #expect(!reopened.automaticDiarizationEnabled)
        #expect(!reopened.automaticallyDiarizesOnBattery)
        var restored = reopened
        restored.autoDiarizeOnPowerAdapter = true
        #expect(restored.automaticallyDiarizesOnBattery)
        let fresh = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(AppSettings()))
        #expect(fresh.autoDiarizeOnPowerAdapter)
        #expect(!fresh.autoDiarizeOnBattery)
    }

    @Test func defaultsSelectLocalInsteadOfConfiguredRemote() throws {
        var settings = AppSettings()
        let remote = settings.newProvider(kind: .runpod)
        settings.providers.append(remote)
        let reopened = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        let provider = try #require(reopened.providers.first { $0.id == reopened.defaultProviders.diarization })
        #expect(reopened.automaticDiarizationEnabled)
        #expect(provider.kind == .speakerLabeling)
        #expect(!reopened.shouldLabelDuringTranscription(providerID: remote.id))
    }

    @Test func explicitNoneAndDisabledLabelingSurviveRepeatedOpenAndReadiness() throws {
        var settings = AppSettings()
        settings.selectProvider(nil, for: .diarization)
        settings.autoDiarizeOnPowerAdapter = false
        settings.autoDiarizeOnBattery = false
        settings.recordExplicitFeatureChoice(\.autoDiarizeOnPowerAdapter, enabled: false)
        for _ in 0..<3 {
            settings = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
            let changed = settings.assignInitiallyHealthyProvider(UUID(), capabilities: [.diarization])
            #expect(!changed)
            #expect(settings.defaultProviders.diarization == nil)
            #expect(!settings.automaticDiarizationEnabled)
        }
    }

    @Test func explicitRecordedAssociationAndProviderRemainIndependent() throws {
        var settings = AppSettings()
        let remote = ServiceProvider(kind: .runpod)
        settings.providers = [ThisMacProvider.record(), remote]
        settings.selectProvider(remote.id, for: .diarization)
        settings.recognizeSpeakers = true
        settings.autoDiarizeOnPowerAdapter = false
        settings.autoDiarizeOnBattery = false
        let reopened = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        #expect(reopened.defaultProviders.diarization == remote.id)
        #expect(reopened.recognizeSpeakers)
        #expect(!reopened.automaticDiarizationEnabled)
        let data = try JSONEncoder().encode(reopened)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["showLiveSpeakerLabels"] == nil)
        #expect(object["recognizeLiveSpeakers"] == nil)
        #expect(object["liveDiarizationProviderID"] == nil)
    }
}
