import AppKit
import Foundation
import SwiftUI
import Testing

@testable import GdayMeetings

/// Records how the search tool calls its backend.
final class BatchRecordingBackend: AgentSearchBackend, @unchecked Sendable {
    let base: SmartSearchFixtureBackend
    private let lock = NSLock()
    private(set) var batches: [[String]] = []
    private(set) var singles = 0
    init(base: SmartSearchFixtureBackend) { self.base = base }

    func search(_ query: String, limit: Int, filters: AgentSearchFilters) async throws -> [AgentSearchPassage] {
        lock.withLock { singles += 1 }
        return try await base.search(query, limit: limit, filters: filters)
    }

    func searchBatch(_ queries: [String], limit: Int, filters: AgentSearchFilters) async throws
        -> [Result<[AgentSearchPassage], Error>]
    {
        lock.withLock { batches.append(queries) }
        return try await queries.asyncMap { .success(try await base.search($0, limit: limit, filters: filters)) }
    }
}

extension Array {
    fileprivate func asyncMap<T>(_ transform: (Element) async throws -> T) async rethrows -> [T] {
        var values: [T] = []
        for element in self { values.append(try await transform(element)) }
        return values
    }
}

struct SmartSearchProgressiveTests {
    /// A model turn that streams finish or glance arguments in steps, then returns the call.
    static func streaming(
        _ tool: String, _ steps: [String], final arguments: AgentJSON, pause: Duration = .milliseconds(160)
    ) -> ScriptedAgentModel.Step {
        { request in
            request.onToolCall?(tool)
            for step in steps {
                request.onToolArguments?(0, tool, step)
                try await Task.sleep(for: pause)
            }
            return try await ScriptedAgentModel.calls([(tool, arguments)])(request)
        }
    }

    static func partials(_ fixture: AgentLibraryFixture) -> [String] {
        let head = #"{"items":[],"answer":{"lead":"The budget rev"#
        let point = #"iew moved.","points":[{"text":"Alex said Fri"#
        let cites = #"day.","cite":["p1","p4"#
        return [head, head + point, head + point + cites, head + point + cites + #"0"]"#]
    }

    // MARK: Streamed answer

    @Test func streamedAnswerShowsTextAndOnlyCompleteCheckedCitations() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let model = ScriptedAgentModel([
            ScriptedAgentModel.calls([("search", ["query": "budget"])]),
            SmartSearchCommitTests.keep([("p1", "Gives the new date")]),
            Self.streaming("finish", Self.partials(fixture), final: SmartSearchTests.answer(fixture)),
        ])
        let run = SmartSearchRuntime.start(
            query: "budget", people: [], environment: SmartSearchTests.environment(fixture, model: model))
        let (snapshots, result) = await collectSmartSearch(run)
        let drafts = snapshots.compactMap(\.draft)
        #expect(drafts.contains { $0.lead == "The budget rev" && $0.points.isEmpty })
        #expect(
            drafts.contains { $0.points.first?.text == "Alex said Fri" && $0.points.first?.citations.isEmpty == true })
        // p1 shows once complete; the partial p4 and the invalid p40 never do.
        let labels = Set(drafts.flatMap { $0.points.flatMap { $0.citations.map(\.id) } })
        #expect(labels == ["p1"])
        guard case .ready(let answer) = result.answer else {
            Issue.record("Expected the final answer, got \(result.answer)")
            return
        }
        // The point keeps its identity from draft to final answer.
        #expect(answer.points.map(\.id) == [0])
        #expect(drafts.last?.points.map(\.id) == [0])
    }

    @Test func glanceShowsACheckedFirstAnswerThatFinishReplaces() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let glance: AgentJSON = [
            "lead": "Early: the review moved.",
            "points": [["text": "Moved to Friday.", "cite": ["p1", "p40"]]],
        ]
        let model = ScriptedAgentModel([
            ScriptedAgentModel.calls([("search", ["query": "budget"])]),
            SmartSearchCommitTests.keep([("p1", "Gives the new date")]),
            ScriptedAgentModel.calls([("glance", glance), ("search", ["query": "budget owner"])]),
            ScriptedAgentModel.calls([("finish", SmartSearchTests.answer(fixture))]),
        ])
        let run = SmartSearchRuntime.start(
            query: "budget", people: [], environment: SmartSearchTests.environment(fixture, model: model))
        let (snapshots, result) = await collectSmartSearch(run)
        let glanced = try #require(snapshots.compactMap(\.draft).first { $0.lead == "Early: the review moved." })
        #expect(glanced.points.first?.citations.map(\.id) == ["p1"])
        // The model learns which citation wasn't shown.
        #expect(model.requests[3].messages.contains { $0.content.contains("Not shown: Unknown passage p40.") })
        #expect(result.progress.steps.contains { $0.title == "Showing a first answer" && $0.state == .done })
        guard case .ready(let answer) = result.answer else {
            Issue.record("Expected the final answer")
            return
        }
        #expect(answer.lead == "The budget review moved to Friday.")
    }

    @Test func stoppingKeepsTheDraftMarkedIncomplete() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let model = ScriptedAgentModel([
            ScriptedAgentModel.calls([("search", ["query": "budget"])]),
            SmartSearchCommitTests.keep([("p1", "Gives the new date")]),
            { request in
                request.onToolCall?("finish")
                request.onToolArguments?(0, "finish", Self.partials(fixture)[2])
                try await Task.sleep(for: .seconds(30))
                throw CancellationError()
            },
        ])
        let run = SmartSearchRuntime.start(
            query: "budget", people: [], environment: SmartSearchTests.environment(fixture, model: model))
        for await snapshot in run.progress where snapshot.draft?.points.isEmpty == false { run.stop() }
        let result = await run.result.value
        guard case .incomplete(let answer, .stopped) = result.answer else {
            Issue.record("Expected the kept draft, got \(result.answer)")
            return
        }
        #expect(answer.points.first?.text == "Alex said Friday.")
        #expect(answer.points.first?.citations.map(\.id) == ["p1"])
    }

    /// A long transcript takes a while to parse; the streamed answer must not wait for it.
    @Test func streamedAnswerDoesNotWaitForTranscriptReads() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let gate = AsyncStream.makeStream(of: Void.self)
        let transcripts = SmartSearchTranscriptDetails(library: fixture.library) {
            for await _ in gate.stream { return }
        }
        let (progress, emit) = AsyncStream.makeStream(of: SmartSearchProgress.self)
        let reducer = SmartSearchReducer(
            library: fixture.library, people: [], needsQuickSearchModel: false, excludedTags: [], emit: emit,
            transcripts: transcripts)
        let evidence = AgentEvidence()
        _ = evidence.label(key: "row-65") {
            AgentEvidenceEntry(
                label: $0, meetingID: fixture.meetingID, path: fixture.meeting + "/transcript.jsonl", kind: .transcript,
                start: 65, end: 120)
        }
        var snapshots = progress.makeAsyncIterator()
        let arguments = #"{"lead":"Moved.","points":[{"text":"Alex said Fri"#
        await reducer.receive(.modelWriting(turn: 1, tool: "glance", arguments: arguments), evidence: evidence)
        let first = try #require(await snapshots.next())
        #expect(first.draft?.points.first?.text == "Alex said Fri")
        // The citation shows while its transcript is still unread; the speaker follows.
        await reducer.receive(
            .modelWriting(turn: 1, tool: "glance", arguments: arguments + #"day.","cite":["p1"]"#),
            evidence: evidence)
        var cited = try #require(await snapshots.next())
        while cited.draft?.points.first?.citations.isEmpty != false { cited = try #require(await snapshots.next()) }
        #expect(cited.draft?.points.first?.citations.first?.speaker == nil)
        gate.continuation.yield()
        var named = cited
        while named.draft?.points.first?.citations.first?.speaker == nil {
            named = try #require(await snapshots.next())
        }
        #expect(named.draft?.points.first?.citations.first?.speaker?.name == "Alex Sample")
    }

    @Test func streamedPointCitingTwoMeetingsShowsEachCompleteCitationWithItsMeeting() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let (progress, emit) = AsyncStream.makeStream(of: SmartSearchProgress.self)
        let reducer = SmartSearchReducer(
            library: fixture.library, people: [], needsQuickSearchModel: false, excludedTags: [], emit: emit)
        let evidence = AgentEvidence()
        _ = evidence.label(key: "summary") {
            AgentEvidenceEntry(
                label: $0, meetingID: fixture.meetingID, path: fixture.meeting + "/summary.md", kind: .summary)
        }
        _ = evidence.label(key: "notes") {
            AgentEvidenceEntry(label: $0, meetingID: fixture.otherID, path: fixture.other + "/notes.md", kind: .notes)
        }
        var snapshots = progress.makeAsyncIterator()
        let head = #"{"lead":"Two meetings.","points":[{"text":"Alex sends the notes","cite":["p1","p"#
        await reducer.receive(.modelWriting(turn: 1, tool: "glance", arguments: head), evidence: evidence)
        let first = try #require(await snapshots.next())
        // The partial second label doesn't show yet.
        #expect(first.draft?.points.first?.citations.map(\.id) == ["p1"])
        #expect(first.draft?.citesSeveralMeetings == false)
        await reducer.receive(.modelWriting(turn: 1, tool: "glance", arguments: head + #"2"]"#), evidence: evidence)
        var both = try #require(await snapshots.next())
        while both.draft?.points.first?.citations.count != 2 { both = try #require(await snapshots.next()) }
        let draft = try #require(both.draft)
        let citations = try #require(draft.points.first?.citations)
        #expect(citations.map(\.meetingID) == [fixture.meetingID, fixture.otherID])
        #expect(citations.map(\.title) == ["Synthetic planning sync", "Synthetic retro"])
        #expect(draft.citesSeveralMeetings)
        #expect(citations.allSatisfy { $0.dateText() != nil })
    }

    @Test func citationsThatWouldShowTheSameChipMergeIntoTheFirst() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let (progress, emit) = AsyncStream.makeStream(of: SmartSearchProgress.self)
        let reducer = SmartSearchReducer(
            library: fixture.library, people: [], needsQuickSearchModel: false, excludedTags: [], emit: emit)
        let evidence = AgentEvidence()
        // Two sections of one summary: both chips would read "Summary" and open the same summary.
        for section in ["Decisions", "Next steps"] {
            _ = evidence.label(key: section) {
                AgentEvidenceEntry(
                    label: $0, meetingID: fixture.meetingID, path: fixture.meeting + "/summary.md", kind: .summary,
                    section: section)
            }
        }
        var snapshots = progress.makeAsyncIterator()
        let arguments = #"{"lead":"One meeting.","points":[{"text":"Alex sends the notes","cite":["p1","p2"]}]}"#
        await reducer.receive(.modelWriting(turn: 1, tool: "glance", arguments: arguments), evidence: evidence)
        let snapshot = try #require(await snapshots.next())
        #expect(snapshot.draft?.points.first?.citations.map(\.id) == ["p1"])
    }

    @Test func transcriptChipsWithinOneSecondStayApartWhenTheyPlayDifferentPlaces() {
        let meeting = UUID()
        let early = SmartSearchAnswer.Citation(
            id: "p1", meetingID: meeting, title: "Synthetic sync", kind: .transcript, start: 30.1, segmentID: UUID())
        let late = SmartSearchAnswer.Citation(
            id: "p2", meetingID: meeting, title: "Synthetic sync", kind: .transcript, start: 30.8, segmentID: UUID())
        // Both read "00:30", but they play from different points and open different segments.
        #expect(early.label == late.label)
        #expect(early.chipKey != late.chipKey)
        let first = SmartSearchAnswer.Citation(id: "p3", meetingID: meeting, title: "Synthetic sync", kind: .summary)
        let second = SmartSearchAnswer.Citation(id: "p4", meetingID: meeting, title: "Synthetic sync", kind: .summary)
        #expect(first.chipKey == second.chipKey)
    }

    @Test func copiedAnswerNamesMeetingsInCitationsOnlyWhenThereAreSeveral() {
        let first = UUID()
        let second = UUID()
        let summary = SmartSearchAnswer.Citation(id: "p1", meetingID: first, title: "Synthetic sync", kind: .summary)
        let timed = SmartSearchAnswer.Citation(
            id: "p2", meetingID: second, title: "Synthetic retro", kind: .transcript, start: 1342)
        let several = SmartSearchAnswer(
            lead: "Two follow-ups.",
            points: [
                .init(id: 0, text: "Alex sends the notes", citations: [summary, timed]),
                .init(id: 1, text: "Sam books the room", citations: [timed]),
            ], passagesRead: 4)
        #expect(
            several.markdown == """
                Two follow-ups.

                - Alex sends the notes [Synthetic sync Summary] [Synthetic retro 22:22]
                - Sam books the room [Synthetic retro 22:22]
                """)
        let one = SmartSearchAnswer(
            lead: "One follow-up.", points: [.init(id: 0, text: "Alex sends the notes", citations: [summary])],
            passagesRead: 1)
        #expect(
            one.markdown == """
                One follow-up.

                - Alex sends the notes [Summary]

                Source: Synthetic sync
                """)
        #expect(several.meetingIDs == [first, second])
        #expect(!one.citesSeveralMeetings)
    }

    @Test func chipDatesAreShortAndNameTheYearOutsideTheCurrentOne() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let locale = Locale(identifier: "en_GB")
        let date = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 7, hour: 10)))
        let citation = SmartSearchAnswer.Citation(
            id: "p1", meetingID: UUID(), title: "Synthetic sync", date: date, kind: .summary)
        let now = date.addingTimeInterval(86_400 * 3)
        #expect(citation.dateText(now: now, locale: locale, calendar: calendar) == "7 Dec")
        let nextYear = date.addingTimeInterval(86_400 * 40)
        #expect(citation.dateText(now: nextYear, locale: locale, calendar: calendar) == "7 Dec 2026")
    }

    @Test func resultsArriveWhenPassagesAreKeptBeforeTheAnswer() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let model = ScriptedAgentModel([
            ScriptedAgentModel.calls([("search", ["query": "budget"])]),
            SmartSearchCommitTests.keep([("p1", "Gives the new date"), ("p2", "Owner"), ("p3", "Follow-up")]),
            { request in
                try await Task.sleep(for: .milliseconds(300))
                return try await ScriptedAgentModel.calls([("finish", SmartSearchTests.answer(fixture))])(request)
            },
        ])
        let run = SmartSearchRuntime.start(
            query: "budget", people: [], environment: SmartSearchTests.environment(fixture, model: model))
        let (snapshots, result) = await collectSmartSearch(run)
        // Raw search hits never show; kept passages do, before the answer.
        #expect(
            !snapshots.contains {
                $0.turns < 3 && !$0.results.results.isEmpty && $0.steps.allSatisfy { $0.kind != .keep }
            })
        let early = try #require(snapshots.first { !$0.results.results.isEmpty })
        #expect(early.phase == .running && !early.writing)
        #expect(early.results.results.count == 3)
        #expect(result.results.first?.meetingID == fixture.meetingID)
    }

    // MARK: Session

    @MainActor @Test func stopDuringPreparationEndsTheSearchAtOnce() async throws {
        let session = LibrarySearchSession(resolvePeople: { query, _ in .empty(query) })
        let started = Counter()
        session.submitSmart("budget") { _, _ in
            started.increment()
            // Preparation that would take long, such as loading the Quick Search model.
            try await Task.sleep(for: .seconds(30))
            throw CancellationError()
        }
        #expect(try await waitForMainActorTestCondition { started.value == 1 })
        session.stopSmart()
        #expect(!session.isLoading)
        #expect(session.completion?.stopped == true)
        #expect(session.smart.answer == .stopped)
        try await Task.sleep(for: .milliseconds(100))
        #expect(!session.isLoading)
    }

    // MARK: Batch search

    @Test func searchSendsAllPhrasingsAsOneBatch() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let backend = BatchRecordingBackend(base: SmartSearchFixtureBackend(fixture: fixture))
        let tool = AgentSearchTool(backend: backend)
        let result = try await tool.execute(["queries": ["budget review", "review date", "Budget Review"]])
        // Case-insensitive duplicates go once.
        #expect(backend.batches == [["budget review", "review date"]])
        #expect(backend.singles == 0)
        #expect(result.text.contains("search “budget review”: 3 passages"))
        #expect(result.text.contains("search “review date”: 3 passages"))
    }

    // MARK: Grep at library scale

    /// About 8 MB of transcripts, mostly CJK, like a large library.
    static func largeTranscriptFixture(meetings: Int = 40, rows: Int = 1_200) throws -> AgentLibraryFixture {
        let fixture = try AgentLibraryFixture()
        let words = ["预算", "评审", "项目", "进度", "计划", "客户", "设计", "测试", "上线", "会议"]
        for meeting in 0..<meetings {
            var lines: [String] = []
            lines.reserveCapacity(rows)
            for row in 0..<rows {
                var text = (0..<12).map { words[($0 * 7 + row + meeting) % words.count] }.joined()
                if row % 997 == 0 { text += " Synthetic budget checkpoint" }
                lines.append(
                    #"{"start":\#(row * 4),"end":\#(row * 4 + 3),"speaker":"Speaker \#(row % 3)","text":"\#(text)，我们下周再讨论一下这个问题。"}"#
                )
            }
            try fixture.write(
                "meetings/2026-01-\(String(format: "%02d", meeting % 28 + 1))-synthetic-\(meeting)/transcript.jsonl",
                lines.joined(separator: "\n"))
        }
        return fixture
    }

    @Test func libraryWideGrepStaysFast() async throws {
        let fixture = try Self.largeTranscriptFixture()
        defer { fixture.remove() }
        let tool = AgentGrepTool(library: fixture.library, formats: AgentFormats.standard)
        for arguments: AgentJSON in [
            ["pattern": "budget|checkpoint|预算评审项目进度计划客户"],
            ["pattern": "budget.*checkpoint|下周再讨论", "regex": true, "limit": 50],
            ["pattern": "nothing-matches-this|无此内容"],
        ] {
            let started = ContinuousClock.now
            let result = try await tool.execute(arguments)
            let elapsed = ContinuousClock.now - started
            print("grep benchmark \(arguments["pattern"]?.stringValue ?? ""): \(elapsed), \(result.count ?? 0) matches")
            #expect(elapsed < .seconds(5))
        }
    }

    @Test func grepStopsAtItsDeadlineAndOnCancellation() async throws {
        let fixture = try Self.largeTranscriptFixture(meetings: 4, rows: 500)
        defer { fixture.remove() }
        var tool = AgentGrepTool(library: fixture.library, formats: AgentFormats.standard)
        tool.timeLimit = .zero
        let partial = try await tool.execute(["pattern": "budget"])
        #expect(partial.text.contains("Stopped after 0 seconds with 0 of "))

        // A slow scan ends when asked, keeping the lines found so far.
        let matcher = try AgentGrepMatcher(pattern: "预算", regex: false, caseSensitive: false)
        let text = Array(repeating: "预算评审", count: 5_000).joined(separator: "\n")
        var polls = 0
        let stopped = matcher.matchingLines(in: text, limit: 10_000) {
            polls += 1
            return polls > 3
        }
        #expect(stopped.stopped)
        #expect(!stopped.lines.isEmpty && stopped.lines.count < 5_000)
        #expect(stopped.lines == Array(0..<stopped.lines.count))

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await AgentGrepTool(library: fixture.library, formats: AgentFormats.standard)
                .execute(["pattern": "budget"])
        }
        await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
    }

    @Test func grepMatchesLiteralsAndRegexesByLine() throws {
        let text = "Alpha one\nbeta TWO\n预算 three\n\nalpha again"
        let literal = try AgentGrepMatcher(pattern: "ALPHA|预算", regex: false, caseSensitive: false)
        #expect(literal.matchingLines(in: text, limit: 10) { false }.lines == [0, 2, 4])
        let exact = try AgentGrepMatcher(pattern: "alpha", regex: false, caseSensitive: true)
        #expect(exact.matchingLines(in: text, limit: 10) { false }.lines == [4])
        let regex = try AgentGrepMatcher(pattern: "t(wo|hree)$", regex: true, caseSensitive: false)
        #expect(regex.matchingLines(in: text, limit: 10) { false }.lines == [1, 2])
        let multiline = try AgentGrepMatcher(pattern: "(?m)^b|three", regex: true, caseSensitive: false)
        #expect(multiline.matchingLines(in: text, limit: 10) { false }.lines == [1, 2])
        #expect(literal.matchingLines(in: text, limit: 2) { false }.lines == [0, 2])
    }

    @Test func grepCantProbeRedactedSecrets() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        try fixture.write(
            fixture.meeting + "/notes.md", #"Config: {"apiKey":"sk-abcdefghijklmnopqrstuvwx"}"# + "\nPlain line")
        let tool = AgentGrepTool(library: fixture.library, formats: AgentFormats.standard)
        let probe = try await tool.execute(["pattern": "sk-abcdefgh"])
        #expect(probe.count == 0)
        let config = try await tool.execute(["pattern": "Config"])
        #expect(config.count == 1)
        #expect(!config.text.contains("sk-abcdefgh"))
    }

    @Test func longSearchPassagesShowTheirBestPart() throws {
        let filler = String(repeating: "General discussion of unrelated items. ", count: 300)
        let text = filler + "The budget review moves to Friday after the vendor call. " + filler
        let passage = AgentSearchPassage(
            meetingID: UUID(), title: "Synthetic review", path: "meetings/m/summary.md", start: nil, end: nil,
            score: 0.5, text: text)
        let excerpt = AgentSearchTool.excerpt(passage, query: "when is the budget review")
        #expect(excerpt.text.count <= AgentSearchTool.excerptLimit + 2)
        #expect(excerpt.text.contains("budget review moves to Friday"))
        #expect(excerpt.anchor.map { text.contains($0) } == true)
        print("summary passage: before \(text.count) characters, after \(excerpt.text.count)")
        // A short transcript window is shown whole.
        let row = AgentSearchPassage(
            meetingID: UUID(), title: "Synthetic", path: "meetings/m/transcript.jsonl", start: 5, end: 9, score: nil,
            text: "Short row.")
        #expect(AgentSearchTool.excerpt(row, query: "row").text == "Short row.")
    }

    @Test func plainTextAnswersAreShownMarkedIncomplete() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let (_, continuation) = AsyncStream.makeStream(of: SmartSearchProgress.self)
        let reducer = SmartSearchReducer(
            library: fixture.library, people: [], needsQuickSearchModel: false, excludedTags: [], emit: continuation)
        var outcome = AgentOutcome(ending: .answered, turns: 3)
        outcome.answer = "The review moved to Friday."
        let result = await reducer.finish(outcome, evidence: nil)
        continuation.finish()
        guard case .incomplete(let answer, .finished) = result.answer else {
            Issue.record("Expected an incomplete answer, got \(result.answer)")
            return
        }
        #expect(answer.lead == "The review moved to Friday.")
        #expect(answer.points.isEmpty)
    }

    @Test func weekPhrasesFollowTheFirstWeekday() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        // Sunday 6 December 2026, afternoon, and the Wednesday four days earlier.
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 6, hour: 15))!
        let wednesday = calendar.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 15))!
        let lastMonday = calendar.date(from: DateComponents(year: 2026, month: 11, day: 30, hour: 10))!
        var time = AgentTimeContext(now: now, timeZone: calendar.timeZone)
        time.firstWeekday = 2
        #expect(time.format(wednesday).hasSuffix(", Wednesday afternoon"))
        #expect(time.format(lastMonday).hasSuffix(", Monday morning"))
        time.firstWeekday = 1
        #expect(time.format(wednesday).hasSuffix(", last Wednesday afternoon"))
        #expect(time.format(lastMonday).hasSuffix(", last Monday morning"))
    }

    @Test func grepOutputIsBoundedInTokens() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let line = "Synthetic budget line " + String(repeating: "x", count: 300)
        try fixture.write(fixture.meeting + "/notes.md", Array(repeating: line, count: 1_000).joined(separator: "\n"))
        let result = try await fixture.run("grep", ["pattern": "budget"])
        #expect(result.text.utf8.count <= AgentGrepTool.tokens * AgentLoop.bytesPerToken)
        #expect(result.text.contains("More: cursor"))
        #expect(result.text.contains("narrow pattern, path or name"))
        // Matches are counted up to the count limit, though fewer are shown.
        #expect((result.count ?? 0) >= AgentGrepTool.countLimit)
        #expect((result.counts["shown"] ?? 0) > 5 && (result.counts["shown"] ?? 0) < 100)
    }

    // MARK: Exclusions

    static func excludedFixture() throws -> (AgentLibraryFixture, UUID) {
        let fixture = try AgentLibraryFixture()
        let tag = UUID()
        try fixture.write(
            fixture.other + "/metadata.json",
            #"{"id":"\#(fixture.otherID.uuidString)","title":"Synthetic retro","createdAt":800086400,"tagIDs":["\#(tag.uuidString)"]}"#
        )
        try fixture.write("history/search.jsonl", #"{"excerpt":"Budget review follow-up."}"#)
        return (fixture, tag)
    }

    @Test func excludedMeetingsAreHiddenFromEveryTool() async throws {
        let (fixture, tag) = try Self.excludedFixture()
        defer { fixture.remove() }
        var library = fixture.library
        library.hidden = AgentHiddenPaths.scan(root: library.root, excludedTags: [tag])
        #expect(library.hidden != nil)
        let tools = AgentLibraryTools.standard(library: library)
        func run(_ name: String, _ arguments: AgentJSON) async throws -> AgentToolResult {
            try await tools.first { $0.name == name }!.execute(arguments)
        }
        let listing = try await run("list", ["path": "meetings"])
        #expect(listing.text.contains("Synthetic planning sync"))
        #expect(!listing.text.contains("Synthetic retro"))
        let root = try await run("list", [:])
        #expect(!root.text.contains("history"))
        // A hidden meeting reads as missing, so its existence doesn't leak.
        let hiddenRead = try? await run("read", ["path": .string(fixture.other + "/notes.md")])
        #expect(hiddenRead == nil || hiddenRead?.isError == true)
        #expect(hiddenRead?.text.contains("follow-up") != true)
        let grep = try await run("grep", ["pattern": "follow-up"])
        #expect(grep.count == 0)
        let found = try await run("find", ["name": "notes.md"])
        #expect(found.text.contains(fixture.meeting))
        #expect(!found.text.contains(fixture.other))
        // The finish check treats the hidden folder as unknown.
        #expect(throws: AgentFinishRejection.self) {
            _ = try SmartSearchTask.check(
                ["items": [["meeting": .string(fixture.other), "reason": "x"]]], library: library, evidence: nil)
        }
    }

    @Test func searchResultsFromExcludedMeetingsAreDropped() async throws {
        let (fixture, tag) = try Self.excludedFixture()
        defer { fixture.remove() }
        var library = fixture.library
        library.hidden = AgentHiddenPaths.scan(root: library.root, excludedTags: [tag])
        let backend = SmartSearchExcludingBackend(
            base: SmartSearchFixtureBackend(fixture: fixture), excludedTags: [tag], library: library)
        let single = try await backend.search("budget", limit: 10, filters: AgentSearchFilters())
        #expect(!single.contains { $0.meetingID == fixture.otherID })
        let batch = try await backend.searchBatch(["budget", "review"], limit: 10, filters: AgentSearchFilters())
        #expect(batch.allSatisfy { (try? $0.get())?.contains { $0.meetingID == fixture.otherID } == false })
    }

    @Test func providerDataIsNeverAvailableToAgents() async throws {
        // Search logs quote result excerpts of any meeting, including excluded ones.
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        try fixture.write("providers/quick-search/search-log.jsonl", #"{"excerpt":"Budget review follow-up."}"#)
        let tools = AgentLibraryTools.standard(library: fixture.library)
        func run(_ name: String, _ arguments: AgentJSON) async throws -> AgentToolResult {
            try await tools.first { $0.name == name }!.execute(arguments)
        }
        let root = try await run("list", [:])
        #expect(!root.text.contains("providers"))
        let read = try? await run("read", ["path": "providers/quick-search/search-log.jsonl"])
        #expect(read == nil || read?.isError == true)
        #expect(read?.text.contains("follow-up") != true)
        let grep = try await run("grep", ["pattern": "follow-up"])
        #expect(!grep.text.contains("providers/"))
        let found = try await run("find", ["name": "search-log.jsonl"])
        #expect(!found.text.contains("providers/"))
        // Root app files, such as the task journal, can name excluded meetings; they're hidden too.
        let (excluded, tag) = try Self.excludedFixture()
        defer { excluded.remove() }
        try excluded.write(
            "tasks.jsonl", #"{"meetingID":"\#(excluded.otherID.uuidString)","title":"Synthetic retro summary"}"#)
        var library = excluded.library
        library.hidden = AgentHiddenPaths.scan(root: library.root, excludedTags: [tag])
        let excludedTools = AgentLibraryTools.standard(library: library)
        let journalGrep = try await excludedTools.first { $0.name == "grep" }!.execute(["pattern": "Synthetic retro"])
        #expect(journalGrep.count == 0)
        let journal = try? await excludedTools.first { $0.name == "read" }!.execute(["path": "tasks.jsonl"])
        #expect(journal == nil || journal?.isError == true)
        #expect(journal?.text.contains("retro") != true)
        // A folder of the same name inside a meeting is ordinary content.
        #expect((try? fixture.library.entry(fixture.meeting + "/notes.md")) != nil)
    }

    @Test func nothingIsHiddenWithoutExcludedTags() throws {
        let (fixture, _) = try Self.excludedFixture()
        defer { fixture.remove() }
        #expect(AgentHiddenPaths.scan(root: fixture.root, excludedTags: []) == nil)
        #expect(AgentHiddenPaths.scan(root: fixture.root, excludedTags: [UUID()])?.meetingFolders.isEmpty == true)
    }

    // MARK: Selectors

    @Test func outOfRangeSelectorNumbersAreToolErrors() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        for bad: AgentJSON in [
            ["lines": [.number(.nan), 3]], ["bytes": [0, .number(.nan)]], ["lines": [.number(.infinity), 3]],
            ["time": [.number(.nan), 10]], ["lines": [9, 2]],
        ] {
            #expect(throws: AgentToolError.self) { _ = try AgentSelector.parse(bad) }
        }
        guard case .lines(let start, let end)? = try AgentSelector.parse(["lines": [1e100, 1e300]]) else {
            Issue.record("Expected a lines selector")
            return
        }
        #expect(start > 1_000_000_000 && end == Int.max)
        #expect(try AgentSelector.parse(["lines": [1, .number(.infinity)]]) == .lines(1, Int.max))
        // Both bounds clamp before conversion, negative ones included.
        #expect(try AgentSelector.parse(["lines": [-1e100, -1e99]]) == .lines(1, 0))
        #expect(try AgentSelector.parse(["bytes": [-1e100, -1e99]]) == .bytes(0, 0))
        #expect(try AgentSelector.parse(["time": ["start": -1e100, "end": -1e99]]) == .time(0, 0))
        #expect(
            try AgentSelector.parse(["time": ["start": 1e300, "end": .number(.infinity)]]) == .time(1e9, .infinity))
        #expect(AgentText.time(-1e99) == "00:00")
        let tool = AgentReadTool(library: AgentLibrary(root: URL(fileURLWithPath: "/tmp")), formats: .standard)
        #expect(
            tool.summarize([
                "path": "meetings/m/transcript.jsonl", "selector": ["time": ["start": -1e100, "end": -1e99]],
            ])
                == "read m/transcript.jsonl 00:00-00:00")
        // A huge range reads to the end instead of trapping.
        let read = try await fixture.run(
            "read", ["path": .string(fixture.meeting + "/notes.md"), "selector": ["lines": [2, 1e100]]])
        #expect(read.text.contains("Line two"))
        #expect(AgentText.time(.nan) == "end")
        #expect(SmartSearchAnswer.time(.infinity) == "00:00")
    }

    // MARK: Streaming render cost

    /// Main-thread cost of a streamed answer in the inspector: each coalesced snapshot applied,
    /// laid out and drawn offscreen, for an answer growing over about 3 seconds at the 120 ms cadence.
    @MainActor @Test func streamedAnswerRenderCost() throws {
        let model = SmartSearchModel()
        model.reset()
        let view = SmartSearchAnswerView(
            model: model, open: { _ in }, play: { _ in }, navigate: { _ in }, retry: {}, searchWithQuickSearch: {})
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 340, height: 720)
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        let lead =
            "The **budget review** moved to Friday after the sample notes were sent, and two follow-ups remain open."
        let sentences = [
            "Alex Sample said the review moves to Friday so the `Q3 sample` numbers can be checked first.",
            "Jamie Sample asked for the notes by Thursday and offered to draft the summary for the group.",
            "The retro agreed that the budget review should keep a short agenda with three fixed items.",
            "Sam Sample will confirm the room and share the link once the time is final next week.",
            "Riley Sample noted that the earlier plan missed the vendor quote, which arrives on Monday.",
        ]
        let words = ([lead] + sentences).map { $0.split(separator: " ").map(String.init) }
        let total = words.reduce(0) { $0 + $1.count }
        let meeting = UUID()
        var times: [Double] = []
        var written = 0
        let step = 4  // words per 120 ms snapshot, about 33 words a second
        while written < total {
            written = min(total, written + step)
            var remaining = written
            var parts: [String] = []
            for sentence in words {
                let count = min(sentence.count, remaining)
                parts.append(sentence.prefix(count).joined(separator: " "))
                remaining -= count
            }
            let points = parts.dropFirst().enumerated().filter { !$0.element.isEmpty }.map { index, text in
                SmartSearchAnswer.Point(
                    id: index, text: text,
                    citations: text.count > 40
                        ? [
                            SmartSearchAnswer.Citation(
                                id: "p\(index + 1)", meetingID: meeting, title: "Synthetic meeting \(index + 1)",
                                kind: .transcript, start: 30)
                        ]
                        : [])
            }
            var snapshot = SmartSearchProgress()
            snapshot.turns = 3
            snapshot.writing = true
            snapshot.draft = SmartSearchAnswer(lead: parts[0], points: points, passagesRead: 12)
            let started = ContinuousClock.now
            model.apply(snapshot)
            host.layoutSubtreeIfNeeded()
            host.cacheDisplay(in: host.bounds, to: bitmap)
            times.append(Double(started.duration(to: .now) / .microseconds(1)) / 1000)
        }
        let sorted = times.sorted()
        let sum = times.reduce(0, +)
        let line = String(
            format:
                "streamed answer render: %d snapshots, per snapshot mean %.2f ms, median %.2f ms, max %.2f ms; total %.1f ms",
            times.count, sum / Double(times.count), sorted[sorted.count / 2], sorted.last ?? 0, sum)
        print(line)
        try? line.write(
            to: FileManager.default.temporaryDirectory.appendingPathComponent("smart-search-render-cost.txt"),
            atomically: true, encoding: .utf8)
        #expect(times.count >= 20)
        // One frame at 60 Hz is 16.7 ms; leave room for slower CI machines.
        #expect(sum / Double(times.count) < 33)
    }
}
