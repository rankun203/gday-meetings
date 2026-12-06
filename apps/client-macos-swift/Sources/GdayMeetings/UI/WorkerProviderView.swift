import SwiftUI

/// RunPod and Gday Meetings website transcription. The worker behind the connection defines
/// the endpoint, so these providers choose a connection without endpoint or model overrides.
struct WorkerProviderView: View {
    @EnvironmentObject private var store: MeetingStore
    @EnvironmentObject private var drafts: ProviderDraftCoordinator
    @Binding var draft: ServiceProvider
    @ViewState private var failure: String?

    private var saved: ServiceProvider? { store.settings.provider(draft.id) }
    private var hasChanges: Bool { saved != draft }

    var body: some View {
        Form {
            ProviderPaneHeader(
                title: draft.kind.title, systemImage: draft.kind.systemImage, name: $draft.name,
                isEnabled: $draft.isEnabled)
            ProviderConnectionSection(draft: $draft)
            Section("Capabilities") {
                ForEach(ProviderCapability.allCases.filter { draft.kind.capabilities.contains($0) }) { capability in
                    VStack(alignment: .leading, spacing: AppTheme.compactSpacing) {
                        Toggle(capability.title, isOn: capabilityBinding(capability))
                        Text(disclosure(capability)).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            languagesSection
            if draft.kind == .runpod {
                Section("Speaker Association") {
                    VoiceMatchingPolicyControls(
                        policy: Binding(get: { draft.voiceMatchingPolicy }, set: { draft.voiceMatchingPolicy = $0 }))
                }
            }
            ProviderReadinessSection(
                provider: draft, refresh: { Task { await store.refreshProviderHealth(providerID: draft.id) } },
                refreshDisabled: hasChanges)
            ProviderUsedInGeneralSection(providerID: draft.id, capabilities: draft.kind.capabilities)
            ProviderSaveSection(failure: failure, canSave: hasChanges && !draft.name.isEmpty, save: save)
        }
        .formStyle(.grouped)
        .task { await store.refreshProviderHealth(providerID: draft.id) }
    }

    private func capabilityBinding(_ capability: ProviderCapability) -> Binding<Bool> {
        Binding(
            get: { draft.enabledCapabilities.contains(capability) },
            set: { enabled in
                if enabled {
                    draft.enabledCapabilities.insert(capability)
                }
                else {
                    draft.enabledCapabilities.remove(capability)
                }
            })
    }

    private func disclosure(_ capability: ProviderCapability) -> String {
        switch capability {
        case .transcription: "Transcription sends recording audio to this provider."
        case .diarization: "Speaker labels use recording audio to identify when each speaker talks."
        default: ""
        }
    }

    private var languageState: ProviderLanguageState { store.languageState(for: draft.id) }

    /// Website lists load only from this button or the language picker; saving never
    /// loads them. RunPod's list is built in, so it has no Load Languages action.
    private var languagesSection: some View {
        Section("Transcription Languages") {
            if let catalog = ProviderLanguageService.builtInCatalog(for: draft) {
                Label("\(catalog.languages.count) languages · Built in", systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
                    .font(.callout)
            }
            else {
                HStack(alignment: .firstTextBaseline) {
                    AppInlineMessage(text: languageStatus.text, systemImage: languageStatus.icon)
                    Spacer()
                    Button("Load Languages") {
                        Task { await store.refreshProviderLanguages(providerID: draft.id) }
                    }
                    .disabled(hasChanges || saved?.supports(.transcription) != true || languageState == .loading)
                }
            }
        }
    }

    private var languageStatus: (text: String, icon: String) {
        if hasChanges { return ("Save to load languages.", "pencil.circle") }
        guard let saved, saved.isEnabled else {
            return ("Enable this provider to load languages.", "circle.slash")
        }
        guard saved.supports(.transcription) else {
            return ("Turn on Transcription to load languages.", "circle.slash")
        }
        switch languageState {
        case .idle, .builtIn: return ("Not Loaded", "circle.dashed")
        case .loading: return ("Loading Languages…", "clock")
        case .failed(let message): return (message, "exclamationmark.circle.fill")
        case .loaded(let catalog, let fetchedAt):
            let count = catalog.languages.count
            return (
                "\(count) \(count == 1 ? "language" : "languages") · Updated \(fetchedAt.formatted(date: .abbreviated, time: .shortened))",
                "checkmark.circle"
            )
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
