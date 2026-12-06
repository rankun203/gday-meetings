import Foundation
import Testing

@testable import GdayMeetings

@MainActor
struct ProviderDraftCoordinatorTests {
    private func settings(_ providers: [ServiceProvider], connections: [ServiceConnection] = []) -> AppSettings {
        var settings = AppSettings()
        settings.providers = providers
        settings.connections = connections
        return settings
    }

    @Test(arguments: [ServiceProviderKind.runpod, .summarization, .smartSearch, .speakerLabeling, .quickSearch])
    func cancelAndFailedSaveRetainDraft(kind: ServiceProviderKind) {
        let coordinator = ProviderDraftCoordinator()
        let saved = ServiceProvider(kind: kind)
        let savedSettings = settings([saved])
        var edited = saved
        edited.name = "Synthetic edited provider"
        edited.apiKey = "synthetic-secret"
        if kind == .quickSearch {
            edited.quickSearch = .init(
                semanticModel: .granite311M, speakerMatchBoost: 0.15)
        }
        coordinator.update(edited)
        #expect(coordinator.hasChanges(in: savedSettings))
        var writes = 0
        #expect(
            !coordinator.resolve(.cancel, saved: savedSettings) { _ in
                writes += 1
                return true
            })
        #expect(writes == 0)
        #expect(
            !coordinator.resolve(.save, saved: savedSettings) { _ in
                writes += 1
                return false
            })
        #expect(writes == 1)
        #expect(coordinator.draft(for: saved) == edited)
        #expect(saved.apiKey.isEmpty)
        #expect(
            coordinator.resolve(.discard, saved: savedSettings) { _ in
                writes += 1
                return true
            })
        #expect(writes == 1)
        #expect(coordinator.draft(for: saved) == saved)
    }

    @Test func saveCommitsNormalizedDraftsAndPreservesOthers() {
        let coordinator = ProviderDraftCoordinator()
        let first = ServiceConnection(kind: .filedrop)
        var second = ServiceConnection(kind: .openAICompatible)
        second.name = " Untouched connection "
        second.endpoint = " https://untouched.example.invalid "
        let provider = ServiceProvider(kind: .summarization)
        var edited = first
        edited.name = "  Synthetic upload  "
        edited.endpoint = " https://upload.example.invalid "
        coordinator.update(edited)
        var renamed = provider
        renamed.name = " Synthetic summaries "
        coordinator.update(renamed)
        let saved = settings([provider], connections: [first, second])
        var committed = AppSettings()
        #expect(
            coordinator.resolve(.save, saved: saved) {
                committed = $0
                return true
            })
        #expect(committed.connections.first?.name == "Synthetic upload")
        #expect(committed.connections.first?.endpoint == "https://upload.example.invalid")
        #expect(committed.connections.last == second)
        #expect(committed.providers.first?.name == "Synthetic summaries")
        #expect(!coordinator.hasChanges(in: committed))
    }

    @Test func invalidDraftBlocksTransitionWithoutWriting() {
        let coordinator = ProviderDraftCoordinator()
        let saved = ServiceConnection(kind: .runpod)
        var edited = saved
        edited.name = "   "
        coordinator.update(edited)
        var wrote = false
        #expect(
            !coordinator.resolve(.save, saved: settings([], connections: [saved])) { _ in
                wrote = true
                return true
            })
        #expect(!wrote)
        #expect(coordinator.draft(for: saved).name == "   ")
    }

    @Test func repairRequestReplacesRetainedSelectionOnlyAfterAuthorization() {
        let coordinator = ProviderDraftCoordinator()
        let previous = ServiceProvider(kind: .runpod)
        let requested = ServiceConnection(kind: .filedrop)
        coordinator.selection = previous.id
        coordinator.update(previous)
        coordinator.select(requested.id) { false }
        #expect(coordinator.selection == previous.id)
        coordinator.select(requested.id) { true }
        #expect(coordinator.selection == requested.id)
        var askedAgain = false
        coordinator.select(requested.id) {
            askedAgain = true
            return false
        }
        #expect(!askedAgain)
        #expect(coordinator.selection == requested.id)
    }

    /// Image Input is a draft like other fields, and it describes one endpoint and model.
    @Test func imageInputIsADraftScopedToItsModel() throws {
        let coordinator = ProviderDraftCoordinator()
        var connection = ServiceConnection(kind: .openAICompatible)
        connection.endpoint = "https://llm.example.invalid/v1"
        connection.model = "synthetic-vision"
        connection.setImageSupport(false, endpoint: connection.endpoint, model: "synthetic-text")
        var summarization = ServiceProvider(kind: .summarization)
        summarization.connectionID = connection.id
        let saved = settings([ThisMacProvider.record(), summarization], connections: [connection])
        #expect(coordinator.imageInput(for: summarization, in: saved) == nil)
        coordinator.setImageInput(true, for: summarization, in: saved)
        #expect(coordinator.imageInput(for: summarization, in: saved) == true)
        // Leaving the pane now asks to save.
        #expect(coordinator.hasChanges(in: saved))
        let applied = try #require(coordinator.applied(to: saved))
        #expect(applied.connections[0].imageSupport(endpoint: connection.endpoint, model: "synthetic-vision") == true)
        // After choosing another model, the choice no longer applies and the new model keeps its fact.
        var edited = summarization
        edited.model = "synthetic-text"
        coordinator.update(edited)
        #expect(coordinator.imageInput(for: edited, in: saved) == false)
        let reapplied = try #require(coordinator.applied(to: saved))
        #expect(reapplied.connections[0].imageSupport(endpoint: connection.endpoint, model: "synthetic-text") == false)
        #expect(reapplied.connections[0].imageSupport(endpoint: connection.endpoint, model: "synthetic-vision") == nil)
    }
}
