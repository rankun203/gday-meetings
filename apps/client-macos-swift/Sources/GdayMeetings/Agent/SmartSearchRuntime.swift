import Foundation

/// What a Smart Search run needs from the app. Built on the main actor, used off it.
struct SmartSearchEnvironment: Sendable {
    var library: AgentLibrary
    var model: any AgentModelClient
    /// The Quick Search provider adapted for the `search` tool; nil when its model is missing.
    var search: (any AgentSearchBackend)?
    var recorder: (any AgentDataRecorder)?
    /// Tags hidden in the library. Their meetings are skipped in searches and results.
    var excludedTags: Set<UUID> = []
    var limits = AgentLimits()
    /// The clock the agent reasons from; the app passes the current time and time zone.
    var time: AgentTimeContext
}

/// A running Smart Search. `progress` delivers coalesced snapshots; `result` completes once.
final class SmartSearchRun: Sendable {
    let progress: AsyncStream<SmartSearchProgress>
    let result: Task<SmartSearchResult, Never>
    private let agent: SmartSearchAgentHandle

    fileprivate init(
        progress: AsyncStream<SmartSearchProgress>, result: Task<SmartSearchResult, Never>,
        agent: SmartSearchAgentHandle
    ) {
        self.progress = progress
        self.result = result
        self.agent = agent
    }

    /// Stops the agent; `result` still completes with the results gathered so far.
    func stop() { agent.stop() }

    /// Cancels everything, for a search that was replaced.
    func discard() {
        agent.stop()
        result.cancel()
    }
}

/// Holds the agent run once it starts, so Stop works before and after that point.
private final class SmartSearchAgentHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var run: AgentRun?
    private var stopped = false

    func attach(_ run: AgentRun) {
        let cancel = lock.withLock {
            self.run = run
            return stopped
        }
        if cancel { run.cancel() }
    }

    func stop() {
        let run = lock.withLock {
            stopped = true
            return self.run
        }
        run?.cancel()
    }
}

enum SmartSearchRuntime {
    /// Snapshots publish at most this often, except at turn starts and the end.
    static let coalescingInterval: Duration = .milliseconds(120)

    static func start(query: String, people: [PeopleNameRecord], environment: SmartSearchEnvironment)
        -> SmartSearchRun
    {
        let (stream, continuation) = AsyncStream.makeStream(
            of: SmartSearchProgress.self, bufferingPolicy: .bufferingNewest(1))
        let handle = SmartSearchAgentHandle()
        let result = Task.detached(priority: .userInitiated) { () -> SmartSearchResult in
            // Excluded tags hide meetings from every tool at the library boundary, before any
            // content can reach the model.
            var library = environment.library
            if library.hidden == nil {
                library.hidden = AgentHiddenPaths.scan(root: library.root, excludedTags: environment.excludedTags)
            }
            let search = environment.search.map {
                SmartSearchExcludingBackend(base: $0, excludedTags: environment.excludedTags, library: library)
                    as any AgentSearchBackend
            }
            let reducer = SmartSearchReducer(
                library: library, people: people, needsQuickSearchModel: search == nil,
                excludedTags: environment.excludedTags, emit: continuation)
            let registry: AgentToolRegistry
            do { registry = try AgentToolRegistry(SmartSearchTask.tools(library: library, search: search)) }
            catch {
                let outcome = AgentOutcome(ending: .failed(error.localizedDescription))
                let value = await reducer.finish(outcome, evidence: nil)
                continuation.finish()
                return value
            }
            let task = SmartSearchTask.task(
                input: SmartSearchTask.input(query: query, time: environment.time, people: people),
                context: AgentContext.load(library: library), limits: environment.limits, time: environment.time)
            let run = await AgentRunner(model: environment.model, tools: registry, recorder: environment.recorder)
                .start(task)
            handle.attach(run)
            for await event in run.events { await reducer.receive(event, evidence: run.evidence) }
            let outcome = await run.outcome.value
            let value = await reducer.finish(outcome, evidence: run.evidence)
            continuation.finish()
            return value
        }
        // A consumer that goes away, such as a replaced search, discards the run.
        continuation.onTermination = { termination in
            if case .cancelled = termination {
                handle.stop()
                result.cancel()
            }
        }
        return SmartSearchRun(progress: stream, result: result, agent: handle)
    }
}

/// Applies the library's hidden tags to every search the agent makes. The index filters by tag;
/// hidden paths are dropped as well, in case the index lags behind a tag change.
struct SmartSearchExcludingBackend: AgentSearchBackend {
    let base: any AgentSearchBackend
    let excludedTags: Set<UUID>
    var library: AgentLibrary? = nil
    func search(_ query: String, limit: Int, filters: AgentSearchFilters) async throws -> [AgentSearchPassage] {
        var filters = filters
        filters.excludingTags.formUnion(excludedTags)
        let passages = try await base.search(query, limit: limit, filters: filters)
        guard let library, library.hidden != nil else { return passages }
        return passages.filter { !library.isHidden($0.path) }
    }

    func searchBatch(_ queries: [String], limit: Int, filters: AgentSearchFilters) async throws
        -> [Result<[AgentSearchPassage], Error>]
    {
        var filters = filters
        filters.excludingTags.formUnion(excludedTags)
        let results = try await base.searchBatch(queries, limit: limit, filters: filters)
        guard let library, library.hidden != nil else { return results }
        return results.map { $0.map { $0.filter { !library.isHidden($0.path) } } }
    }
}

/// Folds agent events into progress snapshots off the main actor, and assembles the final
/// results and answer. Snapshots are coalesced; turn starts and the end publish at once.
actor SmartSearchReducer {
    private let library: AgentLibrary
    private let people: [UUID: String]
    private let excludedTags: Set<UUID>
    private let emit: AsyncStream<SmartSearchProgress>.Continuation
    private var progress = SmartSearchProgress()
    private var lastEmitted: SmartSearchProgress?
    private var lastEmit: ContinuousClock.Instant?
    private var pendingFlush: Task<Void, Never>?
    /// Results returned since the current turn started, for the next "Reviewing" row.
    private var returnedThisTurn = 0
    /// Passages per search query, in the order queries finished.
    private var searches: [[AgentSearchPassage]] = []
    /// The first query that returned each passage, for choosing the part a result shows.
    private var firstQuery: [String: String] = [:]
    private var meetings: [String: SmartSearchMeetingInfo?] = [:]
    private var evidence: AgentEvidence?
    /// The glance or finish arguments streaming now; parsed into the draft when a snapshot publishes.
    private var streaming: (tool: String, arguments: String)?
    private var streamingChanged = false

    init(
        library: AgentLibrary, people: [PeopleNameRecord], needsQuickSearchModel: Bool, excludedTags: Set<UUID>,
        emit: AsyncStream<SmartSearchProgress>.Continuation
    ) {
        self.library = library
        self.people = Dictionary(people.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        self.excludedTags = excludedTags
        self.emit = emit
        progress.needsQuickSearchModel = needsQuickSearchModel
    }

    func receive(_ event: AgentEvent, evidence: AgentEvidence?) {
        self.evidence = evidence
        var immediate = false
        switch event {
        case .started:
            immediate = true
        case .turnStarted(let turn):
            markTurnDone()
            progress.turns = turn
            let title = turn == 1 ? "Planning searches" : "Reviewing \(returnedThisTurn.formatted()) results"
            progress.steps.append(SmartSearchStep(id: "turn.\(turn)", turn: turn, kind: .turn, title: title))
            returnedThisTurn = 0
            immediate = true
        case .modelCalling(let turn, let tool):
            guard tool == "finish", !progress.writing else { break }
            markTurnDone()
            startWriting(turn: turn, evidence: evidence)
            immediate = true
        case .modelWriting(_, let tool, let arguments):
            streaming = (tool, arguments)
            streamingChanged = true
        case .modelReplied(let turn, _, let usage):
            markTurnDone()
            if let usage, usage.inputTokens > 0, let index = index("turn.\(turn)") {
                progress.steps[index].detail = SmartSearchStep.contextText(usage.inputTokens)
            }
        case .toolStarted(let activity):
            started(activity, evidence: evidence)
        case .toolFinished(let activity, let result):
            finished(activity, result)
        case .finished, .cancelled, .failed:
            break
        }
        progress.passagesRead = Self.passageCount(evidence)
        publish(immediately: immediate)
    }

    // MARK: Rows

    private func index(_ id: String) -> Int? { progress.steps.firstIndex { $0.id == id } }

    private func markTurnDone() {
        if let index = index("turn.\(progress.turns)"), progress.steps[index].state == .running {
            progress.steps[index].state = .done
        }
    }

    private func startWriting(turn: Int, evidence: AgentEvidence?) {
        progress.writing = true
        let passages = Self.passageCount(evidence)
        progress.steps.append(
            SmartSearchStep(
                id: "write.\(turn)", turn: turn, kind: .write,
                title: "Writing answer from \(passages.formatted()) \(passages == 1 ? "passage" : "passages")"))
    }

    private func started(_ activity: AgentToolActivity, evidence: AgentEvidence?) {
        let arguments = activity.arguments
        switch activity.name {
        case "search":
            let queries = AgentSearchTool.queries(arguments)
            let detail = searchConstraints(arguments)
            for (offset, query) in queries.enumerated() {
                progress.steps.append(
                    SmartSearchStep(
                        id: "\(activity.id).\(offset)", turn: activity.turn, kind: .search, title: "“\(query)”",
                        detail: detail))
            }
            progress.searches += queries.count
        case "grep":
            let pattern = arguments["pattern"]?.stringValue ?? ""
            let scope = arguments["path"]?.stringValue.flatMap { $0.isEmpty ? nil : "in " + folderName($0) }
            progress.steps.append(
                SmartSearchStep(
                    id: activity.id, turn: activity.turn, kind: .text, title: "Exact text “\(pattern)”", detail: scope))
        case "commit":
            progress.steps.append(
                SmartSearchStep(id: activity.id, turn: activity.turn, kind: .keep, title: "Keeping passages"))
        case "read":
            progress.steps.append(
                SmartSearchStep(id: activity.id, turn: activity.turn, kind: .read, title: readTitle(arguments)))
        case "list":
            progress.steps.append(
                SmartSearchStep(
                    id: activity.id, turn: activity.turn, kind: .other,
                    title: "Listing " + folderName(arguments["path"]?.stringValue ?? "")))
        case "finish":
            // JSON reply mode doesn't stream call names; the row appears when finish runs.
            if !progress.writing { startWriting(turn: activity.turn, evidence: evidence) }
        case "glance":
            progress.steps.append(
                SmartSearchStep(id: activity.id, turn: activity.turn, kind: .other, title: "Showing a first answer"))
        default:
            progress.steps.append(
                SmartSearchStep(id: activity.id, turn: activity.turn, kind: .other, title: activity.summary))
        }
    }

    private func finished(_ activity: AgentToolActivity, _ result: AgentToolResult) {
        switch activity.name {
        case "search":
            let perQuery = AgentSearchTool.passages(from: result)
            let errors = Dictionary(
                (result.payload?["searches"]?.arrayValue ?? []).compactMap { item -> (String, String)? in
                    guard let query = item["query"]?.stringValue, let error = item["error"]?.stringValue else {
                        return nil
                    }
                    return (query, error)
                }, uniquingKeysWith: { first, _ in first })
            let queries = AgentSearchTool.queries(activity.arguments)
            for (offset, query) in queries.enumerated() {
                guard let index = index("\(activity.id).\(offset)") else { continue }
                if let error = errors[query] {
                    progress.steps[index].state = .failed(Self.shortReason(error))
                }
                else if result.isError, perQuery.isEmpty {
                    progress.steps[index].state = .failed(Self.shortReason(result.summary))
                }
                else {
                    let passages = perQuery.first { $0.query == query }?.passages ?? []
                    progress.steps[index].state = .done
                    progress.steps[index].count = passages.count
                    searches.append(passages)
                    for passage in passages where firstQuery[passage.evidenceKey] == nil {
                        firstQuery[passage.evidenceKey] = query
                    }
                    returnedThisTurn += passages.count
                }
            }
            if evidence?.commitsRequired != true { publishProvisionalResults() }
        case "commit":
            guard let index = index(activity.id) else { break }
            if result.isError {
                progress.steps[index].state = .failed(Self.shortReason(result.summary))
                break
            }
            let labels = (result.payload?["kept"]?.arrayValue ?? []).compactMap { $0["label"]?.stringValue }
            progress.steps[index].state = .done
            progress.steps[index].title = keptTitle(labels)
            progress.steps[index].count = labels.count
            progress.steps[index].countsPassages = true
            publishProvisionalResults()
        case "glance":
            if let index = index(activity.id) {
                progress.steps[index].state = result.isError ? .failed(Self.shortReason(result.summary)) : .done
            }
            streaming = nil
            // The checked glance replaces its streamed text; invalid citations never show.
            if !result.isError, let answer = result.payload?["answer"],
                let draft = buildAnswer(answer, final: true), !draft.points.isEmpty
            {
                progress.draft = draft
            }
        case "finish":
            streaming = nil
            guard let index = index("write.\(activity.turn)") else { break }
            if result.isError {
                // A rejected answer goes back to the model; its next turn writes again.
                progress.steps.remove(at: index)
                progress.writing = false
            }
            else {
                progress.steps[index].state = .done
            }
        default:
            guard let index = index(activity.id) else { break }
            if result.isError {
                progress.steps[index].state = .failed(Self.shortReason(result.summary))
                break
            }
            progress.steps[index].state = .done
            if activity.name == "grep" {
                progress.steps[index].count = result.count ?? 0
            }
            else if activity.name == "read", isTranscriptRead(activity.arguments) {
                progress.steps[index].count = result.count
                progress.steps[index].countsPassages = true
            }
            returnedThisTurn += result.count ?? 0
        }
    }

    // MARK: Publishing

    private func publish(immediately: Bool) {
        let now = ContinuousClock.now
        if immediately || lastEmit.map({ $0.duration(to: now) >= SmartSearchRuntime.coalescingInterval }) ?? true {
            flush()
            return
        }
        guard pendingFlush == nil, let lastEmit else { return }
        let due = lastEmit.advanced(by: SmartSearchRuntime.coalescingInterval)
        pendingFlush = Task { [weak self] in
            // A cancelled flush was replaced by an immediate one.
            guard (try? await Task.sleep(until: due, clock: .continuous)) != nil else { return }
            await self?.flush()
        }
    }

    private func flush() {
        pendingFlush?.cancel()
        pendingFlush = nil
        lastEmit = .now
        updateDraft()
        guard progress != lastEmitted else { return }
        lastEmitted = progress
        emit.yield(progress)
    }

    // MARK: Progressive answer and results

    /// Parses the streaming arguments once per snapshot. A new stream replaces a shown draft
    /// with points only once it has a point itself, so the answer never blanks between glance and finish.
    private func updateDraft() {
        guard streamingChanged, let streaming else { return }
        streamingChanged = false
        guard let arguments = AgentPartialJSON.parse(streaming.arguments) else { return }
        let answer = streaming.tool == "finish" ? arguments["answer"] : arguments
        guard let answer, let draft = buildAnswer(answer, final: false), !draft.lead.isEmpty || !draft.points.isEmpty
        else { return }
        // A new stream that has only its lead so far keeps the points already shown.
        if draft.points.isEmpty, progress.draft?.points.isEmpty == false { return }
        progress.draft = draft
    }

    /// Passages the answer can draw on: kept ones in runs that stage passages, otherwise all labelled.
    static func passageCount(_ evidence: AgentEvidence?) -> Int {
        guard let evidence else { return 0 }
        return evidence.commitsRequired ? evidence.commits.count : evidence.count
    }

    private func publishProvisionalResults() {
        var results = evidence?.commitsRequired == true ? committedResults(order: nil) : gatheredResults()
        if !excludedTags.isEmpty {
            results.removeAll { result in
                info(meetingID: result.meetingID).map { !$0.tagIDs.isDisjoint(with: excludedTags) } ?? false
            }
        }
        progress.results = SmartSearchProvisionalResults(revision: progress.results.revision + 1, results: results)
    }

    // MARK: End

    func finish(_ outcome: AgentOutcome, evidence: AgentEvidence?) -> SmartSearchResult {
        self.evidence = evidence
        let ending: SmartSearchResult.Ending
        switch outcome.ending {
        case .finished, .answered: ending = .finished
        case .cancelled: ending = .stopped
        case .failed(let message): ending = .failed(message)
        case .limit(let kind): ending = .limit(kind)
        }
        let rowEnd: SmartSearchStep.State
        switch ending {
        case .finished:
            progress.phase = .finished
            rowEnd = .done
        case .stopped:
            progress.phase = .stopped
            rowEnd = .stopped
        case .failed(let message):
            progress.phase = .failed
            rowEnd = .failed(Self.shortReason(message))
        case .limit(let kind):
            progress.phase = .limit
            rowEnd = .failed(kind.title + " reached")
        }
        let running = progress.steps.indices.filter { progress.steps[$0].state == .running }
        for index in running { progress.steps[index].state = rowEnd }
        // Nothing was running, such as a limit reached between turns: the last turn row shows why.
        if running.isEmpty, case .failed = rowEnd,
            let last = progress.steps.lastIndex(where: { $0.kind == .turn || $0.kind == .write })
        {
            progress.steps[last].state = rowEnd
        }
        if running.isEmpty, case .failed = rowEnd, progress.steps.isEmpty {
            progress.steps.append(
                SmartSearchStep(id: "turn.1", turn: 1, kind: .turn, title: "Planning searches", state: rowEnd))
        }
        progress.writing = false
        progress.turns = outcome.turns
        progress.passagesRead = Self.passageCount(evidence)

        var results: [FusedSearchResult]
        var answer: SmartSearchAnswerPhase
        let kept = evidence?.commitsRequired == true && !(evidence?.commits.isEmpty ?? true)
        if case .finished = outcome.ending, let payload = outcome.result {
            results = kept ? committedResults(order: payload) : finishedResults(payload)
            answer = resolveAnswer(payload).map(SmartSearchAnswerPhase.ready) ?? .noAnswer
        }
        else {
            // Stop and limits keep what was kept; a run that kept nothing shows what it found.
            results = kept ? committedResults(order: nil) : gatheredResults()
            switch ending {
            case .finished: answer = .noAnswer
            case .stopped: answer = .stopped
            case .failed: answer = .failed
            case .limit(let kind): answer = .limit(kind)
            }
            // What was already shown stays, marked incomplete.
            updateDraft()
            if ending != .finished, let draft = progress.draft { answer = .incomplete(draft, ending) }
            // A model that answered in plain text instead of calling finish still gets its answer shown.
            if case .answered = outcome.ending,
                let text = outcome.answer?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty
            {
                answer = .incomplete(
                    SmartSearchAnswer(lead: text, points: [], passagesRead: progress.passagesRead), .finished)
            }
        }
        if !excludedTags.isEmpty {
            results.removeAll { result in
                info(meetingID: result.meetingID).map { !$0.tagIDs.isDisjoint(with: excludedTags) } ?? false
            }
        }
        flush()
        return SmartSearchResult(
            ending: ending, results: results, answer: answer, progress: progress, outcome: outcome)
    }

    /// Results in the order of the finish items. Each meeting shows the passages its searches
    /// returned, the one nearest the item's start first.
    private func finishedResults(_ payload: AgentJSON) -> [FusedSearchResult] {
        let scores = fusedScores()
        let passages = uniquePassages()
        var results: [FusedSearchResult] = []
        var sequence: Int64 = 0
        for (rank, item) in (payload["items"]?.arrayValue ?? []).enumerated() {
            guard let folder = item["meeting"]?.stringValue.map(SmartSearchTask.normalizedFolder),
                let info = info(folder: folder)
            else { continue }
            let start = item["start"]?.doubleValue
            var matches = passages.filter { $0.meetingID == info.id }
            matches.sort { left, right in
                if let start {
                    let leftDistance = left.start.map { abs($0 - start) } ?? .infinity
                    let rightDistance = right.start.map { abs($0 - start) } ?? .infinity
                    if leftDistance != rightDistance { return leftDistance < rightDistance }
                }
                return (scores[left.evidenceKey] ?? 0) > (scores[right.evidenceKey] ?? 0)
            }
            let evidence: [ProviderSearchResult]
            if matches.isEmpty {
                // Found by listing or exact text: show the meeting with the model's reason.
                sequence += 1
                let reason = item["reason"]?.stringValue ?? ""
                evidence = [
                    ProviderSearchResult(
                        id: "smart:\(folder)", meetingID: info.id, title: info.title, excerpt: reason,
                        sourceRevision: nil,
                        passage: LibrarySearchResult(
                            id: sequence, meetingID: info.id, title: info.title, createdAt: info.date ?? .distantPast,
                            kind: .title, segmentID: nil, start: nil, excerpt: reason),
                        createdAt: info.date)
                ]
            }
            else {
                evidence = matches.map { passage in
                    sequence += 1
                    return self.result(passage, sequence: sequence, date: info.date)
                }
            }
            let score = 1 / Double(rank + 1)
            results += evidence.map { FusedSearchResult(meetingID: info.id, score: score, evidence: [$0]) }
        }
        return results
    }

    /// Kept passages with their reasons. With finish arguments, meetings follow the finish items
    /// and others drop out; each meeting's passages start nearest the item's start, then in
    /// commit order. Without them, commit order.
    private func committedResults(order payload: AgentJSON?) -> [FusedSearchResult] {
        guard let evidence else { return [] }
        let found = Dictionary(
            uniquePassages().compactMap { passage in
                evidence.existingLabel(key: passage.evidenceKey).map { ($0, passage) }
            }, uniquingKeysWith: { first, _ in first })
        var speakers = SmartSearchSpeakers(library: library)
        var sequence: Int64 = 0
        func make(_ entry: AgentEvidenceEntry, reason: String) -> ProviderSearchResult? {
            guard let folder = entry.meetingFolder, let info = info(folder: folder) else { return nil }
            sequence += 1
            var result: ProviderSearchResult
            if let passage = found[entry.label] {
                result = self.result(passage, sequence: sequence, date: info.date)
            }
            else {
                let kind: LibrarySearchKind =
                    switch entry.kind {
                    case .notes: .notes
                    case .summary: .summary
                    case .transcript: .transcript
                    case .other: .title
                    }
                let text = entry.kind == .transcript ? speakers.rowText(for: entry, folder: folder) ?? "" : ""
                let created = info.date ?? .distantPast
                result = ProviderSearchResult(
                    id: "smart:\(entry.path)#\(entry.label)", meetingID: info.id, title: info.title, excerpt: text,
                    sourceRevision: nil,
                    passage: LibrarySearchResult(
                        id: sequence, meetingID: info.id, title: info.title, createdAt: created, kind: kind,
                        segmentID: entry.segmentID, start: entry.start, excerpt: text, end: entry.end),
                    createdAt: created)
            }
            result.reason = reason
            return result
        }
        let commits = evidence.commits
        guard let payload else {
            return commits.prefix(SearchCoordinator.maximumResults).enumerated().compactMap { offset, commit in
                make(commit.entry, reason: commit.reason).map {
                    FusedSearchResult(meetingID: $0.meetingID, score: 1 / Double(offset + 1), evidence: [$0])
                }
            }
        }
        var results: [FusedSearchResult] = []
        var listed: Set<String> = []
        for (rank, item) in (payload["items"]?.arrayValue ?? []).enumerated() {
            guard let folder = item["meeting"]?.stringValue.map(SmartSearchTask.normalizedFolder),
                listed.insert(folder).inserted, let info = info(folder: folder)
            else { continue }
            let start = item["start"]?.doubleValue
            let matches = commits.enumerated().filter { $0.element.entry.meetingFolder == folder }.sorted {
                left, right in
                if let start {
                    let leftDistance = left.element.entry.start.map { abs($0 - start) } ?? .infinity
                    let rightDistance = right.element.entry.start.map { abs($0 - start) } ?? .infinity
                    if leftDistance != rightDistance { return leftDistance < rightDistance }
                }
                return left.offset < right.offset
            }.map(\.element)
            var evidence = matches.compactMap { make($0.entry, reason: $0.reason) }
            if evidence.isEmpty {
                // Listed without a kept passage, such as a meeting found by its date: the meeting itself.
                sequence += 1
                let reason = item["reason"]?.stringValue ?? ""
                evidence = [
                    ProviderSearchResult(
                        id: "smart:\(folder)", meetingID: info.id, title: info.title, excerpt: "", sourceRevision: nil,
                        passage: LibrarySearchResult(
                            id: sequence, meetingID: info.id, title: info.title, createdAt: info.date ?? .distantPast,
                            kind: .title, segmentID: nil, start: nil, excerpt: ""),
                        createdAt: info.date, reason: reason)
                ]
            }
            let score = 1 / Double(rank + 1)
            results += evidence.map { FusedSearchResult(meetingID: info.id, score: score, evidence: [$0]) }
        }
        return results
    }

    /// Stop, failure and limits: the passages searches returned, in Quick Search order,
    /// merged across queries by reciprocal rank.
    private func gatheredResults() -> [FusedSearchResult] {
        let scores = fusedScores()
        let passages = uniquePassages().enumerated().sorted { left, right in
            let leftScore = scores[left.element.evidenceKey] ?? 0
            let rightScore = scores[right.element.evidenceKey] ?? 0
            return leftScore == rightScore ? left.offset < right.offset : leftScore > rightScore
        }.map(\.element)
        return passages.prefix(SearchCoordinator.maximumResults).enumerated().map { offset, passage in
            FusedSearchResult(
                meetingID: passage.meetingID, score: scores[passage.evidenceKey] ?? 0,
                evidence: [self.result(passage, sequence: Int64(offset + 1), date: passage.createdAt)])
        }
    }

    private func fusedScores() -> [String: Double] {
        var scores: [String: Double] = [:]
        for list in searches {
            for (rank, passage) in list.enumerated() {
                scores[passage.evidenceKey, default: 0] += 1 / Double(61 + rank)
            }
        }
        return scores
    }

    private func uniquePassages() -> [AgentSearchPassage] {
        var seen: Set<String> = []
        return searches.flatMap { $0 }.filter { seen.insert($0.evidenceKey).inserted }
    }

    /// A search passage as a result, showing the part the agent saw: it starts and ends at words.
    private func result(_ passage: AgentSearchPassage, sequence: Int64, date: Date?) -> ProviderSearchResult {
        let kind: LibrarySearchKind =
            switch AgentEvidenceEntry.kind(path: passage.path) {
            case .notes: .notes
            case .summary: .summary
            case .transcript: .transcript
            case .other: .title
            }
        let created = passage.createdAt ?? date ?? .distantPast
        let text = AgentSearchTool.excerpt(passage, query: firstQuery[passage.evidenceKey] ?? "").text
        return ProviderSearchResult(
            id: "smart:" + passage.evidenceKey, meetingID: passage.meetingID, title: passage.title,
            excerpt: text, sourceRevision: nil,
            passage: LibrarySearchResult(
                id: sequence, meetingID: passage.meetingID, title: passage.title, createdAt: created, kind: kind,
                segmentID: passage.segmentID, start: passage.start, excerpt: text, end: passage.end),
            createdAt: created)
    }

    private func resolveAnswer(_ payload: AgentJSON) -> SmartSearchAnswer? {
        guard let answer = payload["answer"], answer != .null, var resolved = buildAnswer(answer, final: true),
            !resolved.points.isEmpty
        else { return nil }
        resolved.droppedCitations = payload[SmartSearchTask.droppedKey]?.intValue ?? 0
        return resolved
    }

    /// Resolves titles, dates and speakers. A checked answer keeps points with citations; a
    /// streamed one also shows the point being written, with partial text and only citations
    /// whose labels are complete and match a passage read from that meeting.
    private func buildAnswer(_ answer: AgentJSON, final: Bool) -> SmartSearchAnswer? {
        var speakers = SmartSearchSpeakers(library: library)
        var points: [SmartSearchAnswer.Point] = []
        for (offset, item) in (answer["points"]?.arrayValue ?? []).prefix(SmartSearchTask.maxPoints).enumerated() {
            guard let meeting = AgentPartialJSON.text(item["meeting"]), meeting.complete,
                let text = AgentPartialJSON.text(item["text"]), !text.text.isEmpty
            else { continue }
            let folder = SmartSearchTask.normalizedFolder(meeting.text)
            guard let info = info(folder: folder), info.tagIDs.isDisjoint(with: excludedTags) else { continue }
            var labels: [String] = []
            for value in item["cite"]?.arrayValue ?? [] {
                guard let label = AgentPartialJSON.text(value), label.complete else { continue }
                let normalized = label.text.trimmingCharacters(in: .whitespaces).lowercased()
                if !labels.contains(normalized) { labels.append(normalized) }
            }
            let citations = labels.prefix(SmartSearchTask.maxCitations).compactMap { label in
                evidence?.entry(label).flatMap { entry -> SmartSearchAnswer.Citation? in
                    guard entry.meetingFolder == folder else { return nil }
                    // Only kept passages count as evidence where the run stages them.
                    if evidence?.commitsRequired == true, evidence?.isCommitted(label) != true { return nil }
                    let kind: LibrarySearchKind =
                        switch entry.kind {
                        case .notes: .notes
                        case .summary: .summary
                        case .transcript, .other: .transcript
                        }
                    return SmartSearchAnswer.Citation(
                        id: entry.label, meetingID: info.id, kind: kind, start: entry.start, end: entry.end,
                        segmentID: entry.segmentID,
                        speaker: kind == .transcript ? speakers.speaker(for: entry, folder: folder) : nil)
                }
            }
            if final, citations.isEmpty { continue }
            let id = final ? (item[SmartSearchTask.positionKey]?.intValue ?? offset) : offset
            points.append(
                SmartSearchAnswer.Point(
                    id: id, meetingID: info.id, title: info.title, date: info.date, text: text.text,
                    citations: citations))
        }
        return SmartSearchAnswer(
            lead: AgentPartialJSON.text(answer["lead"])?.text ?? "", points: points,
            passagesRead: Self.passageCount(evidence))
    }

    // MARK: Library lookups

    private func info(folder: String) -> SmartSearchMeetingInfo? {
        if let cached = meetings[folder] { return cached }
        let value = SmartSearchMeetingInfo.read(folder: folder, library: library)
        meetings[folder] = value
        return value
    }

    private func info(meetingID: UUID) -> SmartSearchMeetingInfo? {
        meetings.values.compactMap { $0 }.first { $0.id == meetingID }
            ?? AgentMeetingFolders(library: library).folder(for: meetingID).flatMap(info(folder:))
    }

    private func folderName(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/ ."))
        switch trimmed {
        case "": return "the library"
        case AgentLibrary.meetingsFolder: return "meetings"
        case AgentLibrary.peopleFolder: return "People"
        case AgentLibrary.tagsFolder: return "Tags"
        default:
            if let folder = AgentText.meetingFolder(trimmed), let info = info(folder: folder) { return info.title }
            return trimmed
        }
    }

    /// The meetings of kept passages, such as `Kept from Budget Review and Design Sync`.
    private func keptTitle(_ labels: [String]) -> String {
        var titles: [String] = []
        for label in labels {
            guard let folder = evidence?.entry(label)?.meetingFolder, let title = info(folder: folder)?.title,
                !titles.contains(title)
            else { continue }
            titles.append(title)
        }
        guard !titles.isEmpty else { return "Kept passages" }
        let shown = titles.count > 2 ? [titles[0], "\(titles.count - 1) more"] : titles
        return "Kept from " + shown.formatted(.list(type: .and))
    }

    /// A read item's file and position; a passage label resolves to the passage's file and place.
    private func target(_ item: AgentJSON) -> (path: String, selector: AgentSelector?) {
        let selector = try? AgentSelector.parse(item["selector"])
        if case .around(.label(let label), _, _)? = selector, let entry = evidence?.entry(label) {
            if let start = entry.start { return (entry.path, .time(start, entry.end ?? start)) }
            return (entry.path, entry.section.map { .heading($0) })
        }
        return (item["path"]?.stringValue ?? "", selector)
    }

    /// What a read shows, such as `Reading Budget Review, 01:20–03:05` or `…, rows 40–80`.
    private func readTitle(_ arguments: AgentJSON) -> String {
        let items = arguments["items"]?.arrayValue.flatMap { $0.isEmpty ? nil : $0 } ?? [arguments]
        let described = items.map { describe(target($0)) }
        guard let first = described.first else { return "Reading" }
        return "Reading " + first + (described.count > 1 ? " and \(described.count - 1) more" : "")
    }

    private func describe(_ target: (path: String, selector: AgentSelector?)) -> String {
        let path = target.path
        let parts = path.split(separator: "/").map(String.init)
        if parts.first == AgentLibrary.peopleFolder { return "People" }
        if parts.first == AgentLibrary.tagsFolder { return "Tags" }
        guard let folder = AgentText.meetingFolder(path), let info = info(folder: folder) else {
            return (path as NSString).lastPathComponent
        }
        let kind = AgentEvidenceEntry.kind(path: path)
        switch target.selector {
        case .time(let start, let end)?:
            let range =
                end.isFinite && end > start ? "\(AgentText.time(start))–\(AgentText.time(end))" : AgentText.time(start)
            return "\(info.title), \(range)"
        case .lines(let start, let end)?:
            return "\(info.title), \(kind == .transcript ? "rows" : "lines") \(start)–\(end)"
        case .heading(let heading)?, .around(.heading(let heading), _, _)?:
            return "\(info.title), \(heading)"
        case .around(.time(let time), _, _)?:
            return "\(info.title), around \(AgentText.time(time))"
        case .around(.line(let line), _, _)?, .around(.rowPart(let line, _), _, _)?:
            return "\(info.title), \(kind == .transcript ? "row" : "line") \(line)"
        default:
            switch kind {
            case .notes: return "\(info.title), notes"
            case .summary: return "\(info.title), summary"
            default: return info.title
            }
        }
    }

    private func isTranscriptRead(_ arguments: AgentJSON) -> Bool {
        let items = arguments["items"]?.arrayValue.flatMap { $0.isEmpty ? nil : $0 } ?? [arguments]
        return items.allSatisfy { item in
            let path = target(item).path
            return AgentEvidenceEntry.kind(path: path) == .transcript
                || AgentAudioReader().matches(AgentEntry(path: path, url: library.root, isDirectory: false, size: 0))
        }
    }

    private func searchConstraints(_ arguments: AgentJSON) -> String? {
        guard let filters = try? AgentSearchTool.filters(arguments) else { return nil }
        var parts: [String] = []
        let names = filters.people.isEmpty ? [:] : AgentRecordNames.shared.names(library: library).people
        parts += filters.people.compactMap { people[$0] ?? names[$0.uuidString] }.sorted()
        let day = Date.ISO8601FormatStyle(timeZone: .current).year().month().day()
        if let after = filters.after { parts.append("from " + after.formatted(day)) }
        if let before = filters.before { parts.append("before " + before.formatted(day)) }
        if !filters.meetings.isEmpty {
            parts.append(filters.meetings.count == 1 ? "in 1 meeting" : "in \(filters.meetings.count) meetings")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// A few words for a row that ended with an error. The full text stays in the trace.
    static func shortReason(_ message: String) -> String {
        let lower = message.lowercased()
        if lower.contains("timed out") { return "Timed out" }
        if lower.contains("offline") || lower.contains("connect") || lower.contains("network")
            || lower.contains("host")
        {
            return "Couldn’t connect"
        }
        if lower.contains("cancel") { return "Stopped" }
        let trimmed = message.trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespacesAndNewlines))
        return trimmed.count <= 40 ? trimmed : "Couldn’t finish"
    }
}

/// Title, date and tags of a meeting folder, from `metadata.json`.
struct SmartSearchMeetingInfo: Sendable, Equatable {
    let id: UUID
    let title: String
    let date: Date?
    let tagIDs: Set<UUID>

    static func read(folder: String, library: AgentLibrary) -> SmartSearchMeetingInfo? {
        let name = (folder as NSString).lastPathComponent
        let json = (try? library.entry(AgentText.join(folder, MeetingFile.metadata.relativePath)))
            .flatMap { try? library.text($0) }.flatMap(AgentJSON.parse)
        guard let id = json?["id"]?.stringValue.flatMap(UUID.init) ?? MeetingFolderLocation.identity(name) else {
            return nil
        }
        return SmartSearchMeetingInfo(
            id: id, title: json?["title"]?.stringValue ?? "Untitled Meeting",
            date: json?["createdAt"]?.doubleValue.map(Date.init(timeIntervalSinceReferenceDate:)),
            tagIDs: Set((json?["tagIDs"]?.arrayValue ?? []).compactMap { $0.stringValue.flatMap(UUID.init) }))
    }
}

/// Speaker of a cited transcript passage, from the meeting's saved speaker associations.
struct SmartSearchSpeakers {
    let library: AgentLibrary
    private var rows: [String: [AgentTranscriptReader.Row]] = [:]
    private var speakers: [String: [String: (label: String, track: String, personID: UUID?)]] = [:]

    init(library: AgentLibrary) { self.library = library }

    mutating func speaker(for entry: AgentEvidenceEntry, folder: String) -> SmartSearchAnswer.Speaker? {
        var speakerID = entry.speakerID
        var label: String?
        if speakerID == nil, let start = entry.start {
            // Search passages span rows; the row speaking at the passage start is the speaker.
            let row =
                transcriptRows(folder).first { $0.start <= start + 0.5 && $0.end > start }
                ?? transcriptRows(folder).first { $0.start >= start }
            speakerID = row?.speakerID
            label = row?.speaker
        }
        let known = speakerID.flatMap { meetingSpeakers(folder)[$0] }
        let personID = known?.personID
        let personName = personID.flatMap { AgentRecordNames.shared.names(library: library).people[$0.uuidString] }
        let speakerLabel = known?.label ?? label ?? ""
        guard let name = personName ?? (speakerLabel.isEmpty ? nil : speakerLabel) else { return nil }
        return SmartSearchAnswer.Speaker(
            name: name,
            colorKey: TranscriptSpeakerPalette.displayKey(
                personID: personID, track: known?.track ?? "", label: speakerLabel))
    }

    /// The text of a cited transcript row, for a kept passage that came from a read.
    mutating func rowText(for entry: AgentEvidenceEntry, folder: String) -> String? {
        let rows = transcriptRows(folder)
        let row =
            entry.segmentID.flatMap { id in rows.first { $0.id == id } }
            ?? entry.start.flatMap { start in rows.first { $0.start <= start + 0.5 && $0.end > start } }
        return row?.text
    }

    private mutating func transcriptRows(_ folder: String) -> [AgentTranscriptReader.Row] {
        if let cached = rows[folder] { return cached }
        let text =
            (try? library.entry(AgentText.join(folder, MeetingFile.transcript.relativePath)))
            .flatMap { try? library.text($0) } ?? ""
        let parsed = text.split(separator: "\n").enumerated().compactMap {
            AgentTranscriptReader.row($1, number: $0 + 1)
        }
        rows[folder] = parsed
        return parsed
    }

    private mutating func meetingSpeakers(_ folder: String) -> [String: (label: String, track: String, personID: UUID?)]
    {
        if let cached = speakers[folder] { return cached }
        let json = (try? library.entry(AgentText.join(folder, MeetingFile.content.relativePath)))
            .flatMap { try? library.text($0) }.flatMap(AgentJSON.parse)
        var result: [String: (label: String, track: String, personID: UUID?)] = [:]
        for speaker in json?["speakers"]?.arrayValue ?? [] {
            guard let id = speaker["id"]?.stringValue else { continue }
            result[id] = (
                speaker["label"]?.stringValue ?? "", speaker["track"]?.stringValue ?? "",
                speaker["personID"]?.stringValue.flatMap(UUID.init)
            )
        }
        speakers[folder] = result
        return result
    }
}
