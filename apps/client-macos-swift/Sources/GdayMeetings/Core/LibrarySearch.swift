import AppKit
import Combine
import Foundation
import SwiftUI

/// Indexed source locations let search open content without starting playback.
enum LibrarySearchKind: String, Codable, Sendable { case title, notes, summary, transcript }

struct LibrarySearchPassage: Hashable, Sendable {
    var kind: LibrarySearchKind
    var segmentID: UUID? = nil
    var start: Double? = nil
    var text: String
    var end: Double? = nil
}

struct LibrarySearchResult: Identifiable, Equatable, Codable, Sendable {
    let id: Int64
    let meetingID: UUID
    let title: String
    let createdAt: Date
    let kind: LibrarySearchKind
    let segmentID: UUID?
    let start: Double?
    let excerpt: String
    var end: Double? = nil
}

/// The results header after a search finishes, timed from Enter to the final results.
/// Smart Search adds the model turns and searches it used.
struct SearchCompletionSummary: Equatable, Sendable {
    var matches: Int
    var seconds: Double
    var turns: Int? = nil
    var searches: Int? = nil
    /// Smart Search stopped by the person; the results are those gathered so far.
    var stopped = false

    func text(locale: Locale = .current) -> String {
        let time = seconds.formatted(.number.precision(.fractionLength(3)).locale(locale)) + " seconds"
        let count = matches.formatted(.number.locale(locale)) + (matches == 1 ? " match" : " matches")
        let found = matches == 0 ? "No matches found in \(time)" : "Found \(count) in \(time)"
        guard let turns, let searches else { return found + "." }
        if stopped {
            return "Stopped after \(Self.usage(turns: turns, searches: searches)). "
                + (matches == 0 ? "No matches found so far." : "Showing \(count) found so far.")
        }
        // Same sentence as Quick Search, with Smart Search's effort as a short aside.
        let turnCount = "\(turns) \(turns == 1 ? "turn" : "turns")"
        let searchCount = "\(searches) \(searches == 1 ? "search" : "searches")"
        return "\(found) (\(turnCount), \(searchCount))."
    }

    /// "3 turns and 8 searches", with singular forms.
    static func usage(turns: Int, searches: Int) -> String {
        "\(turns) \(turns == 1 ? "turn" : "turns") and \(searches) \(searches == 1 ? "search" : "searches")"
    }
}

/// The toolbar search field's provider for this app session. It starts at the General
/// default each launch, keeps a switch until the app quits, and is never saved.
@MainActor @Observable final class SearchProviderSwitch {
    static let shared = SearchProviderSwitch()
    /// nil follows the General default.
    private(set) var chosen: SearchProviderChoice?
    /// The person hid the Smart Search answer during this app session.
    var answerHidden = false

    func choose(_ choice: SearchProviderChoice, default defaultChoice: SearchProviderChoice) {
        // Choosing the default again keeps following it, so a later change in General applies.
        chosen = choice == defaultChoice && chosen == nil ? nil : choice
    }

    /// The active provider: the session's choice while it is listed, otherwise the default.
    func active(listed: [SearchProviderChoice], default defaultChoice: SearchProviderChoice) -> SearchProviderChoice {
        if let chosen, listed.contains(chosen) { return chosen }
        return defaultChoice
    }

    /// A provider that left the list, such as Text Search turned off, returns the field to the default.
    func reconcile(listed: [SearchProviderChoice]) {
        if let chosen, !listed.contains(chosen) { self.chosen = nil }
    }

    func reset() {
        chosen = nil
        answerHidden = false
    }
}

/// Smart Search progress and answer for the results page. Observed separately from the
/// session, so progress updates re-evaluate only the step list and status line.
@MainActor @Observable final class SmartSearchModel {
    private(set) var progress = SmartSearchProgress()
    private(set) var answer: SmartSearchAnswerPhase = .idle
    /// Identifies the run, so a view can react to a new search once.
    private(set) var runID = UUID()
    /// The list collapses when a search finishes; the choice belongs to that search.
    var stepsExpanded = true
    /// The run whose answer already opened on its own; returning to its results keeps the person's choice.
    @ObservationIgnored var answerOpenedRunID: UUID?
    @ObservationIgnored private var announcedTurn = 0

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    func reset() {
        runID = UUID()
        progress = SmartSearchProgress()
        answer = .searching
        stepsExpanded = true
        announcedTurn = 0
    }

    func clear() {
        progress = SmartSearchProgress()
        answer = .idle
    }

    /// One coalesced snapshot; Core Animation interpolates the change. The draft goes to
    /// `answer` and results to the session, so the step list re-evaluates only for its own rows.
    func apply(_ snapshot: SmartSearchProgress) {
        if let draft = snapshot.draft, answer != .draft(draft) {
            let first = answer.shownAnswer == nil
            withAnimation(reduceMotion ? nil : (first ? .easeInOut(duration: 0.25) : .smooth(duration: 0.2))) {
                answer = .draft(draft)
            }
            if first { Self.announce("First answer shown") }
        }
        var steps = snapshot
        steps.draft = nil
        steps.results = SmartSearchProvisionalResults()
        guard steps != progress else { return }
        let wasWriting = progress.writing
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .snappy) { progress = steps }
        if steps.writing != wasWriting, answer.shownAnswer == nil {
            answer = steps.writing ? .writing(passages: steps.passagesRead) : .searching
        }
        announceTurn(steps)
    }

    func finish(_ result: SmartSearchResult, status: String) {
        apply(result.progress)
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { answer = result.answer }
        // Failed, stopped and limited searches stay expanded so the ending step is visible.
        if result.progress.phase == .finished {
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.35).delay(0.4)) { stepsExpanded = false }
        }
        Self.announce(status)
        if case .ready = result.answer { Self.announce("Answer ready") }
    }

    private func announceTurn(_ snapshot: SmartSearchProgress) {
        let turn = snapshot.turns
        guard turn > announcedTurn else { return }
        let queries = snapshot.steps.filter { $0.turn == turn && $0.kind == .search }.map(\.title)
        guard let first = queries.first else { return }
        announcedTurn = turn
        let query = first.trimmingCharacters(in: CharacterSet(charactersIn: "“”"))
        Self.announce(
            queries.count > 1 ? "Searching for \(query) and \(queries.count - 1) more" : "Searching for \(query)")
    }

    private static func announce(_ text: String) {
        var message = AttributedString(text)
        message.accessibilitySpeechAnnouncementPriority = .low
        AccessibilityNotification.Announcement(message).post()
    }
}

enum SearchPreparationError: LocalizedError {
    case noProvider
    var errorDescription: String? { "Choose a Search provider in General settings." }
}

struct LibrarySearchPage: Sendable {
    let results: [LibrarySearchResult]
    let total: Int
}

struct SearchDisplayResult: Identifiable, Equatable, Codable, Sendable {
    let id: String
    let meetingID: UUID
    let title: String
    let excerpt: String
    let createdAt: Date?
    let passage: LibrarySearchResult?
    let audio: ProviderSearchAudioRange?
    var scoreBreakdown: SpeakerMatchScore? = nil
    /// Why Smart Search kept this passage.
    var reason: String? = nil
    var segmentID: UUID? { passage?.segmentID }
}

extension MeetingFolderStorage {
    static func searchPassages(id: UUID, directory: URL) throws -> [LibrarySearchPassage] {
        let folder = try MeetingFolderLocation.resolve(id: id, directory: directory)
        return try searchPassages(folder: folder, directory: directory)
    }

    static func searchPassages(folder: URL, directory: URL) throws -> [LibrarySearchPassage] {
        try MeetingFolderLocation.validate(folder, directory: directory)
        var passages: [LibrarySearchPassage] = []
        for (name, kind) in [("notes.md", LibrarySearchKind.notes), ("summary.md", .summary)] {
            let file = folder.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: file.path) {
                passages.append(
                    LibrarySearchPassage(
                        kind: kind,
                        text: NotesReadingDocument(try String(contentsOf: file, encoding: .utf8)).searchableText))
            }
        }
        passages += try TranscriptStorage.read(at: folder).map {
            LibrarySearchPassage(kind: .transcript, segmentID: $0.id, start: $0.start, text: $0.text, end: $0.end)
        }
        return passages
    }
}

/// Reuse the production block and inline parsers before FTS chooses an excerpt.
/// This keeps timing metadata, link destinations, and image paths out of snippets.
extension NotesReadingDocument {
    static func searchableInline(_ source: String) -> String {
        let text = NSMutableString(string: source)
        for image in NotesImageReference.parse(in: source).reversed() {
            text.replaceCharacters(in: image.range, with: image.alt)
        }
        return MarkdownSelectionSourceMap(source: text as String).rendered
    }
    private static let blockMarker = try! NSRegularExpression(
        pattern: #"^\s*(?:#{1,6}\s+|>\s?|(?:[-+*]|\d+\.)\s+(?:\[[ xX]\]\s+)?)"#)

    /// The 1-based line of `markdown` where `quote`, cut from `searchableText`, begins. Search
    /// passages hold rendered text, without Markdown syntax or timing comments, so the quote is
    /// matched against the same rendering of each line, ignoring case and line breaks.
    static func sourceLine(ofSearchableQuote quote: String, in markdown: String) -> Int? {
        func normalized(_ text: String) -> String {
            text.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        }
        let wanted = normalized(quote)
        guard !wanted.isEmpty else { return nil }
        var joined = ""
        var lineStarts: [(offset: Int, line: Int)] = []
        var sourceLine = 1
        for line in NotesDocument(markdown).lines {
            // A timing comment on its own line is merged into the next line's prefix.
            let markdown = line.markdown
            let ownLine = sourceLine + line.prefix.count { $0 == "\n" }
            sourceLine += markdown.count { $0 == "\n" }
            let range = NSRange(line.text.startIndex..., in: line.text)
            let body = blockMarker.stringByReplacingMatches(in: line.text, range: range, withTemplate: "")
            let visible = normalized(searchableInline(body))
            guard !visible.isEmpty else { continue }
            if !joined.isEmpty { joined += " " }
            lineStarts.append((joined.count, ownLine))
            joined += visible
        }
        guard let found = joined.range(of: wanted) else { return nil }
        let offset = joined.distance(from: joined.startIndex, to: found.lowerBound)
        return lineStarts.last { $0.offset <= offset }?.line
    }

    var searchableText: String {
        let inline = Self.searchableInline
        return blocks.compactMap { block -> String? in
            switch block.content {
            case .text(let text), .literal(let text), .heading(let text, _), .list(let text, _), .quote(let text):
                return inline(text)
            case .code(let text): return text
            case .image(let image): return image.alt
            case .table(let rows, _): return rows.map { $0.map(inline).joined(separator: " ") }.joined(separator: "\n")
            case .divider: return nil
            }
        }.joined(separator: "\n")
    }
}

@MainActor
final class LibrarySearchSession: ObservableObject {
    @Published private(set) var query = ""
    @Published private(set) var results: [LibrarySearchResult] = []
    @Published private(set) var total: Int?
    @Published private(set) var isLoading = false
    @Published private(set) var error: String?
    @Published private(set) var peopleResolution = PeopleNameResolution.empty("")
    @Published private(set) var contentQuery = ""
    @Published private(set) var peopleError: String?
    @Published private(set) var completion: SearchCompletionSummary?
    /// The provider that ran the current search; Retry and Back to Search Results reuse it.
    @Published private(set) var provider: SearchProviderChoice = .quick
    /// Smart Search's step list and answer, observed apart from this session.
    let smart = SmartSearchModel()
    /// Smart Search ended with an error; the status line offers Try Again and Quick Search.
    @Published private(set) var smartFailure: String?
    private var smartStart: (@MainActor (String, [PeopleNameRecord]) async throws -> SmartSearchRun)?
    private var smartRun: SmartSearchRun?
    private let peopleResolver: PeopleNameResolver
    private let resolveNames: @Sendable (String, [PeopleNameRecord]) async throws -> PeopleNameResolution
    private var nameTask: Task<Void, Never>?
    private var nameRequest = UUID()
    private var completedNameRequest: UUID?
    /// The People records behind `peopleResolution`, so a search can reuse a finished resolution.
    private var resolvedPeople: [PeopleNameRecord]?
    private var people: [PeopleNameRecord] = []
    private var preparingProviders = false
    /// Submission-owned work: provider preparation, speculative query work, and the hand-off to search.
    /// The controller's shared model preparation outlives a cancelled waiter.
    private var preparation: Task<Void, Never>?
    private var providerPreparation: Task<[any SearchProvider], Error>?
    private var speculation: Task<Void, Never>?
    private var searchLogs: [SearchLog] = []
    private var submissionID = UUID()
    private var submissionStarted = ContinuousClock.now
    /// Enter, or the latest retry or People refresh, for the status line.
    private var searchStarted = ContinuousClock.now
    private var displaySnapshotID: UUID?
    private var displayedAt = ContinuousClock.now

    private func record(_ event: SearchLogEvent) {
        for log in searchLogs { log.record(event) }
    }
    private func recordDisplay(isFinal: Bool) {
        let snapshotID = UUID()
        displaySnapshotID = snapshotID
        displayedAt = .now
        record(
            .init(
                kind: "results_displayed", requestID: generation, submissionID: submissionID,
                timingsMS: ["sinceSubmission": SearchLog.milliseconds(since: submissionStarted)],
                display: displayResults, snapshotID: snapshotID, isFinal: isFinal,
                failures: Dictionary(uniqueKeysWithValues: providerFailures.map { ($0.key.uuidString, $0.value) })))
    }
    func recordInteraction(_ result: SearchDisplayResult, action: String, input: String) {
        guard let snapshotID = displaySnapshotID,
            let rank = displayResults.firstIndex(where: { $0.id == result.id && $0.meetingID == result.meetingID })
        else { return }
        let groups = SearchResultGroup.grouping(displayResults)
        guard let group = groups.firstIndex(where: { $0.id == result.meetingID }),
            let match = groups[group].matches.firstIndex(where: { $0.id == result.id })
        else { return }
        record(
            .init(
                kind: "result_interaction", requestID: generation, submissionID: submissionID,
                snapshotID: snapshotID,
                interaction: .init(
                    resultID: result.id, meetingID: result.meetingID, action: action, input: input,
                    resultRank: rank + 1, groupRank: group + 1, matchRank: match + 1,
                    elapsedSinceDisplayMS: SearchLog.milliseconds(since: displayedAt))))
    }
    private func cancelPreparation() {
        preparation?.cancel()
        providerPreparation?.cancel()
        speculation?.cancel()
        preparation = nil
        providerPreparation = nil
        speculation = nil
    }
    /// Stops all session-owned work: name resolution, preparation, speculation and search.
    /// Tasks hold the session weakly, so releasing the view also reaches `deinit`.
    func cancel() {
        cancelPreparation()
        nameTask?.cancel()
        nameTask = nil
        task?.cancel()
        task = nil
        smartRun?.discard()
        smartRun = nil
        if isLoading { isLoading = false }
    }
    /// Ends the search: stops its work and forgets its query and results, so Search shows its landing screen.
    func clear() {
        cancel()
        generation = UUID()
        submissionID = UUID()
        searchLogs = []
        smartStart = nil
        smartFailure = nil
        smart.clear()
        preparingProviders = false
        coordinator = nil
        query = ""
        contentQuery = ""
        peopleResolution = .empty("")
        peopleError = nil
        results = []
        rankedResults = []
        providerFailures = [:]
        total = nil
        exhausted = false
        error = nil
        completion = nil
        selection = nil
        scrollOffset = 0
    }
    isolated deinit {
        cancelPreparation()
        nameTask?.cancel()
        task?.cancel()
        smartRun?.discard()
    }
    private func startSubmission() {
        if preparingProviders, error == nil {
            record(
                .init(
                    kind: "preparation_cancelled", requestID: submissionID, submissionID: submissionID,
                    timingsMS: ["sinceSubmission": SearchLog.milliseconds(since: submissionStarted)]))
        }
        submissionID = UUID()
        submissionStarted = .now
        displaySnapshotID = nil
        searchStarted = submissionStarted
        completion = nil
    }
    private func complete(matches: Int) {
        completion = .init(matches: matches, seconds: SearchLog.milliseconds(since: searchStarted) / 1000)
    }
    @Published private(set) var mode: SearchMode = .text
    @Published private(set) var rankedResults: [FusedSearchResult] = []
    @Published private(set) var providerFailures: [UUID: String] = [:]
    var selection: String?
    @Published var activeMatches: [UUID: String] = [:]
    var scrollOffset: Double = 0
    private(set) var generation = UUID() {
        didSet {
            activeMatches = [:]
            displaySnapshotID = nil
        }
    }
    private var task: Task<Void, Never>?
    private var index: LibraryIndex?
    private var exhausted = false
    private var excludingTagIDs: Set<UUID> = []
    private var coordinator: SearchCoordinator?
    private let loadPage: (@Sendable (LibraryIndex, String, Int64, Set<UUID>) async throws -> LibrarySearchPage)?

    init(
        resolvePeople: (@Sendable (String, [PeopleNameRecord]) async throws -> PeopleNameResolution)? = nil,
        loadPage: (@Sendable (LibraryIndex, String, Int64, Set<UUID>) async throws -> LibrarySearchPage)? = nil
    ) {
        self.loadPage = loadPage
        let resolver = PeopleNameResolver()
        peopleResolver = resolver
        resolveNames = resolvePeople ?? { query, people in try await resolver.resolve(query, people: people) }
    }
    func updatePeople(_ records: [PeopleNameRecord], refreshSearch: Bool = true) {
        guard people != records else { return }
        people = records
        let resolver = peopleResolver
        Task { await resolver.update(records) }
        if refreshSearch && !query.isEmpty {
            searchStarted = .now
            task?.cancel()
            generation = UUID()
            results = []
            rankedResults = []
            total = nil
            exhausted = false
            resolvePeopleAndLoad()
        }
    }
    private func resolvePeopleAndLoad() {
        isLoading = true
        completion = nil
        // Preparation already resolved this query against these People; the search reuses it.
        if completedNameRequest == nameRequest, resolvedPeople == people, peopleResolution.query == query,
            peopleError == nil
        {
            contentQuery = peopleResolution.residualQuery
            startContentSearch()
            return
        }
        nameTask?.cancel()
        nameRequest = UUID()
        completedNameRequest = nil
        resolvedPeople = nil
        peopleError = nil
        peopleResolution = .empty(query)
        contentQuery = query
        if people.isEmpty {
            completedNameRequest = nameRequest
            resolvedPeople = []
            nameTask = nil
            startContentSearch()
            return
        }
        let current = generation
        let peopleStarted = ContinuousClock.now
        let query = query
        let people = people
        let resolver = resolveNames
        let request = nameRequest
        nameTask = Task { [weak self] in
            let resolution: PeopleNameResolution
            var failure: String?
            do { resolution = try await resolver(query, people) }
            catch {
                failure = "Couldn’t match People names. \(error.localizedDescription)"
                resolution = .empty(query)
            }
            guard let self, !Task.isCancelled, current == generation else { return }
            if let failure { peopleError = failure }
            guard request == nameRequest else { return }
            completedNameRequest = request
            resolvedPeople = people
            peopleResolution = resolution
            record(
                .init(
                    kind: "people_resolved", requestID: submissionID, submissionID: submissionID,
                    timingsMS: [
                        "peopleResolution": SearchLog.milliseconds(since: peopleStarted),
                        "sinceSubmission": SearchLog.milliseconds(since: submissionStarted),
                    ],
                    people: resolution, error: peopleError))
            contentQuery = resolution.residualQuery
            guard !preparingProviders else {
                if error != nil { isLoading = false }
                return
            }
            startContentSearch()
        }
    }
    private func startContentSearch() {
        guard !preparingProviders else { return }
        // Smart Search reads the whole query, names included.
        if provider == .smart {
            loadSmart()
            return
        }
        guard !contentQuery.isEmpty else {
            isLoading = false
            exhausted = true
            total = 0
            return
        }
        if coordinator != nil {
            loadRanked()
        }
        else {
            load()
        }
    }
    private enum NameWait {
        case done
        case pending(Task<Void, Never>?)
    }
    private func nameWait() -> NameWait {
        completedNameRequest == nameRequest ? .done : .pending(nameTask)
    }
    /// Waits for the latest name resolution, holding the session only between waits.
    /// Returns false when the session was released.
    private static func waitForNames(of session: @escaping () -> LibrarySearchSession?) async -> Bool {
        while !Task.isCancelled {
            guard let state = session()?.nameWait() else { return false }
            guard case .pending(let task) = state else { return true }
            if let task {
                await task.value
            }
            else {
                await Task.yield()
            }
        }
        return false
    }
    func waitForPeopleResolution() async {
        _ = await Self.waitForNames { [weak self] in self }
    }
    func finishPeopleOnly() {
        preparingProviders = false
        error = nil
        isLoading = false
        exhausted = true
        total = 0
    }
    var canLoadMore: Bool { !isLoading && error == nil && !exhausted }
    /// The results header: the timed summary once final, partial counts while loading. A search that
    /// failed before counting shows no status; its error appears where results would be.
    var status: String? {
        if !isLoading, let completion { return completion.text() }
        if let total { return "\(total.formatted()) \(total == 1 ? "match" : "matches")" }
        return isLoading ? "Searching…" : nil
    }
    func beginPreparation(_ draft: String, mode: SearchMode, log: SearchLog? = nil) {
        cancelPreparation()
        startSubmission()
        searchLogs = log.map { [$0] } ?? []
        record(
            .init(
                kind: "query_submitted", requestID: submissionID, submissionID: submissionID,
                request: .init(id: submissionID, query: draft, mode: mode)))
        task?.cancel()
        generation = UUID()
        query = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        self.mode = mode
        provider = .quick
        discardSmart()
        preparingProviders = true
        coordinator = nil
        results = []
        rankedResults = []
        providerFailures = [:]
        total = nil
        exhausted = true
        error = nil
        selection = nil
        scrollOffset = 0
        isLoading = true
        resolvePeopleAndLoad()
    }
    /// Resolves People and prepares providers at the same time, then searches the residual query.
    /// Each provider embeds the full query as soon as it is ready, overlapping name matching; the
    /// search reuses that vector when no name was removed. A newer submission discards this one.
    @discardableResult
    func submit(
        _ draft: String, mode: SearchMode, log: SearchLog? = nil, excludingTagIDs: Set<UUID> = [],
        prepare: @escaping @MainActor () async throws -> [any SearchProvider]
    ) -> Bool {
        let query = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return false }
        beginPreparation(query, mode: mode, log: log)
        let submission = submissionID
        let started = ContinuousClock.now
        let providers = Task { try await prepare() }
        providerPreparation = providers
        speculation = Task { [weak self] in
            guard let ready = try? await providers.value else { return }
            for provider in ready {
                guard !Task.isCancelled, self?.submissionID == submission else { return }
                await provider.prepareQuery(query)
            }
        }
        // Await providers without holding the session, so a torn-down session is released and cancels this.
        preparation = Task { [weak self] in
            let ready: Result<[any SearchProvider], Error>
            do { ready = .success(try await providers.value) }
            catch { ready = .failure(error) }
            let preparedMS = SearchLog.milliseconds(since: started)
            guard await Self.waitForNames(of: { self }) else { return }
            guard let self, !Task.isCancelled, submission == submissionID else { return }
            switch ready {
            case .success(let ready):
                record(
                    .init(
                        kind: "providers_prepared", requestID: submission, submissionID: submission,
                        timingsMS: [
                            "providerPreparation": preparedMS,
                            "sinceSubmission": SearchLog.milliseconds(since: submissionStarted),
                        ]))
                submit(query, mode: mode, providers: ready, excludingTagIDs: excludingTagIDs)
            case .failure(let error):
                preparationFailed(error.localizedDescription)
            }
        }
        return true
    }

    func preparationFailed(_ message: String) {
        record(
            .init(
                kind: "preparation_failed", requestID: submissionID, submissionID: submissionID,
                timingsMS: ["sinceSubmission": SearchLog.milliseconds(since: submissionStarted)], error: message))
        error = message
        isLoading = false
    }
    var usesRankedSearch: Bool { coordinator != nil || provider == .smart }
    var displayResults: [SearchDisplayResult] {
        if usesRankedSearch {
            return rankedResults.compactMap { fused in
                guard let first = fused.evidence.first else { return nil }
                let passage = fused.evidence.compactMap(\.passage).first
                return .init(
                    id: first.id, meetingID: fused.meetingID,
                    title: first.title, excerpt: passage?.excerpt ?? first.excerpt,
                    createdAt: passage?.createdAt ?? first.createdAt, passage: passage,
                    audio: fused.evidence.compactMap(\.audio).first, scoreBreakdown: first.scoreBreakdown,
                    reason: first.reason)
            }
        }
        return results.map {
            .init(
                id: "passage:" + String($0.id), meetingID: $0.meetingID,
                title: $0.title, excerpt: $0.excerpt, createdAt: $0.createdAt, passage: $0, audio: nil)
        }
    }

    @discardableResult
    func submit(_ draft: String, index: LibraryIndex?, excludingTagIDs: Set<UUID> = []) -> Bool {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        cancelPreparation()
        task?.cancel()
        generation = UUID()
        startSubmission()
        searchLogs =
            index.map {
                [
                    SearchLog(
                        directory: $0.directory, providerKey: ProviderKey.textSearch,
                        providerID: TextSearchProvider.id)
                ]
            } ?? []
        self.index = index
        self.excludingTagIDs = excludingTagIDs
        query = trimmed
        mode = .text
        provider = .text
        discardSmart()
        preparingProviders = false
        coordinator = nil
        rankedResults = []
        providerFailures = [:]
        results = []
        total = nil
        exhausted = false
        error = nil
        selection = nil
        scrollOffset = 0
        resolvePeopleAndLoad()
        return true
    }

    /// Providers publish bounded ranked snapshots as they finish.
    @discardableResult
    func submit(_ draft: String, mode: SearchMode, providers: [any SearchProvider], excludingTagIDs: Set<UUID> = [])
        -> Bool
    {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        task?.cancel()
        generation = UUID()
        if !preparingProviders {
            cancelPreparation()
            startSubmission()
        }
        searchLogs = providers.compactMap(\.searchLog)
        query = trimmed
        self.mode = mode
        provider = .quick
        discardSmart()
        preparingProviders = false
        self.excludingTagIDs = excludingTagIDs
        coordinator = SearchCoordinator(providers: providers)
        results = []
        rankedResults = []
        providerFailures = [:]
        total = nil
        exhausted = true
        error = nil
        selection = nil
        scrollOffset = 0
        resolvePeopleAndLoad()
        return true
    }

    // MARK: Smart Search

    /// Runs Smart Search on the agent core. `start` prepares the run from the app's
    /// configuration; progress arrives as coalesced snapshots and results publish once.
    @discardableResult
    func submitSmart(
        _ draft: String, log: SearchLog? = nil,
        start: @escaping @MainActor (String, [PeopleNameRecord]) async throws -> SmartSearchRun
    ) -> Bool {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        cancelPreparation()
        task?.cancel()
        generation = UUID()
        startSubmission()
        searchLogs = log.map { [$0] } ?? []
        record(
            .init(
                kind: "query_submitted", requestID: submissionID, submissionID: submissionID,
                request: .init(id: submissionID, query: trimmed, mode: .semantic)))
        query = trimmed
        mode = .semantic
        provider = .smart
        smartStart = start
        preparingProviders = false
        coordinator = nil
        results = []
        rankedResults = []
        providerFailures = [:]
        total = nil
        exhausted = true
        error = nil
        selection = nil
        scrollOffset = 0
        discardSmart()
        smart.reset()
        isLoading = true
        resolvePeopleAndLoad()
        return true
    }

    /// Stops the agent; the results gathered so far appear when it ends.
    func stopSmart() {
        guard provider == .smart, isLoading else { return }
        if let smartRun {
            smartRun.stop()
            return
        }
        // Still preparing (People names, Quick Search, the run itself): end now. A new
        // generation makes any run that finishes preparing afterwards discard itself.
        nameTask?.cancel()
        nameTask = nil
        task?.cancel()
        generation = UUID()
        finishSmart(
            SmartSearchResult(
                ending: .stopped, results: [], answer: .stopped, progress: smart.progress,
                outcome: AgentOutcome(ending: .cancelled)))
    }

    var isSmartSearchRunning: Bool { provider == .smart && isLoading }

    private func discardSmart() {
        smartRun?.discard()
        smartRun = nil
        smartFailure = nil
        if provider != .smart { smart.clear() }
    }

    private func loadSmart() {
        guard let start = smartStart else { return }
        task?.cancel()
        smartRun?.discard()
        smartRun = nil
        generation = UUID()
        let generation = generation
        smart.reset()
        smartFailure = nil
        rankedResults = []
        total = nil
        error = nil
        isLoading = true
        let query = query
        let people = peopleResolution.candidates.filter { peopleResolution.unambiguousPeople.contains($0.personID) }
            .map { PeopleNameRecord(id: $0.personID, name: $0.name) }
        let submission = submissionID
        task = Task { [weak self] in
            let run: SmartSearchRun
            do { run = try await start(query, people) }
            catch {
                guard let self, !Task.isCancelled, generation == self.generation else { return }
                smartFailure = error.localizedDescription
                self.error = error.localizedDescription
                smart.clear()
                isLoading = false
                return
            }
            // Holds the session only between awaits, so a released session can still deinit.
            guard !Task.isCancelled, self?.attachSmart(run, generation: generation) == true else {
                run.discard()
                return
            }
            // A cancelled consumer ends the stream, which discards the run.
            var shownResults = 0
            for await snapshot in run.progress {
                guard let self, generation == self.generation else { return }
                smart.apply(snapshot)
                // Results show as soon as searches return them; the final ranking replaces them.
                if snapshot.results.revision != shownResults {
                    shownResults = snapshot.results.revision
                    showProvisional(snapshot.results.results)
                }
            }
            let result = await run.result.value
            guard let self, !Task.isCancelled, generation == self.generation, submission == submissionID else {
                return
            }
            finishSmart(result)
        }
    }

    private func showProvisional(_ results: [FusedSearchResult]) {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        withAnimation(reduceMotion ? nil : .snappy) { rankedResults = results }
        total = results.count
    }

    private func attachSmart(_ run: SmartSearchRun, generation: UUID) -> Bool {
        guard generation == self.generation else { return false }
        smartRun = run
        return true
    }

    private func finishSmart(_ result: SmartSearchResult) {
        smartRun = nil
        rankedResults = result.results
        total = result.results.count
        isLoading = false
        let turns = result.progress.turns
        let searches = result.progress.searches
        switch result.ending {
        case .failed(let message):
            smartFailure = message
            let status =
                "Couldn’t finish Smart Search after \(SearchCompletionSummary.usage(turns: turns, searches: searches))."
            // Without results the page shows the error itself, with its recovery actions.
            if result.results.isEmpty { error = message }
            smart.finish(result, status: status)
        case .stopped:
            completion = .init(
                matches: result.results.count, seconds: SearchLog.milliseconds(since: searchStarted) / 1000,
                turns: turns, searches: searches, stopped: true)
            smart.finish(result, status: completion?.text() ?? "")
        case .finished, .limit:
            completion = .init(
                matches: result.results.count, seconds: SearchLog.milliseconds(since: searchStarted) / 1000,
                turns: turns, searches: searches)
            smart.finish(result, status: completion?.text() ?? "")
        }
        recordDisplay(isFinal: true)
        recordSmart(result)
    }

    /// Counts only: the search log never stores answer text.
    private func recordSmart(_ result: SmartSearchResult) {
        let outcome = result.outcome
        var counts: [String: String] = [
            "ending": String(describing: outcome.ending), "turns": String(outcome.turns),
            "toolCalls": String(outcome.toolCalls), "searches": String(result.progress.searches),
            "inputTokens": String(outcome.usage.inputTokens), "outputTokens": String(outcome.usage.outputTokens),
            "cachedInputTokens": String(outcome.usage.cachedInputTokens), "mode": outcome.mode.rawValue,
            "passagesRead": String(result.progress.passagesRead),
        ]
        // The model name and cost aren't library content.
        if let model = outcome.usage.model { counts["model"] = model }
        // A reported charge logs as `cost`; one estimated in whole or part from stored prices as `estimatedCost`.
        if let usage = result.progress.usage, let cost = usage.cost {
            counts[usage.costIsEstimate ? "estimatedCost" : "cost"] = String(cost)
        }
        if case .ready(let answer) = result.answer {
            counts["answerPoints"] = String(answer.points.count)
            counts["answerCitations"] = String(answer.points.reduce(0) { $0 + $1.citations.count })
            counts["droppedCitations"] = String(answer.droppedCitations)
        }
        record(
            .init(
                kind: "smart_search_finished", requestID: submissionID, submissionID: submissionID,
                configuration: counts,
                timingsMS: [
                    "agent": Double(outcome.duration / .milliseconds(1)),
                    "sinceSubmission": SearchLog.milliseconds(since: submissionStarted),
                ]))
    }

    func retry() {
        searchStarted = .now
        completion = nil
        if provider == .smart {
            loadSmart()
        }
        else if coordinator != nil {
            loadRanked()
        }
        else {
            load()
        }
    }
    func loadMore() { if canLoadMore { load() } }

    private func loadRanked() {
        guard let coordinator else { return }
        task?.cancel()
        generation = UUID()
        displaySnapshotID = nil
        let generation = generation
        let request = ProviderSearchRequest(
            id: generation, query: contentQuery, mode: mode, limit: SearchCoordinator.maximumResults,
            excludingTagIDs: excludingTagIDs, ranked: mode != .text,
            identifiedPeople: peopleResolution.unambiguousPeople, submissionID: submissionID)
        isLoading = true
        error = nil
        providerFailures = [:]
        task = Task { [weak self] in
            do {
                for try await progress in coordinator.search(request) {
                    guard let self, !Task.isCancelled, generation == self.generation else { return }
                    rankedResults = progress.results
                    providerFailures = progress.failures
                    total = progress.results.count
                    isLoading = !progress.isFinal
                    recordDisplay(isFinal: progress.isFinal)
                    if progress.isFinal, progress.results.isEmpty, !progress.failures.isEmpty {
                        error = progress.failures.values.sorted().joined(separator: " ")
                    }
                    else if progress.isFinal {
                        complete(matches: progress.results.count)
                    }
                }
            }
            catch {
                guard let self, !Task.isCancelled, generation == self.generation else { return }
                self.error = error.localizedDescription
                isLoading = false
            }
        }
    }

    private func load() {
        guard let index else {
            error = "The library index is unavailable. Try again after the library finishes loading."
            isLoading = false
            return
        }
        isLoading = true
        error = nil
        let generation = generation
        let query = contentQuery
        let cursor = results.last?.id ?? 0
        let excludingTagIDs = excludingTagIDs
        let loadPage = loadPage
        let submissionID = submissionID
        task = Task { [weak self] in
            do {
                let page: LibrarySearchPage
                if let loadPage {
                    page = try await loadPage(index, query, cursor, excludingTagIDs)
                }
                else {
                    page = try await TextSearchProvider(index: index).page(
                        query: query, after: cursor, excludingTagIDs: excludingTagIDs,
                        requestID: generation, submissionID: submissionID)
                }
                guard let self, !Task.isCancelled, generation == self.generation else { return }
                results += page.results
                total = page.total
                exhausted = page.results.count < 50
                isLoading = false
                recordDisplay(isFinal: true)
                if cursor == 0 { complete(matches: page.total) }
            }
            catch {
                guard let self, !Task.isCancelled, generation == self.generation else { return }
                self.error = "Couldn’t search the library. \(error.localizedDescription)"
                isLoading = false
            }
        }
    }
}
