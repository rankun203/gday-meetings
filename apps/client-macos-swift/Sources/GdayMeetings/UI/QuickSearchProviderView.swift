import AppKit
import SwiftUI

struct QuickSearchProviderView: View {
    @EnvironmentObject private var store: MeetingStore
    @EnvironmentObject private var drafts: ProviderDraftCoordinator
    @ObservedObject private var health = ProviderHealthStore.shared
    @ObservedObject private var localModels = LocalModelManager.shared
    @Binding var draft: ServiceProvider
    @ViewState private var failure: String?

    private var changed: Bool { store.settings.providers.first { $0.id == draft.id } != draft }

    var body: some View {
        Form {
            ProviderPaneHeader(
                title: draft.kind.title, systemImage: draft.kind.systemImage, name: $draft.name,
                isEnabled: $draft.isEnabled,
                description: "Searches meeting titles, notes, summaries, and transcripts by meaning on this Mac.")
            Section("Search Model") {
                Picker("Model", selection: modelBinding) {
                    ForEach(SemanticModelID.allCases) { model in Text(model.title).tag(model) }
                }
                LocalModelDownloadView(modelID: configuration.selectedModel.localID)
                Text("Changing models builds a separate search index. Progress appears in Data and Tasks.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("Ranking") {
                LabeledContent(
                    "Speaker Match Boost", value: configuration.boost.formatted(.number.precision(.fractionLength(2))))
                Slider(value: boostBinding, in: 0...0.2, step: 0.01) { Text("Speaker Match Boost") }.labelsHidden()
                Text(
                    "Ranks passages higher when identified people in your query speak in them. Set to 0 to rank by content similarity only."
                )
                .font(.callout).foregroundStyle(.secondary)
            }
            ProviderReadinessSection(
                provider: draft, refresh: { Task { await store.refreshProviderHealth(providerID: draft.id) } },
                refreshDisabled: changed)
            ProviderUsedInGeneralSection(providerID: draft.id, capabilities: draft.kind.capabilities)
            ProviderSaveSection(
                failure: failure,
                canSave: changed && !draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, save: save)
        }
        .formStyle(.grouped)
        .task(id: localModels.state(for: configuration.selectedModel.localID).healthIdentity) {
            await store.refreshProviderHealth(providerID: draft.id)
            store.searchConfigurationChanged()
        }
    }

    private var configuration: QuickSearchConfiguration { draft.quickSearch ?? .init() }
    private var modelBinding: Binding<SemanticModelID> {
        Binding(
            get: { configuration.selectedModel },
            set: { value in
                var next = configuration
                next.semanticModel = value
                draft.quickSearch = next
            })
    }
    private var boostBinding: Binding<Double> {
        Binding(
            get: { configuration.boost },
            set: { value in
                var next = configuration
                next.speakerMatchBoost = value
                draft.quickSearch = next
            })
    }
    private func save() {
        if let error = store.saveProvider(draft) {
            failure = error
            return
        }
        drafts.clear(draft.id)
        failure = nil
        Task { await store.refreshProviderHealth(providerID: draft.id) }
    }
}
