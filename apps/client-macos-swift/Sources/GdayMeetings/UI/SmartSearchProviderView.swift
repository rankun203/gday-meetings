import SwiftUI

/// Smart Search: an agent that searches the library through an OpenAI-compatible connection.
struct SmartSearchProviderView: View {
    @EnvironmentObject private var store: MeetingStore
    @EnvironmentObject private var drafts: ProviderDraftCoordinator
    @ObservedObject private var health = ProviderHealthStore.shared
    @Binding var draft: ServiceProvider
    @ViewState private var failure: String?

    private var changed: Bool { store.settings.provider(draft.id) != draft }
    private var limits: Binding<SmartSearchLimits> {
        Binding(get: { draft.searchLimits }, set: { draft.searchLimits = $0 })
    }
    /// Smart Search still runs without Quick Search; it searches exact text and reads files instead.
    private var quickSearchNote: String? {
        let quick = store.settings.selectedSearchProvider
        let ready = quick.map { health.validationState(providerID: $0.id, capability: .search).isReady }
        return ready == true ? nil : "Searching by meaning needs the Quick Search model."
    }

    var body: some View {
        Form {
            ProviderPaneHeader(
                title: draft.kind.title, systemImage: draft.kind.systemImage, name: $draft.name,
                isEnabled: $draft.isEnabled,
                description:
                    "Plans searches, reads matching passages and ranks meetings. Uses Quick Search, exact text search and the library’s AGENTS.md."
            )
            ProviderConnectionSection(draft: $draft) {
                Text(
                    "Smart Search sends your query, up to 300 People names, and the passages it reads to the connection."
                )
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section("Limits") {
                Stepper(value: limits.maxTurns, in: SmartSearchLimits.turnRange) {
                    LabeledContent("Turns", value: "\(draft.searchLimits.maxTurns)")
                }
                Stepper(value: limits.maxToolCalls, in: SmartSearchLimits.toolCallRange, step: 4) {
                    LabeledContent("Tool Calls", value: "\(draft.searchLimits.maxToolCalls)")
                }
                Stepper(value: limits.timeLimitSeconds, in: SmartSearchLimits.secondsRange, step: 15) {
                    LabeledContent("Time Limit", value: "\(draft.searchLimits.timeLimitSeconds) seconds")
                }
                Stepper(
                    value: limits.maxTotalTokens, in: SmartSearchLimits.tokenRange, step: SmartSearchLimits.tokenStep
                ) {
                    LabeledContent("Max Tokens", value: draft.searchLimits.maxTotalTokens.formatted())
                }
                .help("Input and output tokens across the whole search")
                Text("A search stops at the first limit it reaches and shows the results found so far.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Restore Defaults") { draft.smartSearchLimits = nil }
                    .disabled(draft.smartSearchLimits == nil)
            }
            ProviderReadinessSection(
                provider: draft, note: quickSearchNote,
                refresh: { Task { await store.refreshProviderHealth(providerID: draft.id) } }, refreshDisabled: changed)
            ProviderUsedInGeneralSection(providerID: draft.id, capabilities: draft.kind.capabilities)
            ProviderSaveSection(failure: failure, canSave: changed && !draft.name.isEmpty, save: save)
        }
        .formStyle(.grouped)
        .task {
            await store.refreshProviderHealth(providerID: draft.id)
            if let quick = store.settings.selectedSearchProvider {
                await store.refreshProviderHealth(providerID: quick.id)
            }
        }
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
