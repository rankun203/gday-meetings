import Foundation
import Testing

@testable import GdayMeetings

private actor PipelineGate {
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var entered = 0
    func wait() async {
        entered += 1
        if open { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        open = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}

private actor PipelineRecorder {
    private(set) var requests: [ProviderSearchRequest] = []
    private(set) var preparedQueries: [String] = []
    private(set) var resolutions = 0
    func record(_ request: ProviderSearchRequest) { requests.append(request) }
    func prepared(_ query: String) { preparedQueries.append(query) }
    func resolved() { resolutions += 1 }
}

private struct PipelineProvider: SearchProvider {
    let descriptor = SearchProviderDescriptor(id: UUID(), name: "Pipeline fixture", modes: [.semantic])
    let recorder: PipelineRecorder
    let excerpt: String
    var searchGate: PipelineGate? = nil
    func prepareQuery(_ query: String) async { await recorder.prepared(query) }
    func search(_ request: ProviderSearchRequest) -> AsyncThrowingStream<ProviderResult<ProviderSearchSnapshot>, Error>
    {
        AsyncThrowingStream { continuation in
            let task = Task {
                await recorder.record(request)
                await searchGate?.wait()
                let result = ProviderSearchResult(
                    id: "fixture-" + excerpt, meetingID: UUID(), title: "Synthetic meeting", excerpt: excerpt,
                    sourceRevision: nil, passage: nil)
                continuation.yield(
                    .init(
                        value: .init(
                            requestID: request.id, providerID: descriptor.id, sequence: 0, results: [result],
                            total: 1, nextCursor: nil, isFinal: true),
                        dataFlow: .init(
                            location: .local, targetID: descriptor.id, targetName: descriptor.name,
                            startedAt: Date(), endedAt: Date(), bodies: ["Search query"], purpose: "Test retrieval")))
                continuation.finish()
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct SearchPipelineTests {
    private func waitUntil(_ condition: () async -> Bool) async throws {
        while await !condition() {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    @Test func preparationRunsAlongsideNameMatchingAndSearchReusesTheResolution() async throws {
        let recorder = PipelineRecorder()
        let names = PipelineGate()
        let session = LibrarySearchSession(resolvePeople: { query, people in
            await recorder.resolved()
            await names.wait()
            return PeopleNameIndex(people: people).resolve(query)
        })
        let first = PeopleNameRecord(id: UUID(), name: "Zora Vale")
        let duplicate = PeopleNameRecord(id: UUID(), name: "Zora Vale")
        session.updatePeople([first, duplicate, .init(id: UUID(), name: "Mira Lane")])
        var preparations = 0
        let provider = PipelineProvider(recorder: recorder, excerpt: "current")
        #expect(
            session.submit("Zora Vale budget review", mode: .semantic) {
                preparations += 1
                return [provider]
            })
        // Providers prepare and embed the full query while names are still resolving.
        try await waitUntil { await recorder.preparedQueries == ["Zora Vale budget review"] }
        #expect(preparations == 1)
        #expect(await names.entered == 1)
        #expect(await recorder.requests.isEmpty)
        await names.release()
        try await waitUntil { session.completion != nil }
        #expect(await recorder.resolutions == 1)
        let request = try #require(await recorder.requests.first)
        #expect(await recorder.requests.count == 1)
        #expect(request.query == "budget review")
        #expect(request.identifiedPeople == [first.id, duplicate.id])
        #expect(session.contentQuery == "budget review")
        #expect(session.displayResults.map(\.excerpt) == ["current"])
        #expect(session.completion?.matches == 1)
        #expect(!session.isLoading)
    }

    @Test func newerSubmissionDiscardsSlowerPreparationAndSearch() async throws {
        let recorder = PipelineRecorder()
        let slowPreparation = PipelineGate()
        let slowSearch = PipelineGate()
        let session = LibrarySearchSession()
        let stale = PipelineProvider(recorder: recorder, excerpt: "stale")
        let current = PipelineProvider(recorder: recorder, excerpt: "current")
        session.submit("first topic", mode: .semantic) {
            await slowPreparation.wait()
            return [stale]
        }
        try await waitUntil { await slowPreparation.entered == 1 }
        session.submit("second topic", mode: .semantic) { [current] }
        try await waitUntil { session.completion != nil }
        await slowPreparation.release()
        for _ in 0..<50 { await Task.yield() }
        #expect(await recorder.requests.map(\.query) == ["second topic"])
        #expect(session.displayResults.map(\.excerpt) == ["current"])

        // A search already running for an older submission cannot publish either.
        let running = PipelineProvider(recorder: recorder, excerpt: "stale", searchGate: slowSearch)
        session.submit("third topic", mode: .semantic) { [running] }
        try await waitUntil { await slowSearch.entered == 1 }
        session.submit("fourth topic", mode: .semantic) { [current] }
        try await waitUntil { session.completion != nil && session.query == "fourth topic" }
        await slowSearch.release()
        for _ in 0..<50 { await Task.yield() }
        #expect(session.displayResults.map(\.excerpt) == ["current"])
        #expect(session.completion?.matches == 1)
    }

    @Test func preparationFailureShowsItsMessageWithoutASummary() async throws {
        let session = LibrarySearchSession()
        session.submit("budget", mode: .semantic) { throw SearchPreparationError.noProvider }
        try await waitUntil { session.error != nil }
        #expect(session.error == "Choose a Search provider in General settings.")
        #expect(session.completion == nil)
        #expect(!session.isLoading)
    }

    @Test func statusLineCountsMatchesAndSecondsFromEnter() {
        let locale = Locale(identifier: "en_US")
        #expect(
            SearchCompletionSummary(matches: 100, seconds: 0.4123).text(locale: locale)
                == "Found 100 matches in 0.412 seconds.")
        #expect(
            SearchCompletionSummary(matches: 1, seconds: 0.05).text(locale: locale) == "Found 1 match in 0.050 seconds."
        )
        #expect(
            SearchCompletionSummary(matches: 0, seconds: 0.0071).text(locale: locale)
                == "No matches found in 0.007 seconds.")
        #expect(
            SearchCompletionSummary(matches: 1_234, seconds: 1.5).text(locale: locale)
                == "Found 1,234 matches in 1.500 seconds.")
        #expect(
            SearchCompletionSummary(matches: 36, seconds: 4.12, turns: 3, searches: 8).text(locale: locale)
                == "Searched in 3 turns and 8 searches, found 36 matches in 4.120 seconds.")
    }
}

private actor CountingEmbedding: SemanticEmbedding {
    nonisolated let modelID: SemanticModelID = .granite97M
    private(set) var queries: [String] = []
    private(set) var passages = 0
    var failing = false
    func setFailing(_ value: Bool) { failing = value }
    func prepare() {}
    func unload() {}
    func passageParts(_ text: String) -> [String] { [text] }
    func embed(_ text: String, isQuery: Bool) async throws -> [Double] {
        if isQuery {
            queries.append(text)
        }
        else {
            passages += 1
        }
        try await Task.sleep(for: .milliseconds(20))
        if failing { throw SearchProviderError.invalidResponse }
        return [Double(text.count)]
    }
}

extension SearchPipelineTests {
    @Test func queryEmbeddingIsSharedButPassagesAndFailuresAreNot() async throws {
        let base = CountingEmbedding()
        let cache = QueryEmbeddingCache(base: base)
        async let speculative = cache.embed("budget review", isQuery: true)
        async let search = cache.embed("budget review", isQuery: true)
        #expect(try await [speculative, search] == [[13], [13]])
        #expect(await base.queries == ["budget review"])
        _ = try await cache.embed("budget review", isQuery: false)
        _ = try await cache.embed("budget review", isQuery: false)
        #expect(await base.passages == 2)
        await base.setFailing(true)
        await #expect(throws: SearchProviderError.self) { _ = try await cache.embed("roadmap", isQuery: true) }
        await base.setFailing(false)
        #expect(try await cache.embed("roadmap", isQuery: true) == [7])
        #expect(await base.queries == ["budget review", "roadmap", "roadmap"])
        // Unloading clears vectors; a provider prepared again embeds afresh.
        await cache.unload()
        try await cache.prepare()
        _ = try await cache.embed("budget review", isQuery: true)
        #expect(await base.queries.count == 4)
    }
}

private actor SlowEmbedding: SemanticEmbedding {
    nonisolated let modelID: SemanticModelID = .granite97M
    private(set) var started: [String] = []
    private(set) var cancelled: [String] = []
    private(set) var unloaded = false
    private(set) var embeddedAfterUnload = false
    func prepare() {}
    func unload() { unloaded = true }
    func passageParts(_ text: String) -> [String] { [text] }
    func embed(_ text: String, isQuery: Bool) async throws -> [Double] {
        if unloaded { embeddedAfterUnload = true }
        started.append(text)
        do { try await Task.sleep(for: .seconds(30)) }
        catch {
            cancelled.append(text)
            throw error
        }
        return [1]
    }
}

extension SearchPipelineTests {
    @Test func sharedEmbeddingStopsOnlyWhenItsLastConsumerCancels() async throws {
        let base = SlowEmbedding()
        let cache = QueryEmbeddingCache(base: base)
        let first = Task { try await cache.embed("budget", isQuery: true) }
        let second = Task { try await cache.embed("budget", isQuery: true) }
        try await waitUntil { await base.started == ["budget"] }
        first.cancel()
        for _ in 0..<50 { await Task.yield() }
        #expect(await base.cancelled.isEmpty)
        second.cancel()
        try await waitUntil { await base.cancelled == ["budget"] }
        await #expect(throws: CancellationError.self) { _ = try await second.value }
        #expect(await cache.outstanding == 0)
    }

    @Test func unloadCancelsAndDrainsEmbeddingsBeforeReleasingTheEncoder() async throws {
        let base = SlowEmbedding()
        let cache = QueryEmbeddingCache(base: base)
        let pending = Task { try await cache.embed("budget", isQuery: true) }
        try await waitUntil { await base.started == ["budget"] }
        await cache.unload()
        #expect(await base.cancelled == ["budget"])
        #expect(await base.unloaded)
        await #expect(throws: CancellationError.self) { _ = try await pending.value }
        await #expect(throws: CancellationError.self) { _ = try await cache.embed("roadmap", isQuery: true) }
        #expect(await base.embeddedAfterUnload == false)
        #expect(await base.started == ["budget"])
    }

    @Test func outstandingEmbeddingsAreBounded() async throws {
        let base = SlowEmbedding()
        let cache = QueryEmbeddingCache(base: base)
        let queries = (0...QueryEmbeddingCache.maximumInFlight).map { "query \($0)" }
        var tasks: [Task<[Double], Error>] = []
        for query in queries {
            tasks.append(Task { try await cache.embed(query, isQuery: true) })
            try await waitUntil { await base.started.contains(query) }
        }
        try await waitUntil { await base.cancelled == ["query 0"] }
        #expect(await cache.outstanding == QueryEmbeddingCache.maximumInFlight)
        await #expect(throws: CancellationError.self) { _ = try await tasks[0].value }
        await cache.unload()
    }

    @Test func supersededOrReleasedSubmissionsDoNotSpeculate() async throws {
        let recorder = PipelineRecorder()
        let gate = PipelineGate()
        let session = LibrarySearchSession()
        let stale = PipelineProvider(recorder: recorder, excerpt: "stale")
        session.submit("first topic", mode: .semantic) {
            await gate.wait()
            return [stale]
        }
        try await waitUntil { await gate.entered == 1 }
        session.submit("second topic", mode: .semantic) { [PipelineProvider(recorder: recorder, excerpt: "current")] }
        try await waitUntil { session.completion != nil }
        await gate.release()
        for _ in 0..<50 { await Task.yield() }
        #expect(await recorder.preparedQueries == ["second topic"])

        // A session torn down while preparing starts no query work afterward.
        let released = PipelineGate()
        var owner: LibrarySearchSession? = LibrarySearchSession()
        owner?.submit("third topic", mode: .semantic) {
            await released.wait()
            return [stale]
        }
        try await waitUntil { await released.entered == 1 }
        owner = nil
        await released.release()
        for _ in 0..<50 { await Task.yield() }
        #expect(await recorder.preparedQueries == ["second topic"])
        #expect(await recorder.requests.map(\.query) == ["second topic"])
    }
}

/// Inference that ignores cancellation until released, like a suspended Core ML call.
private actor UninterruptibleEmbedding: SemanticEmbedding {
    nonisolated let modelID: SemanticModelID = .granite97M
    let gate = PipelineGate()
    private(set) var events: [String] = []
    func prepare() {}
    func unload() { events.append("unload") }
    func passageParts(_ text: String) -> [String] { [text] }
    func embed(_ text: String, isQuery: Bool) async throws -> [Double] {
        events.append("start " + text)
        await gate.wait()
        events.append("finish " + text)
        return [1]
    }
    var started: Int { events.filter { $0.hasPrefix("start") }.count }
}

private actor NamesGate {
    let gate = PipelineGate()
    func resolve(_ query: String, people: [PeopleNameRecord]) async -> PeopleNameResolution {
        await gate.wait()
        return PeopleNameIndex(people: people).resolve(query)
    }
}

extension SearchPipelineTests {
    @Test func unloadWaitsForCancelledInferenceToFinish() async throws {
        let base = UninterruptibleEmbedding()
        let cache = QueryEmbeddingCache(base: base)
        let consumer = Task { try await cache.embed("budget", isQuery: true) }
        try await waitUntil { await base.started == 1 }
        consumer.cancel()
        let unload = Task { await cache.unload() }
        for _ in 0..<50 { await Task.yield() }
        #expect(await base.events == ["start budget"])
        #expect(await cache.outstanding == 1)
        await base.gate.release()
        await unload.value
        #expect(await base.events == ["start budget", "finish budget", "unload"])
        #expect(await cache.outstanding == 0)
    }

    @Test func cancelledInferenceCountsTowardTheBound() async throws {
        let base = UninterruptibleEmbedding()
        let cache = QueryEmbeddingCache(base: base)
        var consumers: [Task<[Double], Error>] = []
        for index in 0..<QueryEmbeddingCache.maximumInFlight {
            consumers.append(Task { try await cache.embed("query \(index)", isQuery: true) })
            try await waitUntil { await base.started == index + 1 }
        }
        for consumer in consumers { consumer.cancel() }
        let next = Task { try await cache.embed("next", isQuery: true) }
        for _ in 0..<50 { await Task.yield() }
        #expect(await base.started == QueryEmbeddingCache.maximumInFlight)
        #expect(await cache.outstanding == QueryEmbeddingCache.maximumInFlight)
        await base.gate.release()
        #expect(try await next.value == [1])
        #expect(await base.events.contains("start next"))
        await cache.unload()
    }

    @Test func releasingTheSessionDuringNameResolutionStopsAllWork() async throws {
        let recorder = PipelineRecorder()
        let names = NamesGate()
        let providers = PipelineGate()
        var owner: LibrarySearchSession? = LibrarySearchSession(resolvePeople: { await names.resolve($0, people: $1) })
        weak let released = owner
        owner?.updatePeople([.init(id: UUID(), name: "Zora Vale")])
        let provider = PipelineProvider(recorder: recorder, excerpt: "stale")
        owner?.submit("Zora Vale budget", mode: .semantic) {
            await providers.wait()
            return [provider]
        }
        try await waitUntil { await names.gate.entered == 1 }
        try await waitUntil { await providers.entered == 1 }
        owner = nil
        #expect(released == nil)
        await names.gate.release()
        await providers.release()
        for _ in 0..<50 { await Task.yield() }
        #expect(await recorder.preparedQueries.isEmpty)
        #expect(await recorder.requests.isEmpty)
    }

    @Test func cancellingTheSessionStopsResolutionPreparationAndSearch() async throws {
        let recorder = PipelineRecorder()
        let names = NamesGate()
        let providers = PipelineGate()
        let session = LibrarySearchSession(resolvePeople: { await names.resolve($0, people: $1) })
        session.updatePeople([.init(id: UUID(), name: "Zora Vale")])
        let provider = PipelineProvider(recorder: recorder, excerpt: "stale")
        session.submit("Zora Vale budget", mode: .semantic) {
            await providers.wait()
            return [provider]
        }
        try await waitUntil { await names.gate.entered == 1 }
        try await waitUntil { await providers.entered == 1 }
        session.cancel()
        #expect(!session.isLoading)
        await names.gate.release()
        await providers.release()
        for _ in 0..<50 { await Task.yield() }
        #expect(await recorder.preparedQueries.isEmpty)
        #expect(await recorder.requests.isEmpty)
        #expect(session.completion == nil)
    }
}

/// Each query's inference ignores cancellation and finishes only when released.
private actor GatedEmbedding: SemanticEmbedding {
    nonisolated let modelID: SemanticModelID = .granite97M
    private var gates: [String: PipelineGate] = [:]
    private(set) var started: [String] = []
    func prepare() {}
    func unload() {}
    func passageParts(_ text: String) -> [String] { [text] }
    private func gate(_ text: String) -> PipelineGate {
        if let gate = gates[text] { return gate }
        let gate = PipelineGate()
        gates[text] = gate
        return gate
    }
    func release(_ text: String) async { await gate(text).release() }
    func releaseAll() async { for gate in gates.values { await gate.release() } }
    func embed(_ text: String, isQuery: Bool) async throws -> [Double] {
        started.append(text)
        await gate(text).wait()
        return [1]
    }
}

extension SearchPipelineTests {
    private func fillCapacity(_ cache: QueryEmbeddingCache, _ base: GatedEmbedding) async throws -> [Task<
        [Double], Error
    >] {
        var tasks: [Task<[Double], Error>] = []
        for index in 0..<QueryEmbeddingCache.maximumInFlight {
            let query = "query \(index)"
            tasks.append(Task { try await cache.embed(query, isQuery: true) })
            try await waitUntil { await base.started.contains(query) }
        }
        return tasks
    }

    @Test func anyFinishedEmbeddingFreesCapacityForAWaitingQuery() async throws {
        let base = GatedEmbedding()
        let cache = QueryEmbeddingCache(base: base)
        let running = try await fillCapacity(cache, base)
        // The newest query cancels the oldest, which keeps running, then waits.
        let newest = Task { try await cache.embed("newest", isQuery: true) }
        for _ in 0..<50 { await Task.yield() }
        #expect(await !base.started.contains("newest"))
        await base.release("query 1")
        #expect(try await running[1].value == [1])
        try await waitUntil { await base.started.contains("newest") }
        #expect(await cache.outstanding == QueryEmbeddingCache.maximumInFlight)
        await base.release("newest")
        #expect(try await newest.value == [1])
        await base.releaseAll()
        await cache.unload()
        #expect(await cache.outstanding == 0)
    }

    @Test func cancellingAQueryWaitingForCapacityReturnsAtOnce() async throws {
        let base = GatedEmbedding()
        let cache = QueryEmbeddingCache(base: base)
        _ = try await fillCapacity(cache, base)
        let waiting = Task { try await cache.embed("waiting", isQuery: true) }
        for _ in 0..<50 { await Task.yield() }
        waiting.cancel()
        await #expect(throws: CancellationError.self) { _ = try await waiting.value }
        #expect(await !base.started.contains("waiting"))
        #expect(await cache.outstanding == QueryEmbeddingCache.maximumInFlight)
        await base.releaseAll()
        await cache.unload()
        #expect(await cache.outstanding == 0)
    }
}
