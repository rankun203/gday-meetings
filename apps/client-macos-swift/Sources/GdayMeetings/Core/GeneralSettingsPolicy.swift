import Foundation

extension AppSettings {
    mutating func recordExplicitFeatureChoice(_ keyPath: WritableKeyPath<AppSettings, Bool>, enabled: Bool) {
        guard let name = Self.featureNames[keyPath] else { return }
        if enabled {
            explicitlyDisabledFeatures.remove(name)
        }
        else {
            explicitlyDisabledFeatures.insert(name)
        }
    }

    private static var featureNames: [WritableKeyPath<AppSettings, Bool>: String] {
        [
            \.showLiveTranscript: "liveTranscription",
            \.autoDiarizeOnPowerAdapter: "recordedLabeling",
            \.recognizeSpeakers: "recordedAssociation", \.autoTranscribe: "recordedTranscription",
            \.autoSummarize: "summary", \.autoExtractTodos: "todos",
        ]
    }

    private mutating func enableInitially(_ keyPath: WritableKeyPath<AppSettings, Bool>) {
        guard let name = Self.featureNames[keyPath], !explicitlyDisabledFeatures.contains(name) else { return }
        self[keyPath: keyPath] = true
    }

    func selectedProvider(for capability: ProviderCapability) -> UUID? {
        switch capability {
        case .liveTranscription: defaultProviders.liveTranscription
        case .transcription: defaultProviders.transcription
        case .diarization: defaultProviders.diarization
        case .summarization: defaultProviders.summarization
        case .search: defaultProviders.search
        case .playback: nil
        }
    }

    /// Explicit selections, including None, must survive later provider checks.
    mutating func selectProvider(_ id: UUID?, for capability: ProviderCapability) {
        if id != nil, selectedProvider(for: capability) == nil, !initializedCapabilities.contains(capability) {
            enableInitialFeatures(for: capability)
        }
        initializedCapabilities.insert(capability)
        switch capability {
        case .liveTranscription: defaultProviders.liveTranscription = id
        case .transcription: defaultProviders.transcription = id
        case .diarization: defaultProviders.diarization = id
        case .summarization: defaultProviders.summarization = id
        case .search: defaultProviders.search = id
        case .playback: break
        }
    }

    /// The first-provider rule: a newly ready provider fills a capability that has never had a
    /// default. Search starts with Quick Search, and Smart Search never fills it automatically,
    /// because Smart Search sends library text to a connection.
    @discardableResult
    mutating func assignInitiallyHealthyProvider(_ id: UUID, capabilities: Set<ProviderCapability>) -> Bool {
        var changed = false
        let kind = provider(id)?.kind ?? (id == ThisMacProvider.id ? .appleSpeech : nil)
        for capability in capabilities {
            guard selectedProvider(for: capability) == nil, !initializedCapabilities.contains(capability),
                capability != .playback
            else { continue }
            if capability == .search, kind != .quickSearch { continue }
            selectProvider(id, for: capability)
            changed = true
        }
        return changed
    }

    private mutating func enableInitialFeatures(for capability: ProviderCapability) {
        switch capability {
        case .liveTranscription: enableInitially(\.showLiveTranscript)
        case .transcription: enableInitially(\.autoTranscribe)
        // Battery use stays an explicit choice.
        case .diarization: enableInitially(\.autoDiarizeOnPowerAdapter)
        case .summarization:
            enableInitially(\.autoSummarize)
            enableInitially(\.autoExtractTodos)
        case .search, .playback: break
        }
    }

    func shouldLabelDuringTranscription(providerID: UUID) -> Bool {
        automaticDiarizationEnabled && defaultProviders.diarization == providerID
    }
}
