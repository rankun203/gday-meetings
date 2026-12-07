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
                SmartSearchLimitField(
                    title: "Context Limit", unit: "tokens", value: limits.maxTotalTokens,
                    range: SmartSearchLimits.tokenRange, step: SmartSearchLimits.tokenStep,
                    help: "The most tokens in one request to the model")
                SmartSearchLimitField(
                    title: "Time Limit", unit: "seconds", value: limits.timeLimitSeconds,
                    range: SmartSearchLimits.secondsRange, step: 15)
                SmartSearchLimitField(
                    title: "Turns", unit: nil, value: limits.maxTurns, range: SmartSearchLimits.turnRange, step: 1,
                    help: "A safety limit on requests to the model")
                SmartSearchLimitField(
                    title: "Tool Calls", unit: nil, value: limits.maxToolCalls, range: SmartSearchLimits.toolCallRange,
                    step: 4, help: "A safety limit on searches, reads and other tool calls")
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

/// A limit typed as a number or stepped; values outside the range are clamped when the field commits.
struct SmartSearchLimitField: View {
    let title: String
    let unit: String?
    @Binding var value: Int
    let range: ClosedRange<Int>
    let step: Int
    var help: String? = nil

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 6) {
                TextField(title, value: clamped, format: .number)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .frame(width: 90)
                // A fixed unit column keeps every field and stepper in line, with or without a unit.
                Text(unit ?? "").foregroundStyle(.secondary)
                    .frame(width: 64, alignment: .leading)
                    .accessibilityHidden(unit == nil)
                Stepper(title, value: $value, in: range, step: step).labelsHidden()
            }
        }
        .help(rangeHelp)
        .accessibilityElement(children: .contain)
        .accessibilityHint(rangeHelp)
    }

    /// Typed values commit on Return or focus loss and snap into the range.
    private var clamped: Binding<Int> {
        Binding(get: { value }, set: { value = min(max($0, range.lowerBound), range.upperBound) })
    }

    private var rangeHelp: String {
        let span = "\(range.lowerBound.formatted())–\(range.upperBound.formatted())\(unit.map { " " + $0 } ?? "")"
        return [help, span].compactMap { $0 }.joined(separator: ". ")
    }
}
