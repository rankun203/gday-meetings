import Foundation

/// Quick Search settings: the semantic model, which uses managed local assets, and ranking.
struct QuickSearchConfiguration: Codable, Equatable, Sendable {
    var semanticModel: SemanticModelID?
    var speakerMatchBoost: Double?
    var selectedModel: SemanticModelID { semanticModel ?? .granite97M }
    var boost: Double {
        let value = speakerMatchBoost ?? 0.1
        return value.isFinite ? min(0.2, max(0, value)) : 0.1
    }
}
