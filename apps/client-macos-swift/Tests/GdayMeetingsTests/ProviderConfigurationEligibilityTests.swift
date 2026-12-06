import Testing

@testable import GdayMeetings

struct ProviderConfigurationEligibilityTests {
    private func configured() throws -> AppSettings {
        let test = try UIPreview.testProviders(
            configuration: """
                RUNPOD_ENDPOINT_URL=https://example.invalid/v2/test
                RUNPOD_API_KEY=test-key
                FILE_DROP_URL=https://files.example.invalid
                FILE_DROP_API_KEY=test-key
                """)
        var settings = AppSettings()
        settings.connections = test.connections
        settings.providers.append(test.runpod)
        return settings
    }

    private func runpod(_ settings: AppSettings) -> ServiceProvider {
        settings.providers.first { $0.kind == .runpod }!
    }

    @Test func runpodRequiresItsConnectionFields() throws {
        var settings = try configured()
        #expect(ProviderConfigurationEligibility.canSelect(runpod(settings), for: .transcription, settings: settings))
        for endpoint in ["", "not-a-url", "https://example.invalid/v2/test/run"] {
            settings.connections[0].endpoint = endpoint
            #expect(
                !ProviderConfigurationEligibility.canSelect(runpod(settings), for: .transcription, settings: settings))
        }
        settings = try configured()
        settings.connections[0].apiKey = "  "
        #expect(!ProviderConfigurationEligibility.canSelect(runpod(settings), for: .transcription, settings: settings))
        settings = try configured()
        settings.connections[0].isEnabled = false
        #expect(!ProviderConfigurationEligibility.canSelect(runpod(settings), for: .transcription, settings: settings))
    }

    @Test func runpodRequiresConfiguredEnabledUploadConnection() throws {
        var settings = try configured()
        settings.connections[0].uploadConnectionID = nil
        #expect(!ProviderConfigurationEligibility.canSelect(runpod(settings), for: .transcription, settings: settings))
        settings = try configured()
        settings.connections[1].isEnabled = false
        #expect(!ProviderConfigurationEligibility.canSelect(runpod(settings), for: .transcription, settings: settings))
        settings = try configured()
        settings.connections[1].endpoint = ""
        #expect(!ProviderConfigurationEligibility.canSelect(runpod(settings), for: .transcription, settings: settings))
    }

    @Test func localSummarizationNeedsModelButNotAPIKey() {
        var settings = AppSettings()
        var connection = ServiceConnection(kind: .openAICompatible)
        connection.endpoint = "http://localhost:8080/v1"
        settings.connections = [connection]
        let summarization = settings.providers.first { $0.kind == .summarization }!
        #expect(!ProviderConfigurationEligibility.canSelect(summarization, for: .summarization, settings: settings))
        settings.connections[0].model = "local-model"
        #expect(ProviderConfigurationEligibility.canSelect(summarization, for: .summarization, settings: settings))
        var custom = summarization
        custom.model = "other-model"
        settings.connections[0].model = ""
        #expect(ProviderConfigurationEligibility.canSelect(custom, for: .summarization, settings: settings))
        settings.connections[0].isEnabled = false
        #expect(!ProviderConfigurationEligibility.canSelect(custom, for: .summarization, settings: settings))
    }
}
