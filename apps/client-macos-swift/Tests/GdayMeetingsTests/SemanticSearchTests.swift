import Foundation
import Testing
import Tokenizers

@testable import GdayMeetings

private actor FixtureSemanticEncoder: SemanticEmbedding {
    nonisolated let modelID: SemanticModelID = .granite97M
    var queries: [String] = []
    var passages = 0
    func prepare() {}
    func unload() {}
    func passageParts(_ text: String) -> [String] { [text] }
    func embed(_ text: String, isQuery: Bool) -> [Double] {
        if isQuery {
            queries.append(text)
        }
        else {
            passages += 1
        }
        let similarity = text.contains("speaker passage") ? 0.76 : 0.8
        var vector = Array(repeating: 0.0, count: modelID.dimensions)
        vector[0] = isQuery ? 1 : similarity
        vector[1] = isQuery ? 0 : sqrt(1 - similarity * similarity)
        return vector
    }
}

/// Query embeddings wait long enough for a test to cancel the search while it is in flight.
private actor SlowQuerySemanticEncoder: SemanticEmbedding {
    nonisolated let modelID: SemanticModelID = .granite97M
    func prepare() {}
    func unload() {}
    func passageParts(_ text: String) -> [String] { [text] }
    func embed(_ text: String, isQuery: Bool) async throws -> [Double] {
        if isQuery { try await Task.sleep(for: .seconds(5)) }
        var vector = Array(repeating: 0.0, count: modelID.dimensions)
        vector[0] = 1
        return vector
    }
}

struct SemanticSearchTests {
    /// Cancelling a search stops it promptly and publishes no results.
    @Test func cancellingASearchStopsBeforeResults() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var meeting = Meeting(title: "Synthetic cancel")
        meeting.transcript = [.init(start: 0, end: 8, text: "Cancel passage")]
        try MeetingFolderStorage.write(meeting, directory: root)
        let index = try SemanticSearchIndex(directory: root, indexDirectory: root, providerKey: ProviderKey.localSearch)
        let provider = SemanticSearchProvider(
            id: UUID(), configuration: .init(), directory: root, index: index, encoder: SlowQuerySemanticEncoder())
        try await provider.updateIndex(meetingID: meeting.id) { _ in }
        let task = Task {
            var count = 0
            for try await _ in provider.search(.init(query: "Cancel", mode: .semantic, limit: 10)) { count += 1 }
            return count
        }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        let started = ContinuousClock.now
        let outcome = await task.result
        #expect(started.duration(to: .now) < .seconds(2))
        if case .success(let count) = outcome { #expect(count == 0) }
    }

    /// Ranking reads only the index; displayed rows still skip a meeting whose folder
    /// was removed outside the app before the next indexing scan.
    @Test func resultsSkipMeetingsRemovedOutsideTheApp() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var kept = Meeting(title: "Synthetic kept")
        kept.transcript = (0..<3).map { .init(start: Double($0 * 60), end: Double($0 * 60 + 8), text: "Kept \($0)") }
        var removed = Meeting(title: "Synthetic removed")
        removed.transcript = (0..<3).map {
            .init(start: Double($0 * 60), end: Double($0 * 60 + 8), text: "Removed \($0)")
        }
        try MeetingFolderStorage.write(kept, directory: root)
        try MeetingFolderStorage.write(removed, directory: root)
        let index = try SemanticSearchIndex(directory: root, indexDirectory: root, providerKey: ProviderKey.localSearch)
        let provider = SemanticSearchProvider(
            id: UUID(), configuration: .init(), directory: root, index: index, encoder: FixtureSemanticEncoder())
        try await provider.updateIndex(meetingID: kept.id) { _ in }
        try await provider.updateIndex(meetingID: removed.id) { _ in }
        var unreadable = Meeting(title: "Synthetic unreadable")
        unreadable.transcript = [.init(start: 0, end: 8, text: "Unreadable 0")]
        try MeetingFolderStorage.write(unreadable, directory: root)
        try await provider.updateIndex(meetingID: unreadable.id) { _ in }
        try FileManager.default.removeItem(at: MeetingFolderLocation.resolve(id: removed.id, directory: root))
        try FileManager.default.removeItem(
            at: MeetingFolderLocation.resolve(id: unreadable.id, directory: root).appendingPathComponent(
                "metadata.json"))
        let request = ProviderSearchRequest(query: "Synthetic", mode: .semantic, limit: 100)
        for try await result in SearchCoordinator(providers: [provider]).search(request) where result.isFinal {
            let meetings = Set(result.results.map(\.meetingID))
            #expect(meetings == [kept.id])
            #expect(result.results.count == 4)
        }
        // The first search removed the orphaned rows, so they no longer take candidate slots.
        var query = Array(repeating: 0.0, count: SemanticModelID.granite97M.dimensions)
        query[0] = 1
        let again = try await index.searchWithTrace(vector: query, model: .granite97M, request: request, boost: 0)
        #expect(again.trace.removedMeetings == nil)
        #expect(Set(again.trace.reranked.map { String($0.prefix { $0 != ":" }) }) == [kept.id.uuidString])
    }

    @Test func hundredthResultBoundaryIncludesSpeakerBoostBeforeTruncation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let person = UUID()
        let speaker = MeetingSpeaker(
            label: "Speaker 1", track: "microphone.wav", providerName: "Fixture", personID: person, confirmed: true)
        var meeting = Meeting(title: "Synthetic discussion")
        meeting.speakers = [speaker]
        meeting.transcript = (0..<120).map { position in
            .init(start: Double(position * 60), end: Double(position * 60 + 8), text: "Content passage \(position)")
        }
        meeting.transcript.append(
            .init(start: 7260, end: 7268, text: "speaker passage", speakerID: speaker.id, source: .microphone))
        try MeetingFolderStorage.write(meeting, directory: root)
        let index = try SemanticSearchIndex(directory: root, indexDirectory: root, providerKey: ProviderKey.localSearch)
        let encoder = FixtureSemanticEncoder()
        let provider = SemanticSearchProvider(
            id: UUID(), configuration: .init(), directory: root, index: index, encoder: encoder)
        try await provider.updateIndex(meetingID: meeting.id) { _ in }
        // The query shares no term with the passages, so BM25 adds nothing and the dense
        // ranking alone decides the boundary.
        let request = ProviderSearchRequest(
            query: "Zora", mode: .semantic, limit: 100, identifiedPeople: [person])
        for try await result in SearchCoordinator(providers: [provider]).search(request) where result.isFinal {
            #expect(result.results.count == 100)
            #expect(result.results.first?.evidence.first?.excerpt == "speaker passage")
        }
        await SearchLog.flush()
        let log = try #require(provider.searchLog)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let events = try Data(contentsOf: log.fileURL).split(separator: 10).map {
            try decoder.decode(SearchLogEvent.self, from: Data($0))
        }
        let started = try #require(events.first { $0.kind == "search_started" })
        let completed = try #require(events.first { $0.kind == "search_completed" })
        #expect(started.request?.identifiedPeople == [person])
        #expect(started.configuration?["embeddingSpace"] == SemanticModelID.granite97M.space)
        #expect(started.configuration?["modelAssetsDigest"]?.count == 64)
        let trace = try #require(completed.retrieval)
        let candidates = try #require(trace.rounds.last).candidates
        #expect(candidates.count > 100)
        #expect(candidates.allSatisfy { !$0.sourceRevision.isEmpty && !$0.sourceFingerprint.isEmpty })
        let boosted = try #require(completed.snapshot?.results.first)
        #expect(trace.reranked.first == boosted.id)
        let candidate = try #require(candidates.first { $0.resultID == boosted.id })
        #expect(candidate.annRank != nil && candidate.annDistance != nil)
        #expect(candidate.speakerUnion && candidate.score?.bonus == 0.1)
        #expect(completed.snapshot?.results.count == 100)
        #expect(completed.timingsMS?["embedding"] != nil && trace.timingsMS["ann"] != nil)
        #expect(trace.indexEpoch != nil && trace.indexSequence > 0)
        var contentOnly = provider.configuration
        contentOnly.speakerMatchBoost = 0
        let unboosted = SemanticSearchProvider(
            id: provider.id, configuration: contentOnly, directory: root, index: index, encoder: encoder)
        for try await result in SearchCoordinator(providers: [unboosted]).search(request) where result.isFinal {
            #expect(result.results.count == 100)
            #expect(!result.results.flatMap(\.evidence).contains { $0.excerpt == "speaker passage" })
        }
    }

    @Test func boostCountsDistinctSpeakersAndHasNoHardFilter() {
        let first = UUID()
        let second = UUID()
        let score = SpeakerMatchScore(similarity: 0.7, identified: [first, second], speakers: [first], boost: 0.1)
        #expect(abs(score.total - 0.75) < 0.000001)
        #expect(score.matchedPeople == 1)
        #expect(SpeakerMatchScore(similarity: 0.7, identified: [], speakers: [first], boost: 0.1).total == 0.7)
        #expect(SpeakerMatchScore(similarity: 0.7, identified: [first], speakers: [], boost: 0.1).total == 0.7)
        #expect(SpeakerMatchScore(similarity: 0.7, identified: [first], speakers: [first], boost: 0).total == 0.7)
    }

    @Test func rankingBoostPrecedesTopKAndOriginalQueryIsEmbeddedOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let person = UUID()
        let speaker = MeetingSpeaker(
            label: "Speaker 1", track: "microphone.wav", providerName: "Fixture", personID: person, confirmed: true)
        var meeting = Meeting(title: "Synthetic discussion")
        meeting.speakers = [speaker]
        meeting.transcript = [
            .init(start: 0, end: 8, text: "speaker passage", speakerID: speaker.id, source: .microphone)
        ]
        try MeetingFolderStorage.write(meeting, directory: root)
        let index = try SemanticSearchIndex(directory: root, indexDirectory: root, providerKey: ProviderKey.localSearch)
        let encoder = FixtureSemanticEncoder()
        let provider = SemanticSearchProvider(
            id: UUID(), configuration: .init(), directory: root, index: index, encoder: encoder)
        try await provider.updateIndex(meetingID: meeting.id) { _ in }
        // No query term occurs in the passages, so the speaker boost alone decides the order.
        let query = "What did Zora mention?"
        let request = ProviderSearchRequest(query: query, mode: .semantic, limit: 1, identifiedPeople: [person])
        for try await result in provider.search(request) {
            #expect(result.value.results.first?.excerpt == "speaker passage")
            #expect(result.value.results.first?.scoreBreakdown?.matchedPeople == 1)
        }
        let reopened = try SemanticSearchIndex(
            directory: root, indexDirectory: root, providerKey: ProviderKey.localSearch)
        var queryVector = Array(repeating: 0.0, count: encoder.modelID.dimensions)
        queryVector[0] = 1
        let persisted = try await reopened.search(vector: queryVector, model: .granite97M, request: request, boost: 0.1)
        #expect(persisted.first?.excerpt == "speaker passage")
        #expect(persisted.first?.passage?.start == 0)
        #expect(persisted.first?.passage?.end == 8)
        #expect(abs((persisted.first?.scoreBreakdown?.total ?? 0) - 0.86) < 0.000001)
        #expect(await encoder.queries == [query])
        var all = request
        all.limit = 10
        for try await result in SearchCoordinator(providers: [provider]).search(all) where result.isFinal {
            #expect(result.results.count == 2)
            #expect(Set(result.results.flatMap(\.evidence).map(\.id)).count == 2)
        }
        let before = await encoder.passages
        try await provider.updateIndex(meetingID: meeting.id) { _ in }
        #expect(await encoder.passages == before)
        var contentOnly = provider.configuration
        contentOnly.speakerMatchBoost = 0
        let unboosted = SemanticSearchProvider(
            id: provider.id, configuration: contentOnly, directory: root, index: index, encoder: encoder)
        for try await result in unboosted.search(request) {
            #expect(result.value.results.first?.excerpt == "Synthetic discussion")
        }
        var otherModel = Array(repeating: 0.0, count: SemanticModelID.granite311M.dimensions)
        otherModel[0] = 1
        #expect(try await index.search(vector: otherModel, model: .granite311M, request: request, boost: 0.1).isEmpty)
        meeting.title = "Changed discussion"
        try MeetingFolderStorage.write(meeting, directory: root)
        // Search serves the index until the scan reindexes the changed meeting; it reads no meeting files.
        for try await result in provider.search(request) { #expect(!result.value.results.isEmpty) }
        try await provider.updateIndex(meetingID: meeting.id) { _ in }
        #expect(await encoder.passages == before + 1)
        // A separate connection sees replacements and removals without a stale vector cache.
        #expect(
            try await reopened.search(vector: queryVector, model: .granite97M, request: request, boost: 0.1).count == 1)
        try await index.remove(meeting.id)
        #expect(
            try await reopened.search(vector: queryVector, model: .granite97M, request: request, boost: 0.1).isEmpty)
    }

    @Test func attendanceAndUnconfirmedLabelsNeverSupplySpeakers() {
        let person = UUID()
        var meeting = Meeting(title: "Synthetic meeting")
        let speaker = MeetingSpeaker(
            label: "Speaker 1", track: "system.wav", providerName: "Fixture", personID: person, confirmed: false)
        meeting.speakers = [speaker]
        meeting.transcript = [
            .init(start: 0, end: 5, text: "Zora was mentioned.", speakerID: speaker.id, personID: person)
        ]
        #expect(SemanticSource.windows(meeting).allSatisfy { $0.people.isEmpty })
        meeting.speakers[0].confirmed = true
        #expect(SemanticSource.windows(meeting).first { $0.kind == "transcript" }?.people == [person])
    }

    @Test func nativeTokenizationAndCoreMLMatchConversionProbes() async throws {
        guard let path = ProcessInfo.processInfo.environment["GDAY_SEMANTIC_MODEL_FIXTURE_ROOT"] else { return }
        struct Probe: Decodable {
            let ids: [Int]
            let mask: [Int]
            let reference: [Double]
        }
        for model in SemanticModelID.allCases {
            let folder = URL(fileURLWithPath: path).appendingPathComponent(
                model == .granite97M ? "granite-97m-v1" : "granite-311m-v1")
            let probes = try JSONDecoder().decode(
                [Probe].self, from: Data(contentsOf: folder.appendingPathComponent("validation-probes.json")))
            let tokenizer = try await AutoTokenizer.from(modelFolder: folder)
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let manager = await LocalModelManager(root: root)
            let destination = await manager.modelDirectory(for: model.localID)
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: folder, to: destination)
            let encoder = CoreMLSemanticEmbedding(modelID: model, manager: manager)
            let texts = [
                "Which release date did the team agree on?",
                "Alex proposed Monday. Sam corrected the date to Friday, and the team agreed.",
                "会议最后决定什么时候发布？", "最初建议周一发布，讨论后改为周五。", "Budget review",
                "The team discussed a supplier but did not choose one.",
                String(repeating: "A recorded discussion. ", count: 100),
            ]
            for (text, probe) in zip(texts, probes) {
                let tokens = tokenizer.encode(text: text)
                #expect(tokens == Array(probe.ids.prefix(probe.mask.reduce(0, +))))
                let vector = try await encoder.embed(text, isQuery: true)
                let dot = zip(vector, probe.reference).reduce(0) { $0 + $1.0 * $1.1 }
                #expect(dot > 0.99999)
            }
            await encoder.unload()
        }
    }
}

extension SemanticSearchTests {
    @Test func fingerprintUsesSearchContentRatherThanPersistenceNoise() throws {
        var meeting = Meeting(title: "Synthetic discussion")
        meeting.summary = "- [ ] Send the report"
        let original = try SemanticSource.fingerprint(meeting)
        meeting.language = "fr"
        meeting.chat.append(.init(content: "A separate chat message"))
        meeting.summary = "- [x] Send the report"
        #expect(try SemanticSource.fingerprint(meeting) == original)
        meeting.title = "Revised discussion"
        #expect(try SemanticSource.fingerprint(meeting) != original)
        let updated = try SemanticSource.fingerprint(meeting)
        meeting.tagIDs = [UUID(), UUID()]
        #expect(try SemanticSource.fingerprint(meeting) != updated)
        let tagged = try SemanticSource.fingerprint(meeting)
        meeting.tagIDs.reverse()
        #expect(try SemanticSource.fingerprint(meeting) == tagged)
    }

    @Test func transcriptWindowsKeepWholeSegmentsWithoutOverlap() {
        var meeting = Meeting(title: "Synthetic discussion")
        meeting.transcript = [
            .init(start: 0, end: 15, text: "First turn"),
            .init(start: 15, end: 30, text: "Second turn"),
            .init(start: 30, end: 31, text: "Third turn"),
            .init(start: 40, end: 90, text: "A long turn"),
        ]
        let windows = SemanticSource.windows(meeting).filter { $0.kind == "transcript" }
        #expect(windows.map(\.text) == ["First turn Second turn", "Third turn", "A long turn"])
        #expect(windows.map(\.start) == [0, 30, 40])
        #expect(windows.map(\.end) == [30, 31, 90])
    }

    @Test func irrelevantWritesSkipEmbeddingAndRebuildReusesPassages() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var meeting = Meeting(title: "Synthetic discussion")
        meeting.summary = "- [ ] Send the report"
        try MeetingFolderStorage.write(meeting, directory: root)
        let index = try SemanticSearchIndex(directory: root, indexDirectory: root, providerKey: ProviderKey.localSearch)
        let encoder = FixtureSemanticEncoder()
        let provider = SemanticSearchProvider(
            id: UUID(), configuration: .init(), directory: root, index: index, encoder: encoder)
        try await provider.updateIndex(meetingID: meeting.id) { _ in }
        let count = await encoder.passages
        meeting.summary = "- [x] Send the report"
        meeting.chat.append(.init(content: "A separate chat message"))
        try MeetingFolderStorage.write(meeting, directory: root)
        try await provider.updateIndex(meetingID: meeting.id) { _ in }
        #expect(await encoder.passages == count)
        meeting.tagIDs = [UUID()]
        try MeetingFolderStorage.write(meeting, directory: root)
        try await provider.updateIndex(meetingID: meeting.id) { _ in }
        #expect(await encoder.passages == count)
        try await provider.refreshIndex(meetingID: meeting.id) { _ in }
        #expect(await encoder.passages == count)
        meeting.title = "Changed discussion"
        try MeetingFolderStorage.write(meeting, directory: root)
        try await provider.updateIndex(meetingID: meeting.id) { _ in }
        #expect(await encoder.passages == count + 1)
    }

    @Test func fingerprintRejectsLinkedSourceFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = Meeting(title: "Synthetic discussion")
        try MeetingFolderStorage.write(meeting, directory: root)
        let folder = MeetingFolderStorage.folder(id: meeting.id, directory: root)
        let external = root.appendingPathComponent("external.md")
        try Data("External text".utf8).write(to: external)
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("notes.md"), withDestinationURL: external)
        #expect(throws: (any Error).self) { try SemanticSource.fingerprint(folder: folder) }
    }
}
