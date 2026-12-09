import Foundation

/// What one model costs at one endpoint, in US dollars per token, from LiteLLM's public price list.
/// Output covers reasoning tokens, which the APIs count as output.
struct ModelPrice: Codable, Equatable, Sendable {
    var input: Double
    /// Nil when the list has no cached-input price; cached input then costs the input price.
    var cachedInput: Double?
    var output: Double
    /// When the price list was retrieved.
    var retrievedAt: Date

    /// The estimated charge for one request. Cached tokens are part of the input count.
    func cost(inputTokens: Int, cachedInputTokens: Int, outputTokens: Int) -> Double {
        let input = max(inputTokens, 0)
        let cached = min(max(cachedInputTokens, 0), input)
        return Double(input - cached) * self.input + Double(cached) * (cachedInput ?? self.input)
            + Double(max(outputTokens, 0)) * output
    }

    /// Per million tokens, such as `USD 1.25 in · 0.125 cached · 10 out per 1M tokens`.
    func perMillionText(locale: Locale = .current) -> String {
        var parts = ["USD \(Self.perMillion(input, locale)) in"]
        if let cachedInput, cachedInput != input { parts.append("\(Self.perMillion(cachedInput, locale)) cached") }
        parts.append("\(Self.perMillion(output, locale)) out per 1M tokens")
        return parts.joined(separator: " · ")
    }

    func accessibilityText(locale: Locale = .current) -> String {
        var parts = ["\(Self.perMillion(input, locale)) for input"]
        if let cachedInput, cachedInput != input {
            parts.append("\(Self.perMillion(cachedInput, locale)) for cached input")
        }
        parts.append("\(Self.perMillion(output, locale)) for output")
        return "Price per million tokens in US dollars: " + parts.joined(separator: ", ")
    }

    func sourceText(locale: Locale = .current) -> String {
        "Price from the LiteLLM price list, retrieved \(retrievedAt.formatted(Date.FormatStyle(date: .long, time: .omitted).locale(locale)))."
    }

    private static func perMillion(_ perToken: Double, _ locale: Locale) -> String {
        (perToken * 1_000_000).formatted(.number.precision(.significantDigits(1...3)).locale(locale))
    }
}

/// LiteLLM's model price list (the source ccusage uses), reduced to per-token prices. It is
/// retrieved only with an endpoint's model list, and only prices for listed models are kept.
enum ModelPriceList {
    static let source = URL(
        string: "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json")!
    /// The list is about 5 MB; refuse anything far larger.
    static let maximumBytes = 64 << 20

    struct Entry: Equatable, Sendable {
        var input: Double
        var cachedInput: Double?
        var output: Double
        /// LiteLLM's provider, such as `openai` or `openrouter`.
        var provider: String
        /// LiteLLM's `supports_vision`: whether the model accepts images; nil when not stated.
        var supportsVision: Bool? = nil
    }
    typealias Table = [String: Entry]

    /// A retrieved table and when it was retrieved.
    struct Snapshot: Sendable {
        var table: Table
        var retrievedAt: Date
    }

    /// Keeps entries with input and output token prices; skips the rest, such as image or
    /// per-second models and the documentation entry.
    static func parse(_ data: Data) throws -> Table {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ServiceError("The price list is not a JSON object.")
        }
        func price(_ value: Any?) -> Double? {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            let value = number.doubleValue
            return value.isFinite && value >= 0 ? value : nil
        }
        func flag(_ value: Any?) -> Bool? {
            guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
            return number.boolValue
        }
        var table: Table = [:]
        for (key, value) in object {
            guard let entry = value as? [String: Any], let provider = entry["litellm_provider"] as? String,
                let input = price(entry["input_cost_per_token"]), let output = price(entry["output_cost_per_token"])
            else { continue }
            table[key] = Entry(
                input: input, cachedInput: price(entry["cache_read_input_token_cost"]), output: output,
                provider: provider, supportsVision: flag(entry["supports_vision"]))
        }
        return table
    }

    /// The price for a model an endpoint lists, or nil. Matches exact names only, never a similar
    /// one. On OpenAI, the bare ID with LiteLLM provider `openai`. On OpenRouter, LiteLLM's own
    /// `openrouter/<id>` entry, else the vendor's entry for `vendor/name` (or the `~vendor/name`
    /// alias) when its provider is that vendor. Other endpoints may charge their own rates: none.
    static func match(model: String, endpoint: String, in table: Table) -> Entry? {
        guard let host = URL(string: endpoint.trimmingCharacters(in: .whitespacesAndNewlines))?.host?.lowercased()
        else { return nil }
        switch host {
        case "api.openai.com":
            return table[model].flatMap { $0.provider == "openai" ? $0 : nil }
        case "openrouter.ai":
            if let entry = table["openrouter/" + model], entry.provider == "openrouter" { return entry }
            let id = model.hasPrefix("~") ? String(model.dropFirst()) : model
            let parts = id.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
            let vendor = String(parts[0])
            for key in [String(parts[1]), id] {
                if let entry = table[key], entry.provider == vendor { return entry }
            }
            return nil
        default:
            return nil
        }
    }

    /// What was known about a listed model before this retrieval.
    typealias Known = (price: ModelPrice?, imageSupport: Bool?, checked: Bool)

    /// Adds the list's price and image support to listed models. With a snapshot, each model gets
    /// its match or none, marked checked; without one (not retrieved, or retrieval failed), each
    /// keeps what was known for it.
    static func priced(
        _ models: [ProviderModel], endpoint: String, snapshot: Snapshot?, previous: (String) -> Known
    ) -> [ProviderModel] {
        models.map { model in
            var model = model
            if let snapshot {
                let entry = match(model: model.id, endpoint: endpoint, in: snapshot.table)
                model.price = entry.map {
                    ModelPrice(
                        input: $0.input, cachedInput: $0.cachedInput, output: $0.output,
                        retrievedAt: snapshot.retrievedAt)
                }
                model.listImageSupport = entry?.supportsVision
                model.priceChecked = true
            }
            else {
                (model.price, model.listImageSupport, model.priceChecked) = previous(model.id)
            }
            return model
        }
    }

    /// Downloads the list. The request carries no user data or credentials.
    static func download() async throws -> Data {
        var request = URLRequest(url: source)
        request.timeoutInterval = 30
        let (data, response) = try await ServiceHTTP.data(
            for: request, trace: NetworkTrace(provider: "LiteLLM", data: "model prices"))
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status) else {
            throw ServiceHTTPStatusError(statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        guard data.count <= maximumBytes else { throw ServiceError("The price list is too large.") }
        return data
    }
}

/// Retrieves the price list for model list refreshes. Panes that open together share one
/// download, and a list retrieved within the last hour is reused, so moving between panes
/// doesn't download about 5 MB each time.
actor ModelPriceSource {
    static let reuse: TimeInterval = 3600
    typealias Load = @Sendable () async throws -> Data
    private let load: Load
    private var latest: ModelPriceList.Snapshot?
    private var pending: Task<ModelPriceList.Snapshot?, Never>?

    init(load: @escaping Load = { try await ModelPriceList.download() }) {
        self.load = load
    }

    /// A list retrieved within the last hour, without downloading; for retrievals that must not
    /// start a download, such as a summary's.
    func recentSnapshot(now: Date = Date()) -> ModelPriceList.Snapshot? {
        latest.flatMap { now.timeIntervalSince($0.retrievedAt) < Self.reuse ? $0 : nil }
    }

    /// Nil when the list couldn't be retrieved; callers then keep the prices they have.
    func snapshot(now: Date = Date()) async -> ModelPriceList.Snapshot? {
        if let latest, now.timeIntervalSince(latest.retrievedAt) < Self.reuse { return latest }
        if let pending { return await pending.value }
        let load = load
        // Unstructured, so a pane that closes doesn't cancel the download another pane awaits.
        let task = Task.detached(priority: .utility) { () -> ModelPriceList.Snapshot? in
            guard let data = try? await load(), let table = try? ModelPriceList.parse(data), !table.isEmpty else {
                return nil
            }
            return ModelPriceList.Snapshot(table: table, retrievedAt: now)
        }
        pending = task
        let result = await task.value
        pending = nil
        if let result { latest = result }
        return result
    }
}

extension AppSettings {
    /// The model list a provider's models come from: its connection's when it inherits the
    /// connection's endpoint and key, or its own for a custom endpoint, even one at the same URL,
    /// because its key may list different models. Pass the provider as stored or drafted, not
    /// resolved: a resolved copy always carries an endpoint.
    func modelListID(for provider: ServiceProvider) -> UUID {
        provider.usesCustomEndpoint ? provider.id : connection(for: provider)?.id ?? provider.id
    }

    /// What the price list told about the model a provider resolves to (price, image support),
    /// from the record that owns its endpoint: the provider for a custom endpoint, otherwise its
    /// connection.
    func listFact(for provider: ServiceProvider) -> ModelFact? {
        let resolved = resolved(provider)
        guard !resolved.model.isEmpty else { return nil }
        if provider.usesCustomEndpoint {
            return provider.customModelFact.flatMap {
                $0.endpoint == resolved.endpoint && $0.model == resolved.model ? $0 : nil
            }
        }
        return connection(for: provider)?.modelFact(endpoint: resolved.endpoint, model: resolved.model)
    }

    /// The stored price of the model a provider resolves to.
    func modelPrice(for provider: ServiceProvider) -> ModelPrice? { listFact(for: provider)?.price }
}

@MainActor extension MeetingStore {
    /// Retrieves an endpoint's model list and stores it under `listID`, with prices and image
    /// support from the price list: downloaded if needed with `downloadingPrices`, otherwise only
    /// one retrieved within the hour. Without a list, or when the download fails, models keep what
    /// was known. Then records both for the models settings use. A failed settings write leaves
    /// settings as they were and reports the error through `errorMessage`; the model list still loads.
    func retrieveModelList(
        targetID: UUID, name: String, endpoint: String, apiKey: String, listID: UUID, downloadingPrices: Bool = true,
        fetch: (() async throws -> [ProviderModel])? = nil
    ) async throws -> [ProviderModel] {
        let listed: [ProviderModel]
        if let fetch {
            listed = try await fetch()
        }
        else {
            listed = try await ProviderModelList.fetch(
                targetID: targetID, name: name, endpoint: endpoint, apiKey: apiKey
            ).value
        }
        let snapshot =
            downloadingPrices ? await modelPriceSource.snapshot() : await modelPriceSource.recentSnapshot()
        try Task.checkCancellation()
        let fingerprint = ProviderModelList.fingerprint(endpoint: endpoint)
        let previous = providerModelCache.entry(providerID: listID, fingerprint: fingerprint)?.value ?? []
        let models = ModelPriceList.priced(listed, endpoint: endpoint, snapshot: snapshot) { id in
            if let known = previous.first(where: { $0.id == id }) {
                return (known.price, known.listImageSupport, known.priceChecked)
            }
            let stored = self.ownedListFact(listID: listID, endpoint: endpoint, model: id)
            return (stored?.price, stored?.learnedImageSupport, false)
        }
        storeModelList(models, id: listID, fingerprint: fingerprint)
        recordModelPrices()
        return models
    }

    /// What the list's own owner stored for a model: the connection for its list, or the provider
    /// for a custom endpoint's list. Another owner's fact for the same model may be older.
    private func ownedListFact(listID: UUID, endpoint: String, model: String) -> ModelFact? {
        if let connection = settings.connection(listID) {
            return connection.modelFact(endpoint: endpoint, model: model)
        }
        return settings.provider(listID)?.customModelFact.flatMap {
            $0.endpoint == endpoint && $0.model == model ? $0 : nil
        }
    }

    /// Settings with the price and image support of every model they use (each connection's model
    /// and each LLM provider's resolved model) taken from the model lists retrieved this session,
    /// on the record that owns the endpoint. A list checked against a fresh price list replaces
    /// both, nil included; carried-over values only fill gaps; otherwise, including a model the list
    /// omits, stored values stay. Values for models no longer used are dropped.
    func withModelPrices(_ settings: AppSettings) -> AppSettings {
        typealias Facts = (price: ModelPrice?, imageSupport: Bool?)
        var next = settings
        func listed(_ model: String, endpoint: String, listID: UUID) -> ProviderModel? {
            providerModelCache.entry(
                providerID: listID, fingerprint: ProviderModelList.fingerprint(endpoint: endpoint))?
                .value.first { $0.id == model }
        }
        /// The values to store, given what is stored now.
        func update(_ stored: ModelFact?, from listed: ProviderModel?) -> Facts {
            guard let listed else { return (stored?.price, stored?.learnedImageSupport) }
            if listed.priceChecked { return (listed.price, listed.listImageSupport) }
            // Without a fresh answer the owner's own values stay; carried-over values only fill gaps.
            return (stored?.price ?? listed.price, stored?.learnedImageSupport ?? listed.listImageSupport)
        }
        var used: [UUID: Set<[String]>] = [:]
        for index in next.connections.indices where next.connections[index].kind == .openAICompatible {
            let connection = next.connections[index]
            guard !connection.model.isEmpty else { continue }
            used[connection.id, default: []].insert([connection.endpoint, connection.model])
            let facts = update(
                connection.modelFact(endpoint: connection.endpoint, model: connection.model),
                from: listed(connection.model, endpoint: connection.endpoint, listID: connection.id))
            next.connections[index].setListFacts(
                price: facts.price, imageSupport: facts.imageSupport, endpoint: connection.endpoint,
                model: connection.model)
        }
        for index in next.providers.indices where next.providers[index].kind.allowsOverrides {
            let stored = next.providers[index]
            let resolved = next.resolved(stored)
            let model = listed(resolved.model, endpoint: resolved.endpoint, listID: next.modelListID(for: stored))
            if stored.usesCustomEndpoint {
                guard !resolved.model.isEmpty else {
                    next.providers[index].customModelFact = nil
                    continue
                }
                let facts = update(next.listFact(for: stored), from: model)
                let fact = ModelFact(
                    endpoint: resolved.endpoint, model: resolved.model, learnedImageSupport: facts.imageSupport,
                    price: facts.price)
                next.providers[index].customModelFact = fact.isEmpty ? nil : fact
                continue
            }
            next.providers[index].customModelFact = nil
            guard !resolved.model.isEmpty, let connection = next.connection(for: stored),
                let connectionIndex = next.connections.firstIndex(where: { $0.id == connection.id })
            else { continue }
            used[connection.id, default: []].insert([resolved.endpoint, resolved.model])
            let facts = update(connection.modelFact(endpoint: resolved.endpoint, model: resolved.model), from: model)
            next.connections[connectionIndex].setListFacts(
                price: facts.price, imageSupport: facts.imageSupport, endpoint: resolved.endpoint,
                model: resolved.model)
        }
        for index in next.connections.indices where next.connections[index].kind == .openAICompatible {
            let kept = used[next.connections[index].id] ?? []
            for fact in next.connections[index].modelFacts
            where (fact.price != nil || fact.learnedImageSupport != nil) && !kept.contains([fact.endpoint, fact.model])
            {
                next.connections[index].setListFacts(
                    price: nil, imageSupport: nil, endpoint: fact.endpoint, model: fact.model)
            }
        }
        return next
    }

    /// Records prices for the models settings use, after a model list is retrieved. Returns false
    /// when the write fails; settings then stay as they were, so a later retrieval tries again.
    @discardableResult func recordModelPrices() -> Bool {
        let next = withModelPrices(settings)
        guard next != settings else { return true }
        let previous = settings
        settings = next
        guard saveSettings() else {
            settings = previous
            return false
        }
        return true
    }
}
