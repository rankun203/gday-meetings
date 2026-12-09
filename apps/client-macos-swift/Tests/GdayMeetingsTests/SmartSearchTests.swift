import Foundation
import Testing

@testable import GdayMeetings

/// Quick Search stand-in for the `search` tool: fixed passages from the synthetic library.
struct SmartSearchFixtureBackend: AgentSearchBackend {
    let fixture: AgentLibraryFixture
    var delay: Duration = .zero
    var fails = false

    func passages() -> [AgentSearchPassage] {
        let date = Date(timeIntervalSinceReferenceDate: 800_000_000)
        return [
            AgentSearchPassage(
                meetingID: fixture.meetingID, title: "Synthetic planning sync",
                path: fixture.meeting + "/transcript.jsonl", start: 30, end: 65, score: 0.9,
                text: "The budget review moves to Friday.", createdAt: date),
            AgentSearchPassage(
                meetingID: fixture.meetingID, title: "Synthetic planning sync",
                path: fixture.meeting + "/transcript.jsonl", start: 65, end: 120, score: 0.7,
                text: "Alex will send the sample notes.", createdAt: date),
            AgentSearchPassage(
                meetingID: fixture.otherID, title: "Synthetic retro", path: fixture.other + "/notes.md", start: nil,
                end: nil, score: 0.5, text: "Budget review follow-up.", createdAt: date.addingTimeInterval(86_400)),
        ]
    }

    func search(_ query: String, limit: Int, filters: AgentSearchFilters) async throws -> [AgentSearchPassage] {
        if delay > .zero { try await Task.sleep(for: delay) }
        if fails { throw AgentToolError("Index unavailable.") }
        return Array(passages().prefix(limit))
    }
}

/// Collects every snapshot a run publishes and its result.
func collectSmartSearch(_ run: SmartSearchRun) async -> ([SmartSearchProgress], SmartSearchResult) {
    var snapshots: [SmartSearchProgress] = []
    for await snapshot in run.progress { snapshots.append(snapshot) }
    return (snapshots, await run.result.value)
}

struct SmartSearchTests {
    static func environment(
        _ fixture: AgentLibraryFixture, model: ScriptedAgentModel, search: (any AgentSearchBackend)? = nil,
        limits: AgentLimits = AgentLimits()
    ) -> SmartSearchEnvironment {
        SmartSearchEnvironment(
            library: fixture.library, model: model, search: search ?? SmartSearchFixtureBackend(fixture: fixture),
            recorder: nil, limits: limits,
            time: AgentTimeContext(
                now: Date(timeIntervalSinceReferenceDate: 820_000_000), timeZone: TimeZone(identifier: "UTC")!))
    }

    static func answer(_ fixture: AgentLibraryFixture, cite: [String] = ["p1"]) -> AgentJSON {
        [
            "items": [["meeting": .string(fixture.meeting), "reason": "Budget review date", "start": 30]],
            "answer": [
                "lead": "The budget review moved to Friday.",
                "points": [
                    [
                        "text": "Alex Sample said the review moves to Friday.",
                        "cite": .array(cite.map(AgentJSON.string)),
                    ]
                ],
            ],
        ]
    }

    // MARK: Citation validation

    @Test func validAnswerPassesAndUnknownCitationsAreRejectedWithRepair() throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let evidence = AgentEvidence()
        let transcript = fixture.meeting + "/transcript.jsonl"
        _ = evidence.label(key: "a") {
            AgentEvidenceEntry(label: $0, meetingID: fixture.meetingID, path: transcript, kind: .transcript, start: 30)
        }
        _ = evidence.label(key: "b") {
            AgentEvidenceEntry(label: $0, meetingID: fixture.otherID, path: fixture.other + "/notes.md", kind: .notes)
        }
        let valid = try SmartSearchTask.check(Self.answer(fixture), library: fixture.library, evidence: evidence)
        #expect(valid["answer"]?["points"]?.arrayValue?.first?["cite"] == ["p1"])
        #expect(valid[SmartSearchTask.droppedKey] == nil)

        // p9 was never shown: it goes back to the model, and the repair keeps p1 and p2.
        do {
            _ = try SmartSearchTask.check(
                Self.answer(fixture, cite: ["p1", "p2", "p9"]), library: fixture.library, evidence: evidence)
            Issue.record("Expected a rejection")
        }
        catch let rejection as AgentFinishRejection {
            #expect(rejection.message == "Unknown passage p9.")
            let repaired = try #require(rejection.repaired)
            #expect(repaired["answer"]?["points"]?.arrayValue?.first?["cite"] == ["p1", "p2"])
            #expect(repaired[SmartSearchTask.droppedKey]?.intValue == 1)
        }

        // A point left without valid citations is dropped, and so is an answer without points.
        do {
            _ = try SmartSearchTask.check(
                Self.answer(fixture, cite: ["p9"]), library: fixture.library, evidence: evidence)
            Issue.record("Expected a rejection")
        }
        catch let rejection as AgentFinishRejection {
            #expect(rejection.repaired?["answer"] == nil)
            #expect(rejection.repaired?["items"]?.arrayValue?.count == 1)
        }
    }

    @Test func aPointCitingTwoMeetingsPassesAndBothJoinTheItems() throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let evidence = AgentEvidence()
        _ = evidence.label(key: "a") {
            AgentEvidenceEntry(
                label: $0, meetingID: fixture.meetingID, path: fixture.meeting + "/transcript.jsonl",
                kind: .transcript, start: 30)
        }
        _ = evidence.label(key: "b") {
            AgentEvidenceEntry(label: $0, meetingID: fixture.otherID, path: fixture.other + "/notes.md", kind: .notes)
        }
        let arguments: AgentJSON = [
            "items": [],
            "answer": ["lead": "Lead.", "points": [["text": "Alex sends the notes", "cite": ["p2", "p1"]]]],
        ]
        let checked = try SmartSearchTask.check(arguments, library: fixture.library, evidence: evidence)
        #expect(checked["answer"]?["points"]?.arrayValue?.first?["cite"] == ["p2", "p1"])
        #expect(checked["answer"]?["points"]?.arrayValue?.first?["meeting"] == nil)
        // Cited meetings join the results in citation order.
        #expect(
            checked["items"]?.arrayValue?.compactMap { $0["meeting"]?.stringValue } == [fixture.other, fixture.meeting])
    }

    @Test func limitsTrimPointsAndCitationsAndPointMeetingsJoinTheItems() throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let evidence = AgentEvidence()
        for index in 0..<5 {
            _ = evidence.label(key: "\(index)") {
                AgentEvidenceEntry(
                    label: $0, meetingID: fixture.meetingID, path: fixture.meeting + "/transcript.jsonl",
                    kind: .transcript, start: Double(index))
            }
        }
        _ = evidence.label(key: "other") {
            AgentEvidenceEntry(label: $0, meetingID: fixture.otherID, path: fixture.other + "/notes.md", kind: .notes)
        }
        let point: AgentJSON = ["text": "Synthetic point.", "cite": ["p1", "p2", "p3", "p4"]]
        let otherPoint: AgentJSON = ["text": "Other point.", "cite": ["p6"]]
        let arguments: AgentJSON = [
            "items": [["meeting": .string(fixture.meeting), "reason": "r"]],
            "answer": ["lead": "Lead.", "points": .array([otherPoint] + Array(repeating: point, count: 5))],
        ]
        do {
            _ = try SmartSearchTask.check(arguments, library: fixture.library, evidence: evidence)
            Issue.record("Expected a rejection")
        }
        catch let rejection as AgentFinishRejection {
            #expect(!rejection.message.contains("points."))
            #expect(rejection.message.contains("Cite at most 3 passages per point."))
            let repaired = try #require(rejection.repaired)
            let points = try #require(repaired["answer"]?["points"]?.arrayValue)
            // Every point stays: the answer covers as many findings as the search needs.
            #expect(points.count == 6)
            #expect(points[1]["cite"]?.arrayValue?.count == 3)
            // The other meeting's point added its meeting after the existing item.
            #expect(
                repaired["items"]?.arrayValue?.compactMap { $0["meeting"]?.stringValue } == [
                    fixture.meeting, fixture.other,
                ])
        }
    }

    @Test func lastTurnAcceptsRepairedArgumentsAndEarlierTurnsAskAgain() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let finish = SmartSearchTask.finish(library: fixture.library)
        let evidence = AgentEvidence()
        let bad = Self.answer(fixture, cite: ["p7"])
        await AgentRunContext.$evidence.withValue(evidence) {
            await #expect(throws: AgentFinishRejection.self) { try await finish.finish(bad, lastChance: false) }
            let accepted = try? await finish.finish(bad, lastChance: true)
            #expect(accepted?.payload?["items"]?.arrayValue?.count == 1)
            #expect(accepted?.payload?["answer"] == nil)
            #expect(accepted?.payload?[SmartSearchTask.droppedKey]?.intValue == 1)
        }
        // Unknown folders are dropped on the last turn as well.
        let unknown: AgentJSON = ["items": [["meeting": "meetings/20260101_missing", "reason": "x"]]]
        let accepted = try await finish.finish(unknown, lastChance: true)
        #expect(accepted.payload?["items"] == [])
    }

    // MARK: Passage labels

    @Test func toolsLabelPassagesOnlyInsideALabellingRunAndKeepLabelsStable() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let search = AgentSearchTool(backend: SmartSearchFixtureBackend(fixture: fixture))
        let unlabelled = try await search.execute(["query": "budget"])
        #expect(unlabelled.text.contains("\n1. " + fixture.meeting))

        let evidence = AgentEvidence()
        try await AgentRunContext.$evidence.withValue(evidence) {
            let first = try await search.execute(["queries": ["budget", "budget review"]])
            #expect(first.text.contains("p1. " + fixture.meeting + "/transcript.jsonl [00:30-01:05]"))
            // The second query returns the same passages, which keep their labels.
            #expect(evidence.count == 3)
            let read = try await fixture.tool("read").execute([
                "path": .string(fixture.meeting + "/transcript.jsonl"),
                "selector": ["time": ["start": 70, "end": 100]],
            ])
            #expect(read.text.contains("p4 [01:05-02:00] Alex Sample: Alex will send the sample notes."))
            let row = try #require(evidence.entry("p4"))
            #expect(row.meetingID == fixture.meetingID)
            #expect(row.speakerID == fixture.speakerID.uuidString)
            #expect(row.segmentID != nil)
            let summary = try await fixture.tool("read").execute(["path": .string(fixture.meeting + "/summary.md")])
            #expect(summary.text.contains("[p5] # Summary"))
            #expect(summary.text.contains("[p6] ## Decisions"))
            #expect(evidence.entry("p6")?.section == "Decisions")
            #expect(evidence.entry("p6")?.kind == .summary)
        }
    }

    // MARK: Runtime

    @Test func finishedRunPublishesStepsResultsAndACitedAnswer() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let model = ScriptedAgentModel([
            ScriptedAgentModel.calls([
                ("search", ["queries": ["budget review", "review date"]]), ("grep", ["pattern": "Friday"]),
            ]),
            ScriptedAgentModel.calls([
                (
                    "commit",
                    [
                        "passages": [
                            ["label": "p2", "reason": "Says who sends notes"],
                            ["label": "p1", "reason": "Gives the new date"],
                        ]
                    ]
                )
            ]),
            ScriptedAgentModel.calls([("finish", Self.answer(fixture, cite: ["p2"]))]),
        ])
        let run = SmartSearchRuntime.start(
            query: "when is the budget review", people: [], environment: Self.environment(fixture, model: model))
        let (snapshots, result) = await collectSmartSearch(run)
        #expect(result.ending == .finished)
        #expect(result.progress.phase == .finished)
        #expect(result.progress.turns == 3)
        // Two Quick Search queries and one exact-text search.
        #expect(result.progress.searches == 3)
        let steps = result.progress.steps
        #expect(steps.first?.title == "Planning searches")
        #expect(steps.contains { $0.title == "“budget review”" && $0.count == 3 && $0.state == .done })
        #expect(steps.contains { $0.kind == .text && $0.title == "Exact text “Friday”" && $0.count == 2 })
        #expect(steps.contains { $0.title == "Reviewing 8 results" })
        #expect(steps.allSatisfy { $0.state == .done })
        #expect(snapshots.last == result.progress)
        // The model sees labels and the task prompt asks for the answer.
        #expect(model.requests[0].messages[0].content.contains("cites 1-3 kept passages"))
        #expect(model.requests[1].messages.contains { $0.content.contains("p1. " + fixture.meeting) })

        // Results are the kept passages, following the finish items, nearest the item's start first.
        #expect(result.results.map(\.meetingID) == [fixture.meetingID, fixture.meetingID])
        #expect(result.results.first?.evidence.first?.passage?.start == 30)
        #expect(result.results.first?.evidence.first?.reason == "Gives the new date")
        guard case .ready(let answer) = result.answer else {
            Issue.record("Expected an answer")
            return
        }
        #expect(answer.lead == "The budget review moved to Friday.")
        let citation = try #require(answer.points.first?.citations.first)
        #expect(citation.title == "Synthetic planning sync")
        #expect(citation.meetingID == fixture.meetingID)
        #expect(citation.label == "01:05")
        #expect(citation.kind == .transcript)
        // The speaker comes from the saved association, with the person's color key.
        #expect(citation.speaker?.name == "Alex Sample")
        #expect(citation.speaker?.colorKey == fixture.personID.uuidString)
        #expect(answer.passagesRead == 2)
        // One meeting: plain citations, and the meeting named once as the source.
        #expect(answer.markdown.contains("- Alex Sample said the review moves to Friday. [01:05]"))
        #expect(answer.markdown.contains("\n\nSource: Synthetic planning sync"))
    }

    @Test func finishStreamingShowsAWritingRowAndARejectedAnswerRemovesIt() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let model = ScriptedAgentModel([
            ScriptedAgentModel.calls([("search", ["query": "budget"])]),
            ScriptedAgentModel.calls([("commit", ["passages": [["label": "p1", "reason": "The new date"]]])]),
            { request in
                request.onToolCall?("finish")
                return try await ScriptedAgentModel.calls([("finish", Self.answer(fixture, cite: ["p40"]))])(request)
            },
            ScriptedAgentModel.calls([("finish", Self.answer(fixture))]),
        ])
        let run = SmartSearchRuntime.start(
            query: "budget", people: [], environment: Self.environment(fixture, model: model))
        let (snapshots, result) = await collectSmartSearch(run)
        #expect(snapshots.contains { $0.writing && $0.steps.contains { $0.title == "Writing answer from 1 passage" } })
        #expect(model.requests[3].messages.last?.content.contains("Unknown passage p40.") == true)
        // The rejected turn's row is gone; the corrected turn's row finished.
        #expect(result.progress.steps.filter { $0.kind == .write }.map(\.id) == ["write.4"])
        guard case .ready = result.answer else {
            Issue.record("Expected the corrected answer")
            return
        }
    }

    @Test func stoppingShowsResultsGatheredSoFarWithoutAnAnswer() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let model = ScriptedAgentModel([
            ScriptedAgentModel.calls([("search", ["query": "budget"])]),
            { _ in
                try await Task.sleep(for: .seconds(30))
                throw CancellationError()
            },
        ])
        let run = SmartSearchRuntime.start(
            query: "budget", people: [], environment: Self.environment(fixture, model: model))
        var snapshots: [SmartSearchProgress] = []
        for await snapshot in run.progress {
            snapshots.append(snapshot)
            if snapshot.turns == 2 { run.stop() }
        }
        let result = await run.result.value
        #expect(result.ending == .stopped)
        #expect(result.answer == .stopped)
        #expect(result.progress.phase == .stopped)
        #expect(result.progress.steps.last?.state == .stopped)
        // Results so far, in Quick Search order.
        #expect(result.results.compactMap { $0.evidence.first?.passage?.start } == [30, 65])
        #expect(result.results.last?.meetingID == fixture.otherID)
    }

    @Test func failuresBeforeAndAfterSearchesReportTheFailingStep() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        // URLSession errors carry these localized descriptions.
        let early = ScriptedAgentModel([
            { _ in
                throw URLError(
                    .notConnectedToInternet,
                    userInfo: [NSLocalizedDescriptionKey: "The Internet connection appears to be offline."])
            }
        ])
        let (_, first) = await collectSmartSearch(
            SmartSearchRuntime.start(query: "budget", people: [], environment: Self.environment(fixture, model: early)))
        guard case .failed = first.ending else {
            Issue.record("Expected a failure")
            return
        }
        #expect(first.results.isEmpty)
        #expect(first.answer == .failed("The Internet connection appears to be offline."))
        #expect(first.progress.steps.map(\.title) == ["Planning searches"])
        #expect(first.progress.steps.first?.state == .failed("Couldn’t connect"))

        // A timeout is retried; one that persists through every retry fails the run.
        let late = ScriptedAgentModel(
            [ScriptedAgentModel.calls([("search", ["query": "budget"])])],
            fallback: { _ in
                throw URLError(.timedOut, userInfo: [NSLocalizedDescriptionKey: "The request timed out."])
            })
        var quick = AgentLimits()
        quick.retryDelay = .milliseconds(1)
        let (_, second) = await collectSmartSearch(
            SmartSearchRuntime.start(
                query: "budget", people: [], environment: Self.environment(fixture, model: late, limits: quick)))
        #expect(late.requests.count == 2 + quick.maxRetries)
        #expect(second.results.count == 3)
        #expect(second.progress.steps.first { $0.kind == .search }?.state == .done)
        #expect(second.progress.steps.last?.state == .failed("Timed out"))
    }

    @Test func timeLimitKeepsFinishedSearchesAndMarksTheRunningStep() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let model = ScriptedAgentModel([
            ScriptedAgentModel.calls([("search", ["query": "budget"])]),
            ScriptedAgentModel.calls([("search", ["query": "slow"])]),
        ])
        var limits = AgentLimits()
        limits.wallClock = .milliseconds(400)
        let slowAfterFirst = SlowSecondSearch(base: SmartSearchFixtureBackend(fixture: fixture))
        let (_, result) = await collectSmartSearch(
            SmartSearchRuntime.start(
                query: "budget", people: [],
                environment: Self.environment(fixture, model: model, search: slowAfterFirst, limits: limits)))
        #expect(result.ending == .limit(.time))
        #expect(result.answer == .limit(.time))
        #expect(result.progress.steps.contains { $0.title == "“budget”" && $0.state == .done })
        #expect(result.progress.steps.contains { $0.title == "“slow”" && $0.state == .failed("Time limit reached") })
        #expect(result.results.count == 3)
    }

    @Test func missingQuickSearchModelLeavesExactTextAndANote() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let model = ScriptedAgentModel([
            { request in
                #expect(!request.tools.contains { $0.name == "search" })
                return try await ScriptedAgentModel.calls([("finish", ["items": []])])(request)
            }
        ])
        var environment = Self.environment(fixture, model: model)
        environment.search = nil
        let (_, result) = await collectSmartSearch(
            SmartSearchRuntime.start(query: "budget", people: [], environment: environment))
        #expect(result.progress.needsQuickSearchModel)
        #expect(result.answer == .noAnswer)
    }

    @Test func earlyTurnsFoldWhenMoreThanSixRowsShow() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let model = ScriptedAgentModel([
            ScriptedAgentModel.calls([("search", ["queries": ["a", "b", "c", "d"]])]),
            ScriptedAgentModel.calls([("search", ["queries": ["e", "f"]])]),
            ScriptedAgentModel.calls([("finish", ["items": []])]),
        ])
        let (_, result) = await collectSmartSearch(
            SmartSearchRuntime.start(query: "x", people: [], environment: Self.environment(fixture, model: model)))
        let steps = result.progress.visibleSteps
        #expect(steps.count <= SmartSearchProgress.visibleRows)
        #expect(steps.first?.kind == .summary)
        #expect(steps.first?.title == "Turn 1 · 4 searches, 12 results")
        // Show Steps lists every call, under a turn row that names what the turn did.
        let expanded = result.progress.expandedSteps
        #expect(expanded.first?.title == "Turn 1 · 4 searches, 12 results")
        #expect(expanded.filter { $0.kind == .search }.map(\.title) == ["“a”", "“b”", "“c”", "“d”", "“e”", "“f”"])
    }

    @Test func longRunsFoldWithinTheRowCap() {
        var progress = SmartSearchProgress()
        progress.turns = 25
        for turn in 1...24 {
            progress.steps.append(
                SmartSearchStep(id: "turn.\(turn)", turn: turn, kind: .turn, title: "Reviewing", state: .done))
            progress.steps.append(
                SmartSearchStep(
                    id: "\(turn).0.0", turn: turn, kind: .search, title: "“q\(turn)”", state: .done, count: 10))
        }
        progress.steps.append(SmartSearchStep(id: "turn.25", turn: 25, kind: .turn, title: "Reviewing"))
        let visible = progress.visibleSteps
        #expect(visible.count <= SmartSearchProgress.visibleRows)
        #expect(visible.first?.title.hasPrefix("Turns 1–") == true)
        #expect(visible.last?.id == "turn.25")
        // Show Steps still lists every row.
        #expect(progress.expandedSteps.count == 49)
    }

    @Test func aWideCurrentTurnStaysWithinTheRowCap() {
        var progress = SmartSearchProgress()
        progress.turns = 3
        for turn in 1...2 {
            progress.steps.append(
                SmartSearchStep(id: "turn.\(turn)", turn: turn, kind: .turn, title: "Reviewing", state: .done))
            progress.steps.append(
                SmartSearchStep(
                    id: "\(turn).0.0", turn: turn, kind: .search, title: "“q\(turn)”", state: .done, count: 10))
        }
        progress.steps.append(SmartSearchStep(id: "turn.3", turn: 3, kind: .turn, title: "Reviewing"))
        for index in 0..<8 {
            progress.steps.append(
                SmartSearchStep(id: "3.0.\(index)", turn: 3, kind: .search, title: "“wide \(index)”"))
        }
        let visible = progress.visibleSteps
        #expect(visible.count == SmartSearchProgress.visibleRows)
        #expect(visible.first?.title.hasPrefix("Turns 1–2") == true)
        #expect(visible.last?.kind == .more && visible.last?.state == .running)
        #expect(visible.last?.title == "+\(1 + 1 + 8 - 5) more")
        #expect(progress.expandedSteps.count == 13)
    }

    // MARK: Coalescing

    @Test func reducerCoalescesBurstsAndPublishesTurnStartsAtOnce() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let (stream, continuation) = AsyncStream.makeStream(of: SmartSearchProgress.self)
        let reducer = SmartSearchReducer(
            library: fixture.library, people: [], needsQuickSearchModel: false, excludedTags: [], emit: continuation)
        await reducer.receive(.turnStarted(turn: 1), evidence: nil)
        for index in 0..<40 {
            let activity = AgentToolActivity(
                id: "1.\(index)", turn: 1, name: "grep", summary: "grep", arguments: ["pattern": .string("x\(index)")])
            await reducer.receive(.toolStarted(activity), evidence: nil)
            await reducer.receive(
                .toolFinished(activity, AgentToolResult(text: "", summary: "1 match", count: 1)), evidence: nil)
        }
        await reducer.receive(.turnStarted(turn: 2), evidence: nil)
        _ = await reducer.finish(AgentOutcome(ending: .finished, turns: 2), evidence: nil)
        continuation.finish()
        var snapshots: [SmartSearchProgress] = []
        for await snapshot in stream { snapshots.append(snapshot) }
        // 81 events in a burst become a few snapshots: the first turn, the second turn and the end.
        #expect(snapshots.count <= 4)
        #expect(snapshots.contains { $0.turns == 2 && $0.steps.contains { $0.title == "Reviewing 40 results" } })
        #expect(snapshots.last?.phase == .finished)
    }

    // MARK: Session

    @MainActor @Test func newerSmartSearchDiscardsTheOlderRun() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let session = LibrarySearchSession(resolvePeople: { query, _ in .empty(query) })
        let slow = ScriptedAgentModel([
            { _ in
                try await Task.sleep(for: .seconds(30))
                throw CancellationError()
            }
        ])
        let fast = ScriptedAgentModel([
            ScriptedAgentModel.calls([("search", ["query": "budget"])]),
            SmartSearchCommitTests.keep([("p1", "Gives the new date")]),
            ScriptedAgentModel.calls([("finish", Self.answer(fixture))]),
        ])
        let started = Counter()
        session.submitSmart("first") { query, people in
            started.increment()
            return SmartSearchRuntime.start(
                query: query, people: people, environment: Self.environment(fixture, model: slow))
        }
        #expect(try await waitForMainActorTestCondition { started.value == 1 })
        session.submitSmart("second") { query, people in
            SmartSearchRuntime.start(query: query, people: people, environment: Self.environment(fixture, model: fast))
        }
        #expect(try await waitForMainActorTestCondition(timeout: .seconds(5)) { !session.isLoading })
        #expect(session.query == "second")
        #expect(session.provider == .smart)
        #expect(session.displayResults.first?.meetingID == fixture.meetingID)
        #expect(session.completion?.turns == 3)
        guard case .ready = session.smart.answer else {
            Issue.record("Expected the second answer")
            return
        }
        // Stop after the end does nothing; the first run never applies.
        session.stopSmart()
        try await Task.sleep(for: .milliseconds(100))
        #expect(session.query == "second")
    }

    @MainActor @Test func stoppedSessionShowsStoppedStatusAndFailedSessionOffersRecovery() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let session = LibrarySearchSession(resolvePeople: { query, _ in .empty(query) })
        let model = ScriptedAgentModel([
            ScriptedAgentModel.calls([("search", ["query": "budget"])]),
            { _ in
                try await Task.sleep(for: .seconds(30))
                throw CancellationError()
            },
        ])
        session.submitSmart("budget") { query, people in
            SmartSearchRuntime.start(query: query, people: people, environment: Self.environment(fixture, model: model))
        }
        #expect(try await waitForMainActorTestCondition(timeout: .seconds(5)) { session.smart.progress.turns == 2 })
        session.stopSmart()
        #expect(try await waitForMainActorTestCondition(timeout: .seconds(5)) { !session.isLoading })
        #expect(session.completion?.stopped == true)
        #expect(
            session.completion?.text(locale: Locale(identifier: "en_US")).hasPrefix(
                "Stopped after 2 turns and 1 search.") == true)
        #expect(session.displayResults.count == 3)
        #expect(session.smart.answer == .stopped)
        #expect(session.smart.stepsExpanded)

        session.submitSmart("budget") { _, _ in throw SmartSearchSetupError() }
        #expect(try await waitForMainActorTestCondition { !session.isLoading })
        #expect(session.smartFailure == "Add an OpenAI-compatible LLM connection to use Smart Search.")
        #expect(session.error != nil)
        #expect(session.displayResults.isEmpty)
    }

    @Test func statusLineWordingForSmartSearch() {
        let locale = Locale(identifier: "en_US")
        #expect(
            SearchCompletionSummary(matches: 36, seconds: 4.12, turns: 3, searches: 8).text(locale: locale)
                == "Found 36 matches in 4.120 seconds (3 turns, 8 searches).")
        #expect(
            SearchCompletionSummary(matches: 0, seconds: 4.12, turns: 1, searches: 1).text(locale: locale)
                == "No matches found in 4.120 seconds (1 turn, 1 search).")
        #expect(
            SearchCompletionSummary(matches: 14, seconds: 2, turns: 2, searches: 5, stopped: true).text(locale: locale)
                == "Stopped after 2 turns and 5 searches. Showing 14 matches found so far.")
    }

    // MARK: Provider switch

    @MainActor @Test func switchFollowsTheDefaultUntilChosenAndReturnsWhenUnavailable() {
        let state = SearchProviderSwitch()
        #expect(state.active(listed: [.quick, .smart], default: .quick) == .quick)
        // A General change applies while the person hasn't switched.
        #expect(state.active(listed: [.quick, .smart], default: .smart) == .smart)
        state.choose(.quick, default: .quick)
        #expect(state.chosen == nil)
        state.choose(.smart, default: .quick)
        #expect(state.active(listed: [.quick, .smart, .text], default: .text) == .smart)
        // Smart Search not ready: the field shows the default without forgetting the choice.
        #expect(state.active(listed: [.quick], default: .quick) == .quick)
        state.choose(.text, default: .quick)
        state.reconcile(listed: [.quick, .smart])
        #expect(state.chosen == nil)
        state.choose(.smart, default: .quick)
        state.answerHidden = true
        // A new app session starts from the default.
        state.reset()
        #expect(state.chosen == nil)
        #expect(!state.answerHidden)
    }

    @Test func evaluationInstructionsMatchTheApp() throws {
        // The live evaluation measures the app's prompt; a drift would make RESULTS.md stale.
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../experiments/agent-search/instructions/v15.md").standardized
        #expect(try String(contentsOf: file, encoding: .utf8) == SmartSearchTask.instructions)
    }

    @Test func reasoningIsTurnedOffOnlyForModelsThatNeedIt() {
        #expect(AgentConnection.defaultReasoningEffort(model: "gpt-6-luna") == "none")
        #expect(AgentConnection.defaultReasoningEffort(model: "openai/gpt-5.6-terra") == "none")
        #expect(AgentConnection.defaultReasoningEffort(model: "gpt-5.4-nano") == nil)
        #expect(AgentConnection.defaultReasoningEffort(model: "local-model") == nil)
    }

    @Test func streamDecoderReportsToolNamesBeforeArguments() throws {
        var decoder = AgentStreamDecoder()
        let event =
            #"data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"finish","arguments":""}}]}}]}"#
        for byte in Array((event + "\n\n").utf8) { try decoder.receive(byte) }
        #expect(decoder.callNames == ["finish"])
    }
}

/// The first search answers at once; later searches outlast the time limit.
struct SlowSecondSearch: AgentSearchBackend {
    let base: SmartSearchFixtureBackend
    private let calls = Counter()
    func search(_ query: String, limit: Int, filters: AgentSearchFilters) async throws -> [AgentSearchPassage] {
        calls.increment()
        if calls.value > 1 { try await Task.sleep(for: .seconds(30)) }
        return try await base.search(query, limit: limit, filters: filters)
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}
