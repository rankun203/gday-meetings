import Foundation
import Testing

@testable import GdayMeetings

@MainActor struct ProviderModelTests {
    private func llm(endpoint: String = "https://openrouter.ai/api/v1", key: String = "synthetic") -> ServiceConnection
    {
        var connection = ServiceConnection(kind: .openAICompatible)
        connection.endpoint = endpoint
        connection.apiKey = key
        return connection
    }

    @Test func parsesIDsAndOptionalNamesAndSkipsMalformedEntries() throws {
        let response: [String: Any] = [
            "data": [
                ["id": "openai/gpt-4o", "name": "OpenAI: GPT-4o"],
                ["id": "anthropic/claude-sonnet"],
                ["id": "openai/gpt-4o", "name": "Duplicate"],
                ["id": ""], ["id": " padded "], ["name": "No ID"], ["id": "same", "name": "same"],
            ]
        ]
        let models = try ProviderModelList.parse(response)
        #expect(models.map(\.id) == ["anthropic/claude-sonnet", "openai/gpt-4o", "same"])
        #expect(models.first { $0.id == "openai/gpt-4o" }?.name == "OpenAI: GPT-4o")
        #expect(models.first { $0.id == "same" }?.name == nil)
        #expect(throws: (any Error).self) { try ProviderModelList.parse([:]) }
        #expect(throws: (any Error).self) { try ProviderModelList.parse(["data": [["id": ""]]]) }
    }

    @Test func requestSendsOnlyTheKeyToTheModelsPath() throws {
        let connection = llm()
        let request = try ProviderModelList.request(endpoint: connection.endpoint, apiKey: connection.apiKey)
        #expect(request.url?.absoluteString == "https://openrouter.ai/api/v1/models")
        #expect(request.httpMethod == "GET")
        #expect(request.httpBody == nil)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic")
    }

    @Test func filterMatchesIDOrNameAndShowsAllForAnExactChoice() {
        let models = [
            ProviderModel(id: "openai/gpt-4o", name: "OpenAI: GPT-4o"),
            ProviderModel(id: "anthropic/claude-sonnet", name: "Anthropic: Claude Sonnet"),
        ]
        #expect(ProviderModelList.filter(models, query: "").count == 2)
        #expect(ProviderModelList.filter(models, query: "GPT").map(\.id) == ["openai/gpt-4o"])
        #expect(ProviderModelList.filter(models, query: "anthropic: claude").map(\.id) == ["anthropic/claude-sonnet"])
        #expect(ProviderModelList.filter(models, query: "openai/gpt-4o").count == 2)
        #expect(ProviderModelList.filter(models, query: "missing").isEmpty)
    }

    @Test func listingPolicyNeverContactsDisabledConnectionsOnOpen() {
        let saved = (endpoint: "https://openrouter.ai/api/v1", apiKey: "synthetic")
        #expect(ProviderModelListPolicy.plan(draft: saved, saved: saved, enabled: true) == .immediate)
        #expect(ProviderModelListPolicy.plan(draft: saved, saved: saved, enabled: false) == .none)
        // Editing the endpoint or key lists models after typing pauses.
        let edited = (endpoint: saved.endpoint, apiKey: "typed")
        #expect(ProviderModelListPolicy.plan(draft: edited, saved: saved, enabled: false) == .debounced)
        #expect(ProviderModelListPolicy.plan(draft: saved, saved: nil, enabled: false) == .debounced)
        // Incomplete or invalid fields send nothing.
        #expect(ProviderModelListPolicy.plan(draft: (saved.endpoint, " "), saved: nil, enabled: true) == .none)
        #expect(
            ProviderModelListPolicy.plan(draft: ("http://example.com/v1", "synthetic"), saved: nil, enabled: true)
                == .none)
    }

    @Test func modelListsStayInMemoryPerConnectionAndEndpoint() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let connection = llm()
        let models = [ProviderModel(id: "openai/gpt-4o", name: nil)]
        let cache = ProviderMetadataCache<[ProviderModel]>(directory: directory)
        let fingerprint = ProviderModelList.fingerprint(endpoint: connection.endpoint)
        cache.store(
            .init(providerID: connection.id, fingerprint: fingerprint, value: models, fetchedAt: Date()),
            keeping: [connection.id])
        #expect(cache.entry(providerID: connection.id, fingerprint: fingerprint)?.value == models)
        #expect(
            cache.entry(
                providerID: connection.id,
                fingerprint: ProviderModelList.fingerprint(endpoint: "https://other.example/v1"))
                == nil)
        // Connections own no folders, so nothing is written to the library.
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test func disabledConnectionsAreNeverChecked() async {
        // `.invalid` never resolves; the guard must reject before any request.
        for kind in ConnectionKind.allCases {
            var connection = ServiceConnection(kind: kind)
            connection.endpoint = "https://provider.invalid/v1"
            connection.apiKey = "synthetic"
            connection.isEnabled = false
            do {
                _ = try await ProviderConnectionChecker.check(connection)
                Issue.record("A disabled connection must not be checked")
            }
            catch {
                #expect(error.localizedDescription.contains("Enable this connection"))
            }
        }
    }

    @Test func languageCachesPersistPerProviderKeyAndIgnoreRootCache() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        let removed = UUID()
        let keys = [id: "runpod", removed: "runpod-2"]
        let languages = ProviderMetadataCache<[String]>(
            directory: directory, file: { .providerLanguages(providerKey: $0) }, providerKeys: { keys })
        let entry = ProviderMetadataCache<[String]>.Entry(
            providerID: id, fingerprint: "languages", value: ["en"], fetchedAt: Date())
        try JSONEncoder().encode(entry).write(to: directory.appendingPathComponent("languages.json"))
        #expect(languages.entry(providerID: id, fingerprint: "languages") == nil)
        languages.store(
            .init(providerID: removed, fingerprint: "old", value: ["fr"], fetchedAt: Date()), keeping: [id, removed])
        languages.store(entry, keeping: [id])
        let reopened = ProviderMetadataCache<[String]>(
            directory: directory, file: { .providerLanguages(providerKey: $0) }, providerKeys: { keys })
        #expect(reopened.entry(providerID: id, fingerprint: "languages")?.value == ["en"])
        #expect(reopened.entry(providerID: removed, fingerprint: "old") == nil)
        #expect(
            FileManager.default.fileExists(
                atPath: directory.appendingPathComponent("providers/runpod/languages.json").path))
    }
}

@MainActor @Test func readOnlyLibraryGainsNoCacheFile() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let id = UUID()
    let cache = ProviderMetadataCache<[String]>(
        directory: directory, file: { .providerLanguages(providerKey: $0) }, providerKeys: { [id: "runpod"] },
        canWrite: { false })
    cache.store(.init(providerID: id, fingerprint: "f", value: [], fetchedAt: Date()), keeping: [id])
    #expect(cache.entry(providerID: id, fingerprint: "f") != nil)
    #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("providers").path))
}
