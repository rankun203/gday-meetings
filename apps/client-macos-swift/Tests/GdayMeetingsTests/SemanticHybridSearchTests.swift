import CSQLite
import Foundation
import Testing

@testable import GdayMeetings

/// Dense scores come from fixed phrases, so lexical and dense rankings can disagree on purpose.
private actor HybridFixtureEncoder: SemanticEmbedding {
    nonisolated let modelID: SemanticModelID = .granite97M
    var delay: Duration = .zero
    func prepare() {}
    func unload() {}
    func passageParts(_ text: String) -> [String] { [text] }
    func setDelay(_ value: Duration) { delay = value }
    func embed(_ text: String, isQuery: Bool) async throws -> [Double] {
        if delay > .zero { try await Task.sleep(for: delay) }
        // Passages naming the rare term are far from the query in embedding space.
        let similarity = text.contains("Kestrel") ? 0.2 : 0.8
        var vector = Array(repeating: 0.0, count: modelID.dimensions)
        vector[0] = isQuery ? 1 : similarity
        vector[1] = isQuery ? 0 : sqrt(1 - similarity * similarity)
        return vector
    }
}

private struct HybridFixture {
    let root: URL
    let index: SemanticSearchIndex
    let encoder = HybridFixtureEncoder()
    let provider: SemanticSearchProvider

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        index = try SemanticSearchIndex(directory: root, indexDirectory: root)
        provider = SemanticSearchProvider(
            id: UUID(), configuration: .init(), directory: root, index: index, encoder: encoder)
    }

    @discardableResult func add(_ title: String, _ passages: [String], tags: [UUID] = []) async throws -> Meeting {
        var meeting = Meeting(title: title)
        meeting.tagIDs = tags
        meeting.transcript = passages.enumerated().map {
            .init(start: Double($0.offset * 60), end: Double($0.offset * 60 + 8), text: $0.element)
        }
        try MeetingFolderStorage.write(meeting, directory: root)
        try await provider.updateIndex(meetingID: meeting.id) { _ in }
        return meeting
    }

    func count(_ sql: String) throws -> Int {
        let connection = try IndexDatabase.open(at: root.appendingPathComponent("index.db"))
        let statement = try connection.prepare(sql)
        defer { connection.release(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw connection.failure() }
        return Int(sqlite3_column_int64(statement, 0))
    }

    var termRows: Int { get throws { try count("SELECT count(*) FROM provider_semantic_terms_windows") } }
    var windowRows: Int { get throws { try count("SELECT count(*) FROM provider_semantic_windows") } }

    func lexical(_ query: String, excluding: Set<UUID> = []) async throws -> [Int64] {
        try await index.terms.search(
            query: query, space: SemanticModelID.granite97M.space, excludingTagIDs: excluding
        ).keys
    }

    func search(_ query: String, limit: Int = 100) async throws -> [ProviderSearchResult] {
        var results: [ProviderSearchResult] = []
        for try await snapshot in provider.search(.init(query: query, mode: .semantic, limit: limit)) {
            results = snapshot.value.results
        }
        return results
    }

    func texts(_ keys: [Int64]) throws -> [String] {
        let connection = try IndexDatabase.open(at: root.appendingPathComponent("index.db"))
        let statement = try connection.prepare("SELECT metadata FROM provider_semantic_windows WHERE key=?")
        defer { connection.release(statement) }
        return try keys.map { key in
            sqlite3_reset(statement)
            sqlite3_bind_int64(statement, 1, key)
            guard sqlite3_step(statement) == SQLITE_ROW, let pointer = sqlite3_column_blob(statement, 0) else {
                throw connection.failure()
            }
            let data = Data(bytes: pointer, count: Int(sqlite3_column_bytes(statement, 0)))
            return try JSONDecoder().decode(SemanticWindow.self, from: data).text
        }
    }

    func lastTrace() async throws -> SearchRetrievalTrace {
        await SearchLog.flush()
        let log = try #require(provider.searchLog)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let events = try Data(contentsOf: log.fileURL).split(separator: 10).map {
            try decoder.decode(SearchLogEvent.self, from: Data($0))
        }
        return try #require(events.last { $0.kind == "search_completed" }?.retrieval)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

struct SemanticHybridSearchTests {
    @Test func chineseTermsIncludeHanPairsSoDifferentWordSplitsStillMatch() {
        let tokenizer = SearchTermTokenizer()
        // The word tokenizer splits this synthetic name as one character plus a two-character word.
        let passage = tokenizer.terms("王小明说明天讨论搜索质量")
        #expect(passage.contains("王"))
        #expect(passage.contains("讨论"))
        #expect(passage.contains("王小") && passage.contains("小明") && passage.contains("明说"))
        let query = tokenizer.queryTerms("王小明")
        #expect(query.contains("王小") && query.contains("小明"))
        #expect(Set(query).isSubset(of: Set(passage)))
    }

    @Test func englishAndMixedTermsAreFoldedConsistently() {
        let tokenizer = SearchTermTokenizer()
        #expect(tokenizer.terms("Café RÉSUMÉ ＡＢＣ naïve") == ["cafe", "resume", "abc", "naive"])
        let mixed = tokenizer.terms("在会议上讨论 Q3 Roadmap, then the 预算.")
        // Han text inside an English sentence is still segmented into words.
        #expect(mixed.contains("roadmap") && mixed.contains("q3") && mixed.contains("讨论") && mixed.contains("预算"))
        #expect(mixed.contains("上"))
        // Pairs span word boundaries inside a Han run and stop at Latin text.
        #expect(mixed.contains("上讨") && !mixed.contains("论q"))
        // Punctuation-only tokens carry no evidence.
        #expect(!mixed.contains(",") && !mixed.contains("."))
        #expect(tokenizer.queryTerms("plan plan PLAN") == ["plan"])
        #expect(tokenizer.terms(String(repeating: "word ", count: 10_000)).count == SearchTermTokenizer.passageLimit)
        #expect(SearchTermTokenizer.matchExpression(["a\"b", "c"]) == "\"a\"\"b\" OR \"c\"")
    }

    private func protected(_ identifier: String) -> String {
        SearchTermTokenizer.identifiers(SearchTermTokenizer.normalize(identifier)).first?.form ?? ""
    }

    @Test func identifiersKeepTheirPunctuation() {
        let tokenizer = SearchTermTokenizer()
        let passage = tokenizer.terms("We use C++ and C# on .NET-based tools, usearch 2.26.4, and dana@example.com.")
        for identifier in ["c++", "c#", ".net", "2.26.4", "dana@example.com"] {
            #expect(passage.contains(protected(identifier)), "\(identifier)")
        }
        // Passages keep the split words too, so a query for the bare word still finds them.
        #expect(passage.contains("c") && passage.contains("net") && passage.contains("based"))
        #expect(tokenizer.queryTerms("C++") == [protected("c++")])
        #expect(tokenizer.queryTerms(".NET 8") == [protected(".net"), "8"])
        // The encoding is one-to-one and never equals an ordinary word.
        #expect(protected("a+b@example.com") != protected("aplusb@example.com"))
        // An address is one identifier with its whole local part; elsewhere a hyphen ends one.
        #expect(tokenizer.queryTerms("alice-smith@example.com") == [protected("alice-smith@example.com")])
        #expect(protected("alice-smith@example.com") != protected("bob-smith@example.com"))
        #expect(protected("first_last.name+tag@example.com").count == "first_last.name+tag@example.com".count)
        #expect(SearchTermTokenizer.identifiers(".net-based").map(\.form) == [protected(".net")])
        #expect(tokenizer.queryTerms(".NET-based") == [protected(".net"), "based"])
        #expect(!protected("c++").contains("plus") && protected("c++") != "c")
        #expect(tokenizer.terms("\u{E001}c").contains("c"))
        // Sentence punctuation is not part of an identifier.
        #expect(tokenizer.queryTerms("Done.") == ["done"])
        #expect(tokenizer.queryTerms("c, then") == ["c", "then"])
        // Identifiers survive the term cap in a long passage.
        let long = tokenizer.terms("Notes on C++ " + String(repeating: "word ", count: 10_000))
        #expect(long.count == SearchTermTokenizer.passageLimit && long.contains(protected("c++")))
    }

    @Test func exactIdentifierQueriesMatchOnlyThatIdentifier() async throws {
        let fixture = try HybridFixture()
        defer { fixture.remove() }
        let passages = [
            "The parser moved to C++ last week", "The client is written in C# now", "Grade C for the draft",
            "We target .NET for the service", "The net result was positive", "Upgrade usearch to 2.26.4 today",
            "Release 2.26.5 adds paging", "Version 26 of the plan", "Send notes to dana@example.com",
            "Dana sent the example", "Programming in C is simple", "We moved to .NET-based tooling",
            "Write to a+b@example.com", "Write to aplusb@example.com", "Mail alice-smith@example.com today",
            "Mail bob-smith@example.com today", "Alice joined the call",
        ]
        try await fixture.add("Synthetic engineering", passages)
        for (query, expected) in [
            ("C++", ["The parser moved to C++ last week"]), ("C#", ["The client is written in C# now"]),
            (".NET", ["We target .NET for the service", "We moved to .NET-based tooling"]),
            ("2.26.4", ["Upgrade usearch to 2.26.4 today"]),
            ("dana@example.com", ["Send notes to dana@example.com"]),
            ("a+b@example.com", ["Write to a+b@example.com"]), ("aplusb@example.com", ["Write to aplusb@example.com"]),
            ("alice-smith@example.com", ["Mail alice-smith@example.com today"]),
            ("bob-smith@example.com", ["Mail bob-smith@example.com today"]),
        ] {
            #expect(Set(try fixture.texts(try await fixture.lexical(query))) == Set(expected), "\(query)")
        }
        // A bare word still finds the identifiers that contain it.
        let bare = Set(try fixture.texts(try await fixture.lexical("c")))
        #expect(bare.isSuperset(of: ["The parser moved to C++ last week", "Grade C for the draft"]))
    }

    @Test func commonTermsAreSkippedButAQueryKeepsItsRarestTerm() async throws {
        let fixture = try HybridFixture()
        defer { fixture.remove() }
        try await fixture.add("Synthetic letters", ["Alpha beta one", "Alpha two", "Alpha three gamma", "Alpha gamma"])
        let space = SemanticModelID.granite97M.space
        // "alpha" is in 4 of 5 windows: common once the floor is lowered for this small library.
        let mixed = try await fixture.index.terms.search(
            query: "alpha beta", space: space, excludingTagIDs: [], commonTermFloor: 0)
        #expect(mixed.commonTerms == 1)
        #expect(try fixture.texts(mixed.keys) == ["Alpha beta one"])
        // Only common terms: the least common one still ranks, so the query is never empty.
        let common = try await fixture.index.terms.search(
            query: "alpha", space: space, excludingTagIDs: [], commonTermFloor: 0)
        #expect(common.commonTerms == 0 && common.keys.count == 4)
        // Under the default floor, small libraries keep every term.
        let kept = try await fixture.index.terms.search(query: "alpha beta", space: space, excludingTagIDs: [])
        #expect(kept.commonTerms == 0 && kept.keys.count == 4)
    }

    @Test func orphanRemovalRerunsTheLexicalLookup() async throws {
        let fixture = try HybridFixture()
        defer { fixture.remove() }
        // 200 short matches fill the lexical top 200 ahead of the longer surviving passage.
        let removed = try await fixture.add("Synthetic removed", (0..<200).map { "Kestrel \($0)" })
        // The surviving meeting alone fills the result page, so the rerun must not depend on a short page.
        let kept = try await fixture.add(
            "Synthetic kept", (0..<120).map { "Status update \($0)" } + ["the Kestrel survivor passage with more words"]
        )
        try FileManager.default.removeItem(at: MeetingFolderLocation.resolve(id: removed.id, directory: fixture.root))
        let results = try await fixture.search("Kestrel", limit: 100)
        #expect(results.count == 100 && Set(results.map(\.meetingID)) == [kept.id])
        #expect(results.first?.excerpt == "the Kestrel survivor passage with more words")
        let trace = try await fixture.lastTrace()
        #expect(trace.removedMeetings == 1)
        let survivor = try #require(results.first { $0.excerpt.contains("survivor") })
        let candidate = try #require(trace.rounds.last?.candidates.first { $0.resultID == survivor.id })
        #expect(candidate.lexicalRank == 1)
    }

    @Test func prunedQueryFallsBackWhenKeptTermsMatchOnlyExcludedMeetings() async throws {
        let fixture = try HybridFixture()
        defer { fixture.remove() }
        let tag = UUID()
        try await fixture.add("Synthetic hidden", ["Alpha beta"], tags: [tag])
        try await fixture.add("Synthetic shown", ["Alpha one", "Alpha two", "Alpha three"])
        // "alpha" is in 4 of 6 windows (common with the floor lowered); "beta" is only in the
        // excluded meeting, so the pruned lookup finds nothing and every matching term is used.
        let ranking = try await fixture.index.terms.search(
            query: "alpha beta", space: SemanticModelID.granite97M.space, excludingTagIDs: [tag], commonTermFloor: 0)
        #expect(ranking.commonTerms == 0)
        #expect(Set(try fixture.texts(ranking.keys)) == ["Alpha one", "Alpha two", "Alpha three"])
    }

    @Test func lookupStaysInTheRequestedModelSpace() async throws {
        let fixture = try HybridFixture()
        defer { fixture.remove() }
        try await fixture.add("Synthetic current", ["Kestrel current passage"])
        // A window from another model space with a matching term row.
        let connection = try IndexDatabase.open(at: fixture.root.appendingPathComponent("index.db"))
        try connection.execute(
            "INSERT INTO provider_semantic_state(space,epoch,dimensions) VALUES('other-space','\(UUID().uuidString)',8); INSERT INTO provider_semantic_windows(key,space,meeting,identity,metadata,fp32,int8) VALUES(9000,'other-space','\(UUID().uuidString)','x',x'7B7D',x'',x''); INSERT INTO provider_semantic_terms_windows(rowid,terms) VALUES(9000,'kestrel')"
        )
        let keys = try await fixture.lexical("kestrel")
        #expect(keys.count == 1 && !keys.contains(9000))
        #expect(try fixture.texts(keys) == ["Kestrel current passage"])
    }

    @Test func termRowsFollowReplaceDeleteAndReset() async throws {
        let fixture = try HybridFixture()
        defer { fixture.remove() }
        var meeting = try await fixture.add("Synthetic planning", ["Alpha passage", "Beta passage"])
        #expect(try fixture.termRows == 3)
        #expect(try await fixture.lexical("beta").count == 1)
        // Replacing a passage replaces its term row in the same write.
        meeting.transcript[1].text = "Gamma passage"
        try MeetingFolderStorage.write(meeting, directory: fixture.root)
        try await fixture.provider.updateIndex(meetingID: meeting.id) { _ in }
        #expect(try fixture.termRows == 3)
        #expect(try await fixture.lexical("beta").isEmpty)
        #expect(try await fixture.lexical("gamma").count == 1)
        try await fixture.index.remove(meeting.id)
        #expect(try fixture.termRows == 0)
        try await fixture.add("Synthetic review", ["Delta passage"])
        #expect(try fixture.termRows == 2)
        try await fixture.provider.resetIndex()
        #expect(try fixture.termRows == 0)
        #expect(try await fixture.lexical("delta").isEmpty)
    }

    @Test func backfillFillsTermsFromStoredWindowsWithoutEmbedding() async throws {
        let fixture = try HybridFixture()
        defer { fixture.remove() }
        try await fixture.add("Synthetic backlog", (0..<5).map { "Backlog item \($0) Kestrel" })
        try await fixture.add("Synthetic roadmap", ["Roadmap passage"])
        // Simulate an index built before the term table existed.
        let connection = try IndexDatabase.open(at: fixture.root.appendingPathComponent("index.db"))
        try connection.execute(
            "DELETE FROM provider_semantic_terms_windows; UPDATE provider_semantic_terms_state SET complete=0")
        #expect(try fixture.termRows == 0)
        let backfill = try SemanticTermIndex(indexDirectory: fixture.root).backfill
        // A stopped backfill keeps its progress and finishes on the next run.
        backfill.start()
        backfill.stop()
        // Small batches exercise resumption across write transactions.
        try await backfill.run(batchSize: 2)
        #expect(try fixture.termRows == fixture.windowRows)
        #expect(try fixture.count("SELECT complete FROM provider_semantic_terms_state") == 1)
        #expect(try await fixture.lexical("kestrel").count == 5)
        // A finished backfill does no further work, and later writes keep rows current.
        try await backfill.run()
        try await fixture.add("Synthetic follow-up", ["Follow-up passage"])
        #expect(try fixture.termRows == fixture.windowRows)
    }

    @Test func lexicalMatchRescuesAnExactTermTheDenseRankingPlacesLow() async throws {
        let fixture = try HybridFixture()
        defer { fixture.remove() }
        try await fixture.add("Synthetic weekly", (0..<40).map { "Status update number \($0)" })
        let target = try await fixture.add("Synthetic vendor", ["The Kestrel contract renewal"])
        let dense = try await fixture.index.search(
            vector: try await fixture.encoder.embed("Kestrel", isQuery: true), model: .granite97M,
            request: .init(query: "Kestrel", mode: .semantic, limit: 100), boost: 0)
        let denseRank = try #require(dense.firstIndex { $0.excerpt.contains("Kestrel") })
        #expect(denseRank > 30)
        let fused = try await fixture.search("Kestrel renewal", limit: 5)
        #expect(fused.first?.meetingID == target.id)
        #expect(fused.first?.excerpt == "The Kestrel contract renewal")
        #expect(fused.first?.fusedScore != nil)
        await SearchLog.flush()
        let log = try #require(fixture.provider.searchLog)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let events = try Data(contentsOf: log.fileURL).split(separator: 10).map {
            try decoder.decode(SearchLogEvent.self, from: Data($0))
        }
        let started = try #require(events.last { $0.kind == "search_started" })
        #expect(started.configuration?["fusion"] == SemanticSearchIndex.fusionVersion)
        let trace = try #require(events.last { $0.kind == "search_completed" }?.retrieval)
        #expect(trace.lexicalTerms == 2 && trace.lexicalMatches == 1)
        #expect(trace.timingsMS["lexical"] != nil)
        let candidate = try #require(trace.rounds.last?.candidates.first { $0.resultID == fused.first?.id })
        #expect(candidate.lexicalRank == 1 && (candidate.denseRank ?? 0) > 30)
    }

    @Test func reciprocalRankFusionOrdersByBothRanks() async throws {
        let fixture = try HybridFixture()
        defer { fixture.remove() }
        try await fixture.add("Synthetic notes", ["First passage", "Second passage", "Third passage"])
        let request = ProviderSearchRequest(query: "unused", mode: .semantic, limit: 10)
        let vector = try await fixture.encoder.embed("unused", isQuery: true)
        let dense = try await fixture.index.searchWithTrace(
            vector: vector, model: .granite97M, request: request, boost: 0)
        let keys = try #require(dense.trace.rounds.last).candidates.sorted {
            ($0.denseRank ?? 0) < ($1.denseRank ?? 0)
        }.map(\.key)
        #expect(keys.count == 4 && dense.results.allSatisfy { $0.fusedScore == nil })
        // BM25 order reverses the dense order for the last two windows only.
        let lexical = [keys[3], keys[2]]
        let fused = try await fixture.index.searchWithTrace(
            vector: vector, model: .granite97M, request: request, boost: 0, lexical: lexical)
        let k = SemanticSearchIndex.fusionK
        let expected: [Int64: Double] = [
            keys[0]: 1 / (k + 1), keys[1]: 1 / (k + 2),
            keys[2]: 1 / (k + 3) + 1 / (k + 2), keys[3]: 1 / (k + 4) + 1 / (k + 1),
        ]
        let order = expected.sorted { $0.value > $1.value }.map(\.key)
        let candidates = try #require(fused.trace.rounds.last).candidates
        let byKey = Dictionary(uniqueKeysWithValues: candidates.map { ($0.key, $0) })
        #expect(fused.trace.reranked == order.compactMap { byKey[$0]?.resultID })
        for (key, score) in expected { #expect(abs((byKey[key]?.fusedScore ?? 0) - score) < 1e-12) }
        #expect(fused.results.map(\.id) == fused.trace.reranked)
    }

    @Test func lexicalSearchHonoursExcludedTags() async throws {
        let fixture = try HybridFixture()
        defer { fixture.remove() }
        let tag = UUID()
        let hidden = try await fixture.add("Synthetic hidden", ["Kestrel hidden passage"], tags: [tag])
        let shown = try await fixture.add("Synthetic shown", ["Kestrel shown passage"])
        #expect(try await fixture.lexical("kestrel").count == 2)
        #expect(try await fixture.lexical("kestrel", excluding: [tag]).count == 1)
        var request = ProviderSearchRequest(query: "Kestrel", mode: .semantic, limit: 100)
        request.excludingTagIDs = [tag]
        var meetings = Set<UUID>()
        for try await snapshot in fixture.provider.search(request) {
            meetings = Set(snapshot.value.results.map(\.meetingID))
        }
        #expect(meetings == [shown.id])
        #expect(!meetings.contains(hidden.id))
    }

    @Test func cancellingASearchStopsBeforeResults() async throws {
        let fixture = try HybridFixture()
        defer { fixture.remove() }
        try await fixture.add("Synthetic cancel", ["Kestrel passage"])
        await fixture.encoder.setDelay(.seconds(5))
        let provider = fixture.provider
        let task = Task {
            var count = 0
            for try await _ in provider.search(.init(query: "Kestrel", mode: .semantic, limit: 10)) { count += 1 }
            return count
        }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        let started = ContinuousClock.now
        let outcome = await task.result
        #expect(started.duration(to: .now) < .seconds(2))
        if case .success(let count) = outcome { #expect(count == 0) }
        // A lexical lookup in a cancelled task throws instead of returning partial matches.
        let lookup = Task { try await fixture.lexical("kestrel") }
        lookup.cancel()
        await #expect(throws: CancellationError.self) { try await lookup.value }
    }
}
