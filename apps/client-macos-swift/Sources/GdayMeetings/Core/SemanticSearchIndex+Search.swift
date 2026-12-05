import Accelerate
import CSQLite
import Foundation

extension SemanticSearchIndex {
    struct RankedWindow {
        let key: Int64
        let id: String
        let score: SpeakerMatchScore
        var denseRank = 0
        var lexicalRank: Int?
        var fused: Double?
    }
    /// Reciprocal rank fusion constant. Equal weights; k = 60 damps the head of each list
    /// so one signal alone cannot dominate (Cormack et al., 2009).
    static let fusionK = 60.0
    static let fusionVersion = "rrf-k60-equal-v1"

    func search(
        vector: [Double], model: SemanticModelID, request: ProviderSearchRequest, boost: Double,
        lexical: [Int64]? = nil
    ) throws -> [ProviderSearchResult] {
        try searchWithTrace(vector: vector, model: model, request: request, boost: boost, lexical: lexical).results
    }
    /// `lexical` is the BM25 ranking from `SemanticTermIndex`, best first. When present, the
    /// dense and lexical rankings are fused; without it the dense ranking is returned. With it,
    /// a search that removes orphaned meetings returns `removedMeetings` without retrying.
    func searchWithTrace(
        vector: [Double], model: SemanticModelID, request: ProviderSearchRequest, boost: Double,
        lexical: [Int64]? = nil
    ) throws -> (results: [ProviderSearchResult], trace: SearchRetrievalTrace) {
        try autoreleasepool {
            try searchWindows(vector: vector, model: model, request: request, boost: boost, lexical: lexical)
        }
    }
    private func searchWindows(
        vector: [Double], model: SemanticModelID, request: ProviderSearchRequest, boost: Double, lexical: [Int64]?
    ) throws -> (results: [ProviderSearchResult], trace: SearchRetrievalTrace) {
        var trace = SearchRetrievalTrace()
        let started = ContinuousClock.now
        guard vector.count == model.dimensions, vector.allSatisfy(\.isFinite) else {
            throw SearchProviderError.invalidResponse
        }
        let limit = max(0, min(request.limit, 100))
        guard limit > 0 else { return ([], trace) }
        try Task.checkCancellation()
        try connection.execute("BEGIN")
        do {
            let graph = try ensureGraph(space: model.space, dimensions: model.dimensions)
            trace.indexEpoch = graphEpoch
            trace.indexSequence = graphSequence
            trace.timingsMS["indexPreparation"] = SearchLog.milliseconds(since: started)
            let filteringStarted = ContinuousClock.now
            let query = vector.map(Float.init)
            var excluded = Set<Int64>()
            for tag in request.excludingTagIDs {
                excluded.formUnion(
                    try keys(
                        "SELECT w.key FROM provider_semantic_windows w JOIN provider_semantic_tags t ON w.space=t.space AND w.meeting=t.meeting WHERE t.space=? AND t.tag=?",
                        strings: [model.space, tag.uuidString]))
            }
            var speakers: [Int64: Set<UUID>] = [:]
            if !request.identifiedPeople.isEmpty {
                for person in request.identifiedPeople {
                    for key in try keys(
                        "SELECT key FROM provider_semantic_people WHERE space=? AND person=?",
                        strings: [model.space, person.uuidString])
                    {
                        speakers[key, default: []].insert(person)
                    }
                }
            }
            trace.timingsMS["filters"] = SearchLog.milliseconds(since: filteringStarted)
            // Rank from the index alone. Indexing keeps rows current: the library monitor
            // schedules a scan after meeting files change, and the scan reindexes changed
            // meetings. Reading every candidate meeting here made search cost grow with
            // the library (seconds per search); only displayed rows are checked below.
            try Task.checkCancellation()
            let annStarted = ContinuousClock.now
            let ann = try graph.searchMatches(query, count: 1000, excluding: excluded)
            trace.timingsMS["ann", default: 0] += SearchLog.milliseconds(since: annStarted)
            let annPositions = Dictionary(uniqueKeysWithValues: ann.enumerated().map { ($0.element.key, $0.offset) })
            var candidates = Set(ann.map(\.key))
            if !boost.isFinite || boost > 0 { candidates.formUnion(speakers.keys) }
            // Lexical matches join the candidates, so each also gets its dense score and rank.
            var lexicalRanks: [Int64: Int] = [:]
            for (offset, key) in (lexical ?? []).enumerated() where lexicalRanks[key] == nil {
                lexicalRanks[key] = offset + 1
            }
            candidates.formUnion(lexicalRanks.keys)
            candidates.subtract(excluded)
            var scored: [(candidate: SearchRetrievalTrace.Candidate, window: RankedWindow)] = []
            var ranked: [RankedWindow] = []
            let scoringStarted = ContinuousClock.now
            let statement = try connection.prepare(
                "SELECT w.meeting,w.identity,w.fp32,m.fingerprint,m.revision FROM provider_semantic_windows w JOIN provider_semantic_meetings m ON w.space=m.space AND w.meeting=m.meeting WHERE w.key=? AND w.space=?"
            )
            defer { connection.release(statement) }
            for key in candidates.sorted() {
                try Task.checkCancellation()
                sqlite3_reset(statement)
                sqlite3_bind_int64(statement, 1, key)
                bind(model.space, 2, statement)
                let step = sqlite3_step(statement)
                if step == SQLITE_DONE { continue }
                guard step == SQLITE_ROW else { throw connection.failure() }
                let position = annPositions[key]
                let identity = text(statement, 0) + ":" + text(statement, 1)
                let values = try PackedSemanticArtifact.vector(blob(statement, 2), dimensions: model.dimensions)
                var similarity: Float = 0
                vDSP_dotpr(query, 1, values, 1, &similarity, vDSP_Length(model.dimensions))
                guard similarity.isFinite else { throw SearchProviderError.invalidResponse }
                let score = SpeakerMatchScore(
                    similarity: Double(similarity), identified: request.identifiedPeople,
                    speakers: speakers[key] ?? [], boost: boost)
                scored.append(
                    (
                        .init(
                            key: key, resultID: identity, sourceRevision: text(statement, 4),
                            sourceFingerprint: text(statement, 3), annRank: position.map { $0 + 1 },
                            annDistance: position.map { ann[$0].distance },
                            speakerUnion: speakers[key] != nil && (!boost.isFinite || boost > 0),
                            accepted: true, score: score),
                        .init(key: key, id: identity, score: score, lexicalRank: lexicalRanks[key])
                    ))
            }
            // A stepped statement keeps its read snapshot open. Orphan removal below writes on this
            // connection; on a stale snapshot SQLite returns "database is locked" without waiting.
            sqlite3_reset(statement)
            trace.timingsMS["candidateScoring", default: 0] += SearchLog.milliseconds(since: scoringStarted)
            let sortingStarted = ContinuousClock.now
            ranked = scored.map(\.window)
            ranked.sort { $0.score.total == $1.score.total ? $0.id < $1.id : $0.score.total > $1.score.total }
            for position in ranked.indices { ranked[position].denseRank = position + 1 }
            if lexical != nil {
                for position in ranked.indices {
                    let lexicalScore = ranked[position].lexicalRank.map { 1 / (Self.fusionK + Double($0)) } ?? 0
                    ranked[position].fused = 1 / (Self.fusionK + Double(ranked[position].denseRank)) + lexicalScore
                }
                // Ties keep the dense order.
                ranked.sort {
                    let left = $0.fused ?? 0
                    let right = $1.fused ?? 0
                    return left == right ? $0.denseRank < $1.denseRank : left > right
                }
            }
            let ranks = Dictionary(uniqueKeysWithValues: ranked.map { ($0.key, $0) })
            trace.rounds.append(
                .init(
                    candidates: scored.map { entry in
                        var candidate = entry.candidate
                        candidate.denseRank = ranks[candidate.key]?.denseRank
                        candidate.lexicalRank = ranks[candidate.key]?.lexicalRank
                        candidate.fusedScore = ranks[candidate.key]?.fused
                        return candidate
                    }.sorted {
                        let left = $0.annRank ?? Int.max
                        let right = $1.annRank ?? Int.max
                        return left == right ? $0.resultID < $1.resultID : left < right
                    }))
            trace.reranked = ranked.map(\.id)
            trace.timingsMS["ranking"] = SearchLog.milliseconds(since: sortingStarted)
            let hydrationStarted = ContinuousClock.now
            var results: [ProviderSearchResult] = []
            // Only final rows decode display metadata; candidate ranking reads packed vectors.
            // Displayed rows only: a meeting removed outside the app leaves orphaned rows, so
            // check that its folder and metadata still exist before showing it.
            var present: [String: Bool] = [:]
            var missing: [UUID] = []
            for match in ranked {
                guard results.count < limit else { break }
                let meeting = String(match.id.prefix { $0 != ":" })
                if present[meeting] == nil {
                    let id = UUID(uuidString: meeting)
                    let exists =
                        id.flatMap { try? MeetingFolderLocation.resolve(id: $0, directory: directory) }.map {
                            FileManager.default.fileExists(atPath: $0.appendingPathComponent("metadata.json").path)
                        } ?? false
                    present[meeting] = exists
                    if !exists, let id { missing.append(id) }
                }
                guard present[meeting] == true else { continue }
                let statement = try connection.prepare(
                    "SELECT w.metadata,m.entry,m.revision FROM provider_semantic_windows w JOIN provider_semantic_meetings m ON w.space=m.space AND w.meeting=m.meeting WHERE w.key=?"
                )
                defer { connection.release(statement) }
                sqlite3_bind_int64(statement, 1, match.key)
                guard sqlite3_step(statement) == SQLITE_ROW else { throw connection.failure() }
                let window = try JSONDecoder().decode(SemanticWindow.self, from: blob(statement, 0))
                let entry = try JSONDecoder().decode(MeetingListEntry.self, from: blob(statement, 1))
                let passage = LibrarySearchResult(
                    id: 0, meetingID: entry.id, title: entry.title, createdAt: entry.createdAt,
                    kind: LibrarySearchKind(rawValue: window.kind) ?? .transcript, segmentID: window.segmentID,
                    start: window.start, excerpt: window.text, end: window.end)
                let audio: ProviderSearchAudioRange? = window.track.flatMap { track in
                    guard let start = window.start, let end = window.end, end > start else { return nil }
                    return .init(filename: track, start: start, duration: end - start)
                }
                results.append(
                    .init(
                        id: match.id, meetingID: entry.id, title: entry.title, excerpt: window.text,
                        sourceRevision: text(statement, 2), passage: passage, audio: audio, createdAt: entry.createdAt,
                        scoreBreakdown: match.score, fusedScore: match.fused))
            }
            try Task.checkCancellation()
            try connection.execute("COMMIT")
            try saveGraph()
            trace.timingsMS["hydrationAndCheckpoint"] = SearchLog.milliseconds(since: hydrationStarted)
            trace.timingsMS["indexTotal"] = SearchLog.milliseconds(since: started)
            // Orphaned rows would otherwise keep taking candidate slots, and could fill the whole
            // ANN budget. Remove them and search again; each pass removes at least one meeting.
            // An unavailable library root (an unmounted volume) is not evidence of deletion.
            let meetingsRoot = directory.appendingPathComponent("meetings")
            if !missing.isEmpty, FileManager.default.isReadableFile(atPath: meetingsRoot.path) {
                for id in missing { try remove(id) }
                trace.removedMeetings = missing.count
                // A lexical ranking may have spent its 200 slots on removed meetings, so the caller
                // reruns BM25 and searches again (see `SemanticSearchProvider.search`).
                if results.count < limit, lexical == nil {
                    let retry = try searchWindows(
                        vector: vector, model: model, request: request, boost: boost, lexical: lexical)
                    var merged = retry.trace
                    merged.removedMeetings = (merged.removedMeetings ?? 0) + missing.count
                    return (retry.results, merged)
                }
            }
            return (results, trace)
        }
        catch {
            try? connection.execute("ROLLBACK")
            throw error
        }
    }
}
