import CSQLite
import Foundation

/// BM25 lookups over the semantic windows' terms. It owns a separate WAL connection, so a
/// lexical lookup runs while the index actor embeds, searches the graph, or persists a meeting.
/// Rows are written by `SemanticSearchIndex` in the same transaction as their window;
/// `SemanticTermBackfill` fills windows indexed before the term table existed.
actor SemanticTermIndex {
    /// Versioned with the tokenizer: a new version drops the term table, and the backfill
    /// refills it from stored window text without re-embedding.
    static let module = IndexDatabase.Module(
        namespace: "provider_semantic_terms", version: SearchTermTokenizer.version,
        tables: [
            .init(
                name: "provider_semantic_terms_windows",
                // Terms arrive already segmented and normalized; unicode61 then only splits
                // them on whitespace and punctuation. Han pairs stay intact as single tokens.
                definition: "USING fts5(terms,tokenize='unicode61 remove_diacritics 0')",
                virtual: true, copiedColumns: "rowid,terms"),
            .init(
                name: "provider_semantic_terms_state",
                definition: "(id INTEGER PRIMARY KEY CHECK(id=1),complete INTEGER NOT NULL)"),
        ],
        indexes: "",
        initialValues: "INSERT OR IGNORE INTO provider_semantic_terms_state VALUES(1,0)")
    static let limit = 200
    /// Relevance policy, to be validated by the search benchmark: a term in more than half the
    /// model space's windows gets FTS5's minimum IDF (1e-6), so it barely moves BM25 order, yet
    /// scoring its matches dominates query cost (64 ms for one term in all 48,000 windows,
    /// 190 ms for four; `ORDER BY rank` did not help). Above this many matching windows such
    /// terms are left out. Small libraries keep them, and a query never loses its last term.
    static let commonTermFloor = 1000

    struct Ranking: Sendable {
        /// Window keys, best BM25 match first.
        let keys: [Int64]
        let terms: Int
        var commonTerms = 0
        let milliseconds: Double
    }

    private let connection: IndexDatabase.Connection
    private let tokenizer = SearchTermTokenizer()
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    nonisolated let backfill: SemanticTermBackfill

    init(indexDirectory: URL) throws {
        connection = try IndexDatabase.open(at: indexDirectory.appendingPathComponent("index.db"))
        SemanticTermIndex.interruptOnCancellation(connection)
        // Per-connection view of document frequencies; temp tables need no module registration.
        try connection.execute(
            "CREATE VIRTUAL TABLE IF NOT EXISTS temp.provider_semantic_terms_vocab USING fts5vocab(main,provider_semantic_terms_windows,row)"
        )
        backfill = try SemanticTermBackfill(indexDirectory: indexDirectory)
    }

    /// SQLite calls the handler every 1,000 virtual-machine steps on the thread running the
    /// statement, which is inside the calling task, so a cancelled search stops mid-query.
    nonisolated static func interruptOnCancellation(_ connection: IndexDatabase.Connection) {
        sqlite3_progress_handler(connection.handle, 1000, { _ in Task.isCancelled ? 1 : 0 }, nil)
    }

    private func failure() -> Error {
        sqlite3_errcode(connection.handle) == SQLITE_INTERRUPT ? CancellationError() : connection.failure()
    }

    private func count(_ sql: String, _ values: [String]) throws -> Int {
        let statement = try connection.prepare(sql)
        defer { connection.release(statement) }
        for (offset, value) in values.enumerated() {
            sqlite3_bind_text(statement, Int32(offset + 1), value, -1, transient)
        }
        let step = sqlite3_step(statement)
        if step == SQLITE_DONE { return 0 }
        guard step == SQLITE_ROW else { throw failure() }
        return Int(sqlite3_column_int64(statement, 0))
    }

    /// Drops terms that match nothing and, per the policy above, common terms. Document counts
    /// come from the FTS5 vocabulary, which spans all model spaces; with other spaces present,
    /// a term counts as common only if it is in over half this space's windows even when every
    /// match outside the space is subtracted. Terms that FTS5 splits further (such as "don't")
    /// have no vocabulary row and are kept.
    private func discriminating(_ terms: [String], space: String, floor: Int) throws -> (
        terms: [String], matching: [String], common: Int
    ) {
        var kept: [String] = []
        var matching: [String] = []
        var common: [(term: String, documents: Int)] = []
        var sizes: (space: Int, outside: Int)?
        for term in terms {
            guard SearchTermTokenizer.isSingleToken(term) else {
                kept.append(term)
                matching.append(term)
                continue
            }
            let documents = try count("SELECT doc FROM temp.provider_semantic_terms_vocab WHERE term=?", [term])
            if documents == 0 { continue }
            matching.append(term)
            if documents > floor {
                let current = try sizes ?? spaceSizes(space)
                sizes = current
                if (documents - current.outside) * 2 > current.space {
                    common.append((term, documents))
                    continue
                }
            }
            kept.append(term)
        }
        // A query of only common terms still ranks by its least common term.
        if kept.isEmpty, let rarest = common.min(by: { $0.documents < $1.documents }) {
            kept.append(rarest.term)
            common.removeAll { $0.term == rarest.term }
        }
        return (kept, matching, common.count)
    }

    private func spaceSizes(_ space: String) throws -> (space: Int, outside: Int) {
        let inside = try count("SELECT count(*) FROM provider_semantic_windows WHERE space=?", [space])
        let all = try count("SELECT count(*) FROM provider_semantic_windows", [])
        return (inside, all - inside)
    }

    func search(
        query: String, space: String, excludingTagIDs: Set<UUID>, limit: Int = SemanticTermIndex.limit,
        commonTermFloor: Int = SemanticTermIndex.commonTermFloor
    ) throws -> Ranking {
        let started = ContinuousClock.now
        let terms = tokenizer.queryTerms(query)
        try Task.checkCancellation()
        guard !terms.isEmpty, limit > 0 else {
            return .init(keys: [], terms: terms.count, milliseconds: SearchLog.milliseconds(since: started))
        }
        // One read snapshot: frequencies, the space check and the lookup see the same rows, so a
        // second model space written meanwhile cannot slip into an unjoined lookup.
        try connection.execute("BEGIN")
        defer { try? connection.execute("COMMIT") }
        let selected = try discriminating(terms, space: space, floor: commonTermFloor)
        // Each space with windows has a state row, written before its first window.
        let singleSpace = try count("SELECT count(*) FROM provider_semantic_state WHERE space<>?", [space]) == 0
        let tags = excludingTagIDs.map(\.uuidString).sorted()
        var keys = try lookup(selected.terms, space: space, tags: tags, singleSpace: singleSpace, limit: limit)
        var common = selected.common
        // Frequencies count every window in the space, excluded meetings included. If the kept
        // terms match only excluded windows, rank with every matching term instead.
        if keys.isEmpty, common > 0 {
            keys = try lookup(selected.matching, space: space, tags: tags, singleSpace: singleSpace, limit: limit)
            common = 0
        }
        try Task.checkCancellation()
        return .init(
            keys: keys, terms: terms.count, commonTerms: common, milliseconds: SearchLog.milliseconds(since: started))
    }

    private func lookup(_ terms: [String], space: String, tags: [String], singleSpace: Bool, limit: Int) throws
        -> [Int64]
    {
        guard let expression = SearchTermTokenizer.matchExpression(terms) else { return [] }
        // With one model space every term row belongs to it, and skipping the join halves the
        // cost of a common term. Tag exclusion then uses a key set computed once.
        let tagList = tags.indices.map { "?\($0 + 4)" }.joined(separator: ",")
        let sql: String
        if singleSpace {
            sql =
                "SELECT rowid FROM provider_semantic_terms_windows WHERE provider_semantic_terms_windows MATCH ?1"
                + (tags.isEmpty
                    ? ""
                    : " AND rowid NOT IN (SELECT w.key FROM provider_semantic_windows w JOIN provider_semantic_tags g ON g.space=w.space AND g.meeting=w.meeting WHERE g.space=?2 AND g.tag IN (\(tagList)))")
                + " ORDER BY bm25(provider_semantic_terms_windows) LIMIT ?3"
        }
        else {
            sql =
                "SELECT t.rowid FROM provider_semantic_terms_windows t JOIN provider_semantic_windows w ON w.key=t.rowid WHERE provider_semantic_terms_windows MATCH ?1 AND w.space=?2"
                + (tags.isEmpty
                    ? ""
                    : " AND w.meeting NOT IN (SELECT meeting FROM provider_semantic_tags WHERE space=?2 AND tag IN (\(tagList)))")
                + " ORDER BY bm25(provider_semantic_terms_windows) LIMIT ?3"
        }
        let statement = try connection.prepare(sql)
        defer { connection.release(statement) }
        sqlite3_bind_text(statement, 1, expression, -1, transient)
        sqlite3_bind_text(statement, 2, space, -1, transient)
        sqlite3_bind_int64(statement, 3, Int64(limit))
        for (offset, tag) in tags.enumerated() { sqlite3_bind_text(statement, Int32(offset + 4), tag, -1, transient) }
        var keys: [Int64] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return keys }
            guard step == SQLITE_ROW else { throw failure() }
            keys.append(sqlite3_column_int64(statement, 0))
        }
    }
}

/// Fills term rows for windows that lack them. It runs on its own connection and actor, so a
/// running batch never delays a search, and `start`/`stop` return at once.
final class SemanticTermBackfill: @unchecked Sendable {
    private let worker: Worker
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var generation = 0
    private var complete = false

    init(indexDirectory: URL) throws { worker = try Worker(indexDirectory: indexDirectory) }

    /// Starts the one-time backfill unless it already finished or is running. Searches keep
    /// working meanwhile; they see lexical matches only for windows filled so far.
    func start() {
        lock.lock()
        defer { lock.unlock() }
        guard !complete, task == nil else { return }
        generation += 1
        let current = generation
        task = Task.detached(priority: .utility) { [worker, weak self] in
            // A failed or cancelled run keeps its progress; the next start resumes it.
            let finished = (try? await worker.run(batchSize: 250)) != nil
            self?.finish(generation: current, complete: finished)
        }
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        task?.cancel()
        task = nil
    }

    /// Runs the backfill in the caller's task, for tests and measurement.
    func run(batchSize: Int = 250) async throws {
        try await worker.run(batchSize: batchSize)
        finish(generation: nil, complete: true)
    }

    private func finish(generation finished: Int?, complete done: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if done { complete = true }
        if let finished, finished == generation { task = nil }
    }

    private actor Worker {
        private let connection: IndexDatabase.Connection
        private let tokenizer = SearchTermTokenizer()
        private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

        init(indexDirectory: URL) throws {
            connection = try IndexDatabase.open(at: indexDirectory.appendingPathComponent("index.db"))
            SemanticTermIndex.interruptOnCancellation(connection)
            // Wait briefly for the writer lock, then yield and retry, so cancellation is
            // observed within about 100 ms instead of after the 5-second default timeout.
            sqlite3_busy_timeout(connection.handle, 50)
        }

        /// Short write transactions let index writes interleave. Resumes where it stopped: each
        /// run selects only windows still missing rows.
        func run(batchSize: Int) async throws {
            let state = try connection.prepare("SELECT complete FROM provider_semantic_terms_state WHERE id=1")
            let done = sqlite3_step(state) == SQLITE_ROW && sqlite3_column_int(state, 0) == 1
            connection.release(state)
            if done { return }
            var after: Int64 = 0
            while true {
                try Task.checkCancellation()
                let batch = try read(after: after, limit: batchSize)
                guard let last = batch.last else { break }
                // Tokenize outside the write transaction; only the inserts hold the writer lock.
                let decoder = JSONDecoder()
                let rows = batch.map { row in
                    let window = try? decoder.decode(SemanticWindow.self, from: row.metadata)
                    return (row.key, window.map { tokenizer.terms($0.text) })
                }
                try await write { try insert(rows) }
                after = last.key
                await Task.yield()
            }
            try await write {
                try connection.execute("UPDATE provider_semantic_terms_state SET complete=1 WHERE id=1")
            }
        }

        private func read(after: Int64, limit: Int) throws -> [(key: Int64, metadata: Data)] {
            let select = try connection.prepare(
                "SELECT w.key,w.metadata FROM provider_semantic_windows w WHERE w.key>? AND NOT EXISTS(SELECT 1 FROM provider_semantic_terms_windows t WHERE t.rowid=w.key) ORDER BY w.key LIMIT ?"
            )
            defer { connection.release(select) }
            sqlite3_bind_int64(select, 1, after)
            sqlite3_bind_int64(select, 2, Int64(limit))
            var batch: [(key: Int64, metadata: Data)] = []
            while true {
                let step = sqlite3_step(select)
                if step == SQLITE_DONE { return batch }
                guard step == SQLITE_ROW else {
                    if sqlite3_errcode(connection.handle) == SQLITE_INTERRUPT { throw CancellationError() }
                    throw connection.failure()
                }
                let pointer = sqlite3_column_blob(select, 1)
                let data = pointer.map { Data(bytes: $0, count: Int(sqlite3_column_bytes(select, 1))) } ?? Data()
                batch.append((sqlite3_column_int64(select, 0), data))
            }
        }

        /// Retries a busy writer lock with cancellable sleeps.
        private func write(_ body: () throws -> Void) async throws {
            while true {
                do { return try connection.write(module: SemanticTermIndex.module, body) }
                catch let error as IndexDatabase.DatabaseError where error.code == SQLITE_BUSY {
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
        }

        private func insert(_ rows: [(Int64, [String]?)]) throws {
            // The window may have been replaced or removed since it was read; the index actor
            // writes rows for windows it persists, so skip any row already present.
            let insert = try connection.prepare(
                "INSERT INTO provider_semantic_terms_windows(rowid,terms) SELECT ?1,?2 WHERE EXISTS(SELECT 1 FROM provider_semantic_windows WHERE key=?1) AND NOT EXISTS(SELECT 1 FROM provider_semantic_terms_windows WHERE rowid=?1)"
            )
            defer { connection.release(insert) }
            for (key, terms) in rows {
                sqlite3_reset(insert)
                sqlite3_bind_int64(insert, 1, key)
                // An undecodable window still gets an empty row, so the backfill finishes.
                sqlite3_bind_text(insert, 2, (terms ?? []).joined(separator: " "), -1, transient)
                guard sqlite3_step(insert) == SQLITE_DONE else { throw connection.failure() }
            }
        }
    }
}
