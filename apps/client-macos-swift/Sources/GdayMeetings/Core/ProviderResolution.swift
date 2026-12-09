import Foundation

/// How providers find their connections. Request code receives resolved copies, so the
/// adapters read one endpoint, key and model regardless of where each value came from.
extension AppSettings {
    func provider(_ id: UUID?) -> ServiceProvider? {
        guard let id else { return nil }
        return providers.first { $0.id == id }
    }

    func connection(_ id: UUID?) -> ServiceConnection? {
        guard let id else { return nil }
        return connections.first { $0.id == id }
    }

    /// Automatic resolves to the first enabled connection of the kind the provider can use: complete,
    /// and with a model when the provider doesn't choose its own. Otherwise it names the first enabled
    /// one, or the first one, so readiness can say which connection needs attention.
    func automaticConnection(for provider: ServiceProvider) -> ServiceConnection? {
        guard let kind = provider.kind.connectionKind else { return nil }
        let candidates = connections.filter { $0.kind == kind }
        let needsModel = provider.kind.allowsOverrides && provider.model.isEmpty
        return candidates.first { connection in
            connection.isEnabled && connection.missingRequirement == nil
                && !(needsModel && connection.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } ?? candidates.first(where: \.isEnabled) ?? candidates.first
    }

    /// The connection a provider uses, or nil when it runs on this Mac or none of its kind exists.
    func connection(for provider: ServiceProvider) -> ServiceConnection? {
        guard let kind = provider.kind.connectionKind else { return nil }
        if let id = provider.connectionID {
            return connections.first { $0.id == id && $0.kind == kind }
        }
        return automaticConnection(for: provider)
    }

    /// A copy ready for requests: the connection's endpoint, key, model, reasoning effort and Store
    /// Requests fill the values the provider leaves empty. A provider with a connection is turned off in the copy while that
    /// connection is off, unless it sends to its own endpoint.
    func resolved(_ provider: ServiceProvider) -> ServiceProvider {
        guard provider.kind.connectionKind != nil else { return provider }
        var value = provider
        let connection = connection(for: provider)
        if !provider.usesCustomEndpoint {
            value.endpoint = connection?.endpoint ?? ""
            value.apiKey = connection?.apiKey ?? ""
            if connection?.isEnabled != true { value.isEnabled = false }
        }
        if provider.kind.allowsOverrides {
            if provider.model.isEmpty { value.model = connection?.model ?? "" }
            // Provider, then connection; nil leaves each task's own default.
            value.reasoningEffort = provider.reasoningEffort ?? connection?.reasoningEffort
            // Requests send it only to OpenAI endpoints; see `ProviderEndpoint.isOpenAI`.
            value.storesRequests = provider.storesRequests ?? connection?.storesRequests ?? false
        }
        else {
            value.model = ""
            value.reasoningEffort = nil
            value.storesRequests = nil
        }
        value.uploadProviderID = connection?.uploadConnectionID
        return value
    }

    func resolvedProvider(_ id: UUID?) -> ServiceProvider? { provider(id).map(resolved) }

    /// Providers that use a connection, explicitly or through Automatic.
    func providers(using connectionID: UUID) -> [ServiceProvider] {
        providers.filter { provider in
            guard provider.kind.connectionKind != nil else { return false }
            if provider.usesCustomEndpoint, !provider.model.isEmpty { return false }
            return connection(for: provider)?.id == connectionID
        }
    }

    /// Image support for a resolved LLM provider's endpoint and model, saved on its connection.
    func imageSupport(for resolved: ServiceProvider) -> Bool? {
        guard let connection = connection(for: resolved) else { return nil }
        return connection.imageSupport(endpoint: resolved.endpoint, model: resolved.model)
    }

    /// Why a provider's connection can't be used yet, checked without contacting it. Nil when it can.
    func connectionIssue(for provider: ServiceProvider) -> String? {
        guard let kind = provider.kind.connectionKind else { return nil }
        if provider.usesCustomEndpoint {
            if (try? ProviderEndpoint.base(provider.endpoint)) == nil { return "Enter a valid custom endpoint URL." }
            if provider.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                !ProviderEndpoint.isLocal(provider.endpoint)
            {
                return "Enter the API key for the custom endpoint."
            }
            return resolved(provider).model.isEmpty ? "Choose a model." : nil
        }
        guard let connection = connection(for: provider) else {
            return provider.connectionID == nil
                ? "Add \(kind == .openAICompatible ? "an" : "a") \(kind.title) connection."
                : "The chosen connection was removed. Choose another connection."
        }
        guard connection.isEnabled else { return "\(connection.name) is turned off." }
        if let missing = connection.missingRequirement { return "\(connection.name): \(missing)" }
        if provider.kind.allowsOverrides, resolved(provider).model.isEmpty {
            return "Choose a model for \(connection.name)."
        }
        return nil
    }
}

extension ServiceConnection {
    /// What the connection still needs before anything can use it, checked without contacting it.
    /// Incomplete connections stay in settings so the person can finish them later.
    var missingRequirement: String? {
        let endpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        if endpoint.isEmpty { return kind == .gdayWebsite ? "Enter the website URL." : "Enter the endpoint URL." }
        if (try? ProviderEndpoint.base(endpoint)) == nil { return "Enter a valid URL." }
        // The website signs in instead, and a local LLM server may need no key.
        let keyOptional = kind == .gdayWebsite || (kind == .openAICompatible && ProviderEndpoint.isLocal(endpoint))
        if !keyOptional, apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Enter the API key."
        }
        return nil
    }
}
