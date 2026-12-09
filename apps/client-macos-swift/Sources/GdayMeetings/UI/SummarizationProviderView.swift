import SwiftUI

/// Summarization: its own prompt and image handling, sent through an OpenAI-compatible connection.
struct SummarizationProviderView: View {
    @EnvironmentObject private var store: MeetingStore
    @EnvironmentObject private var drafts: ProviderDraftCoordinator
    @Binding var draft: ServiceProvider
    @ViewState private var failure: String?
    @ViewState private var models: [ProviderModel] = []

    private var saved: ServiceProvider? { store.settings.provider(draft.id) }
    private var changed: Bool { saved != draft || drafts.imageInputChange(for: draft, in: store.settings) != nil }
    /// The endpoint and model this provider sends to, which Image Input describes.
    private var target: ServiceProvider { store.settings.resolved(draft) }
    /// 0 Automatic, 1 Supports Images, 2 Text Only. Kept in the draft coordinator, scoped to the
    /// current endpoint and model, so leaving the pane asks to save it like other changes.
    private var imageInput: Binding<Int> {
        Binding(
            get: {
                switch drafts.imageInput(for: draft, in: store.settings) {
                case true: 1
                case false: 2
                case nil: 0
                }
            },
            set: { drafts.setImageInput($0 == 0 ? nil : $0 == 1, for: draft, in: store.settings) })
    }

    var body: some View {
        Form {
            ProviderPaneHeader(
                title: draft.kind.title, systemImage: draft.kind.systemImage, name: $draft.name,
                isEnabled: $draft.isEnabled)
            ProviderConnectionSection(draft: $draft) {
                Text(
                    "Summaries send meeting details, notes, transcripts, people and the Summary Prompt to the connection, including images when Image Input allows them."
                )
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section("Summary Prompt") {
                TextEditor(text: $draft.summaryPrompt)
                    .font(.body)
                    .frame(height: 180)
                    .accessibilityLabel("Summary Prompt")
                Text("Language and current time are added for each meeting.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Restore Default") { draft.summarizationPrompt = nil }
                    .disabled(draft.summarizationPrompt == nil)
            }
            Section("Image Input") {
                Picker("Image Input", selection: imageInput) {
                    Text("Automatic").tag(0)
                    Text("Supports Images").tag(1)
                    Text("Text Only").tag(2)
                }
                .disabled(target.model.isEmpty || store.settings.connection(for: draft) == nil)
                Text(imageInputDescription).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ProviderReadinessSection(
                provider: draft, refresh: { Task { await store.refreshProviderHealth(providerID: draft.id) } },
                refreshDisabled: changed)
            ProviderUsedInGeneralSection(providerID: draft.id, capabilities: draft.kind.capabilities)
            ProviderSaveSection(failure: failure, canSave: changed && !draft.name.isEmpty, save: save)
        }
        .formStyle(.grouped)
        .task(id: target.endpoint + "\n" + target.model) {
            let id = store.modelListID(for: draft)
            models =
                store.providerModelCache.entry(
                    providerID: id, fingerprint: ProviderModelList.fingerprint(endpoint: target.endpoint))?.value ?? []
        }
        .task { await store.refreshProviderHealth(providerID: draft.id) }
    }

    private var imageInputDescription: String {
        let saved = drafts.imageInput(for: draft, in: store.settings)
        if target.model.isEmpty { return "Choose a model to set its image support." }
        let resolution = SummaryImageSupport.resolution(
            saved: saved, learned: store.settings.listFact(for: draft)?.learnedImageSupport, model: target.model,
            models: models)
        // Automatic results name where they came from, so a wrong one can be traced and corrected.
        let source =
            switch resolution?.source {
            case .endpoint: " Detected from the endpoint’s model list."
            case .priceList: " Detected from the LiteLLM model list."
            case .choice, nil: ""
            }
        switch resolution?.supported {
        case true:
            return
                "Summaries include images from Notes, resized to at most 2,400 pixels. Up to 20 images, totaling 20 MB before encoding, are sent to \(target.model)."
                + source
        case false:
            return "Summaries include Notes text only. Images aren’t sent to \(target.model)." + source
        case nil:
            return
                "Image support for \(target.model) is unknown. For notes with images, choose Supports Images if the model accepts them, or Text Only to omit them."
        }
    }

    /// Image support is a fact about the endpoint and model, so it is saved on the connection
    /// where every feature using that model sees it.
    private func save() {
        let previous = store.settings
        if let connection = drafts.imageInputChange(for: draft, in: store.settings),
            let index = store.settings.connections.firstIndex(where: { $0.id == connection.id })
        {
            store.settings.connections[index] = connection
        }
        if let error = store.saveProvider(draft) {
            store.settings = previous
            failure = error
            return
        }
        drafts.clear(draft.id)
        failure = nil
        Task { await store.refreshProviderHealth(providerID: draft.id) }
    }
}
