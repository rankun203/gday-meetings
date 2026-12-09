import AppKit
import Combine
import Foundation

/// App-owned drafts survive Settings window closure without saving credentials.
/// Providers and connections share one selection, because both appear in one list.
@MainActor
final class ProviderDraftCoordinator: ObservableObject {
    enum Decision { case save, discard, cancel }
    @Published var selection: UUID?
    @Published private var drafts: [UUID: ServiceProvider] = [:]
    @Published private var connectionDrafts: [UUID: ServiceConnection] = [:]
    /// Image Input choices by provider ID. Each describes one endpoint and model, so a choice made
    /// for one model never applies to another after the provider's model or connection changes.
    @Published private var imageDrafts: [UUID: ImageInputDraft] = [:]
    struct ImageInputDraft: Equatable {
        var connectionID: UUID
        var endpoint: String
        var model: String
        var supportsImages: Bool?
    }
    private var isConfirming = false

    func draft(for saved: ServiceProvider) -> ServiceProvider {
        drafts[saved.id]?.keepingRecorded(of: saved) ?? saved
    }
    func update(_ provider: ServiceProvider) { drafts[provider.id] = provider }
    func draft(for saved: ServiceConnection) -> ServiceConnection {
        connectionDrafts[saved.id]?.keepingFacts(of: saved) ?? saved
    }
    func update(_ connection: ServiceConnection) { connectionDrafts[connection.id] = connection }
    func clear(_ id: UUID) {
        drafts.removeValue(forKey: id)
        connectionDrafts.removeValue(forKey: id)
        imageDrafts.removeValue(forKey: id)
    }

    /// The Image Input choice shown for a provider: its draft when it describes the provider's current
    /// endpoint and model, otherwise the fact saved on the connection.
    func imageInput(for provider: ServiceProvider, in settings: AppSettings) -> Bool? {
        guard let target = imageTarget(for: provider, in: settings) else { return nil }
        if let draft = imageDrafts[provider.id], draft.matches(target) { return draft.supportsImages }
        return settings.connection(target.connectionID)?.imageSupport(endpoint: target.endpoint, model: target.model)
    }
    func setImageInput(_ value: Bool?, for provider: ServiceProvider, in settings: AppSettings) {
        guard var target = imageTarget(for: provider, in: settings) else { return }
        target.supportsImages = value
        imageDrafts[provider.id] = target
    }
    /// The connection with this provider's Image Input draft written, or nil when the draft is stale
    /// or matches the saved fact.
    func imageInputChange(for provider: ServiceProvider, in settings: AppSettings) -> ServiceConnection? {
        guard let draft = imageDrafts[provider.id], let target = imageTarget(for: provider, in: settings),
            draft.matches(target), var connection = settings.connection(target.connectionID),
            connection.imageSupport(endpoint: draft.endpoint, model: draft.model) != draft.supportsImages
        else { return nil }
        connection.setImageSupport(draft.supportsImages, endpoint: draft.endpoint, model: draft.model)
        return connection
    }
    /// The trimmed endpoint and model, as saves store them, so a choice made while a name is padded
    /// matches the provider after saving.
    private func imageTarget(for provider: ServiceProvider, in settings: AppSettings) -> ImageInputDraft? {
        var normalized = provider
        normalized.normalizeOverrides()
        let resolved = settings.resolved(normalized)
        guard let connection = settings.connection(for: provider), !resolved.model.isEmpty else { return nil }
        return ImageInputDraft(
            connectionID: connection.id, endpoint: resolved.endpoint, model: resolved.model, supportsImages: nil)
    }
    func select(_ id: UUID, authorize: () -> Bool) {
        guard id != selection, authorize() else { return }
        selection = id
    }
    func hasChanges(in settings: AppSettings) -> Bool {
        settings.providers.contains { provider in
            drafts[provider.id].map { $0.keepingRecorded(of: provider) != provider } ?? false
        }
            || settings.connections.contains { connection in
                connectionDrafts[connection.id].map { $0.keepingFacts(of: connection) != connection } ?? false
            }
            || settings.providers.contains { provider in
                imageInputChange(for: draft(for: provider), in: settings) != nil
            }
    }

    /// Settings with every draft applied, names and endpoints trimmed; nil when a name is empty.
    func applied(to saved: AppSettings) -> AppSettings? {
        var settings = saved
        settings.providers = saved.providers.map { provider in
            guard var value = drafts[provider.id]?.keepingRecorded(of: provider) else { return provider }
            value.name = value.name.trimmingCharacters(in: .whitespacesAndNewlines)
            value.normalizeOverrides()
            return value
        }
        settings.connections = saved.connections.map { connection in
            guard var value = connectionDrafts[connection.id]?.keepingFacts(of: connection) else { return connection }
            value.name = value.name.trimmingCharacters(in: .whitespacesAndNewlines)
            value.endpoint = value.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
            value.model = value.model.trimmingCharacters(in: .whitespacesAndNewlines)
            return value
        }
        // Image Input applies to the endpoint and model the edited provider resolves to.
        for provider in settings.providers {
            guard let connection = imageInputChange(for: provider, in: settings),
                let index = settings.connections.firstIndex(where: { $0.id == connection.id })
            else { continue }
            settings.connections[index] = connection
        }
        let names = settings.providers.map(\.name) + settings.connections.map(\.name)
        return names.allSatisfy { !$0.isEmpty } ? settings : nil
    }

    /// A failed write retains every draft and prevents the requested transition.
    func resolve(_ decision: Decision, saved: AppSettings, persist: (AppSettings) -> Bool) -> Bool {
        switch decision {
        case .cancel: return false
        case .discard:
            drafts.removeAll()
            connectionDrafts.removeAll()
            imageDrafts.removeAll()
            return true
        case .save:
            guard let settings = applied(to: saved), persist(settings) else { return false }
            drafts.removeAll()
            connectionDrafts.removeAll()
            imageDrafts.removeAll()
            return true
        }
    }

    func confirmLeaving(store: MeetingStore) -> Bool {
        guard hasChanges(in: store.settings) else { return true }
        guard !isConfirming else { return false }
        isConfirming = true
        defer { isConfirming = false }
        let alert = NSAlert()
        alert.messageText = "Save changes to provider settings?"
        alert.informativeText = "Save your changes, discard them, or cancel to continue editing."
        alert.addButton(withTitle: "Save Changes")
        alert.addButton(withTitle: "Discard Changes")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        let response = alert.runModal()
        let decision: Decision =
            response == .alertFirstButtonReturn ? .save : response == .alertSecondButtonReturn ? .discard : .cancel
        var error: String?
        let accepted = resolve(decision, saved: store.settings) { settings in
            let previous = store.settings
            // One write: newly chosen models get the prices retrieved with their lists.
            store.settings = store.withModelPrices(settings)
            guard store.saveSettings() else {
                store.settings = previous
                error = store.errorMessage ?? "Couldn’t save provider settings. Try again."
                return false
            }
            return true
        }
        if !accepted, decision == .save {
            let failure = NSAlert()
            failure.messageText = "Couldn’t Save Provider Settings"
            failure.informativeText = error ?? "Enter a name for each provider and connection, then save again."
            failure.addButton(withTitle: "OK")
            failure.runModal()
        }
        return accepted
    }
}

extension ProviderDraftCoordinator.ImageInputDraft {
    func matches(_ target: Self) -> Bool {
        connectionID == target.connectionID && endpoint == target.endpoint && model == target.model
    }
}
