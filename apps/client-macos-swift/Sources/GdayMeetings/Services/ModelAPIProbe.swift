import Foundation

/// Finds which OpenAI-compatible API a model answers on with one short Responses request.
/// The request carries a fixed word and no meeting data.
enum ModelAPIProbe {
    /// Sends one request and returns the API to use. Nil when the result says nothing about
    /// the API, such as a network failure or a rejected key; the stored value then stays.
    static func detect(
        targetID: UUID, name: String, endpoint: String, apiKey: String, model: String,
        send: @Sendable (URLRequest, NetworkTrace) async throws -> (Data, URLResponse) = {
            try await ServiceHTTP.data(for: $0, trace: $1)
        }
    ) async -> ModelAPI? {
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty, let base = try? ProviderEndpoint.base(endpoint) else { return nil }
        // A base URL that already names an API selects it.
        if base.path.hasSuffix("/chat/completions") { return .chatCompletions }
        if base.path.hasSuffix("/responses") { return .responses }
        let body: [String: Any] = ["model": model, "input": "OK", "max_output_tokens": 16, "store": false]
        guard var request = try? ServiceHTTP.request(base.appendingPathComponent("responses"), json: body) else {
            return nil
        }
        request.timeoutInterval = 30
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        let result = try? await ProviderDataOperation.perform(
            targetID: targetID, target: name, endpoint: endpoint, bodies: ["API check request"],
            purpose: "API check"
        ) { try await send(request, NetworkTrace(provider: name, data: "API check")) }
        guard let (data, response) = result?.value, let status = (response as? HTTPURLResponse)?.statusCode else {
            return nil
        }
        if (200..<300).contains(status) { return .responses }
        let message = String(decoding: data.prefix(4096), as: UTF8.self)
        return OpenAIAgentModelClient.responsesMissing(statusCode: status, message: message) ? .chatCompletions : nil
    }
}

extension MeetingStore {
    /// Detects the API for a connection's model or an LLM provider's endpoint and model, and
    /// saves the result on the connection.
    @MainActor func detectModelAPIs(connectionID: UUID? = nil, providerID: UUID? = nil) async {
        var targets: [(connectionID: UUID, name: String, endpoint: String, apiKey: String, model: String)] = []
        if let connectionID, let connection = settings.connection(connectionID), connection.kind == .openAICompatible,
            connection.isEnabled, connection.missingRequirement == nil, !connection.model.isEmpty
        {
            targets.append((connection.id, connection.name, connection.endpoint, connection.apiKey, connection.model))
        }
        if let stored = settings.provider(providerID), stored.kind.allowsOverrides,
            settings.connectionIssue(for: stored) == nil, let connection = settings.connection(for: stored)
        {
            let resolved = settings.resolved(stored)
            // Refreshing a connection checks its model just before each provider that uses it.
            let fact = connection.modelFacts.first { $0.endpoint == resolved.endpoint && $0.model == resolved.model }
            if resolved.isEnabled, (fact?.apiCheckedAt).map({ Date().timeIntervalSince($0) > 60 }) ?? true {
                targets.append((connection.id, resolved.name, resolved.endpoint, resolved.apiKey, resolved.model))
            }
        }
        for target in targets {
            guard
                let api = await ModelAPIProbe.detect(
                    targetID: target.connectionID, name: target.name, endpoint: target.endpoint, apiKey: target.apiKey,
                    model: target.model)
            else { continue }
            recordModelAPI(api, connectionID: target.connectionID, endpoint: target.endpoint, model: target.model)
        }
    }

    /// Saves a detected API on the connection. Settings that changed meanwhile keep their values.
    @MainActor func recordModelAPI(_ api: ModelAPI, connectionID: UUID, endpoint: String, model: String) {
        guard let index = settings.connections.firstIndex(where: { $0.id == connectionID }) else { return }
        settings.connections[index].setAPI(api, endpoint: endpoint, model: model)
        saveSettings()
    }

    /// The app's agent requests start with the saved API and save the API they fall back to.
    @MainActor func followDetectedModelAPIs() {
        AgentAPIMemory.shared.seed(settings.detectedModelAPIs)
        AgentAPIMemory.shared.onAPIChange { [weak self] key, api in
            Task { @MainActor [weak self] in
                guard let self, let target = settings.modelAPITarget(memoryKey: key),
                    settings.connection(target.connectionID)?.api(endpoint: target.endpoint, model: target.model) != api
                else { return }
                recordModelAPI(api, connectionID: target.connectionID, endpoint: target.endpoint, model: target.model)
            }
        }
    }
}

extension AppSettings {
    /// Detected APIs keyed the way the agent client keys its memory: base endpoint and model.
    var detectedModelAPIs: [String: ModelAPI] {
        var result: [String: ModelAPI] = [:]
        for connection in connections where connection.kind == .openAICompatible {
            for fact in connection.modelFacts {
                guard let api = fact.api, let base = try? ProviderEndpoint.base(fact.endpoint) else { continue }
                result[base.absoluteString + "|" + fact.model] = api
            }
        }
        return result
    }

    /// The connection and endpoint a request at this base endpoint and model records its API on.
    func modelAPITarget(memoryKey: String) -> (connectionID: UUID, endpoint: String, model: String)? {
        let candidates =
            connections.filter { $0.kind == .openAICompatible }.map { ($0.id, $0.endpoint, $0.model) }
            + providers.filter(\.kind.allowsOverrides).compactMap { stored in
                connection(for: stored).map { ($0.id, resolved(stored).endpoint, resolved(stored).model) }
            }
        return candidates.first { _, endpoint, model in
            (try? ProviderEndpoint.base(endpoint)).map { $0.absoluteString + "|" + model } == memoryKey
        }
    }
}
