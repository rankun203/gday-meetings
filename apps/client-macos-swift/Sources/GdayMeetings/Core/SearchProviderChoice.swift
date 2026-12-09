import Foundation

/// The search providers the toolbar search field can switch between.
enum SearchProviderChoice: String, CaseIterable, Sendable, Equatable {
    case quick, smart, text
}

/// What Smart Search needs to run, resolved from its provider and connection settings.
struct SmartSearchConfiguration: Sendable, Equatable {
    var providerID: UUID
    var providerKey: String
    var endpoint: URL
    var model: String
    var apiKey: String?
    var limits: AgentLimits
    /// The effort the person chose for Smart Search or its connection; nil keeps the task default.
    var reasoningEffort: ReasoningEffort? = nil
    /// Store Requests as chosen for Smart Search or its connection; sent only to OpenAI endpoints.
    var storesRequests = false
    /// The model's stored price, for estimating cost when the endpoint reports none.
    var price: ModelPrice? = nil
}

// Contract between the settings work (connections and providers) and the search work
// (Smart Search runtime and search field). The settings work owns these implementations.
extension MeetingStore {
    /// Providers to list in the search field, in display order. Smart Search appears while its
    /// provider is enabled and its connection is ready; Text Search appears only while enabled.
    var availableSearchChoices: [SearchProviderChoice] {
        var choices: [SearchProviderChoice] = [.quick]
        if resolvedSmartSearch() != nil { choices.append(.smart) }
        if settings.isTextSearchEnabled { choices.append(.text) }
        return choices
    }

    /// The default chosen in General settings; each launch starts with it. A default that is not
    /// available now, such as Smart Search without a ready connection, falls back to Quick Search.
    var defaultSearchChoice: SearchProviderChoice {
        let choice = settings.searchChoice(for: settings.defaultProviders.search) ?? .quick
        return availableSearchChoices.contains(choice) ? choice : .quick
    }

    /// Smart Search settings ready to run, or nil while its provider or connection is not ready.
    /// Reads the API key loaded at launch; it never reads Keychain.
    func resolvedSmartSearch() -> SmartSearchConfiguration? {
        settings.smartSearchConfiguration()
    }
}

extension AppSettings {
    /// The search-field choice a General Search default names.
    func searchChoice(for providerID: UUID?) -> SearchProviderChoice? {
        if providerID == TextSearchProvider.id { return .text }
        switch provider(providerID)?.kind {
        case .quickSearch: return .quick
        case .smartSearch: return .smart
        default: return nil
        }
    }

    func smartSearchConfiguration() -> SmartSearchConfiguration? {
        guard let stored = providers.first(where: { $0.kind == .smartSearch }), stored.supports(.search),
            connectionIssue(for: stored) == nil
        else { return nil }
        let provider = resolved(stored)
        guard provider.isEnabled, let endpoint = try? ProviderEndpoint.base(provider.endpoint) else { return nil }
        let model = provider.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { return nil }
        let key = provider.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        return SmartSearchConfiguration(
            providerID: provider.id, providerKey: provider.key, endpoint: endpoint, model: model,
            apiKey: key.isEmpty ? nil : key, limits: provider.searchLimits.agentLimits,
            reasoningEffort: provider.reasoningEffort, storesRequests: provider.storesRequests == true,
            price: modelPrice(for: stored))
    }
}
