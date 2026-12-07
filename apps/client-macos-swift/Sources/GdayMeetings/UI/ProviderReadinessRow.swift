import SwiftUI

struct ProviderReadinessRow: View {
    @ObservedObject private var health = ProviderHealthStore.shared
    let provider: ServiceProvider
    let selectProvider: () -> Void
    @ViewState private var showsIssues = false

    private var issues: [String] {
        provider.enabledCapabilities.compactMap { capability in
            health.state(providerID: provider.id, capability: capability).reason
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            SidebarItemLabel(
                title: provider.name, subtitle: provider.sidebarSubtitle, systemImage: provider.kind.systemImage)
            Spacer(minLength: 0)
            if !issues.isEmpty {
                Button {
                    selectProvider()
                    showsIssues = true
                } label: {
                    Image(systemName: "info.circle")
                        .foregroundStyle(.orange)
                        .frame(width: 28, height: 28).contentShape(Rectangle())
                }
                .buttonStyle(ActionButtonStyle(cornerRadius: 6))
                .help("Show provider readiness for \(provider.name)")
                .accessibilityLabel("Provider readiness for \(provider.name)")
                .popover(isPresented: $showsIssues) {
                    ProviderReadinessDetails(issues: issues) {
                        selectProvider()
                        showsIssues = false
                    }
                }
            }
            else {
                Color.clear.frame(width: 28, height: 28).accessibilityHidden(true)
            }
        }
    }
}

struct ProviderReadinessDetails: View {
    let issues: [String]
    let showModels: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Provider Readiness").font(.headline)
            ForEach(Array(issues.enumerated()), id: \.offset) { _, message in
                Text(message).fixedSize(horizontal: false, vertical: true)
            }
            Button("Open Provider Settings", action: showModels)
        }
        .padding(16).frame(width: 320, alignment: .leading)
    }
}

/// A sidebar title with an optional subtitle aligned under the title, to the right of the icon.
struct SidebarItemLabel: View {
    let title: String
    let subtitle: String?
    let systemImage: String

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fixedSize(horizontal: false, vertical: true)
                if let subtitle {
                    // Hierarchical, so a selected row shows it in the selection's secondary color.
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } icon: {
            Image(systemName: systemImage)
        }
    }
}

extension ServiceProvider {
    /// What the provider does, such as "Live and Recorded Transcription", or Disabled.
    /// Nil when it would repeat the name.
    var sidebarSubtitle: String? {
        guard isEnabled else { return "Disabled" }
        var parts: [String] = []
        let live = enabledCapabilities.contains(.liveTranscription)
        let recorded = enabledCapabilities.contains(.transcription)
        if live, recorded {
            parts.append("Live and Recorded Transcription")
        }
        else if live {
            parts.append("Live Transcription")
        }
        else if recorded {
            parts.append(kind == .appleSpeech ? "Recorded Transcription" : "Transcription")
        }
        for capability in [ProviderCapability.diarization, .summarization, .search]
        where enabledCapabilities.contains(capability) {
            parts.append(capability.title)
        }
        let summary =
            parts.isEmpty
            ? "No Capabilities"
            : parts.count == 1 ? parts[0] : parts.dropLast().joined(separator: ", ") + " and " + parts.last!
        return summary == name ? nil : summary
    }
}
