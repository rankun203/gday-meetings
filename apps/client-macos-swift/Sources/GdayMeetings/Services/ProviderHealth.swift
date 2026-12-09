import Combine
import Foundation
import Speech

enum ProviderHealth: Equatable, Sendable {
    case checking, ready
    case notReady(String)
    case unknown(String)
    /// The capability can start, including automatic preparation performed by its provider.
    var isReady: Bool { self == .ready }
    var title: String {
        switch self {
        case .checking: "Checking…"
        case .ready: "Ready"
        case .notReady: "Not Ready"
        case .unknown: "Couldn’t Check"
        }
    }
    var reason: String? {
        switch self {
        case .notReady(let reason), .unknown(let reason): reason
        default: nil
        }
    }
}

extension ServiceProvider {
    /// A readiness estimate; never opens a model or starts billable work.
    @MainActor func health(for capability: ProviderCapability, settings: AppSettings, models: LocalModelManager? = nil)
        async -> ProviderHealth
    {
        guard kind.capabilities.contains(capability) else { return .notReady("Capability unavailable.") }
        guard isEnabled else { return .notReady("Provider is turned off.") }
        guard enabledCapabilities.contains(capability) else { return .notReady("Capability is turned off.") }
        if kind == .quickSearch {
            return await (models ?? .shared).health(for: (quickSearch ?? .init()).selectedModel.localID)
        }
        if kind.isLocalSpeaker {
            for id in localModelIDs(for: capability) {
                let result = await (models ?? .shared).health(for: id)
                if !result.isReady {
                    return .notReady("\(LocalModelRegistry.descriptor(id).title): \(result.reason ?? result.title)")
                }
            }
            return .ready
        }
        if let issue = settings.connectionIssue(for: self) { return .notReady(issue) }
        let resolved = settings.resolved(self)
        guard resolved.isEnabled else { return .notReady("Provider is turned off.") }
        do {
            // Check the requested capability independently of other enabled capabilities.
            var scoped = resolved
            scoped.enabledCapabilities = [capability]
            _ = try await ProviderConnectionChecker.check(scoped)
            if kind == .runpod {
                guard let upload = settings.connection(resolved.uploadProviderID), upload.kind == .filedrop else {
                    return .notReady("Choose a Filedrop connection for audio uploads in the RunPod connection.")
                }
                let result = await ProviderHealthStore.shared.checkConnectionDependency(upload.id, settings: settings)
                guard result.isReady else {
                    return .notReady("Audio uploads (\(upload.name)): \(result.reason ?? result.title)")
                }
            }
            return .ready
        }
        catch is CancellationError { return .unknown("Check cancelled.") }
        catch let error as URLError { return .unknown(error.localizedDescription) }
        catch { return .notReady(error.localizedDescription) }
    }
}

extension ThisMacProvider {
    @MainActor static func health(
        for capability: ProviderCapability, settings: AppSettings,
        speechAvailable: () -> Bool = { SpeechTranscriber.isAvailable },
        supportedLocales: () async -> [Locale] = { await SpeechTranscriber.supportedLocales },
        assetStatus: (Locale) async -> AssetInventory.Status = { locale in
            await AssetInventory.status(forModules: [SpeechTranscriber(locale: locale, preset: .transcription)])
        }
    ) async -> ProviderHealth {
        guard ThisMacProvider.capabilities.contains(capability) else { return .notReady("Capability unavailable.") }
        guard settings.thisMac.isEnabled else { return .notReady("Provider is turned off.") }
        guard settings.thisMac.enabledCapabilities.contains(capability) else {
            return .notReady("Capability is turned off.")
        }
        guard speechAvailable() else { return .notReady("Transcription is unavailable on this Mac.") }
        let locales = await supportedLocales()
        guard let locale = AppleSpeechLanguageMapping.locale(for: settings.effectiveDefaultLanguage, supported: locales)
        else {
            return .notReady("Choose a supported transcription language.")
        }
        let status = await assetStatus(locale)
        switch status {
        // AppleLiveTranscription.prepare installs supported assets before analysis.
        // Readiness describes whether transcription can start, not whether assets are installed.
        case .installed, .downloading, .supported: return .ready
        default: return .notReady("Speech model is unavailable.")
        }
    }
}

@MainActor final class ProviderHealthStore: ObservableObject {
    static let shared = ProviderHealthStore()
    struct Key: Hashable {
        let providerID: UUID
        let capability: ProviderCapability
    }
    @Published private(set) var results: [Key: ProviderHealth] = [:]
    @Published private(set) var validationResults: [Key: ProviderHealth] = [:]
    private var providerValidations: [UUID: Task<[ProviderCapability: ProviderHealth], Never>] = [:]
    private var validationRequests: [UUID: UUID] = [:]
    func validationState(providerID: UUID, capability: ProviderCapability) -> ProviderHealth {
        let key = Key(providerID: providerID, capability: capability)
        return seeded.contains(key) ? (results[key] ?? .checking) : (validationResults[key] ?? .checking)
    }
    @Published var settingsProviderID: UUID?
    private var seeded: Set<Key> = []
    func seed(providerID: UUID, capability: ProviderCapability, health: ProviderHealth) {
        let key = Key(providerID: providerID, capability: capability)
        seeded.insert(key)
        results[key] = health
    }
    struct Configuration: Equatable {
        let connections: [ServiceConnection]
        let providers: [ServiceProvider]
        let language: String
        init(_ settings: AppSettings) {
            // Only image support affects readiness. Detected APIs and prices are learned facts;
            // recording them must not discard readiness results.
            connections = settings.connections.map { connection in
                var connection = connection
                connection.modelFacts = connection.modelFacts.compactMap { fact in
                    fact.supportsImages.map {
                        ModelFact(endpoint: fact.endpoint, model: fact.model, supportsImages: $0)
                    }
                }
                return connection
            }
            providers = settings.providers
            language = settings.effectiveDefaultLanguage
        }
    }
    /// Connection checks, keyed by connection ID, for connection panes and worker dependencies.
    @Published private(set) var connectionResults: [UUID: ProviderHealth] = [:]
    private var connectionChecks: [UUID: (Configuration, Task<ProviderHealth, Never>)] = [:]
    func connectionState(_ id: UUID) -> ProviderHealth { connectionResults[id] ?? .checking }

    @discardableResult func checkConnection(_ id: UUID, settings: AppSettings) async -> ProviderHealth {
        invalidateChangedConfiguration(settings: settings)
        let fingerprint = Configuration(settings)
        if let (configuration, task) = connectionChecks[id], configuration == fingerprint { return await task.value }
        guard let connection = settings.connection(id) else { return .notReady("Connection is unavailable.") }
        connectionResults[id] = .checking
        let task = Task { @MainActor () -> ProviderHealth in
            guard connection.isEnabled else { return .notReady("Connection is turned off.") }
            if let missing = connection.missingRequirement { return .notReady(missing) }
            do {
                _ = try await ProviderConnectionChecker.check(connection)
                return .ready
            }
            catch is CancellationError { return .unknown("Check cancelled.") }
            catch let error as URLError { return .unknown(error.localizedDescription) }
            catch { return .notReady(error.localizedDescription) }
        }
        connectionChecks[id] = (fingerprint, task)
        let result = await task.value
        guard connectionChecks[id]?.0 == fingerprint else { return result }
        connectionChecks[id] = nil
        connectionResults[id] = result
        return result
    }

    /// A suspended provider check cannot restore an earlier configuration when it proceeds
    /// to check its upload connection after settings have changed.
    func checkConnectionDependency(_ id: UUID, settings: AppSettings) async -> ProviderHealth {
        guard configuration == Configuration(settings) else {
            return .unknown("Provider settings changed. Check again.")
        }
        return await checkConnection(id, settings: settings)
    }
    typealias Checker = @MainActor (UUID, ProviderCapability, AppSettings) async -> ProviderHealth
    private let checker: Checker?
    init(checker: Checker? = nil) { self.checker = checker }
    private var configuration: Configuration?
    private var fingerprints: [Key: Configuration] = [:]
    func invalidateChangedConfiguration(settings: AppSettings) {
        let next = Configuration(settings)
        guard configuration != next else { return }
        configuration = next
        requests.removeAll()
        for task in inFlight.values { task.cancel() }
        for task in providerValidations.values { task.cancel() }
        for (_, task) in connectionChecks.values { task.cancel() }
        connectionChecks.removeAll()
        connectionResults.removeAll()
        providerValidations.removeAll()
        validationRequests.removeAll()
        validationResults.removeAll()
        inFlight.removeAll()
        fingerprints.removeAll()
        results = results.filter { seeded.contains($0.key) }
    }
    private var requests: [Key: UUID] = [:]
    private var inFlight: [Key: Task<ProviderHealth, Never>] = [:]

    func state(providerID: UUID, capability: ProviderCapability) -> ProviderHealth {
        results[Key(providerID: providerID, capability: capability)] ?? .checking
    }

    @discardableResult func check(
        providerID: UUID, capability: ProviderCapability, settings: AppSettings, force: Bool = false
    ) async -> ProviderHealth {
        let key = Key(providerID: providerID, capability: capability)
        if seeded.contains(key), let result = results[key] { return result }
        let provider = settings.providers.first { $0.id == providerID }
        invalidateChangedConfiguration(settings: settings)
        let fingerprint = Configuration(settings)
        if !force, fingerprints[key] == fingerprint, let result = results[key], result != .checking { return result }
        if fingerprints[key] == fingerprint, let task = inFlight[key] { return await task.value }
        let request = UUID()
        requests[key] = request
        fingerprints[key] = fingerprint
        results[key] = .checking
        let task = Task { @MainActor in
            if let checker = self.checker { return await checker(providerID, capability, settings) }
            if providerID == ThisMacProvider.id {
                return await ThisMacProvider.health(for: capability, settings: settings)
            }
            if providerID == TextSearchProvider.id {
                return settings.isTextSearchEnabled ? .ready : .notReady("Text Search is turned off.")
            }
            if let provider { return await provider.health(for: capability, settings: settings) }
            return ProviderHealth.notReady("Provider is unavailable.")
        }
        inFlight[key] = task
        let result = await task.value
        guard requests[key] == request else { return result }
        inFlight[key] = nil
        results[key] = result
        return result
    }

    func checkEligible(capability: ProviderCapability, settings: AppSettings) async {
        var ids = settings.providers.filter { $0.kind.capabilities.contains(capability) }.map(\.id)
        if capability == .search, settings.isTextSearchEnabled { ids.append(TextSearchProvider.id) }
        await withTaskGroup(of: Void.self) { group in
            for id in ids {
                group.addTask {
                    _ = await self.check(providerID: id, capability: capability, settings: settings, force: true)
                }
            }
        }
    }

    func checkSelected(settings: AppSettings) async {
        let pairs: [(ProviderCapability, UUID?)] = [
            (.liveTranscription, settings.defaultProviders.liveTranscription),
            (.transcription, settings.defaultProviders.transcription),
            (.diarization, settings.defaultProviders.diarization),
            (.summarization, settings.defaultProviders.summarization),
            (.search, settings.defaultProviders.search),
        ]
        await withTaskGroup(of: Void.self) { group in
            for (capability, id) in pairs {
                guard let id else { continue }
                group.addTask {
                    _ = await self.check(providerID: id, capability: capability, settings: settings, force: true)
                }
            }
        }
    }

    func checkProvider(providerID: UUID, settings: AppSettings) async -> [ProviderCapability: ProviderHealth] {
        invalidateChangedConfiguration(settings: settings)
        if let task = providerValidations[providerID] { return await task.value }
        let capabilities = settings.providers.first(where: { $0.id == providerID })?.kind.capabilities ?? []
        let request = UUID()
        validationRequests[providerID] = request
        var checking = validationResults
        for capability in capabilities { checking[.init(providerID: providerID, capability: capability)] = .checking }
        validationResults = checking
        let provider = settings.providers.first { $0.id == providerID }
        let task = Task { @MainActor in
            var completed: [ProviderCapability: ProviderHealth] = [:]
            for capability in capabilities {
                guard !Task.isCancelled else { return completed }
                let key = Key(providerID: providerID, capability: capability)
                if seeded.contains(key), let value = results[key] {
                    completed[capability] = value
                    continue
                }
                if let checker {
                    completed[capability] = await checker(providerID, capability, settings)
                }
                else if providerID == ThisMacProvider.id {
                    completed[capability] = await ThisMacProvider.health(for: capability, settings: settings)
                }
                else if let provider {
                    let estimate = await provider.health(for: capability, settings: settings)
                    if estimate.isReady {
                        completed[capability] = .ready
                        for id in provider.localModelIDs(for: capability) {
                            let result = await LocalModelManager.shared.validate(id)
                            if !result.isReady {
                                completed[capability] = result
                                break
                            }
                        }
                    }
                    else {
                        completed[capability] = estimate
                    }
                }
                else {
                    completed[capability] = .notReady("Provider is unavailable.")
                }
            }
            return completed
        }
        providerValidations[providerID] = task
        let completed = await task.value
        guard validationRequests[providerID] == request else { return completed }
        providerValidations[providerID] = nil
        var published = validationResults
        for (capability, value) in completed {
            published[.init(providerID: providerID, capability: capability)] = value
        }
        validationResults = published
        return completed
    }

}

extension MeetingStore {
    /// Model changes affect selected local capabilities and capabilities that have
    /// never had a selection. Explicit None and unrelated remote providers stay untouched.
    @MainActor func refreshLocalProviderHealth(health suppliedHealth: ProviderHealthStore? = nil) async {
        let health = suppliedHealth ?? .shared
        let snapshot = settings
        let configuration = ProviderHealthStore.Configuration(snapshot)
        for capability in ProviderCapability.allCases {
            let selected = settings.selectedProvider(for: capability)
            let candidates: [ServiceProvider]
            if let selected {
                candidates = snapshot.providers.filter { $0.id == selected && $0.kind.isLocal }
            }
            else if !settings.initializedCapabilities.contains(capability) {
                candidates = snapshot.providers.filter { $0.kind.isLocal && $0.supports(capability) }
            }
            else {
                continue
            }
            for provider in candidates where provider.kind.capabilities.contains(capability) {
                let result = await health.check(
                    providerID: provider.id, capability: capability, settings: snapshot, force: true)
                guard ProviderHealthStore.Configuration(settings) == configuration else { return }
                if result.isReady {
                    if settings.assignInitiallyHealthyProvider(provider.id, capabilities: [capability]) {
                        saveSettings()
                    }
                    break
                }
            }
        }
    }

    @MainActor func refreshProviderHealth(providerID: UUID) async {
        let snapshot = settings
        let results = await ProviderHealthStore.shared.checkProvider(providerID: providerID, settings: snapshot)
        guard settings.providers == snapshot.providers, settings.connections == snapshot.connections,
            settings.effectiveDefaultLanguage == snapshot.effectiveDefaultLanguage
        else { return }
        let ready = Set(results.filter { $0.value.isReady }.map(\.key))
        if settings.assignInitiallyHealthyProvider(providerID, capabilities: ready) { saveSettings() }
        await detectModelAPIs(providerID: providerID)
    }
}

extension MeetingStore {
    /// After a connection changes, check the connection and the providers that use it, so a newly
    /// ready provider can fill a capability that has never had a default.
    @MainActor func refreshConnection(_ id: UUID) async {
        await ProviderHealthStore.shared.checkConnection(id, settings: settings)
        await detectModelAPIs(connectionID: id)
        for provider in settings.providers(using: id) {
            await refreshProviderHealth(providerID: provider.id)
        }
    }
}

extension ServiceProvider {
    func localModelIDs(for capability: ProviderCapability) -> [LocalModelID] {
        if kind == .quickSearch, capability == .search { return [(quickSearch ?? .init()).selectedModel.localID] }
        guard kind.isLocalSpeaker else { return [] }
        if capability == .diarization { return [.community1] }
        return []
    }
}

/// Repeated requests reuse shared health estimates while preserving the visible result.
/// Callers can force a metadata check after activation or model changes. Changed
/// providers immediately lose the old provider's readiness and reason.
@MainActor final class DiarizationReadiness: ObservableObject {
    @Published private(set) var provider: ServiceProvider?
    @Published private(set) var result = ProviderHealth.checking
    private var request = UUID()

    func isReady(for provider: ServiceProvider?) -> Bool { self.provider == provider && result.isReady }

    func refresh(
        provider: ServiceProvider?, settings: AppSettings, health: ProviderHealthStore? = nil, force: Bool = false
    ) async {
        let token = UUID()
        request = token
        if self.provider != provider {
            self.provider = provider
            result = .checking
        }
        guard let provider else {
            result = .notReady("Choose a Speaker Diarization provider in General settings.")
            return
        }
        guard provider.kind.isLocalSpeaker else {
            result = .notReady(
                VoiceLibraryPreparation.capability(for: provider).unavailableReason
                    ?? "This provider does not support recording scans.")
            return
        }
        // A missing model may have been installed while Settings was open.
        // Retry that failed readiness estimate while keeping a ready result cached.
        let retryUnavailable: Bool
        if case .notReady = result {
            retryUnavailable = true
        }
        else {
            retryUnavailable = false
        }
        let value = await (health ?? .shared).check(
            providerID: provider.id, capability: .diarization, settings: settings, force: force || retryUnavailable)
        guard !Task.isCancelled, request == token, self.provider == provider else { return }
        result = value
    }
}
