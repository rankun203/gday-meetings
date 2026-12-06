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

    @Test func providerAndSearchDefaultsRoundTrip() throws {
        let fresh = AppSettings()
        let quick = try #require(fresh.providers.first { $0.kind == .quickSearch })
        #expect(fresh.defaultProviders.search == quick.id)
        #expect(fresh.providers.contains { $0.kind == .smartSearch })
        var provider = ServiceProvider(kind: .quickSearch)
        provider.quickSearch = .init(
            semanticModel: .granite311M, speakerMatchBoost: 0.15)
        var settings = fresh
        settings.providers = [ThisMacProvider.record(), provider]
        settings.selectProvider(provider.id, for: .search)
        let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        #expect(restored.providers.first { $0.kind == .quickSearch } == provider)
        #expect(restored.selectedProvider(for: .search) == provider.id)
        #expect(restored.selectedSearchProvider == provider)
        #expect(!provider.kind.isLocalSpeaker)
        #expect(provider.kind.isLocal)
        #expect(provider.kind.capabilities == [.search])
    }

    /// Settings saved before connections existed are migrated by settings_connections.py, not decoded.
    @Test func settingsWithoutConnectionsFailToDecode() throws {
        let old = #"""
            {"isTextSearchEnabled":false,"serviceProviders":[{"id":"00000000-0000-0000-0000-000000000001","key":"quick-search","kind":"quickSearch","name":"Quick Search","endpoint":"","model":"","isEnabled":true,"enabledCapabilities":["search"],"quickSearch":{"semanticModel":"granite97M"}}]}
            """#
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(AppSettings.self, from: Data(old.utf8)) }
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8)) }
    }

    @Test func textSearchSwitchRoundTripsAndQuickAndSmartSearchAreRestored() throws {
        var settings = AppSettings()
        #expect(!settings.isTextSearchEnabled)
        settings.isTextSearchEnabled = true
        settings.providers = [ThisMacProvider.record()]
        let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        #expect(restored.isTextSearchEnabled)
        // Quick Search, Smart Search and Summarization can't be removed, so a file without them gets them back.
        #expect(Set(restored.providers.map(\.kind)) == [.appleSpeech, .quickSearch, .smartSearch, .summarization])
    }

    @Test(arguments: ["text", "fusion", "semantic"])
    func obsoleteModeCannotOverrideGeneralProviderSelection(_ mode: String) throws {
        let first = ServiceProvider(kind: .quickSearch)
        let selected = ServiceProvider(kind: .quickSearch, among: [first])
        var settings = AppSettings()
        settings.providers = [ThisMacProvider.record(), first, selected]
        settings.selectProvider(selected.id, for: .search)
        var saved = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
        saved["defaultSearchMode"] = mode

        let restored = try JSONDecoder().decode(AppSettings.self, from: JSONSerialization.data(withJSONObject: saved))

        #expect(restored.selectedSearchProvider == selected)
        let encoded = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(restored)) as? [String: Any])
        #expect(encoded["defaultSearchMode"] == nil)
    }

    @Test func disabledQuickSearchIsNotUsed() {
        var quick = ServiceProvider(kind: .quickSearch)
        quick.isEnabled = false
        var settings = AppSettings()
        settings.providers = [ThisMacProvider.record(), quick]
        settings.selectProvider(quick.id, for: .search)
        #expect(settings.selectedSearchProvider == nil)
        settings.providers[1].isEnabled = true
        // Quick Search also serves Smart Search, so it is used whichever search is the default.
        settings.selectProvider(nil, for: .search)
        #expect(settings.selectedSearchProvider?.id == quick.id)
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
        #expect(ProviderConfigurationEligibility.canSelect(provider, for: .search, settings: AppSettings()))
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
