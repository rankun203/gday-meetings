import SwiftUI

// Shared sections for provider panes. Every pane uses them in one order: header (name and
// Enabled), Connection, feature settings, Readiness, Used in General, Save. Panes omit
// sections they have no content for.

extension MeetingStore {
    /// Saves one provider draft. Returns an error message when saving fails; settings stay unchanged.
    func saveProvider(_ draft: ServiceProvider) -> String? {
        guard let index = settings.providers.firstIndex(where: { $0.id == draft.id }) else {
            return "This provider was removed."
        }
        var value = draft
        value.name = value.name.trimmingCharacters(in: .whitespacesAndNewlines)
        value.endpoint = value.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.usesCustomEndpoint { value.apiKey = "" }
        let previous = settings
        settings.providers[index] = value
        guard saveSettings() else {
            settings = previous
            return errorMessage ?? "Couldn’t save provider settings. Try again."
        }
        return nil
    }

    /// Saves one connection draft. Returns an error message when saving fails; settings stay unchanged.
    func saveConnection(_ draft: ServiceConnection) -> String? {
        guard let index = settings.connections.firstIndex(where: { $0.id == draft.id }) else {
            return "This connection was removed."
        }
        var value = draft
        value.name = value.name.trimmingCharacters(in: .whitespacesAndNewlines)
        value.endpoint = value.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let previous = settings
        settings.connections[index] = value
        guard saveSettings() else {
            settings = previous
            return errorMessage ?? "Couldn’t save connection settings. Try again."
        }
        return nil
    }
}

/// Symbol, title, Name and Enabled. Built-in panes without a stored name pass nil for `name`.
struct ProviderPaneHeader: View {
    let title: String
    let systemImage: String
    var name: Binding<String>?
    var isEnabled: Binding<Bool>?
    var description: String?

    var body: some View {
        Section {
            Label(title, systemImage: systemImage).font(.title2.weight(.semibold))
            if let name { TextField("Name", text: name) }
            if let isEnabled { Toggle("Enabled", isOn: isEnabled) }
            if let description {
                Text(description).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Lists readiness for each capability the provider offers.
struct ProviderReadinessSection: View {
    @ObservedObject private var health = ProviderHealthStore.shared
    let provider: ServiceProvider
    var note: String?
    var refresh: (() -> Void)?
    var refreshDisabled = false

    var body: some View {
        Section("Readiness") {
            ForEach(ProviderCapability.allCases.filter { provider.kind.capabilities.contains($0) }) { capability in
                ProviderHealthSummary(
                    title: capability.title,
                    health: health.validationState(providerID: provider.id, capability: capability))
            }
            if let note { AppInlineMessage(text: note, systemImage: "info.circle") }
            if let refresh { Button("Refresh", action: refresh).disabled(refreshDisabled) }
        }
    }
}

/// Shows where General uses this provider, so automatic behavior stays configured in one place.
struct ProviderUsedInGeneralSection: View {
    @EnvironmentObject private var store: MeetingStore
    @AppStorage("settingsTab") private var settingsTab = "general"
    let providerID: UUID
    let capabilities: Set<ProviderCapability>

    private var lines: [String] {
        let settings = store.settings
        var lines: [String] = []
        for capability in ProviderCapability.allCases where capabilities.contains(capability) {
            guard settings.selectedProvider(for: capability) == providerID else { continue }
            lines.append("Default for \(capability == .transcription ? "Recorded Transcription" : capability.title)")
            for (title, enabled) in Self.steps(for: capability, settings: settings) {
                lines.append("\(title): \(enabled ? "On" : "Off")")
            }
        }
        return lines
    }

    static func steps(for capability: ProviderCapability, settings: AppSettings) -> [(String, Bool)] {
        switch capability {
        case .liveTranscription: [("Automatically Transcribe (Recording)", settings.showLiveTranscript)]
        case .transcription: [("Automatically Transcribe (After Recording)", settings.autoTranscribe)]
        case .diarization: [("Automatically Diarize", settings.automaticDiarizationEnabled)]
        case .summarization:
            [
                ("Automatically Summarize", settings.autoSummarize),
                ("Automatically Extract To-Dos", settings.autoExtractTodos),
            ]
        case .search, .playback: []
        }
    }

    var body: some View {
        Section("Used in General") {
            if lines.isEmpty {
                Text("Not a default provider.").foregroundStyle(.secondary)
            }
            else {
                ForEach(lines, id: \.self) { Text($0) }
            }
            Button("General Settings…") { settingsTab = "general" }
        }
    }
}

/// Save with its failure message. Save is disabled until something changes.
struct ProviderSaveSection: View {
    let failure: String?
    let canSave: Bool
    let save: () -> Void

    var body: some View {
        Section {
            if let failure { AppInlineMessage(text: failure, systemImage: "exclamationmark.circle", tint: .orange) }
            Button("Save", action: save).keyboardShortcut("s", modifiers: .command).disabled(!canSave)
        }
    }
}

/// Connection choice for providers that send requests. LLM features may also use their own
/// endpoint (with its own API key) or model; worker providers use their connection as is.
struct ProviderConnectionSection<Footer: View>: View {
    @EnvironmentObject private var store: MeetingStore
    @Binding var draft: ServiceProvider
    @ViewBuilder var footer: () -> Footer
    @ViewState private var useCustomEndpoint = false
    @ViewState private var useCustomModel = false
    @ViewState private var models: [ProviderModel] = []

    private var kind: ConnectionKind { draft.kind.connectionKind ?? .openAICompatible }
    private var candidates: [ServiceConnection] { store.settings.connections.filter { $0.kind == kind } }
    private var resolvedConnection: ServiceConnection? { store.settings.connection(for: draft) }
    private var automaticTitle: String {
        store.settings.automaticConnection(for: draft).map { "Automatic (\($0.name))" } ?? "Automatic"
    }

    var body: some View {
        Section("Connection") {
            Picker("Connection", selection: $draft.connectionID) {
                Text(automaticTitle).tag(nil as UUID?)
                ForEach(candidates) { connection in
                    Text(connection.isEnabled ? connection.name : "\(connection.name) (Off)").tag(
                        Optional(connection.id))
                }
            }
            if candidates.isEmpty {
                AppInlineMessage(
                    text:
                        "Add \(kind == .openAICompatible ? "an" : "a") \(kind.title) connection with the Add (+) menu.",
                    systemImage: "info.circle")
            }
            if draft.kind.allowsOverrides {
                Picker("Endpoint URL", selection: customEndpointBinding) {
                    Text("Use Connection").tag(false)
                    Text("Custom").tag(true)
                }
                .pickerStyle(.radioGroup).horizontalRadioGroupLayout()
                if useCustomEndpoint {
                    TextField("Custom Endpoint URL", text: $draft.endpoint).textContentType(.URL)
                        .help("Copy the API base URL from the service’s documentation, including the API version path.")
                    SecureField("API Key", text: $draft.apiKey)
                        .help("This key is used only with the custom endpoint.")
                }
                Picker("Model", selection: customModelBinding) {
                    Text(connectionModelTitle).tag(false)
                    Text("Custom").tag(true)
                }
                .pickerStyle(.radioGroup).horizontalRadioGroupLayout()
                if useCustomModel {
                    LabeledContent("Custom Model") { ModelComboBox(text: $draft.model, models: models) }
                }
            }
            footer()
        }
        .onAppear {
            useCustomEndpoint = !draft.endpoint.isEmpty
            useCustomModel = !draft.model.isEmpty
        }
        .task(id: modelListKey) { await loadModels() }
    }

    private var connectionModelTitle: String {
        let model = useCustomEndpoint ? "" : resolvedConnection?.model ?? ""
        return model.isEmpty ? "Use Connection" : "Use Connection: \(model)"
    }

    private var customEndpointBinding: Binding<Bool> {
        Binding(
            get: { useCustomEndpoint },
            set: { value in
                useCustomEndpoint = value
                if !value {
                    draft.endpoint = ""
                    draft.apiKey = ""
                }
            })
    }

    private var customModelBinding: Binding<Bool> {
        Binding(
            get: { useCustomModel },
            set: { value in
                useCustomModel = value
                if !value { draft.model = "" }
            })
    }

    private var modelListKey: String? {
        guard draft.kind.allowsOverrides, useCustomModel else { return nil }
        let target = store.settings.resolved(draft)
        return [target.endpoint, target.apiKey].joined(separator: "\n")
    }

    /// Lists models for the custom model menu from the cache, or once from the endpoint. Free metadata.
    private func loadModels() async {
        guard modelListKey != nil else { return }
        let target = store.settings.resolved(draft)
        let id = store.modelListID(for: target)
        let fingerprint = ProviderModelList.fingerprint(endpoint: target.endpoint)
        if let cached = store.providerModelCache.entry(providerID: id, fingerprint: fingerprint) {
            models = cached.value
            return
        }
        guard target.isEnabled || draft.usesCustomEndpoint, (try? ProviderEndpoint.base(target.endpoint)) != nil else {
            return
        }
        do { try await Task.sleep(for: ProviderModelListPolicy.debounce) }
        catch { return }
        guard
            let fetched = try? await ProviderModelList.fetch(
                targetID: draft.id, name: draft.name, endpoint: target.endpoint, apiKey: target.apiKey),
            !Task.isCancelled
        else { return }
        models = fetched.value
        store.storeModelList(fetched.value, id: id, fingerprint: fingerprint)
    }
}

extension ProviderConnectionSection where Footer == EmptyView {
    init(draft: Binding<ServiceProvider>) {
        self.init(draft: draft, footer: { EmptyView() })
    }
}
