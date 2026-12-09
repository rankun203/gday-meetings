import Foundation
import Testing

@testable import GdayMeetings

/// Counts price list downloads and serves a synthetic list, or fails.
private final class PriceLoads: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var fails = false
    var loads: Int { lock.withLock { count } }

    func load() throws -> Data {
        lock.withLock { count += 1 }
        if lock.withLock({ fails }) { throw URLError(.notConnectedToInternet) }
        return Data(ModelPriceTests.sample.utf8)
    }
}

@MainActor struct ModelPriceTests {
    /// A synthetic excerpt in LiteLLM's format, with entries the parser must skip.
    nonisolated static let sample = #"""
        {
          "sample_spec": {"input_cost_per_token": 0, "output_cost_per_token": 0},
          "gpt-6-luna": {"litellm_provider": "openai", "input_cost_per_token": 1.25e-06,
            "output_cost_per_token": 1e-05, "cache_read_input_token_cost": 1.25e-07},
          "gpt-6-sol": {"litellm_provider": "openai", "input_cost_per_token": 2.5e-06, "output_cost_per_token": 1.5e-05,
            "supports_vision": true},
          "gpt-6-luna-mini": {"litellm_provider": "azure", "input_cost_per_token": 1e-07, "output_cost_per_token": 1e-06},
          "claude-sample": {"litellm_provider": "anthropic", "input_cost_per_token": 3e-06, "output_cost_per_token": 1.5e-05},
          "openrouter/sample/router-model": {"litellm_provider": "openrouter", "input_cost_per_token": 5e-07, "output_cost_per_token": 1e-06},
          "openrouter/~sample/alias-latest": {"litellm_provider": "openrouter", "input_cost_per_token": 4e-07, "output_cost_per_token": 8e-07},
          "image-model": {"litellm_provider": "openai", "output_cost_per_image": 0.04},
          "flag-model": {"litellm_provider": "openai", "input_cost_per_token": true, "output_cost_per_token": 1e-06},
          "negative-model": {"litellm_provider": "openai", "input_cost_per_token": -1, "output_cost_per_token": 1e-06},
          "no-provider": {"input_cost_per_token": 1e-06, "output_cost_per_token": 1e-06}
        }
        """#
    nonisolated static let openAI = "https://api.openai.com/v1"
    nonisolated static let openRouter = "https://openrouter.ai/api/v1"
    nonisolated static let retrieved = Date(timeIntervalSince1970: 1_796_688_000)

    private func table() throws -> ModelPriceList.Table { try ModelPriceList.parse(Data(Self.sample.utf8)) }

    private func store(endpoint: String = openAI, model: String = "gpt-6-luna") throws -> (
        MeetingStore, ServiceConnection
    ) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = MeetingStore(dataDirectory: root)
        var connection = ServiceConnection(kind: .openAICompatible)
        connection.endpoint = endpoint
        connection.apiKey = "synthetic"
        connection.model = model
        store.settings.connections = [connection]
        return (store, connection)
    }

    private static func listed(_ ids: [String]) -> [ProviderModel] { ids.map { ProviderModel(id: $0, name: nil) } }

    // MARK: Parsing and matching

    @Test func parsesTokenPricesAndSkipsOtherEntries() throws {
        let table = try table()
        #expect(table["gpt-6-luna"] == .init(input: 1.25e-6, cachedInput: 1.25e-7, output: 1e-5, provider: "openai"))
        #expect(table["gpt-6-sol"]?.cachedInput == nil)
        for skipped in ["sample_spec", "image-model", "flag-model", "negative-model", "no-provider"] {
            #expect(table[skipped] == nil, "\(skipped)")
        }
        #expect(throws: (any Error).self) { try ModelPriceList.parse(Data("[]".utf8)) }
    }

    @Test func matchesExactNamesOnKnownEndpointsOnly() throws {
        let table = try table()
        func match(_ model: String, _ endpoint: String) -> Double? {
            ModelPriceList.match(model: model, endpoint: endpoint, in: table)?.input
        }
        // OpenAI: bare IDs whose LiteLLM provider is OpenAI.
        #expect(match("gpt-6-luna", Self.openAI) == 1.25e-6)
        #expect(match("gpt-6-luna-mini", Self.openAI) == nil)  // listed under another provider
        #expect(match("openai/gpt-6-luna", Self.openAI) == nil)
        // OpenRouter: its own entries, then the vendor's entry for vendor/name and ~vendor/name.
        #expect(match("sample/router-model", Self.openRouter) == 5e-7)
        #expect(match("~sample/alias-latest", Self.openRouter) == 4e-7)
        #expect(match("openai/gpt-6-luna", Self.openRouter) == 1.25e-6)
        #expect(match("~openai/gpt-6-sol", Self.openRouter) == 2.5e-6)
        #expect(match("anthropic/claude-sample", Self.openRouter) == 3e-6)
        // Never a similar name, another vendor's entry, or a bare ID on OpenRouter.
        #expect(match("openai/gpt-6-luna-0601", Self.openRouter) == nil)
        #expect(match("openai/gpt-6-luna:free", Self.openRouter) == nil)
        #expect(match("azure/gpt-6-luna-mini", Self.openRouter) == azureMatch(table))
        #expect(match("google/claude-sample", Self.openRouter) == nil)
        #expect(match("gpt-6-luna", Self.openRouter) == nil)
        #expect(match("openai/", Self.openRouter) == nil)
        // Other endpoints may charge their own rates.
        #expect(match("gpt-6-luna", "https://gateway.example.com/v1") == nil)
        #expect(match("openai/gpt-6-luna", "https://gateway.example.com/v1") == nil)
    }

    /// `azure/<name>` names the Azure entry exactly, so it matches by the same rule.
    private func azureMatch(_ table: ModelPriceList.Table) -> Double? { table["gpt-6-luna-mini"]?.input }

    @Test func pricingListedModelsReplacesOrKeepsPrices() throws {
        let snapshot = ModelPriceList.Snapshot(table: try table(), retrievedAt: Self.retrieved)
        let old = ModelPrice(input: 9e-6, cachedInput: nil, output: 9e-6, retrievedAt: .distantPast)
        let models = Self.listed(["gpt-6-luna", "unknown-model"])
        let priced = ModelPriceList.priced(models, endpoint: Self.openAI, snapshot: snapshot) { _ in (old, nil, false) }
        #expect(
            priced[0].price
                == ModelPrice(input: 1.25e-6, cachedInput: 1.25e-7, output: 1e-5, retrievedAt: Self.retrieved))
        // A retrieved list without the model clears it, and says it checked.
        #expect(priced[1].price == nil)
        #expect(priced.allSatisfy { $0.priceChecked })
        // Without a list, each model keeps what was known, checked or not.
        let kept = ModelPriceList.priced(models, endpoint: Self.openAI, snapshot: nil) {
            $0 == "gpt-6-luna" ? (old, true, true) : (nil, nil, false)
        }
        #expect(kept.map(\.price) == [old, nil])
        #expect(kept.map(\.priceChecked) == [true, false])
    }

    // MARK: Retrieval and storage

    @Test func retrievalStoresPricesForListedModelsAndRecordsOnlyUsedOnes() async throws {
        let (store, connection) = try store()
        let loads = PriceLoads()
        store.modelPriceSource = ModelPriceSource { try loads.load() }
        let models = try await store.retrieveModelList(
            targetID: connection.id, name: "Sample", endpoint: Self.openAI, apiKey: "synthetic", listID: connection.id,
            fetch: { Self.listed(["gpt-6-luna", "gpt-6-sol", "unpriced-model"]) })
        #expect(models.compactMap(\.price).count == 2)
        let cached = store.providerModelCache.entry(
            providerID: connection.id, fingerprint: ProviderModelList.fingerprint(endpoint: Self.openAI))
        #expect(cached?.value == models)
        // Settings keep the price of the connection's model only.
        let saved = try #require(store.settings.connection(connection.id))
        #expect(saved.price(endpoint: Self.openAI, model: "gpt-6-luna")?.input == 1.25e-6)
        #expect(saved.modelFacts.count == 1)
        #expect(loads.loads == 1)
        // A second retrieval within the hour reuses the list.
        _ = try await store.retrieveModelList(
            targetID: connection.id, name: "Sample", endpoint: Self.openAI, apiKey: "synthetic", listID: connection.id,
            fetch: { Self.listed(["gpt-6-luna"]) })
        #expect(loads.loads == 1)
    }

    @Test func failedPriceRetrievalKeepsKnownPrices() async throws {
        let (store, connection) = try store()
        let loads = PriceLoads()
        store.modelPriceSource = ModelPriceSource { try loads.load() }
        let list: () async throws -> [ProviderModel] = { Self.listed(["gpt-6-luna", "gpt-6-sol"]) }
        _ = try await store.retrieveModelList(
            targetID: connection.id, name: "Sample", endpoint: Self.openAI, apiKey: "synthetic", listID: connection.id,
            fetch: list)
        let price = store.settings.connection(connection.id)?.price(endpoint: Self.openAI, model: "gpt-6-luna")
        #expect(price != nil)
        // A fresh source that fails, as after relaunch with no network.
        loads.fails = true
        store.modelPriceSource = ModelPriceSource { try loads.load() }
        store.providerModelCache = ProviderMetadataCache<[ProviderModel]>(directory: store.dataDirectory)
        let models = try await store.retrieveModelList(
            targetID: connection.id, name: "Sample", endpoint: Self.openAI, apiKey: "synthetic", listID: connection.id,
            fetch: list)
        #expect(models.first { $0.id == "gpt-6-luna" }?.price == price)
        #expect(store.settings.connection(connection.id)?.price(endpoint: Self.openAI, model: "gpt-6-luna") == price)
        // A failed model list fails the retrieval and changes nothing.
        await #expect(throws: (any Error).self) {
            _ = try await store.retrieveModelList(
                targetID: connection.id, name: "Sample", endpoint: Self.openAI, apiKey: "synthetic",
                listID: connection.id, fetch: { throw URLError(.timedOut) })
        }
        #expect(store.settings.connection(connection.id)?.price(endpoint: Self.openAI, model: "gpt-6-luna") == price)
    }

    @Test func savingRecordsTheChosenModelAndDropsUnusedPrices() async throws {
        let (store, connection) = try store()
        store.modelPriceSource = ModelPriceSource { Data(Self.sample.utf8) }
        _ = try await store.retrieveModelList(
            targetID: connection.id, name: "Sample", endpoint: Self.openAI, apiKey: "synthetic", listID: connection.id,
            fetch: { Self.listed(["gpt-6-luna", "gpt-6-sol"]) })
        // The Smart Search provider chooses its own model from the connection's list.
        let index = try #require(store.settings.providers.firstIndex { $0.kind == .smartSearch })
        var provider = store.settings.providers[index]
        provider.model = "gpt-6-sol"
        #expect(store.saveProvider(provider) == nil)
        var saved = try #require(store.settings.connection(connection.id))
        #expect(saved.price(endpoint: Self.openAI, model: "gpt-6-sol")?.input == 2.5e-6)
        // Smart Search carries the stored price.
        #expect(store.resolvedSmartSearch()?.price?.input == 2.5e-6)
        // The connection switches models: the old model's price goes.
        var edited = saved
        edited.model = "gpt-6-sol"
        #expect(store.saveConnection(edited) == nil)
        saved = try #require(store.settings.connection(connection.id))
        #expect(saved.price(endpoint: Self.openAI, model: "gpt-6-luna") == nil)
        #expect(saved.price(endpoint: Self.openAI, model: "gpt-6-sol") != nil)
    }

    /// Review finding 6: a provider at the connection's URL with its own key may list other models.
    @Test func providersShareTheConnectionsListOnlyWhenInheritingEndpointAndKey() throws {
        let (store, connection) = try store()
        let index = try #require(store.settings.providers.firstIndex { $0.kind == .smartSearch })
        var provider = store.settings.providers[index]
        #expect(store.modelListID(for: provider) == connection.id)
        provider.endpoint = Self.openAI
        provider.apiKey = "another-synthetic-key"
        #expect(store.modelListID(for: provider) == provider.id)
        provider.endpoint = "https://gateway.example.com/v1"
        #expect(store.modelListID(for: provider) == provider.id)
    }

    // MARK: Review findings

    nonisolated private static let sol = ModelPrice(
        input: 2.5e-6, cachedInput: nil, output: 1.5e-5, retrievedAt: retrieved)

    /// Finding 1: no authoritative replacement keeps a used model's price.
    @Test func discoveryWithoutAFreshPriceListKeepsUsedPrices() async throws {
        let (store, connection) = try store(model: "gpt-6-sol")
        store.settings.connections[0].setPrice(Self.sol, endpoint: Self.openAI, model: "gpt-6-sol")
        let loads = PriceLoads()
        loads.fails = true
        store.modelPriceSource = ModelPriceSource { try loads.load() }
        func retrieve(_ ids: [String], downloading: Bool = true) async throws {
            _ = try await store.retrieveModelList(
                targetID: connection.id, name: "Sample", endpoint: Self.openAI, apiKey: "synthetic",
                listID: connection.id, downloadingPrices: downloading, fetch: { Self.listed(ids) })
        }
        func stored() -> ModelPrice? {
            store.settings.connection(connection.id)?.price(endpoint: Self.openAI, model: "gpt-6-sol")
        }
        // The list omits the model and the price list fails.
        try await retrieve(["gpt-6-luna"])
        #expect(stored() == Self.sol)
        // Summary discovery lists the model without prices.
        store.providerModelCache = ProviderMetadataCache<[ProviderModel]>(directory: store.dataDirectory)
        try await retrieve(["gpt-6-sol"], downloading: false)
        #expect(stored() == Self.sol)
        // A fresh price list that has no price for the model clears it.
        store.modelPriceSource = ModelPriceSource {
            Data(
                #"{"other": {"litellm_provider": "openai", "input_cost_per_token": 1e-06, "output_cost_per_token": 1e-06}}"#
                    .utf8)
        }
        try await retrieve(["gpt-6-sol"])
        #expect(stored() == nil)
    }

    /// Finding 2: a list for another endpoint never supplies the shown price.
    @Test func displayedListsBelongToOneEndpoint() {
        let openAI = DisplayedModelList.identity(listID: UUID(), endpoint: Self.openAI)
        let gateway = DisplayedModelList.identity(listID: UUID(), endpoint: "https://gateway.example.com/v1")
        var list = DisplayedModelList()
        list.begin(openAI)
        list.show([ProviderModel(id: "gpt-6-sol", name: nil, price: Self.sol)], for: openAI)
        #expect(list.model("gpt-6-sol", identity: openAI)?.price == Self.sol)
        // The endpoint changes: the old list is cleared before the replacement loads.
        list.begin(gateway)
        #expect(list.models.isEmpty)
        #expect(list.model("gpt-6-sol", identity: openAI) == nil)
        // A cancelled or failed retrieval for the old endpoint arrives late: ignored.
        list.show([ProviderModel(id: "gpt-6-sol", name: nil, price: Self.sol)], for: openAI)
        #expect(list.models.isEmpty)
        #expect(list.model("gpt-6-sol", identity: gateway) == nil)
        // Beginning the same list again keeps it.
        list.show(Self.listed(["gpt-6-sol"]), for: gateway)
        list.begin(gateway)
        #expect(list.models.count == 1)
    }

    /// Finding 3: a provider with its own endpoint and no connection owns its price.
    @Test func standaloneCustomEndpointsKeepTheirPrice() async throws {
        let (store, _) = try store()
        store.settings.connections = []
        store.modelPriceSource = ModelPriceSource { Data(Self.sample.utf8) }
        let index = try #require(store.settings.providers.firstIndex { $0.kind == .smartSearch })
        var provider = store.settings.providers[index]
        provider.endpoint = Self.openAI
        provider.apiKey = "synthetic"
        provider.model = "gpt-6-sol"
        #expect(store.saveProvider(provider) == nil)
        _ = try await store.retrieveModelList(
            targetID: provider.id, name: "Smart Search", endpoint: Self.openAI, apiKey: "synthetic",
            listID: store.modelListID(for: provider), fetch: { Self.listed(["gpt-6-sol"]) })
        let saved = try #require(store.settings.provider(provider.id))
        #expect(store.settings.modelPrice(for: saved)?.input == 2.5e-6)
        #expect(store.resolvedSmartSearch()?.price?.input == 2.5e-6)
        // Settings round-trip, as when reopening the app.
        let reopened = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(store.settings))
        var restored = try #require(reopened.provider(provider.id))
        #expect(reopened.modelPrice(for: restored)?.input == 2.5e-6)
        // Another model at that endpoint has no stored price until its list is retrieved.
        restored.model = "gpt-6-luna"
        #expect(reopened.modelPrice(for: restored) == nil)
    }

    /// Finding 4: padded model names are stored trimmed, so prices still match.
    @Test func paddedModelNamesAreStoredTrimmed() async throws {
        let (store, connection) = try store()
        store.modelPriceSource = ModelPriceSource { Data(Self.sample.utf8) }
        _ = try await store.retrieveModelList(
            targetID: connection.id, name: "Sample", endpoint: Self.openAI, apiKey: "synthetic", listID: connection.id,
            fetch: { Self.listed(["gpt-6-luna", "gpt-6-sol"]) })
        var edited = try #require(store.settings.connection(connection.id))
        edited.model = " gpt-6-sol \n"
        #expect(store.saveConnection(edited) == nil)
        let saved = try #require(store.settings.connection(connection.id))
        #expect(saved.model == "gpt-6-sol")
        #expect(saved.price(endpoint: Self.openAI, model: "gpt-6-sol") != nil)
        let index = try #require(store.settings.providers.firstIndex { $0.kind == .smartSearch })
        var provider = store.settings.providers[index]
        provider.model = " gpt-6-luna "
        // The leave-with-changes save normalizes too.
        let drafts = ProviderDraftCoordinator()
        drafts.update(provider)
        let applied = try #require(drafts.applied(to: store.settings))
        #expect(applied.provider(provider.id)?.model == "gpt-6-luna")
        #expect(store.saveProvider(provider) == nil)
        #expect(store.settings.provider(provider.id)?.model == "gpt-6-luna")
        #expect(store.resolvedSmartSearch()?.price?.input == 1.25e-6)
        // Values saved padded by older versions read trimmed.
        var json = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        json["model"] = "  gpt-6-sol  "
        let decoded = try JSONDecoder().decode(
            ServiceConnection.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(decoded.model == "gpt-6-sol")
    }

    /// Finding 5: a failed write keeps nothing unsaved in memory, so a later retrieval retries.
    @Test func failedPriceWritesLeaveSettingsUnchanged() async throws {
        let (store, connection) = try store()
        store.modelPriceSource = ModelPriceSource { Data(Self.sample.utf8) }
        let files = FileManager.default
        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: store.dataDirectory.path)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: store.dataDirectory.path) }
        let models = try await store.retrieveModelList(
            targetID: connection.id, name: "Sample", endpoint: Self.openAI, apiKey: "synthetic", listID: connection.id,
            fetch: { Self.listed(["gpt-6-luna"]) })
        // The list still loads; the price isn't kept as if saved.
        #expect(models.first?.price != nil)
        #expect(store.settings.connection(connection.id)?.price(endpoint: Self.openAI, model: "gpt-6-luna") == nil)
        #expect(store.errorMessage != nil)
        // Once writing works, recording again saves it.
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: store.dataDirectory.path)
        #expect(store.recordModelPrices())
        #expect(store.settings.connection(connection.id)?.price(endpoint: Self.openAI, model: "gpt-6-luna") != nil)
    }

    @Test func nothingButModelListRetrievalDownloadsPrices() async throws {
        let (store, connection) = try store()
        let loads = PriceLoads()
        store.modelPriceSource = ModelPriceSource { try loads.load() }
        store.settings.connections[0].setPrice(
            ModelPrice(input: 1e-6, cachedInput: nil, output: 1e-6, retrievedAt: Self.retrieved), endpoint: Self.openAI,
            model: "gpt-6-luna")
        // Saving, recording and resolving Smart Search use stored prices only.
        #expect(store.saveConnection(connection) == nil)
        store.recordModelPrices()
        #expect(store.resolvedSmartSearch()?.price?.input == 1e-6)
        // Summaries retrieve the model list without prices.
        _ = try await store.retrieveModelList(
            targetID: connection.id, name: "Sample", endpoint: Self.openAI, apiKey: "synthetic", listID: connection.id,
            downloadingPrices: false, fetch: { Self.listed(["gpt-6-luna"]) })
        #expect(loads.loads == 0)
        #expect(store.settings.connection(connection.id)?.price(endpoint: Self.openAI, model: "gpt-6-luna") != nil)
    }

    // MARK: Settings compatibility

    @Test func factsWithoutPricesDecodeAndPricesRoundTrip() throws {
        let older = #"{"endpoint":"https://api.openai.com/v1","model":"gpt-6-luna","api":"responses"}"#
        let fact = try JSONDecoder().decode(ModelFact.self, from: Data(older.utf8))
        #expect(fact.price == nil && fact.api == .responses)
        var connection = ServiceConnection(kind: .openAICompatible)
        let price = ModelPrice(input: 1e-6, cachedInput: 1e-7, output: 2e-6, retrievedAt: Self.retrieved)
        connection.setPrice(price, endpoint: Self.openAI, model: "gpt-6-luna")
        let decoded = try JSONDecoder().decode(ServiceConnection.self, from: JSONEncoder().encode(connection))
        #expect(decoded.price(endpoint: Self.openAI, model: "gpt-6-luna") == price)
        // Clearing the only fact removes it.
        connection.setPrice(nil, endpoint: Self.openAI, model: "gpt-6-luna")
        #expect(connection.modelFacts.isEmpty)
    }

    @Test func connectionDraftsAndReadinessIgnoreRecordedFacts() throws {
        var settings = AppSettings()
        var connection = ServiceConnection(kind: .openAICompatible)
        connection.endpoint = Self.openAI
        settings.connections = [connection]
        let drafts = ProviderDraftCoordinator()
        var draft = connection
        draft.name = "Renamed"
        drafts.update(draft)
        let before = ProviderHealthStore.Configuration(settings)
        // The app records a price while the draft is open.
        settings.connections[0].setPrice(
            ModelPrice(input: 1e-6, cachedInput: nil, output: 1e-6, retrievedAt: Self.retrieved), endpoint: Self.openAI,
            model: "gpt-6-luna")
        #expect(ProviderHealthStore.Configuration(settings) == before)
        #expect(drafts.draft(for: settings.connections[0]).modelFacts == settings.connections[0].modelFacts)
        let applied = try #require(drafts.applied(to: settings))
        #expect(applied.connections[0].name == "Renamed")
        #expect(applied.connections[0].modelFacts == settings.connections[0].modelFacts)
        drafts.clear(connection.id)
        #expect(!drafts.hasChanges(in: settings))
    }

    // MARK: Estimates

    @Test func estimateCountsCachedAndReasoningTokens() {
        let price = ModelPrice(input: 2e-6, cachedInput: 5e-7, output: 1e-5, retrievedAt: Self.retrieved)
        // 1,000 uncached at 2e-6, 3,000 cached at 5e-7, 500 output (reasoning included) at 1e-5.
        let cost = price.cost(inputTokens: 4000, cachedInputTokens: 3000, outputTokens: 500)
        #expect(abs(cost - (0.002 + 0.0015 + 0.005)) < 1e-12)
        // No cached price: cached input costs the input price.
        let flat = ModelPrice(input: 2e-6, cachedInput: nil, output: 1e-5, retrievedAt: Self.retrieved)
        #expect(abs(flat.cost(inputTokens: 4000, cachedInputTokens: 3000, outputTokens: 0) - 0.008) < 1e-12)
        // Cached tokens never exceed the input count.
        #expect(abs(price.cost(inputTokens: 100, cachedInputTokens: 500, outputTokens: 0) - 100 * 5e-7) < 1e-15)
    }

    @Test func clientEstimatesOnlyWhenNoCostIsReported() async throws {
        let price = ModelPrice(input: 1e-6, cachedInput: 1e-7, output: 1e-5, retrievedAt: Self.retrieved)
        var connection = AgentResponsesTests.connection()
        connection.price = price
        let unpriced = MockAgentTransport([.init(body: AgentResponsesTests.responsesStream)])
        let estimated = try await OpenAIAgentModelClient(
            connection: connection, transport: unpriced, memory: AgentAPIMemory()
        ).respond(AgentResponsesTests.request())
        // 176 uncached, 1,024 cached, 40 output.
        let expected = 176 * 1e-6 + 1024 * 1e-7 + 40 * 1e-5
        #expect(abs((estimated.usage?.cost ?? -1) - expected) < 1e-12)
        #expect(estimated.usage?.costIsEstimate == true)
        let billedStream = AgentResponsesTests.responsesStream.replacingOccurrences(
            of: #""cached_tokens":1024}"#, with: #""cached_tokens":1024},"cost":0.0042"#)
        let billed = try await OpenAIAgentModelClient(
            connection: connection, transport: MockAgentTransport([.init(body: billedStream)]), memory: AgentAPIMemory()
        ).respond(AgentResponsesTests.request())
        #expect(billed.usage?.cost == 0.0042)
        #expect(billed.usage?.costIsEstimate == false)
        let unknown = try await OpenAIAgentModelClient(
            connection: AgentResponsesTests.connection(),
            transport: MockAgentTransport([.init(body: AgentResponsesTests.responsesStream)]), memory: AgentAPIMemory()
        ).respond(AgentResponsesTests.request())
        #expect(unknown.usage?.cost == nil)
    }

    @Test func totalsAndTextMarkEstimates() {
        let english = Locale(identifier: "en_US")
        let billed = AgentUsage(inputTokens: 100, outputTokens: 10, cost: 0.002)
        let estimated = AgentUsage(inputTokens: 100, outputTokens: 10, cost: 0.003, costIsEstimate: true)
        let total = AgentUsage.zero + billed + estimated
        #expect(abs((total.cost ?? -1) - 0.005) < 1e-12)
        #expect(total.costIsEstimate)
        #expect((AgentUsage.zero + billed).costIsEstimate == false)
        #expect((total + AgentUsage(inputTokens: 5)).cost == nil)
        #expect(total.costText(locale: english) == "≈ $0.005")
        #expect(billed.costText(locale: english) == "$0.002")
        #expect(total.accessibilityText(locale: english).hasSuffix("estimated cost $0.005"))
        #expect(billed.accessibilityText(locale: english).hasSuffix(", cost $0.002"))
    }

    @Test func settingsShowPricesPerMillionTokens() {
        let english = Locale(identifier: "en_US")
        let price = ModelPrice(input: 1.25e-6, cachedInput: 1.25e-7, output: 1e-5, retrievedAt: Self.retrieved)
        #expect(price.perMillionText(locale: english) == "USD 1.25 in · 0.125 cached · 10 out per 1M tokens")
        let flat = ModelPrice(input: 7.5e-8, cachedInput: 7.5e-8, output: 3e-7, retrievedAt: Self.retrieved)
        #expect(flat.perMillionText(locale: english) == "USD 0.075 in · 0.3 out per 1M tokens")
        #expect(
            price.accessibilityText(locale: english)
                == "Price per million tokens in US dollars: 1.25 for input, 0.125 for cached input, 10 for output")
        #expect(price.sourceText(locale: english).hasPrefix("Price from the LiteLLM price list, retrieved"))
    }

    // MARK: Image support from the price list

    private func summarizationStore() throws -> (MeetingStore, ServiceConnection, ServiceProvider) {
        let (store, connection) = try store(model: "gpt-6-sol")
        let provider = try #require(store.settings.providers.first { $0.kind == .summarization })
        return (store, connection, store.settings.resolved(provider))
    }

    @Test func officialOpenAIModelsGetImageSupportFromThePriceList() async throws {
        let (store, connection, resolved) = try summarizationStore()
        store.modelPriceSource = ModelPriceSource { Data(Self.sample.utf8) }
        // OpenAI lists bare IDs without modalities.
        let models = try await store.retrieveModelList(
            targetID: connection.id, name: "Sample", endpoint: Self.openAI, apiKey: "synthetic", listID: connection.id,
            fetch: { Self.listed(["gpt-6-sol", "gpt-6-luna"]) })
        #expect(models.first { $0.id == "gpt-6-sol" }?.listImageSupport == true)
        let stored = try #require(store.settings.provider(resolved.id))
        let learned = store.settings.listFact(for: stored)?.learnedImageSupport
        #expect(learned == true)
        #expect(
            SummaryImageSupport.resolution(saved: nil, learned: learned, model: "gpt-6-sol", models: [])
                .map { $0.supported == true && $0.source == .priceList } == true)
        // No match: unknown, as before.
        #expect(models.first { $0.id == "gpt-6-luna" }?.listImageSupport == nil)
        #expect(SummaryImageSupport.resolve(saved: nil, model: "gpt-6-luna", models: models) == nil)
    }

    @Test func imageSupportPrecedence() {
        let listed = [
            ProviderModel(id: "sample/model", name: nil, inputModalities: ["text"], listImageSupport: true)
        ]
        // The person's Text Only choice is never overridden.
        #expect(
            SummaryImageSupport.resolution(saved: false, learned: true, model: "sample/model", models: listed)
                .map { $0.supported == false && $0.source == .choice } == true)
        // The endpoint's modalities come before the price list.
        #expect(
            SummaryImageSupport.resolution(saved: nil, learned: true, model: "sample/model", models: listed)
                .map { $0.supported == false && $0.source == .endpoint } == true)
        #expect(SummaryImageSupport.resolve(saved: nil, learned: nil, model: "other", models: listed) == nil)
    }

    @Test func failedPriceListKeepsLearnedImageSupportAndSummariesDontDownload() async throws {
        let (store, connection, resolved) = try summarizationStore()
        store.modelPriceSource = ModelPriceSource { Data(Self.sample.utf8) }
        _ = try await store.retrieveModelList(
            targetID: connection.id, name: "Sample", endpoint: Self.openAI, apiKey: "synthetic", listID: connection.id,
            fetch: { Self.listed(["gpt-6-sol"]) })
        let loads = PriceLoads()
        loads.fails = true
        store.modelPriceSource = ModelPriceSource { try loads.load() }
        store.providerModelCache = ProviderMetadataCache<[ProviderModel]>(directory: store.dataDirectory)
        _ = try await store.retrieveModelList(
            targetID: connection.id, name: "Sample", endpoint: Self.openAI, apiKey: "synthetic", listID: connection.id,
            fetch: { Self.listed(["gpt-6-sol"]) })
        let stored = try #require(store.settings.provider(resolved.id))
        #expect(store.settings.listFact(for: stored)?.learnedImageSupport == true)
        // A summary's retrieval uses a list from the last hour and never downloads one.
        let fresh = PriceLoads()
        store.modelPriceSource = ModelPriceSource { try fresh.load() }
        let models = try await store.retrieveModelList(
            targetID: connection.id, name: "Sample", endpoint: Self.openAI, apiKey: "synthetic", listID: connection.id,
            downloadingPrices: false, fetch: { Self.listed(["gpt-6-sol"]) })
        #expect(fresh.loads == 0)
        #expect(models.first?.listImageSupport == true)  // carried over
        _ = await store.modelPriceSource.snapshot()
        let recent = try await store.retrieveModelList(
            targetID: connection.id, name: "Sample", endpoint: Self.openAI, apiKey: "synthetic", listID: connection.id,
            downloadingPrices: false, fetch: { Self.listed(["gpt-6-sol"]) })
        #expect(fresh.loads == 1)
        #expect(recent.first?.priceChecked == true)
    }

    // MARK: Second review

    /// A Summarization provider with a padded custom model and a Text Only choice made in the pane.
    private func paddedTextOnlyDraft() throws -> (MeetingStore, ProviderDraftCoordinator, ServiceProvider) {
        let (store, _) = try store()
        var provider = try #require(store.settings.providers.first { $0.kind == .summarization })
        provider.model = " sample-model "
        let drafts = ProviderDraftCoordinator()
        drafts.update(provider)
        drafts.setImageInput(false, for: provider, in: store.settings)
        return (store, drafts, provider)
    }

    private func savedImageSupport(_ store: MeetingStore, _ id: UUID) throws -> Bool? {
        let saved = try #require(store.settings.provider(id))
        #expect(saved.model == "sample-model")
        return store.settings.imageSupport(for: store.settings.resolved(saved))
    }

    /// Finding: the leave-with-changes save matched the padded choice against the trimmed provider.
    @Test func paddedModelKeepsTextOnlyThroughLeaveWithChangesSave() throws {
        let (store, drafts, _) = try paddedTextOnlyDraft()
        let provider = try #require(store.settings.providers.first { $0.kind == .summarization })
        let applied = try #require(drafts.applied(to: store.settings))
        store.settings = applied
        #expect(try savedImageSupport(store, provider.id) == false)
    }

    /// Finding: the pane's Save stored the choice under the padded name.
    @Test func paddedModelKeepsTextOnlyThroughPaneSave() throws {
        let (store, drafts, provider) = try paddedTextOnlyDraft()
        // As `SummarizationProviderView.save` does: the Image Input change, then the provider.
        let connection = try #require(drafts.imageInputChange(for: provider, in: store.settings))
        let index = try #require(store.settings.connections.firstIndex { $0.id == connection.id })
        store.settings.connections[index] = connection
        #expect(store.saveProvider(provider) == nil)
        #expect(try savedImageSupport(store, provider.id) == false)
        // The explicit choice wins over image support learned from the price list.
        #expect(SummaryImageSupport.resolve(saved: false, learned: true, model: "sample-model", models: []) == false)
    }

    /// Finding: with no fresh price list, one owner's older fact replaced another owner's newer one.
    @Test func failedRefreshKeepsEachOwnersOwnFacts() async throws {
        let (store, first) = try store(model: "gpt-6-sol")
        let older = ModelPrice(input: 1e-6, cachedInput: nil, output: 1e-6, retrievedAt: .distantPast)
        store.settings.connections[0].setListFacts(
            price: older, imageSupport: false, endpoint: Self.openAI, model: "gpt-6-sol")
        var second = ServiceConnection(kind: .openAICompatible)
        second.endpoint = Self.openAI
        second.apiKey = "synthetic"
        second.model = "gpt-6-sol"
        second.setListFacts(price: Self.sol, imageSupport: true, endpoint: Self.openAI, model: "gpt-6-sol")
        store.settings.connections.append(second)
        let loads = PriceLoads()
        loads.fails = true
        store.modelPriceSource = ModelPriceSource { try loads.load() }
        // As after relaunch: no list in memory, and the price list download fails.
        let models = try await store.retrieveModelList(
            targetID: second.id, name: "Second", endpoint: Self.openAI, apiKey: "synthetic", listID: second.id,
            fetch: { Self.listed(["gpt-6-sol"]) })
        #expect(models.first?.price == Self.sol)
        let saved = try #require(
            store.settings.connection(second.id)?.modelFact(endpoint: Self.openAI, model: "gpt-6-sol"))
        #expect(saved.price == Self.sol && saved.learnedImageSupport == true)
        let untouched = store.settings.connection(first.id)?.modelFact(endpoint: Self.openAI, model: "gpt-6-sol")
        #expect(untouched?.price == older && untouched?.learnedImageSupport == false)
    }
}
