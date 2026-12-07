import AppKit
import Combine
import SwiftUI

/// Providers (how a feature is done) first, then connections (where requests go).
struct ServiceProvidersView: View {
    @EnvironmentObject private var store: MeetingStore
    @ObservedObject private var health = ProviderHealthStore.shared
    @EnvironmentObject private var drafts: ProviderDraftCoordinator
    @ViewState private var listSelection: UUID?
    private var selection: UUID? {
        get { drafts.selection }
        nonmutating set {
            guard newValue != drafts.selection else { return }
            if drafts.confirmLeaving(store: store) { drafts.selection = newValue }
        }
    }
    @ViewState private var confirmsRemoval = false
    @ViewState private var saveError: String?
    @ViewState private var isRemoving = false
    @ViewState private var signInTask: Task<Void, Never>?

    /// Text Search is built in and listed after the stored search providers.
    private var providerRows: [UUID] {
        var ids = store.settings.providers.map(\.id)
        let lastSearch = ids.lastIndex { id in store.settings.provider(id)?.kind.capabilities.contains(.search) == true
        }
        ids.insert(TextSearchProvider.id, at: lastSearch.map { $0 + 1 } ?? ids.endIndex)
        return ids
    }
    private var selectedProvider: ServiceProvider? { store.settings.provider(selection) }
    private var selectedConnection: ServiceConnection? { store.settings.connection(selection) }
    private var canRemove: Bool {
        selectedConnection != nil || selectedProvider?.kind.isRemovable == true
    }

    var body: some View {
        HStack(spacing: AppTheme.contentSpacing) {
            VStack(spacing: 0) {
                List(selection: $listSelection) {
                    Section("Providers") {
                        ForEach(providerRows, id: \.self) { id in
                            if id == TextSearchProvider.id {
                                SidebarItemLabel(
                                    title: "Text Search",
                                    subtitle: store.settings.isTextSearchEnabled ? "Built In" : "Disabled",
                                    systemImage: "text.magnifyingglass"
                                )
                                .tag(id).padding(.vertical, 4)
                            }
                            else if let provider = store.settings.provider(id) {
                                ProviderReadinessRow(provider: provider, selectProvider: { selection = provider.id })
                                    .tag(id).padding(.vertical, 4)
                            }
                        }
                    }
                    Section("Connections") {
                        ForEach(store.settings.connections) { connection in
                            ConnectionRow(connection: connection).tag(connection.id).padding(.vertical, 4)
                        }
                        if store.settings.connections.isEmpty {
                            Text("Add a connection with the Add (+) menu.")
                                .font(.caption).foregroundStyle(.secondary).selectionDisabled()
                        }
                    }
                    ListCountFooter(
                        text: ListCountFooter.text(
                            count: providerRows.count + store.settings.connections.count,
                            singular: "Item", plural: "Items")
                    )
                    .selectionDisabled()
                }
                .scrollContentBackground(.hidden)
                .listStyle(.sidebar)
                HStack {
                    addMenu
                    Button {
                        confirmsRemoval = true
                    } label: {
                        Image(systemName: "minus")
                    }
                    .buttonStyle(.borderless).modifier(ActionHover(cornerRadius: 4)).disabled(!canRemove)
                    .accessibilityLabel(selectedConnection == nil ? "Remove Provider" : "Remove Connection")
                    .help(selectedConnection == nil ? "Remove Provider" : "Remove Connection")
                    Spacer()
                }.padding(12)
            }
            .frame(width: 280)
            .modifier(AppChromeSurface(shape: RoundedRectangle(cornerRadius: AppTheme.cornerRadius)))
            detail
        }
        .disabled(isRemoving)
        .overlay(alignment: .bottom) {
            if isRemoving {
                ProgressView("Removing…").padding()
            }
        }
        .onAppear {
            consumeProviderRequest()
            selection = selection ?? ThisMacProvider.id
            listSelection = selection
        }
        .onChange(of: listSelection) { _, proposed in
            selection = proposed
            // Write the committed value back after a rejected native selection.
            // Denying the binding setter alone leaves AppKit's highlight stale.
            listSelection = selection
        }
        .onChange(of: drafts.selection) { _, committed in listSelection = committed }
        .onChange(of: health.settingsProviderID) { _, _ in consumeProviderRequest() }
        .alert(
            "Couldn’t Update Providers",
            isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })
        ) {
            Button("OK") { saveError = nil }
        } message: {
            Text(saveError ?? "")
        }
        .confirmationDialog(
            selectedConnection == nil ? "Remove Provider?" : "Remove Connection?", isPresented: $confirmsRemoval
        ) {
            Button(selectedConnection == nil ? "Remove Provider" : "Remove Connection", role: .destructive) {
                removeSelected()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(removalMessage)
        }
    }

    @ViewBuilder private var detail: some View {
        if selection == TextSearchProvider.id {
            TextSearchProviderView(status: store.libraryDataStatus)
        }
        else if let connection = selectedConnection {
            ConnectionPanel(draft: connectionBinding(connection), addConnection: add, signInTask: $signInTask)
                .id(connection.id)
        }
        else if let provider = selectedProvider {
            switch provider.kind {
            case .appleSpeech: ThisMacProviderView()
            case .quickSearch: QuickSearchProviderView(draft: draftBinding(provider)).id(provider.id)
            case .speakerLabeling: LocalSpeakerProviderView(draft: draftBinding(provider)).id(provider.id)
            case .smartSearch: SmartSearchProviderView(draft: draftBinding(provider)).id(provider.id)
            case .summarization: SummarizationProviderView(draft: draftBinding(provider)).id(provider.id)
            case .runpod, .gdayWebsite: WorkerProviderView(draft: draftBinding(provider)).id(provider.id)
            }
        }
        else {
            ContentUnavailableView {
                Label("Service Providers", systemImage: "server.rack")
            } description: {
                Text("Choose a provider or connection.")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var addMenu: some View {
        Menu {
            Section("Connections") {
                ForEach(ConnectionKind.allCases) { kind in
                    Button {
                        add(kind)
                    } label: {
                        Label(kind.title, systemImage: kind.systemImage)
                    }
                    .disabled(kind == .gdayWebsite && store.settings.connections.contains { $0.kind == kind })
                }
            }
            Section("Providers") {
                if !store.settings.providers.contains(where: { $0.kind == .speakerLabeling }) {
                    Button {
                        add(.speakerLabeling)
                    } label: {
                        Label(
                            ServiceProviderKind.speakerLabeling.title,
                            systemImage: ServiceProviderKind.speakerLabeling.systemImage)
                    }
                }
            }
        } label: {
            Image(systemName: "plus")
        }
        .menuStyle(.borderlessButton).fixedSize().modifier(ActionHover(cornerRadius: 4))
        .accessibilityLabel("Add Provider or Connection").help("Add Provider or Connection")
    }

    private var removalMessage: String {
        if let connection = selectedConnection {
            let users = store.settings.providers(using: connection.id).map(\.name)
            let base = "This removes the connection and its saved API key from this Mac. Meetings and files are kept."
            return users.isEmpty ? base : base + " Used by: \(users.joined(separator: ", "))."
        }
        return selectedProvider?.kind.isLocal == true
            ? "This removes the provider configuration. Downloaded models and meetings are kept."
            : "This removes the provider configuration. Its connection, meetings and files are kept."
    }

    private func consumeProviderRequest() {
        guard let id = health.settingsProviderID else { return }
        // Consume before presentation so Cancel does not leave a stale request
        // that overrides the retained selection when Settings reopens.
        health.settingsProviderID = nil
        drafts.select(id) { drafts.confirmLeaving(store: store) }
    }

    private func draftBinding(_ provider: ServiceProvider) -> Binding<ServiceProvider> {
        Binding(
            get: { drafts.draft(for: store.settings.provider(provider.id) ?? provider) },
            set: { drafts.update($0) })
    }

    private func connectionBinding(_ connection: ServiceConnection) -> Binding<ServiceConnection> {
        Binding(
            get: { drafts.draft(for: store.settings.connection(connection.id) ?? connection) },
            set: { drafts.update($0) })
    }

    private func commit(_ change: (inout AppSettings) -> Void) -> Bool {
        let previous = store.settings
        change(&store.settings)
        guard store.saveSettings() else {
            store.settings = previous
            saveError = store.errorMessage
            return false
        }
        return true
    }

    /// Adds a connection, and for worker connections the provider that runs on it.
    private func add(_ kind: ConnectionKind) {
        guard drafts.confirmLeaving(store: store) else { return }
        let connection = ServiceConnection(kind: kind)
        guard commit({ $0.addConnection(connection) }) else { return }
        selection = connection.id
    }

    private func add(_ kind: ServiceProviderKind) {
        guard drafts.confirmLeaving(store: store) else { return }
        let provider = store.settings.newProvider(kind: kind)
        guard commit({ $0.providers.append(provider) }) else { return }
        selection = provider.id
    }

    private func removeSelected() {
        guard drafts.confirmLeaving(store: store) else { return }
        guard !isRemoving, let selection, canRemove else { return }
        let connection = selectedConnection
        isRemoving = true
        signInTask?.cancel()
        Task {
            defer { isRemoving = false }
            if connection?.kind == .gdayWebsite {
                do { try await GdayServerService.shared.signOut() }
                catch {
                    saveError = error.localizedDescription
                    return
                }
            }
            guard
                commit({ settings in
                    if connection != nil {
                        settings.removeConnection(selection)
                    }
                    else {
                        settings.removeProvider(selection)
                    }
                })
            else { return }
            self.selection = ThisMacProvider.id
        }
    }
}

/// A connection row with its name, kind or Disabled, and a readiness hint.
private struct ConnectionRow: View {
    @ObservedObject private var health = ProviderHealthStore.shared
    let connection: ServiceConnection

    var body: some View {
        HStack(spacing: 4) {
            SidebarItemLabel(
                title: connection.name,
                subtitle: !connection.isEnabled
                    ? "Disabled" : connection.name != connection.kind.title ? connection.kind.title : nil,
                systemImage: connection.kind.systemImage)
            Spacer(minLength: 0)
            if connection.isEnabled, let reason = health.connectionResults[connection.id]?.reason {
                Image(systemName: "info.circle").foregroundStyle(.orange)
                    .frame(width: 28, height: 28)
                    .help(reason)
                    .accessibilityLabel("Connection issue: \(reason)")
            }
            else {
                Color.clear.frame(width: 28, height: 28).accessibilityHidden(true)
            }
        }
    }
}

extension AppSettings {
    /// Adds a connection; RunPod and website connections also get the provider that runs on them.
    mutating func addConnection(_ connection: ServiceConnection) {
        connections.append(connection)
        if let kind = connection.kind.workerProvider {
            var provider = newProvider(kind: kind)
            provider.connectionID = connection.id
            providers.append(provider)
        }
    }

    mutating func removeProvider(_ id: UUID) {
        guard let provider = provider(id), provider.kind.isRemovable else { return }
        providers.removeAll { $0.id == id }
        for capability in ProviderCapability.allCases where selectedProvider(for: capability) == id {
            // Clearing keeps the capability initialized, so the first-provider rule leaves it to the person.
            selectProvider(nil, for: capability)
        }
    }

    /// Removes a connection. Worker providers created with it go too; LLM providers set to it
    /// return to Automatic, and RunPod connections that uploaded to it lose that choice.
    mutating func removeConnection(_ id: UUID) {
        let workers = providers.filter { $0.connectionID == id && !$0.kind.allowsOverrides }.map(\.id)
        for worker in workers { removeProvider(worker) }
        for index in providers.indices where providers[index].connectionID == id {
            providers[index].connectionID = nil
        }
        for index in connections.indices where connections[index].uploadConnectionID == id {
            connections[index].uploadConnectionID = nil
        }
        connections.removeAll { $0.id == id }
    }
}

/// Settings windows can keep their SwiftUI view alive while closed. Observe the
/// containing window so reopening it also refreshes the selected provider.
struct ProviderPanelWindowObserver: NSViewRepresentable {
    let onBecomeKey: () -> Void

    func makeNSView(context: Context) -> ProviderPanelWindowView {
        let view = ProviderPanelWindowView()
        view.onBecomeKey = onBecomeKey
        return view
    }

    func updateNSView(_ nsView: ProviderPanelWindowView, context: Context) {
        nsView.onBecomeKey = onBecomeKey
    }

    static func dismantleNSView(_ nsView: ProviderPanelWindowView, coordinator: ()) {
        NotificationCenter.default.removeObserver(nsView)
        nsView.onBecomeKey = nil
    }
}

final class ProviderPanelWindowView: NSView {
    var onBecomeKey: (() -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        if let window {
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowBecameKey), name: NSWindow.didBecomeKeyNotification, object: window)
        }
    }

    @objc private func windowBecameKey() {
        guard !isHiddenOrHasHiddenAncestor else { return }
        onBecomeKey?()
    }
}
