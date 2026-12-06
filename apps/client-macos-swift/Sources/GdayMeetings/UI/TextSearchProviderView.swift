import SwiftUI

/// The built-in Text Search pane. Text Search has no stored provider record, so its switch
/// is an app setting that the search field reads when it lists search providers.
struct TextSearchProviderView: View {
    @EnvironmentObject private var store: MeetingStore
    @ObservedObject var status: LibraryDataStatus
    @ViewState private var failure: String?

    var body: some View {
        Form {
            Section {
                Label("Text Search", systemImage: "text.magnifyingglass").font(.title2.weight(.semibold))
                Toggle("Enabled", isOn: enabledBinding)
                Text(
                    "Finds the words you enter in meeting titles, notes, summaries, and transcripts on this Mac. No model or service account is required."
                )
                .font(.callout).foregroundStyle(.secondary)
                if let failure { AppInlineMessage(text: failure, systemImage: "exclamationmark.circle", tint: .orange) }
            }
            Section("Index") {
                Text("Text search updates as saved meeting content changes. Rebuilding reads the library files again.")
                Button("Rebuild Text Index") { store.libraryMonitor?.rebuild() }
                    .disabled(status.isBuilding || store.isChangingLibrary || !store.libraryWritable)
            }
        }.formStyle(.grouped)
    }

    // The pane has no Save button, so the switch saves at once and reverts if saving fails.
    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { store.settings.isTextSearchEnabled },
            set: { value in
                let previous = store.settings
                store.settings.isTextSearchEnabled = value
                if store.saveSettings() {
                    failure = nil
                }
                else {
                    store.settings = previous
                    failure = store.errorMessage ?? "Couldn’t save the Text Search setting."
                }
            })
    }
}
