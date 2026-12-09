import SwiftUI

/// A connection: where requests go and how they are authorized. Feature settings live on providers.
struct ConnectionPanel: View {
    let addConnection: (ConnectionKind) -> Void
    @Binding var signInTask: Task<Void, Never>?
    @EnvironmentObject private var store: MeetingStore
    @EnvironmentObject private var drafts: ProviderDraftCoordinator
    @ObservedObject private var server = GdayServerService.shared
    @ObservedObject private var health = ProviderHealthStore.shared
    @Binding private var draft: ServiceConnection
    @ViewState private var signingIn = false
    @ViewState private var checkTask: Task<Void, Never>?
    @ViewState private var saveError: String?
    @ViewState private var signInError: String?
    @ViewState private var showsConnectionInfo = false
    @ViewState private var models: [ProviderModel] = []
    @ViewState private var modelListState = ModelListState.idle

    init(
        draft: Binding<ServiceConnection>, addConnection: @escaping (ConnectionKind) -> Void,
        signInTask: Binding<Task<Void, Never>?>
    ) {
        _draft = draft
        self.addConnection = addConnection
        _signInTask = signInTask
    }

    private var saved: ServiceConnection? { store.settings.connection(draft.id) }
    private var hasChanges: Bool { saved != draft }
    private var users: [ServiceProvider] { store.settings.providers(using: draft.id) }

    var body: some View {
        Form {
            Section {
                Label(draft.kind.title, systemImage: draft.kind.systemImage).font(.title2.weight(.semibold))
                TextField("Name", text: $draft.name)
                Toggle("Enabled", isOn: $draft.isEnabled)
            }
            Section("Connection") {
                TextField(draft.kind == .gdayWebsite ? "Website URL" : "Endpoint URL", text: $draft.endpoint)
                    .textContentType(.URL)
                    .help(endpointHelp)
                if draft.kind != .gdayWebsite {
                    SecureField("API Key", text: $draft.apiKey)
                        .help("Create an API key in the service’s account settings.")
                    if draft.kind == .openAICompatible {
                        LabeledContent("Model") { ModelComboBox(text: $draft.model, models: models) }
                        if let modelPrice { ModelPriceText(price: modelPrice) }
                        modelStatus
                        Picker("Reasoning Effort", selection: $draft.reasoningEffort) {
                            Text("Automatic").tag(nil as ReasoningEffort?)
                            Divider()
                            ForEach(ReasoningEffort.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
                        }
                        // Only OpenAI receives `store`; other hosts reject it or keep logs by account setting.
                        if ProviderEndpoint.isOpenAI(draft.endpoint) {
                            Toggle(isOn: $draft.storesRequests) {
                                Text("Store Requests")
                                Text(StoreRequestsText.description)
                            }
                        }
                        Text("Features that use this connection use these settings unless they choose their own.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                else {
                    if server.connected {
                        LabeledContent("Account", value: server.email ?? "Signed In")
                        Button("Sign Out") {
                            Task {
                                do {
                                    try await server.signOut()
                                    startCheck()
                                }
                                catch { signInError = error.localizedDescription }
                            }
                        }
                    }
                    Button(signingIn ? "Signing In…" : "Sign In with Browser…") { signIn() }
                        .disabled(signingIn || draft.endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                statusRow
                if let message = saveError ?? signInError {
                    AppInlineMessage(text: message, systemImage: "exclamationmark.circle", tint: .orange)
                }
            }
            if draft.kind == .runpod {
                Section("Audio Uploads") {
                    Picker("Upload Connection", selection: $draft.uploadConnectionID) {
                        Text("None").tag(nil as UUID?)
                        ForEach(store.settings.connections.filter { $0.kind == .filedrop }) { connection in
                            Text(connection.name).tag(Optional(connection.id))
                        }
                    }
                    if let id = saved?.uploadConnectionID, !hasChanges {
                        let state = health.connectionState(id)
                        AppInlineMessage(
                            text: state.reason ?? state.title,
                            systemImage: state == .checking
                                ? "clock" : state.isReady ? "checkmark.circle.fill" : "exclamationmark.circle.fill",
                            tint: state == .checking ? .secondary : state.isReady ? .green : .orange)
                    }
                    Text(
                        "Audio is uploaded to the selected Filedrop connection for RunPod to download. RunPod charges apply."
                    )
                    .font(.caption).foregroundStyle(.secondary)
                    Button("Add Filedrop Connection…") { addConnection(.filedrop) }
                        .disabled(hasChanges)
                }
            }
            Section("Used By") {
                if users.isEmpty {
                    Text(draft.kind == .filedrop ? usedByFiledropText : "No provider uses this connection.")
                        .foregroundStyle(.secondary)
                }
                ForEach(users) { provider in
                    Button {
                        drafts.select(provider.id) { drafts.confirmLeaving(store: store) }
                    } label: {
                        Label(provider.name, systemImage: provider.kind.systemImage)
                    }
                    .buttonStyle(.link)
                    .help("Open \(provider.name)")
                }
            }
            Section {
                HStack {
                    Button("Save") { saveAndCheck() }
                        .keyboardShortcut("s", modifiers: .command)
                        .disabled(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || signingIn)
                    Button("Check Connection") { startCheck() }
                        .disabled(hasChanges || signingIn || saved?.isEnabled != true)
                    Spacer()
                }
            }
        }
        .formStyle(.grouped)
        // Checks send only credentials and start no billable work, so they may run
        // when the pane opens. Disabled connections are never contacted.
        .task { startCheck() }
        .background(ProviderPanelWindowObserver { if !signingIn { startCheck() } })
        .task(id: modelListKey) { await refreshModels() }
        .onDisappear {
            checkTask?.cancel()
            signInTask?.cancel()
        }
    }

    private var usedByFiledropText: String {
        let runpods = store.settings.connections.filter { $0.kind == .runpod && $0.uploadConnectionID == draft.id }
        return runpods.isEmpty
            ? "No RunPod connection uploads audio here."
            : "Audio uploads for \(runpods.map(\.name).joined(separator: ", "))."
    }

    @ViewBuilder private var statusRow: some View {
        let state: ProviderHealth =
            saved?.isEnabled == false
            ? .notReady("Not checked. This connection is turned off.") : health.connectionState(draft.id)
        HStack(alignment: .top) {
            if state == .checking, !hasChanges {
                ProgressView().controlSize(.small).accessibilityLabel("Checking Connection")
            }
            AppInlineMessage(
                text: hasChanges
                    ? "Save to check changes." : state == .checking ? "Checking Connection…" : state.reason ?? "Ready",
                systemImage: hasChanges
                    ? "pencil.circle"
                    : state.isReady
                        ? "checkmark.circle.fill" : state == .checking ? "clock" : "exclamationmark.circle.fill",
                tint: hasChanges || state == .checking ? .secondary : state.isReady ? .green : .orange)
            Spacer()
            Button {
                showsConnectionInfo.toggle()
            } label: {
                Image(systemName: "info.circle").frame(width: 28, height: 28)
            }
            .buttonStyle(ActionButtonStyle(cornerRadius: 6))
            .accessibilityLabel("About Connection Checks")
            .help("About connection checks")
            .popover(isPresented: $showsConnectionInfo) {
                Text(
                    "Enabled connections are checked when this pane opens, when you save, and when you choose Check Connection. Checks send credentials, not recordings or meeting text."
                )
                .font(.callout)
                .padding()
                .frame(width: 280)
            }
        }
    }

    private enum ModelListState: Equatable {
        case idle, loading, loaded
        case failed(String)
    }

    /// Changes to these fields restart the model list task.
    private var modelListKey: String? {
        draft.kind == .openAICompatible
            ? [draft.endpoint, draft.apiKey, String(draft.isEnabled)].joined(separator: "\n") : nil
    }

    /// The chosen model's price: from the list retrieved this session, else the stored one.
    private var modelPrice: ModelPrice? {
        let model = draft.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { return nil }
        if let listed = models.first(where: { $0.id == model }) { return listed.price }
        return saved?.price(endpoint: draft.endpoint.trimmingCharacters(in: .whitespacesAndNewlines), model: model)
    }

    @ViewBuilder private var modelStatus: some View {
        let model = draft.model.trimmingCharacters(in: .whitespacesAndNewlines)
        switch modelListState {
        case .loading:
            Text("Loading Models…").font(.caption).foregroundStyle(.secondary)
        case .failed(let message):
            AppInlineMessage(
                text: "Couldn’t load the model list. \(message) Type a model name instead.",
                systemImage: "exclamationmark.circle", tint: .orange
            )
        case .idle, .loaded:
            if !model.isEmpty, !models.isEmpty, !models.contains(where: { $0.id == model }) {
                Label("\(model) (not listed)", systemImage: "questionmark.circle")
                    .font(.caption).foregroundStyle(.secondary)
                    .help("This connection’s model list does not include this model. It is used as entered.")
            }
            else if models.isEmpty,
                draft.endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || draft.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                Text("Enter the endpoint URL and API key to choose from the connection’s models.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// Shows the cached list at once, then refreshes it when policy allows. Typing
    /// restarts this task, which cancels the pending request and debounce.
    private func refreshModels() async {
        guard draft.kind == .openAICompatible else { return }
        let target = draft
        let fingerprint = ProviderModelList.fingerprint(endpoint: target.endpoint)
        if let cached = store.providerModelCache.entry(providerID: target.id, fingerprint: fingerprint) {
            models = cached.value
            modelListState = .loaded
        }
        else {
            models = []
            modelListState = .idle
        }
        let plan = ProviderModelListPolicy.plan(
            draft: (target.endpoint, target.apiKey), saved: saved.map { ($0.endpoint, $0.apiKey) },
            enabled: saved?.isEnabled == true)
        switch plan {
        case .none: return
        case .immediate: break
        case .debounced:
            do { try await Task.sleep(for: ProviderModelListPolicy.debounce) }
            catch { return }
        }
        modelListState = .loading
        do {
            let fetched = try await store.retrieveModelList(
                targetID: target.id, name: target.name, endpoint: target.endpoint, apiKey: target.apiKey,
                listID: target.id)
            guard !Task.isCancelled else { return }
            models = fetched
            modelListState = .loaded
        }
        catch {
            guard !Task.isCancelled else { return }
            modelListState = .failed(error.localizedDescription)
        }
    }

    private var endpointHelp: String {
        switch draft.kind {
        case .runpod:
            "In the RunPod console, open Serverless, select the endpoint, then copy its base URL from the API tab."
        case .openAICompatible:
            "Copy the API base URL from the service’s documentation, including the API version path."
        case .gdayWebsite:
            "Enter the address of the Gday Meetings website that hosts this account."
        case .filedrop:
            "Enter the Filedrop service base URL supplied by the service administrator."
        }
    }

    @discardableResult private func saveAndCheck() -> Bool {
        if let error = store.saveConnection(draft) {
            saveError = error
            return false
        }
        drafts.clear(draft.id)
        saveError = nil
        startCheck()
        return true
    }

    /// Checks the connection, then the providers that use it, so a newly ready provider can
    /// become a default under the first-provider rule.
    private func startCheck() {
        checkTask?.cancel()
        guard let connection = saved, connection.isEnabled else { return }
        signInError = nil
        checkTask = Task {
            await store.refreshConnection(connection.id)
            if let upload = connection.uploadConnectionID {
                await ProviderHealthStore.shared.checkConnection(upload, settings: store.settings)
            }
        }
    }

    private func signIn() {
        guard saveAndCheck() else { return }
        signingIn = true
        signInTask = Task {
            defer { signingIn = false }
            do {
                try await server.signIn(origin: draft.endpoint)
                try Task.checkCancellation()
                startCheck()
            }
            catch {
                guard !Task.isCancelled else { return }
                signInError = error.localizedDescription
            }
        }
    }
}
