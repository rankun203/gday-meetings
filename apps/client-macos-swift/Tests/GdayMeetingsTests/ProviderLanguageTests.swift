import Foundation
import Testing

@testable import GdayMeetings

func syntheticLanguageResult(languages: [ProviderLanguage], source: String) -> ProviderResult<ProviderLanguageCatalog> {
    let now = Date()
    return ProviderResult(
        value: ProviderLanguageCatalog(languages: languages, source: source),
        dataFlow: DataFlow(
            location: .remote, targetID: UUID(), targetName: source, domain: "example.test", requestBytes: 0,
            responseBytes: 32,
            startedAt: now, endedAt: now, bodies: ["language discovery"], purpose: "Load languages"))
}

@MainActor struct ProviderLanguageTests {
    private func makeStore() -> MeetingStore {
        MeetingStore(dataDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    }
    /// Discovery tests use the website, the only provider whose list is loaded.
    private func provider(_ name: String, kind: ServiceProviderKind = .gdayWebsite) -> ServiceProvider {
        var provider = ServiceProvider(kind: kind)
        provider.name = name
        provider.endpoint = "https://example.test/\(name)"
        provider.enabledCapabilities = [.transcription]
        return provider
    }
    /// Adds the provider with its own connection and returns it as transcription receives it.
    private func install(_ provider: ServiceProvider, in store: MeetingStore) -> ServiceProvider {
        let stored = store.settings.addConnected(provider)
        return store.settings.resolved(stored)
    }
    /// Changes the connection a provider uses and returns the provider as it now resolves.
    private func changeConnection(
        of provider: ServiceProvider, in store: MeetingStore, _ change: (inout ServiceConnection) -> Void
    ) -> ServiceProvider {
        let id = store.settings.provider(provider.id)!.connectionID
        let index = store.settings.connections.firstIndex { $0.id == id }!
        change(&store.settings.connections[index])
        return store.settings.resolvedProvider(provider.id)!
    }

    @Test func listsAreProviderOwnedAndCacheTracksConfiguration() async throws {
        let store = makeStore()
        let first = install(provider("First"), in: store)
        let second = install(provider("Second"), in: store)
        var calls = 0
        store.providerLanguageLoader = { selected in
            calls += 1
            let code = selected.id == first.id ? "ja" : "zh"
            return syntheticLanguageResult(languages: [.init(code: code, name: code)], source: selected.name)
        }
        await store.refreshProviderLanguages(providerID: first.id)
        await store.refreshProviderLanguages(providerID: second.id)
        guard case .loaded(let firstList, _) = store.languageState(for: first.id),
            case .loaded(let secondList, _) = store.languageState(for: second.id)
        else {
            Issue.record("Expected provider language lists")
            return
        }
        #expect(firstList.languages.map(\.code) == ["ja"])
        #expect(secondList.languages.map(\.code) == ["zh"])
        // Load Languages is explicit, so it always asks the provider again.
        await store.refreshProviderLanguages(providerID: first.id)
        #expect(calls == 3)
        // A new key reaches the same worker, so the saved list still applies.
        _ = changeConnection(of: first, in: store) { $0.apiKey = "new-key" }
        guard case .loaded = store.languageState(for: first.id) else {
            Issue.record("A changed key must keep the saved list")
            return
        }
        _ = changeConnection(of: first, in: store) { $0.endpoint += "/changed" }
        #expect(store.languageState(for: first.id) == .idle)
        #expect(calls == 3)
    }

    @Test func readingLanguagesNeverContactsTheProvider() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = MeetingStore(dataDirectory: directory)
        let selected = install(provider("Website"), in: first)
        let meetingID = await first.createMeeting(title: "Synthetic meeting")
        let eventsBefore = try DataEventJournal.read(directory: first.directory(for: meetingID))
        var jobs = 0
        first.providerLanguageLoader = { _ in
            jobs += 1
            return syntheticLanguageResult(languages: [.init(code: "en", name: "English")], source: "Worker")
        }
        // Without a saved list, reading provider support must not send a request.
        #expect(first.languageState(for: selected.id) == .idle)
        #expect(jobs == 0)
        await first.refreshProviderLanguages(providerID: selected.id)
        #expect(jobs == 1)
        // Discovery sends no meeting content, so its receipt must not enter a
        // meeting's data-flow history or be mistaken for a meeting transfer.
        #expect(try DataEventJournal.read(directory: first.directory(for: meetingID)) == eventsBefore)

        // A later launch reads the saved list; validation sends no request.
        let second = MeetingStore(dataDirectory: directory)
        second.settings.connections = first.settings.connections
        second.settings.providers = first.settings.providers
        second.providerLanguageLoader = { _ in
            Issue.record("A saved list must not be loaded again")
            throw ServiceError("Unexpected request")
        }
        guard case .loaded(let catalog, _) = second.languageState(for: selected.id) else {
            Issue.record("Expected the saved list")
            return
        }
        #expect(catalog.languages.map(\.code) == ["en"])
        try await second.validateTranscriptionLanguage("en", for: selected)
    }

    @Test func runpodUsesTheBuiltInWorkerList() throws {
        let catalog = try #require(ProviderLanguageService.builtInCatalog(for: provider("RunPod", kind: .runpod)))
        let names = Dictionary(uniqueKeysWithValues: catalog.languages.map { ($0.code, $0.name) })
        #expect(names["zh-cn"] == "Chinese (Simplified)")
        #expect(names["zh-tw"] == "Chinese (Traditional)")
        // The offered subset keeps its display order; it must also pass the discovery schema checks.
        #expect(
            catalog.languages.map(\.code) == ["en", "zh-cn", "zh-tw", "ja", "ko", "es", "fr", "de", "pt", "ru", "ar"])
        let entries = catalog.languages.map { ["code": $0.code, "name": $0.name] }
        #expect(try ProviderLanguageService.parseLanguages(entries, source: "RunPod") == catalog)
        #expect(ProviderLanguageService.builtInCatalog(for: provider("Website")) == nil)
    }

    @Test func runpodNeverLoadsLanguages() async throws {
        let store = makeStore()
        var selected = provider("RunPod", kind: .runpod)
        store.settings.providers = [ThisMacProvider.record(), selected]
        store.providerLanguageLoader = { _ in
            Issue.record("RunPod languages must never be loaded")
            throw ServiceError("Unexpected request")
        }
        // Provider support is available immediately, even before a key is entered.
        guard case .builtIn(let catalog) = store.languageState(for: selected.id) else {
            Issue.record("Expected the built-in RunPod list")
            return
        }
        #expect(catalog.languages.contains { $0.code == "zh-tw" })
        await store.refreshProviderLanguages(providerID: selected.id)
        try await store.validateTranscriptionLanguage("zh-cn", for: selected)
        await #expect(throws: (any Error).self) { try await ProviderLanguageService.catalog(for: selected) }
        // The list does not depend on the endpoint or model.
        selected.endpoint += "/changed"
        selected.model = "other"
        store.settings.providers[1] = selected
        #expect(store.languageState(for: selected.id) == .builtIn(catalog))
        #expect(store.providerLanguageStates.isEmpty)
        #expect(store.providerLanguageCache.entries.isEmpty)
    }

    @Test func runpodRejectsUnlistedLanguageBeforeUpload() async throws {
        let store = makeStore()
        let selected = provider("RunPod", kind: .runpod)
        store.settings.providers = [ThisMacProvider.record(), selected]
        let id = await store.createMeeting(title: "Welsh meeting", language: "cy")
        do {
            try await store.transcribeWithProvider(id: id, provider: selected)
            Issue.record("An unlisted language must stop transcription")
        }
        catch {
            #expect(
                error.localizedDescription
                    .contains("does not support"))
        }
        #expect(store.meetings.first?.transcriptionAttempt == nil)
    }

    @Test func transcribeLoadsLanguagesOnceWhenNoneAreSaved() async throws {
        let store = makeStore()
        let selected = install(provider("Worker"), in: store)
        var calls = 0
        store.providerLanguageLoader = { _ in
            calls += 1
            return syntheticLanguageResult(languages: [.init(code: "en", name: "English")], source: "Worker")
        }
        try await store.validateTranscriptionLanguage("en", for: selected)
        try await store.validateTranscriptionLanguage("en", for: selected)
        #expect(calls == 1)
    }

    @Test func unsupportedLanguageStopsBeforeAudioOrJobSubmission() async throws {
        let store = makeStore()
        let selected = install(provider("Japanese"), in: store)
        store.providerLanguageLoader = { _ in
            syntheticLanguageResult(languages: [.init(code: "ja", name: "Japanese")], source: "Worker")
        }
        let id = await store.createMeeting(title: "English meeting", language: "en")
        do {
            try await store.transcribeWithProvider(id: id, provider: selected)
            Issue.record("Unsupported language must stop transcription")
        }
        catch {
            #expect(error.localizedDescription.contains("does not support"))
        }
        #expect(store.meetings.first?.transcriptionAttempt == nil)
    }

    @Test func unavailableIsNotAnUnsupportedLanguageAndCanRetry() async {
        let store = makeStore()
        let selected = install(provider("Unavailable"), in: store)
        var calls = 0
        store.providerLanguageLoader = { _ in
            calls += 1
            throw ServiceError("Worker unavailable")
        }
        await store.refreshProviderLanguages(providerID: selected.id)
        #expect(store.languageState(for: selected.id) == .failed("Worker unavailable"))
        await store.refreshProviderLanguages(providerID: selected.id)
        #expect(calls == 2)
    }

    @Test func savedResultDoesNotRequireLanguageDiscovery() async throws {
        let store = makeStore()
        let selected = install(provider("Offline"), in: store)
        store.providerLanguageLoader = { _ in
            Issue.record("A saved result must not discover languages")
            throw ServiceError("Offline")
        }
        let id = await store.createMeeting(title: "Saved result")
        var meeting = try #require(store.meetings.first)
        meeting.transcriptionAttempt = ProviderTranscriptionAttempt(provider: selected, meeting: meeting)
        meeting.transcriptionAttempt?.result = [TranscriptSegment(text: "Saved")]
        await store.updateMeeting(meeting)
        try await store.transcribeWithProvider(id: id, provider: selected)
        #expect(store.meetings.first?.transcript.first?.text == "Saved")
    }

    @Test func pendingJobPollDoesNotRequireLanguageDiscovery() async throws {
        let store = makeStore()
        let selected = provider("Pending", kind: .runpod)
        store.settings.providers = [ThisMacProvider.record(), selected]
        store.providerLanguageLoader = { _ in
            Issue.record("An existing task must not discover languages")
            throw ServiceError("Unavailable")
        }
        let id = await store.createMeeting(title: "Pending task")
        var meeting = try #require(store.meetings.first)
        meeting.transcriptionAttempt = ProviderTranscriptionAttempt(provider: selected, meeting: meeting)
        meeting.transcriptionAttempt?.taskID = "existing-job"
        await store.updateMeeting(meeting)
        do {
            try await store.transcribeWithProvider(id: id, provider: selected)
            Issue.record("Missing poll credentials should fail")
        }
        catch {
            #expect(error.localizedDescription.contains("API key is missing"))
        }
    }

    @Test func inFlightDiscoveryRejectsChangedProviderForEveryCaller() async throws {
        let store = makeStore()
        let selected = install(provider("Changing"), in: store)
        var continuation: CheckedContinuation<ProviderResult<ProviderLanguageCatalog>, Error>?
        store.providerLanguageLoader = { _ in
            try await withCheckedThrowingContinuation { continuation = $0 }
        }
        let original = selected
        let first = Task { try await store.validateTranscriptionLanguage("en", for: original) }
        for _ in 0..<100 where continuation == nil { await Task.yield() }
        let pending = try #require(continuation)
        let second = Task { try await store.validateTranscriptionLanguage("en", for: original) }
        await Task.yield()
        _ = changeConnection(of: selected, in: store) { $0.endpoint += "/changed" }
        pending.resume(
            returning: syntheticLanguageResult(languages: [.init(code: "en", name: "English")], source: "Old"))
        for task in [first, second] {
            do {
                try await task.value
                Issue.record("Changed provider should reject the old catalog")
            }
            catch { #expect(error.localizedDescription.contains("settings changed")) }
        }
        #expect(store.languageState(for: selected.id) == .idle)
    }

    @Test func discoveredListsAreValidated() throws {
        let entries = [["code": "cy", "name": "Welsh"]]
        #expect(try ProviderLanguageService.parseLanguages(entries, source: "Website").languages.map(\.code) == ["cy"])
        #expect(throws: (any Error).self) { try ProviderLanguageService.parseLanguages(nil, source: "Old website") }
        #expect(throws: (any Error).self) { try ProviderLanguageService.parseLanguages([], source: "Unavailable") }
        #expect(throws: (any Error).self) {
            try ProviderLanguageService.parseLanguages([["code": "auto", "name": "Automatic"]], source: "Worker")
        }
    }
}
