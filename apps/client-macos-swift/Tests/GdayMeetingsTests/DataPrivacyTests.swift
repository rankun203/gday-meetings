import Foundation
import Testing

@testable import GdayMeetings

struct DataPrivacyTests {
    private func row(_ rows: [PrivacyRow], _ type: PrivacyDataType) -> PrivacyRow {
        rows.first { $0.type == type }!
    }
    private func texts(_ rows: [PrivacyRow], _ type: PrivacyDataType) -> [String] {
        row(rows, type).destinations.map(\.text)
    }
    /// An LLM connection used by the default Summarization provider.
    private func summarySettings(endpoint: String = "https://llm.example.com/v1", name: String = "Team LLM")
        -> AppSettings
    {
        var settings = AppSettings()
        var connection = ServiceConnection(kind: .openAICompatible)
        connection.name = name
        connection.endpoint = endpoint
        connection.apiKey = "synthetic"
        connection.model = "summary-model"
        settings.connections = [connection]
        settings.defaultProviders.summarization = settings.providers.first { $0.kind == .summarization }?.id
        return settings
    }
    /// RunPod with its connection and an upload connection, as the Add menu creates them.
    private func runpodSettings() -> (settings: AppSettings, runpod: ServiceProvider) {
        var settings = AppSettings()
        let filedrop = ServiceConnection.filedrop(endpoint: "https://files.example.com", apiKey: "synthetic")
        var connection = ServiceConnection(kind: .runpod)
        connection.endpoint = "https://api.runpod.ai/v2/abc"
        connection.apiKey = "synthetic"
        connection.uploadConnectionID = filedrop.id
        settings.connections = [connection, filedrop]
        var runpod = settings.newProvider(kind: .runpod)
        runpod.connectionID = connection.id
        settings.providers.append(runpod)
        settings.defaultProviders.transcription = runpod.id
        return (settings, runpod)
    }
    private func websiteSettings(capabilities: Set<ProviderCapability> = [.transcription]) -> AppSettings {
        var settings = AppSettings()
        var connection = ServiceConnection(kind: .gdayWebsite)
        connection.endpoint = "https://meet.example.com"
        settings.connections = [connection]
        var website = settings.newProvider(kind: .gdayWebsite)
        website.name = "Office Website"
        website.connectionID = connection.id
        website.enabledCapabilities = capabilities
        settings.providers.append(website)
        return settings
    }

    @Test func automaticSummariesDescribeTranscriptTriggeredTextTransfer() {
        var settings = summarySettings()
        #expect(!DataPrivacy.routes(PrivacyContext(settings: settings)).contains { $0.trigger == .afterTranscription })
        settings.autoSummarize = true
        let automatic = DataPrivacy.routes(PrivacyContext(settings: settings)).filter {
            $0.trigger == .afterTranscription && !$0.data.contains(.credentials)
        }
        #expect(automatic.count == 1)
        #expect(automatic.first?.data == [.meetingDetails, .notes, .transcripts, .peopleAndTags, .settings])
        #expect(PrivacyDestination.phrase([.afterTranscription]).contains("Automatically Summarize is on"))
        // Turning off the connection stops every summary request.
        settings.connections[0].isEnabled = false
        #expect(!DataPrivacy.routes(PrivacyContext(settings: settings)).contains { $0.trigger == .afterTranscription })
    }

    @Test func noProviderTransmissionWithoutConnections() {
        let rows = DataPrivacy.rows(PrivacyContext(settings: AppSettings()))
        #expect(rows.map(\.type) == PrivacyDataType.allCases)
        #expect(rows.allSatisfy { !$0.sendsToProvider && $0.note == nil })
        #expect(row(rows, .notes).storageStatus == "Saved in Data Folder")
        #expect(row(rows, .voiceSamples).storageStatus == "Saved in Data Folder")
        #expect(row(rows, .credentials).storageStatus == "Stored in Keychain on This Mac")
        #expect(row(rows, .logs).storageStatus == "Saved on This Mac")
    }

    @Test func runpodSendsAudioThroughFiledrop() {
        var (settings, _) = runpodSettings()
        var rows = DataPrivacy.rows(PrivacyContext(settings: settings))
        #expect(
            texts(rows, .audio) == [
                "Sent to Filedrop (files.example.com) when you transcribe a meeting",
                "Sent to RunPod Transcription (api.runpod.ai) when you transcribe a meeting",
            ])
        #expect(row(rows, .audio).note?.contains("Filedrop link") == true)
        #expect(
            texts(rows, .meetingDetails) == [
                "Sent to RunPod Transcription (api.runpod.ai) when you transcribe a meeting"
            ])
        #expect(row(rows, .meetingDetails).note == "RunPod receives only the meeting language.")
        for type in [PrivacyDataType.notes, .transcripts, .summaries, .todos, .peopleAndTags, .settings, .logs] {
            #expect(!row(rows, type).sendsToProvider)
        }
        #expect(
            texts(rows, .credentials) == [
                // RunPod languages are built in, so Load Languages sends nothing to RunPod.
                "Sent to RunPod (api.runpod.ai) to authenticate when you transcribe a meeting or open it in Service Providers",
                "Sent to Filedrop (files.example.com) to authenticate when you transcribe a meeting or open it in Service Providers",
            ])

        settings.autoTranscribe = true
        rows = DataPrivacy.rows(PrivacyContext(settings: settings))
        #expect(
            texts(rows, .audio).last
                == "Sent to RunPod Transcription (api.runpod.ai) after recording when automatic transcription applies and when you transcribe a meeting"
        )
    }

    @Test func manualProvidersAreDisclosedButOnlyDefaultRunsAutomatically() {
        var (settings, runpod) = runpodSettings()
        var alternate = settings.newProvider(kind: .runpod)
        alternate.name = "Other RunPod"
        alternate.connectionID = runpod.connectionID
        settings.providers.append(alternate)
        settings.autoTranscribe = true
        let routes = DataPrivacy.routes(PrivacyContext(settings: settings))
        #expect(routes.contains { $0.trigger == .transcribe && $0.receivers.contains { $0.id == alternate.id } })
        #expect(!routes.contains { $0.trigger == .afterRecording && $0.receivers.contains { $0.id == alternate.id } })
        #expect(routes.contains { $0.trigger == .afterRecording && $0.receivers.contains { $0.id == runpod.id } })
        let audio = row(DataPrivacy.rows(PrivacyContext(settings: settings)), .audio)
        let filedrop = settings.connections[1].id
        #expect(audio.destinations.filter { $0.id == filedrop }.count == 1)
    }

    @Test func runpodWithoutUsableUploadConnectionSendsNoAudio() {
        var (settings, _) = runpodSettings()
        settings.connections[1].isEnabled = false
        #expect(!row(DataPrivacy.rows(PrivacyContext(settings: settings)), .audio).sendsToProvider)
        settings.connections[1].isEnabled = true
        settings.connections[0].uploadConnectionID = nil
        #expect(!row(DataPrivacy.rows(PrivacyContext(settings: settings)), .audio).sendsToProvider)
    }

    @Test func pendingAttemptKeepsItsOriginalProvider() {
        var (settings, runpod) = runpodSettings()
        settings.defaultProviders.transcription = nil
        let context = PrivacyContext(
            settings: settings,
            pendingTranscriptions: [.init(providerID: runpod.id, uploadProviderID: settings.connections[1].id)])
        #expect(
            row(DataPrivacy.rows(context), .audio).destinations.map(\.provider) == ["Filedrop", "RunPod Transcription"])
    }

    @Test func websiteNeedsSignInAndListsEachAction() {
        var settings = websiteSettings()
        settings.defaultProviders.transcription = settings.providers.last?.id
        #expect(DataPrivacy.rows(PrivacyContext(settings: settings)).allSatisfy { !$0.sendsToProvider })

        let rows = DataPrivacy.rows(
            PrivacyContext(settings: settings, signedInWebsiteOrigin: "https://meet.example.com"))
        let name = "Office Website"
        #expect(
            texts(rows, .audio) == [
                "Sent to \(name) (meet.example.com) when you transcribe a meeting or choose Archive to Server"
            ])
        #expect(texts(rows, .todos) == ["Sent to \(name) (meet.example.com) when you choose Archive to Server"])
        #expect(texts(rows, .peopleAndTags) == texts(rows, .todos))
        #expect(
            texts(rows, .credentials) == [
                "Sent to Gday Meetings Website (meet.example.com) to authenticate when you transcribe a meeting, choose Archive to Server, open it in Service Providers, or choose Load Languages"
            ])
        #expect(!row(rows, .settings).sendsToProvider)
    }

    @Test func summariesSendMeetingTextButNotToDos() {
        var settings = summarySettings(endpoint: "http://localhost:11434/v1")
        settings.connections[0].apiKey = ""
        let smart = settings.providers.firstIndex { $0.kind == .smartSearch }!
        settings.providers[smart].isEnabled = false
        let rows = DataPrivacy.rows(PrivacyContext(settings: settings))
        let expected = "Sent to Summarization (Team LLM) (localhost:11434) when you generate a summary"
        for type in [PrivacyDataType.meetingDetails, .notes, .transcripts, .peopleAndTags, .settings] {
            #expect(texts(rows, type) == [expected])
        }
        #expect(row(rows, .settings).note == "Only the Summary Prompt is sent.")
        for type in [PrivacyDataType.audio, .summaries, .todos, .credentials, .logs] {
            #expect(!row(rows, type).sendsToProvider)
        }

        settings.connections[0].model = ""
        #expect(!row(DataPrivacy.rows(PrivacyContext(settings: settings)), .notes).sendsToProvider)
    }

    @Test func smartSearchSendsPassagesWhenItsConnectionHasAModel() {
        var settings = summarySettings()
        settings.defaultProviders.summarization = nil
        let rows = DataPrivacy.rows(PrivacyContext(settings: settings))
        let expected = "Sent to Smart Search (Team LLM) (llm.example.com) when you search with Smart Search"
        for type in [PrivacyDataType.meetingDetails, .notes, .transcripts, .summaries, .peopleAndTags] {
            #expect(texts(rows, type) == [expected])
        }
        #expect(!row(rows, .todos).sendsToProvider)
        let index = settings.providers.firstIndex { $0.kind == .smartSearch }!
        settings.providers[index].isEnabled = false
        #expect(!row(DataPrivacy.rows(PrivacyContext(settings: settings)), .summaries).sendsToProvider)
    }

    @Test func serverArchiveDoesNotNeedACapability() {
        var settings = websiteSettings(capabilities: [])
        let context = PrivacyContext(settings: settings, signedInWebsiteOrigin: "https://meet.example.com")
        let rows = DataPrivacy.rows(context)
        let archive =
            "Sent to Office Website (meet.example.com) when you choose Archive to Server"
        for type in [
            PrivacyDataType.audio, .meetingDetails, .notes, .transcripts, .summaries, .todos, .peopleAndTags,
        ] {
            #expect(texts(rows, type) == [archive])
        }
        #expect(!row(rows, .settings).sendsToProvider)
        #expect(!row(rows, .logs).sendsToProvider)

        settings.connections[0].isEnabled = false
        let disabled = DataPrivacy.rows(
            PrivacyContext(settings: settings, signedInWebsiteOrigin: "https://meet.example.com"))
        #expect(!row(disabled, .notes).sendsToProvider)
    }

    @Test func disabledConnectionsSendCredentialsOnlyWhileEditingModels() {
        var (settings, _) = runpodSettings()
        settings.connections[0].isEnabled = false
        settings.connections[1].isEnabled = false
        var llm = ServiceConnection(kind: .openAICompatible)
        llm.name = "OpenRouter"
        llm.endpoint = "https://openrouter.ai/api/v1"
        llm.apiKey = "synthetic"
        llm.model = "openai/gpt-4o"
        settings.connections.append(llm)
        settings.defaultProviders.summarization = settings.providers.first { $0.kind == .summarization }?.id
        // Smart Search sends nothing in this test; turn it off to keep the expectation focused.
        let smart = settings.providers.firstIndex { $0.kind == .smartSearch }!
        settings.providers[smart].isEnabled = false
        #expect(
            texts(DataPrivacy.rows(PrivacyContext(settings: settings)), .credentials) == [
                "Sent to OpenRouter (openrouter.ai) to authenticate when you generate a summary or open it in Service Providers"
            ])
        settings.connections[2].isEnabled = false
        #expect(
            texts(DataPrivacy.rows(PrivacyContext(settings: settings)), .credentials) == [
                "Sent to OpenRouter (openrouter.ai) to authenticate when you edit it in Service Providers"
            ])
    }

    @Test func pendingAttemptsExcludeSubmittedJobs() {
        let provider = ServiceProvider(kind: .runpod)
        var unsent = Meeting()
        unsent.transcriptionAttempt = ProviderTranscriptionAttempt(provider: provider, meeting: unsent)
        var submitted = Meeting()
        submitted.transcriptionAttempt = ProviderTranscriptionAttempt(provider: provider, meeting: submitted)
        submitted.transcriptionAttempt?.taskID = "job"
        #expect(PrivacyContext.pending(in: [unsent, submitted, Meeting()]).count == 1)
    }

    @Test func triggerPhrasesJoinActions() {
        #expect(PrivacyDestination.phrase([.transcribe]) == "when you transcribe a meeting")
        #expect(
            PrivacyDestination.phrase([.afterRecording, .transcribe, .summarize, .archive])
                == "after recording when automatic transcription applies and when you transcribe a meeting, generate a summary, or choose Archive to Server"
        )
    }

    @Test func syntheticPreviewProvidersUseUnresolvableHosts() {
        let settings = UIPreview.syntheticProviderSettings(AppSettings())
        #expect(settings.connections.allSatisfy { DataPrivacy.host($0.endpoint).hasSuffix(".invalid") })
        let rows = DataPrivacy.rows(PrivacyContext(settings: settings))
        #expect(row(rows, .audio).destinations.count == 2)
        #expect(row(rows, .notes).sendsToProvider)
    }
}
