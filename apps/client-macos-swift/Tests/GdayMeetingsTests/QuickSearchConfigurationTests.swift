import CryptoKit
import Foundation
import Testing

@testable import GdayMeetings

struct QuickSearchConfigurationTests {
    @Test func semanticInputShapesKeepDocumentsAndLongQueriesComplete() {
        for model in SemanticModelID.allCases {
            #expect(model.inputTokens(isQuery: true, tokenCount: 128) == 128)
            #expect(model.inputTokens(isQuery: true, tokenCount: 129) == 512)
            #expect(model.inputTokens(isQuery: true, tokenCount: 512) == 512)
            #expect(model.inputTokens(isQuery: false, tokenCount: 20) == 512)
            #expect(model.inputTokens(isQuery: false, tokenCount: 512) == 512)
        }
    }

    @Test func providerAndSearchDefaultsRoundTripWithoutAffectingLegacySettings() throws {
        let legacy = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        #expect(legacy.serviceProviders.first?.kind == .quickSearch)
        #expect(legacy.searchProviderID == legacy.serviceProviders.first?.id)
        var provider = ServiceProvider(kind: .quickSearch)
        provider.quickSearch = .init(
            semanticModel: .granite311M, speakerMatchBoost: 0.15)
        var settings = legacy
        settings.serviceProviders = [provider]
        settings.selectProvider(provider.id, for: .search)
        let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        #expect(restored.serviceProviders.first == provider)
        #expect(restored.selectedProvider(for: .search) == provider.id)
        #expect(restored.selectedSearchProvider == provider)
        #expect(!provider.kind.isLocalSpeaker)
        #expect(provider.kind.isLocal)
        #expect(provider.kind.capabilities == [.search])
    }

    /// The shape settings_quick_search.py writes; earlier kinds are migrated by that script, not decoded.
    @Test func migratedSettingsDecodeAndTextSearchSwitchRoundTrips() throws {
        let json = #"""
            {"searchDefaultsVersion":1,"isTextSearchEnabled":false,"serviceProviders":[{"id":"00000000-0000-0000-0000-000000000001","key":"quick-search","kind":"quickSearch","name":"Quick Search","endpoint":"","model":"","isEnabled":true,"enabledCapabilities":["search"],"quickSearch":{"semanticModel":"granite97M"}}]}
            """#
        let settings = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
        #expect(settings.serviceProviders.first?.kind == .quickSearch)
        #expect(settings.serviceProviders.first?.quickSearch?.semanticModel == .granite97M)
        #expect(!settings.isTextSearchEnabled)
        let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        #expect(!restored.isTextSearchEnabled)
        #expect(!AppSettings().isTextSearchEnabled)
        let old = Data(json.replacingOccurrences(of: #""kind":"quickSearch""#, with: #""kind":"localSearch""#).utf8)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(AppSettings.self, from: old) }
    }

    @Test func quickSearchDefaultsMigrateOnceWithoutRestoringRemovedProviders() throws {
        let fresh = AppSettings()
        #expect(fresh.serviceProviders.first?.kind == .quickSearch)
        #expect(fresh.searchProviderID == fresh.serviceProviders.first?.id)
        var migrated = try JSONDecoder().decode(
            AppSettings.self, from: Data(#"{"defaultSearchMode":"text"}"#.utf8))
        let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(migrated))
        #expect(restored.selectedSearchProvider?.kind == .quickSearch)
        #expect(restored.serviceProviders.count == 2)
        #expect(Set(restored.serviceProviders.map(\.kind)) == [.quickSearch, .speakerLabeling])
        #expect(restored.serviceProviders.first { $0.id == restored.diarizationProviderID }?.kind == .speakerLabeling)
        migrated.serviceProviders = []
        let removed = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(migrated))
        #expect(removed.serviceProviders.isEmpty)
    }

    @Test(arguments: ["text", "fusion", "semantic"])
    func obsoleteModeCannotOverrideGeneralProviderSelection(_ mode: String) throws {
        let first = ServiceProvider(kind: .quickSearch)
        let selected = ServiceProvider(kind: .quickSearch, among: [first])
        var settings = AppSettings()
        settings.serviceProviders = [first, selected]
        settings.selectProvider(selected.id, for: .search)
        var saved = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
        saved["defaultSearchMode"] = mode

        let restored = try JSONDecoder().decode(AppSettings.self, from: JSONSerialization.data(withJSONObject: saved))

        #expect(restored.selectedSearchProvider == selected)
        let encoded = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(restored)) as? [String: Any])
        #expect(encoded["defaultSearchMode"] == nil)
    }

    @Test func unavailableSelectedProviderDoesNotFallBackToAnotherProvider() {
        let first = ServiceProvider(kind: .quickSearch)
        var selected = ServiceProvider(kind: .quickSearch)
        selected.isEnabled = false
        var settings = AppSettings()
        settings.serviceProviders = [first, selected]
        settings.selectProvider(selected.id, for: .search)
        #expect(settings.selectedSearchProvider == nil)
        settings.selectProvider(nil, for: .search)
        #expect(settings.selectedSearchProvider == nil)
    }

    @MainActor @Test func managedCoreMLFilesDetermineReadinessWithoutLegacyPaths() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data("synthetic model".utf8)
        let descriptor = LocalModelDescriptor(
            id: .granite97M, title: "Synthetic Embedding", repository: "synthetic/model", revision: "pinned",
            assets: [
                .init(
                    path: "data", remotePath: "data", bytes: Int64(bytes.count),
                    digest: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
            ],
            modelNames: ["SemanticEncoder"])
        let manager = LocalModelManager(
            root: root, descriptor: { _ in descriptor },
            preparer: { _, _ in
                Issue.record("Readiness must not load the model")
                return [:]
            })
        var provider = ServiceProvider(kind: .quickSearch)
        provider.quickSearch = nil
        #expect(ProviderConfigurationEligibility.canSelect(provider, for: .search, providers: [provider]))
        #expect(!(await provider.health(for: .search, settings: AppSettings(), models: manager)).isReady)
        let directory = manager.modelDirectory(for: .granite97M)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try bytes.write(to: directory.appendingPathComponent("data"))
        #expect(await provider.health(for: .search, settings: AppSettings(), models: manager) == .ready)
        provider.quickSearch = .init(semanticModel: .granite97M)
        #expect(await provider.health(for: .search, settings: AppSettings(), models: manager) == .ready)
        try Data("changed".utf8).write(to: directory.appendingPathComponent("data"))
        #expect(!(await provider.health(for: .search, settings: AppSettings(), models: manager)).isReady)
    }

}
