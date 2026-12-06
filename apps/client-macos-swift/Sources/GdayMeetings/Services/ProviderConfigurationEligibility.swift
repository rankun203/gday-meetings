import Foundation

/// Configuration requirements for choosing task defaults. Connection status is
/// checked separately and never prevents saving a provider for later setup.
enum ProviderConfigurationEligibility {
    static func canSelect(_ provider: ServiceProvider, for capability: ProviderCapability, settings: AppSettings)
        -> Bool
    {
        guard provider.supports(capability), hasText(provider.name) else { return false }
        switch provider.kind {
        case .appleSpeech, .quickSearch: return true
        case .speakerLabeling: return capability == .diarization
        case .smartSearch, .summarization, .runpod, .gdayWebsite: break
        }
        guard settings.connectionIssue(for: provider) == nil else { return false }
        let resolved = settings.resolved(provider)
        guard resolved.isEnabled, (try? ProviderEndpoint.base(resolved.endpoint)) != nil else { return false }
        switch provider.kind {
        case .runpod:
            guard (try? ProviderEndpoint.runpod(resolved.endpoint)) != nil, hasText(resolved.apiKey),
                let upload = settings.connection(resolved.uploadProviderID)
            else { return false }
            return upload.kind == .filedrop && upload.isEnabled && hasText(upload.apiKey)
                && (try? ProviderEndpoint.base(upload.endpoint)) != nil
        // connectionIssue already requires an endpoint, a model and, except on this Mac, an API key.
        case .smartSearch, .summarization: return hasText(resolved.model)
        case .gdayWebsite: return true
        case .appleSpeech, .quickSearch, .speakerLabeling: return false
        }
    }

    private static func hasText(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
