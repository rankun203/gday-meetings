import Foundation
import Testing

@testable import GdayMeetings

/// Staged and kept passages: the commit tool, compaction, results and citations.
struct SmartSearchCommitTests {
    static func keep(_ items: [(String, String)]) -> ScriptedAgentModel.Step {
        ScriptedAgentModel.calls([
            ("commit", ["passages": .array(items.map { ["label": .string($0.0), "reason": .string($0.1)] })])
        ])
    }

    @Test func commitKeepsShownPassagesOnceAndRejectsUnknownOnes() async throws {
        let evidence = AgentEvidence(commitsRequired: true)
        for key in ["a", "b"] {
            _ = evidence.label(key: key) {
                AgentEvidenceEntry(label: $0, meetingID: nil, path: "meetings/x/notes.md", kind: .notes)
            }
        }
        let tool = AgentCommitTool()
        await AgentRunContext.$evidence.withValue(evidence) {
            let unknown = await Self.run(tool, [("p1", "Date"), ("p9", "Other")])
            #expect(unknown.isError && unknown.text.contains("p9"))
            // All or nothing: the valid label in a rejected call isn't kept.
            #expect(!evidence.isCommitted("p1"))
            #expect(await Self.run(tool, [("p1", "")]).text.contains("Add what each passage adds"))

            let kept = await Self.run(tool, [("P1", "Gives the date")])
            #expect(!kept.isError && kept.count == 1)
            let again = await Self.run(tool, [("p1", "Another reason")])
            #expect(!again.isError && again.count == 0)
            #expect(evidence.commits.map(\.reason) == ["Gives the date"])

            // A passage the conversation no longer holds can be kept; its text comes back in the result.
            evidence.record("p2", text: "p2. meetings/x/notes.md\n   Synthetic follow-up.\n")
            let late = await Self.run(tool, [("p2", "Late")])
            #expect(!late.isError && late.text == "Kept p2.\np2. meetings/x/notes.md\n   Synthetic follow-up.")
            #expect(late.segments?.last?.label == "p2")
            // One the conversation holds isn't repeated.
            evidence.setVisible([
                "p2": [AgentPassagePart(range: AgentTextSegment.wholePassage, text: evidence.text("p2") ?? "")]
            ])
            #expect(await Self.run(tool, [("p2", "Late")]).text == "Kept p2.")
        }
    }

    @Test func compactionReplacesPassagesThatWerentKeptWithTheirLabels() {
        let segments = [
            AgentTextSegment(label: nil, text: "search \"x\": 3 passages\n"),
            AgentTextSegment(label: "p1", text: "p1. a.md\n   one\n"),
            AgentTextSegment(label: "p2", text: "p2. b.md\n   two\n"),
            AgentTextSegment(label: "p3", text: "p3. c.md\n   three\n"),
        ]
        let compacted = AgentTextSegment.compacted(segments) { $0 == "p2" }
        #expect(
            compacted
                == "search \"x\": 3 passages\n[p1 not kept; commit or read a label to restore]\np2. b.md\n   two\n[p3 not kept; commit or read a label to restore]\n"
        )
    }

    @Test func passagesStayForOneTurnThenOnlyKeptOnesRemainAndLabelsReadAgain() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let model = ScriptedAgentModel([
            ScriptedAgentModel.calls([("search", ["query": "budget"])]),
            Self.keep([("p1", "Gives the new date")]),
            ScriptedAgentModel.calls([("read", ["selector": ["around": ["label": "p2"]]])]),
            Self.keep([("p2", "Names who sends notes")]),
            ScriptedAgentModel.calls([("finish", SmartSearchTests.answer(fixture, cite: ["p1", "p2"]))]),
        ])
        let (_, result) = await collectSmartSearch(
            SmartSearchRuntime.start(
                query: "budget", people: [], environment: SmartSearchTests.environment(fixture, model: model)))
        let search = { (request: AgentModelRequest) in
            request.messages.first { $0.role == .tool }?.content ?? ""
        }
        // Turn 2 sees every passage; turn 3 sees only the kept one in full.
        #expect(search(model.requests[1]).contains("Alex will send the sample notes."))
        #expect(!search(model.requests[2]).contains("Alex will send the sample notes."))
        #expect(search(model.requests[2]).contains("The budget review moves to Friday."))
        #expect(search(model.requests[2]).contains("[p2, p3 not kept; commit or read a label to restore]"))
        // Reading a label shows the passage again, and it can be kept.
        #expect(model.requests[3].messages.last { $0.role == .tool }?.content.contains("Alex will send") == true)
        #expect(model.requests[4].messages.last { $0.role == .tool }?.content.hasPrefix("Kept p2.") == true)
        guard case .ready(let answer) = result.answer else {
            Issue.record("Expected an answer")
            return
        }
        #expect(answer.points.first?.citations.count == 2)
    }

    @Test func committingACompactedLabelKeepsItsTextSourceAndReasonWithoutARead() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let model = ScriptedAgentModel([
            ScriptedAgentModel.calls([("search", ["query": "budget"])]),
            ScriptedAgentModel.calls([("grep", ["pattern": "Friday"])]),
            // p2 was compacted before this turn; keeping it needs no reread.
            Self.keep([("p2", "Names who sends notes")]),
            ScriptedAgentModel.calls([("finish", SmartSearchTests.answer(fixture, cite: ["p2"]))]),
        ])
        let (_, result) = await collectSmartSearch(
            SmartSearchRuntime.start(
                query: "budget", people: [], environment: SmartSearchTests.environment(fixture, model: model)))
        #expect(model.requests[2].messages.contains { $0.content.contains("[p1, p2, p3 not kept") })
        let kept = try #require(model.requests[3].messages.last { $0.role == .tool }?.content)
        #expect(kept.hasPrefix("Kept p2.\np2. " + fixture.meeting + "/transcript.jsonl"))
        #expect(kept.contains("Alex will send the sample notes."))
        #expect(!model.requests.contains { $0.messages.contains { $0.content.contains("Error:") } })
        let first = try #require(result.results.first?.evidence.first)
        #expect(first.reason == "Names who sends notes")
        #expect(first.passage?.start == 65)
        #expect(first.excerpt == "Alex will send the sample notes.")
        guard case .ready(let answer) = result.answer else {
            Issue.record("Expected an answer citing the restored passage")
            return
        }
        #expect(answer.points.first?.citations.map(\.id) == ["p2"])
    }

    @Test func resultsShowOnlyKeptPassagesAsTheyAreKept() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let model = ScriptedAgentModel([
            ScriptedAgentModel.calls([("search", ["query": "budget"])]),
            Self.keep([("p3", "Follow-up notes"), ("p1", "Gives the new date")]),
            ScriptedAgentModel.calls([("finish", SmartSearchTests.answer(fixture, cite: ["p1"]))]),
        ])
        let (snapshots, result) = await collectSmartSearch(
            SmartSearchRuntime.start(
                query: "budget", people: [], environment: SmartSearchTests.environment(fixture, model: model)))
        // Searches alone show no results; kept passages show in commit order with their reasons.
        #expect(snapshots.contains { $0.searches == 1 } && !snapshots.contains { $0.results.results.count == 3 })
        let kept = try #require(snapshots.last { !$0.results.results.isEmpty && $0.phase == .running })
        #expect(kept.results.results.compactMap(\.evidence.first?.reason) == ["Follow-up notes", "Gives the new date"])
        let row = try #require(result.progress.steps.first { $0.kind == .keep })
        #expect(row.title == "Kept from Synthetic retro and Synthetic planning sync")
        #expect(row.trailingText == "2 passages")
        #expect(SmartSearchProgress.summary(turn: 2, in: result.progress.steps) == "Turn 2 · kept 2")
        // The finish items reorder them; meetings the answer left out drop out.
        #expect(result.results.map(\.meetingID) == [fixture.meetingID])
    }

    @Test func citationsOfPassagesThatWerentKeptAreRejected() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let model = ScriptedAgentModel([
            ScriptedAgentModel.calls([("search", ["query": "budget"])]),
            Self.keep([("p1", "Gives the new date")]),
            ScriptedAgentModel.calls([("finish", SmartSearchTests.answer(fixture, cite: ["p2"]))]),
            ScriptedAgentModel.calls([("finish", SmartSearchTests.answer(fixture, cite: ["p1"]))]),
        ])
        let (_, result) = await collectSmartSearch(
            SmartSearchRuntime.start(
                query: "budget", people: [], environment: SmartSearchTests.environment(fixture, model: model)))
        #expect(model.requests[3].messages.last?.content.contains("Passage p2 wasn't kept") == true)
        guard case .ready(let answer) = result.answer else {
            Issue.record("Expected the corrected answer")
            return
        }
        #expect(answer.points.first?.citations.map(\.id) == ["p1"])
    }

    @Test func stopAndLimitsKeepWhatWasKept() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let model = ScriptedAgentModel([
            ScriptedAgentModel.calls([("search", ["query": "budget"])]),
            Self.keep([("p2", "Names who sends notes")]),
            { _ in
                try await Task.sleep(for: .seconds(30))
                throw CancellationError()
            },
        ])
        let run = SmartSearchRuntime.start(
            query: "budget", people: [], environment: SmartSearchTests.environment(fixture, model: model))
        for await snapshot in run.progress where snapshot.turns == 3 { run.stop() }
        let stopped = await run.result.value
        #expect(stopped.ending == .stopped)
        #expect(stopped.results.compactMap { $0.evidence.first?.passage?.start } == [65])

        // A turn limit: the last turn may only finish, and the kept passage stays.
        var limits = AgentLimits()
        limits.maxTurns = 3
        let limited = ScriptedAgentModel([
            ScriptedAgentModel.calls([("search", ["query": "budget"])]),
            Self.keep([("p2", "Names who sends notes")]),
            { request in
                #expect(request.tools.map(\.name) == ["finish"])
                return AgentModelReply(content: "", toolCalls: [], finishReason: "stop", usage: nil, dataFlow: nil)
            },
        ])
        let (_, ended) = await collectSmartSearch(
            SmartSearchRuntime.start(
                query: "budget", people: [],
                environment: SmartSearchTests.environment(fixture, model: limited, limits: limits)))
        #expect(ended.ending == .limit(.turns))
        #expect(ended.progress.steps.contains { $0.state == .failed("Turn limit reached") })
        #expect(ended.results.compactMap { $0.evidence.first?.reason } == ["Names who sends notes"])
    }

    @Test func expandedStepsDescribeEachCall() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let model = ScriptedAgentModel([
            ScriptedAgentModel.calls([
                ("search", ["queries": ["budget", "notes"]]),
                ("grep", ["pattern": "Friday", "path": .string(fixture.meeting)]),
            ]),
            ScriptedAgentModel.calls([
                (
                    "read",
                    [
                        "path": .string(fixture.meeting + "/transcript.jsonl"),
                        "selector": ["time": ["start": 30, "end": 65]],
                    ]
                ),
                ("read", ["selector": ["around": ["label": "p3"]]]),
                ("commit", ["passages": [["label": "p1", "reason": "Gives the new date"]]]),
            ]),
            ScriptedAgentModel.calls([("finish", SmartSearchTests.answer(fixture, cite: ["p1"]))]),
        ])
        let (_, result) = await collectSmartSearch(
            SmartSearchRuntime.start(
                query: "budget", people: [], environment: SmartSearchTests.environment(fixture, model: model)))
        let titles = result.progress.expandedSteps.map { $0.title }
        #expect(titles.contains("Turn 1 · 2 searches, 6 results · exact text, 2 matches"))
        #expect(titles.contains("“budget”") && titles.contains("“notes”"))
        #expect(
            result.progress.steps.contains {
                $0.title == "Exact text “Friday”" && $0.detail == "in Synthetic planning sync"
            })
        #expect(titles.contains { $0.hasPrefix("Turn 2 · read ") })
        #expect(titles.contains("Reading Synthetic planning sync, 00:30–01:05"))
        // A label read names the passage's meeting and file.
        #expect(titles.contains("Reading Synthetic retro, notes"))
        #expect(titles.contains { $0.hasPrefix("Turn 2 · read ") && $0.hasSuffix(" · kept 1") })
        #expect(!titles.contains { $0.contains("0 searches") })
    }

    @Test func turnRowsShowContextInTokens() {
        #expect(SmartSearchStep.contextText(640) == "640 tokens")
        #expect(SmartSearchStep.contextText(8_200) == "8.2k tokens")
        #expect(SmartSearchStep.contextText(42_600) == "43k tokens")
    }

    @Test func runDetailsNameTheModelTokensAndKnownCost() {
        let english = Locale(identifier: "en_US")
        let usage = AgentUsage(
            inputTokens: 33_100, outputTokens: 842, cachedInputTokens: 17_500, model: "openai/gpt-6-luna", cost: 0.0041)
        #expect(usage.summaryText(locale: english) == "openai/gpt-6-luna · 33k in (18k cached) · 842 out · $0.0041")
        // Without cost, cache or model, those parts are left out rather than shown as zero.
        #expect(AgentUsage(inputTokens: 640, outputTokens: 12).summaryText(locale: english) == "640 in · 12 out")
        #expect(AgentUsage(cost: 2.5).costText(locale: english) == "$2.50")
        #expect(
            usage.accessibilityText(locale: english)
                == "Model openai/gpt-6-luna, 33,100 input tokens, 17,500 cached, 842 output tokens, cost $0.0041")
        var turn = SmartSearchStep(id: "turn.2", turn: 2, kind: .turn, title: "Turn 2", detail: "33k tokens")
        // A tooltip only adds what the row doesn't show: no usage, no tooltip.
        #expect(turn.help(locale: english) == nil)
        turn.usage = usage
        #expect(turn.help(locale: english) == "33k in (18k cached) · 842 out · $0.0041")
        // A query row may be cut off, so its tooltip holds the full text; a writing row says it all.
        let search = SmartSearchStep(
            id: "s1", turn: 1, kind: .search, title: "“synthetic long query”", detail: "in Synthetic Meeting")
        #expect(search.help(locale: english) == "“synthetic long query” · in Synthetic Meeting")
        let write = SmartSearchStep(id: "w", turn: 3, kind: .write, title: "Writing answer from 4 passages")
        #expect(write.help(locale: english) == nil)
    }

    @Test func reducerKeepsEachTurnsUsageAndTheRunTotal() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let (_, continuation) = AsyncStream.makeStream(of: SmartSearchProgress.self)
        let reducer = SmartSearchReducer(
            library: fixture.library, people: [], needsQuickSearchModel: false, excludedTags: [], emit: continuation)
        let turnUsage = AgentUsage(inputTokens: 1200, outputTokens: 30, model: "synthetic-model", cost: 0.0002)
        await reducer.receive(.turnStarted(turn: 1), evidence: nil)
        await reducer.receive(.modelReplied(turn: 1, toolCalls: 0, usage: turnUsage), evidence: nil)
        var outcome = AgentOutcome(ending: .finished, turns: 1)
        outcome.usage = .zero + turnUsage
        outcome.contexts = [AgentContextProfile(turn: 1, inputTokens: 1200, estimatedTokens: 1000, bytes: [:])]
        let result = await reducer.finish(outcome, evidence: nil)
        continuation.finish()
        #expect(result.progress.steps.first?.usage == turnUsage)
        #expect(result.progress.usage == outcome.usage)

        // A run whose provider reported no usage shows no run details.
        let (_, other) = AsyncStream.makeStream(of: SmartSearchProgress.self)
        let silent = SmartSearchReducer(
            library: fixture.library, people: [], needsQuickSearchModel: false, excludedTags: [], emit: other)
        await silent.receive(.turnStarted(turn: 1), evidence: nil)
        let none = await silent.finish(
            AgentOutcome(
                ending: .finished, turns: 1,
                contexts: [AgentContextProfile(turn: 1, estimatedTokens: 1000, bytes: [:])]), evidence: nil)
        other.finish()
        #expect(none.progress.usage == nil)
    }

    @Test func excerptsStartAndEndAtWords() {
        let text =
            "ency [90:44][90:57]. Flight tracking moved to the shared board. "
            + String(repeating: "Synthetic planning words continue here. ", count: 20)
        let passage = AgentSearchPassage(
            meetingID: UUID(), title: "Synthetic", path: "meetings/x/summary.md", start: nil, end: nil, score: nil,
            text: text, createdAt: nil)
        let excerpt = AgentSearchTool.excerpt(passage, query: "flight tracking").text
        // Text at the passage start stays: nothing in the source proves "ency" is a cut word.
        #expect(excerpt.hasPrefix("ency"))
        let body = excerpt.trimmingCharacters(in: CharacterSet(charactersIn: "…"))
        #expect(text.contains(body))
        // The end falls on a word boundary.
        let after = text[text.range(of: body)!.upperBound...]
        #expect(after.first.map { !$0.isLetter } ?? true)
    }

    @Test func excerptsKeepAPassageThatStartsAtARealWord() {
        // Lowercase alone doesn't prove a cut word: a passage's own first word is never dropped.
        let short = AgentSearchPassage(
            meetingID: UUID(), title: "Synthetic", path: "meetings/x/notes.md", start: nil, end: nil, score: nil,
            text: "not approved for launch", createdAt: nil)
        #expect(AgentSearchTool.excerpt(short, query: "launch").text == "not approved for launch")
        // A window cut inside a word moves to the next word; one at a word boundary stays.
        let words = (0..<300).map { "word\($0)" }.joined(separator: " ")
        for query in ["word150", "word200", "word299"] {
            let passage = AgentSearchPassage(
                meetingID: UUID(), title: "Synthetic", path: "meetings/x/notes.md", start: nil, end: nil, score: nil,
                text: words, createdAt: nil)
            let body = AgentSearchTool.excerpt(passage, query: query).text.trimmingCharacters(
                in: CharacterSet(charactersIn: "…"))
            let range = try! #require(words.range(of: body))
            #expect(range.lowerBound == words.startIndex || words[words.index(before: range.lowerBound)] == " ")
            #expect(range.upperBound == words.endIndex || words[range.upperBound] == " ")
        }
    }

    @Test func aPassageMentionedAgainIsStillRestoredWhenKept() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let model = ScriptedAgentModel([
            ScriptedAgentModel.calls([("search", ["query": "budget"])]),
            // The same passages again: named as "text shown before", not shown in full.
            ScriptedAgentModel.calls([("search", ["query": "budget again"])]),
            Self.keep([("p1", "Gives the new date")]),
            ScriptedAgentModel.calls([("finish", SmartSearchTests.answer(fixture, cite: ["p1"]))]),
        ])
        let (_, result) = await collectSmartSearch(
            SmartSearchRuntime.start(
                query: "budget", people: [], environment: SmartSearchTests.environment(fixture, model: model)))
        #expect(model.requests[2].messages.contains { $0.content.contains("(text shown before)") })
        let kept = try #require(model.requests[3].messages.last { $0.role == .tool }?.content)
        #expect(kept.contains("The budget review moves to Friday."))
        guard case .ready = result.answer else {
            Issue.record("Expected an answer")
            return
        }
    }

    @Test func aPassageReadAroundAndKeptKeepsItsOwnText() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let model = ScriptedAgentModel([
            ScriptedAgentModel.calls([("search", ["query": "budget"])]),
            ScriptedAgentModel.calls([("grep", ["pattern": "sample"])]),
            // p1 was compacted; reading around it labels the rows it finds.
            ScriptedAgentModel.calls([("read", ["selector": ["around": ["label": "p1"]]])]),
            Self.keep([("p1", "Gives the new date")]),
            ScriptedAgentModel.calls([("grep", ["pattern": "notes"])]),
            // The read and the commit result have been compacted; the kept p1 keeps its text.
            ScriptedAgentModel.calls([("finish", SmartSearchTests.answer(fixture, cite: ["p1"]))]),
        ])
        let (_, result) = await collectSmartSearch(
            SmartSearchRuntime.start(
                query: "budget", people: [], environment: SmartSearchTests.environment(fixture, model: model)))
        let kept = try #require(model.requests[4].messages.last { $0.role == .tool }?.content)
        #expect(kept.hasPrefix("Kept p1.\np1. "))
        #expect(kept.contains("The budget review moves to Friday."))
        let commit = try #require(
            model.requests[5].messages.first { $0.role == .tool && $0.content.hasPrefix("Kept p1.") }?.content)
        #expect(commit.contains("The budget review moves to Friday."))
        guard case .ready(let answer) = result.answer else {
            Issue.record("Expected an answer")
            return
        }
        #expect(answer.points.first?.citations.map(\.id) == ["p1"])
    }

    @Test func aKeptPassageSurvivesAFullContext() async throws {
        // Creates p1 with its text, as search does.
        struct ShowTool: AgentTool {
            var spec: AgentToolSpec {
                AgentToolSpec(name: "show", description: "Test tool.", parameters: AgentSchema.object([:]))
            }
            var capability: AgentToolCapability { .read }
            func execute(_ arguments: AgentJSON) async throws -> AgentToolResult {
                guard let evidence = AgentRunContext.evidence else { throw AgentToolError("No evidence.") }
                let label = evidence.label(key: "a") {
                    AgentEvidenceEntry(label: $0, meetingID: nil, path: "meetings/x/notes.md", kind: .notes)
                }
                // Longer than the slack a line-by-line cut can leave.
                let text =
                    "\(label). meetings/x/notes.md\n   The launch moved to May. "
                    + String(repeating: "Synthetic detail. ", count: 20) + "\n"
                evidence.record(label, text: text)
                let segments = [
                    AgentTextSegment(label: nil, text: "show: 1 passage\n"), AgentTextSegment(label: label, text: text),
                ]
                return AgentToolResult(text: segments.map(\.text).joined(), summary: "1", segments: segments)
            }
        }
        let model = ScriptedAgentModel([
            ScriptedAgentModel.calls([("show", [:])]),
            ScriptedAgentModel.calls([("big", ["size": 100])]),
            // p1 is compacted now. The large result fills the room; the kept passage is fitted first.
            ScriptedAgentModel.calls([
                ("big", ["size": 60_000]), ("commit", ["passages": [["label": "p1", "reason": "Date"]]]),
            ]),
            ScriptedAgentModel.calls([("finish", ["answer": "Done."])]),
        ])
        var task = AgentCoreTests.task(limits: AgentLimits(maxTotalTokens: 20_000))
        task.labelsPassages = true
        task.stagesPassages = true
        let tools = try AgentToolRegistry([ShowTool(), AgentBigTool(), AgentCommitTool(), AgentCoreTests.finish])
        let run = await AgentRunner(model: model, tools: tools).start(task)
        #expect(await run.outcome.value.ending == .finished)
        // The next turn may only finish, and it has the kept passage's text.
        #expect(model.requests[3].tools.map(\.name) == ["finish"])
        let messages = model.requests[3].messages.filter { $0.role == .tool }.map(\.content)
        #expect(messages.last?.hasPrefix("Kept p1.\np1. ") == true)
        #expect(messages.last?.contains("The launch moved to May.") == true)
        #expect(messages.dropLast().last?.contains("Cut to fit the context limit") == true)
        let evidence = try #require(run.evidence)
        #expect(evidence.isCommitted("p1") && evidence.isVisible("p1"))
    }

    @Test func partsOfOneRowReadInOneTurnKeepTheirTextAndKeepingRestoresTheUnseenOne() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let words = (0..<3_000).map { "w\($0 % 10)" }.joined(separator: " ")
        let row = "First part marker " + words + " last part marker"
        try fixture.write(
            fixture.meeting + "/transcript.jsonl", #"{"start":5,"end":900,"text":"\#(row)","speaker":"S"}"#)
        let read = { (offset: Int) -> AgentJSON in
            [
                "path": .string(fixture.meeting + "/transcript.jsonl"),
                "selector": ["around": ["line": 1, "offset": .number(Double(offset)), "after": 100]],
            ]
        }
        let model = ScriptedAgentModel([
            ScriptedAgentModel.calls([("read", read(0)), ("read", read(3_000))]),
            ScriptedAgentModel.calls([("grep", ["pattern": "marker"])]),
            ScriptedAgentModel.calls([("read", read(0))]),
            // Part 0 shows again; the part at 3,000 was compacted.
            Self.keep([("p1", "Synthetic")]),
            ScriptedAgentModel.calls([("finish", SmartSearchTests.answer(fixture, cite: ["p1"]))]),
        ])
        _ = await collectSmartSearch(
            SmartSearchRuntime.start(
                query: "marker", people: [], environment: SmartSearchTests.environment(fixture, model: model)))
        let first = model.requests[1].messages.filter { $0.role == .tool }.map(\.content)
        #expect(first.count == 2)
        #expect(first[0].contains("(characters 0-3000 of"))
        #expect(first[1].contains("(characters 3000-6000 of"))
        #expect(!first.joined().contains("(text shown before)"))
        let kept = try #require(model.requests[4].messages.last { $0.role == .tool }?.content)
        #expect(kept.hasPrefix("Kept p1.\np1 "))
        #expect(kept.contains("(characters 3000-6000 of"))
        #expect(!kept.contains("(characters 0-3000 of"))
    }

    @Test func anotherQuerysExcerptOfAPassageIsShownAndKept() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        // One long notes passage: the alpha topic at its start, the omega topic at its end.
        struct LongPassageBackend: AgentSearchBackend {
            let fixture: AgentLibraryFixture
            func search(_ query: String, limit: Int, filters: AgentSearchFilters) async throws -> [AgentSearchPassage] {
                let filler = String(repeating: "The group discussed sample plans in detail. ", count: 40)
                return [
                    AgentSearchPassage(
                        meetingID: fixture.meetingID, title: "Synthetic planning sync",
                        path: fixture.meeting + "/notes.md",
                        start: nil, end: nil, score: 0.9,
                        text: "Alpha topic was approved. " + filler + "Omega topic moved to May.", createdAt: nil)
                ]
            }
        }
        let model = ScriptedAgentModel([
            ScriptedAgentModel.calls([("search", ["query": "alpha topic"])]),
            ScriptedAgentModel.calls([("grep", ["pattern": "sample"])]),
            // The alpha excerpt was compacted; the omega excerpt is another part, so it shows in full.
            ScriptedAgentModel.calls([("search", ["query": "omega topic"])]),
            ScriptedAgentModel.calls([("grep", ["pattern": "plans"])]),
            Self.keep([("p1", "Synthetic")]),
            ScriptedAgentModel.calls([("finish", SmartSearchTests.answer(fixture, cite: ["p1"]))]),
        ])
        _ = await collectSmartSearch(
            SmartSearchRuntime.start(
                query: "topic", people: [],
                environment: SmartSearchTests.environment(
                    fixture, model: model, search: LongPassageBackend(fixture: fixture))))
        let omega = try #require(model.requests[3].messages.last { $0.role == .tool }?.content)
        #expect(omega.contains("Omega topic moved to May."))
        #expect(!omega.contains("(text shown before)"))
        let kept = try #require(model.requests[5].messages.last { $0.role == .tool }?.content)
        #expect(kept.contains("Alpha topic was approved."))
        #expect(kept.contains("Omega topic moved to May."))
    }

    @Test func theBudgetLineSaysHowManyPassagesAreKept() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let model = ScriptedAgentModel([
            ScriptedAgentModel.calls([("search", ["query": "budget"])]),
            Self.keep([("p1", "Gives the new date")]),
            ScriptedAgentModel.calls([("search", ["query": "notes"])]),
            ScriptedAgentModel.calls([("finish", SmartSearchTests.answer(fixture, cite: ["p1"]))]),
        ])
        _ = await collectSmartSearch(
            SmartSearchRuntime.start(
                query: "budget", people: [], environment: SmartSearchTests.environment(fixture, model: model)))
        let budget = { (turn: Int) in
            model.requests[turn].messages.last?.content.components(separatedBy: "[Budget: ").last ?? ""
        }
        #expect(budget(0).contains("Kept 0 passages so far."))
        #expect(budget(1).contains("Kept 0 passages so far."))
        #expect(budget(2).contains("Kept 1 passage so far."))
    }

    @Test func listOutputIsBoundedInCharactersAndContinues() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        for index in 0..<900 {
            try fixture.write(
                "meetings/bulk/\(String(format: "%04d", index))-" + String(repeating: "x", count: 40) + ".md", "x")
        }
        let tool = AgentListTool(library: fixture.library, formats: AgentFormats.standard)
        let result = try await tool.execute(["path": "meetings/bulk", "limit": 1000])
        #expect(result.text.count <= AgentReadTool.totalLimit + 300)
        #expect(result.text.contains("More: cursor"))
        let next = try #require(result.count)
        let second = try await tool.execute(["path": "meetings/bulk", "limit": 1000, "cursor": .string(String(next))])
        #expect(second.text.contains("entries \(next + 1)-"))
    }

    /// A synthetic five-turn run, profiled with and without staging. Prints bytes per context part
    /// for each turn, so waste shows; the numbers are recorded in the worklog.
    @Test func contextProfileOfASyntheticRun() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let backend = SyntheticWideBackend(fixture: fixture)
        func script() -> ScriptedAgentModel {
            ScriptedAgentModel([
                ScriptedAgentModel.calls([("search", ["queries": ["budget review", "review date", "planning"]])]),
                ScriptedAgentModel.calls([
                    (
                        "commit",
                        [
                            "passages": [
                                ["label": "p1", "reason": "Gives the date"], ["label": "p4", "reason": "Owner"],
                            ]
                        ]
                    ),
                    ("search", ["queries": ["follow-up", "notes owner"]]),
                ]),
                ScriptedAgentModel.calls([
                    ("commit", ["passages": [["label": "p12", "reason": "Follow-up plan"]]]),
                    ("read", ["path": .string(fixture.meeting + "/summary.md")]),
                ]),
                ScriptedAgentModel.calls([("grep", ["pattern": "Friday"])]),
                ScriptedAgentModel.calls([("finish", SmartSearchTests.answer(fixture, cite: ["p1"]))]),
            ])
        }
        var totals: [Bool: [Int]] = [:]
        for staged in [false, true] {
            let model = script()
            let registry = try AgentToolRegistry(SmartSearchTask.tools(library: fixture.library, search: backend))
            var task = SmartSearchTask.task(
                input: "Search: budget review", context: AgentContext.load(library: fixture.library),
                limits: AgentLimits(), time: AgentTimeContext(now: Date(), timeZone: TimeZone(identifier: "UTC")!))
            task.stagesPassages = staged
            let run = await AgentRunner(model: model, tools: registry).start(task)
            let outcome = await run.outcome.value
            totals[staged] = outcome.contexts.map { $0.bytes.values.reduce(0, +) }
            for context in outcome.contexts {
                let parts = context.bytes.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
                print("context staged=\(staged) turn \(context.turn): \(parts.joined(separator: " "))")
            }
        }
        let specs = try AgentToolRegistry(SmartSearchTask.tools(library: fixture.library, search: backend)).specs
        for spec in specs {
            print("spec \(spec.name): \(spec.description.utf8.count + spec.parameters.text.utf8.count) bytes")
        }
        // Staging keeps later turns smaller than keeping every passage.
        let kept = try #require(totals[true]?.last)
        let all = try #require(totals[false]?.last)
        #expect(kept < all)
    }

    private static func run(_ tool: AgentCommitTool, _ items: [(String, String)]) async -> AgentToolResult {
        do {
            return try await tool.execute([
                "passages": .array(items.map { ["label": .string($0.0), "reason": .string($0.1)] })
            ])
        }
        catch { return .failure(error.localizedDescription) }
    }
}

/// Ten passages a query with longer text, like a real index.
struct SyntheticWideBackend: AgentSearchBackend {
    let fixture: AgentLibraryFixture
    func search(_ query: String, limit: Int, filters: AgentSearchFilters) async throws -> [AgentSearchPassage] {
        (0..<min(limit, 10)).map { index in
            let seed = query.utf8.reduce(0) { $0 &+ Int($1) } * 100 + index
            return AgentSearchPassage(
                meetingID: index.isMultiple(of: 2) ? fixture.meetingID : fixture.otherID,
                title: index.isMultiple(of: 2) ? "Synthetic planning sync" : "Synthetic retro",
                path: (index.isMultiple(of: 2) ? fixture.meeting + "/transcript.jsonl" : fixture.other + "/notes.md"),
                start: index.isMultiple(of: 2) ? Double(seed % 3000) : nil,
                end: index.isMultiple(of: 2) ? Double(seed % 3000 + 40) : nil, score: 0.9 - Double(index) / 20,
                text: "Synthetic passage \(seed) about \(query). "
                    + String(repeating: "The group discussed sample plans and next steps in detail. ", count: 6),
                createdAt: Date(timeIntervalSinceReferenceDate: 800_000_000))
        }
    }
}
