import AppKit
import Foundation
import SwiftUI
import Testing

@testable import GdayMeetings

/// Transient model-request failures are retried inside the turn; other failures end the run
/// with their message visible.
struct AgentRetryTests {
    static func call(_ name: String, id: String, arguments: String = "{}", input: Int = 100) -> String {
        let item = #"{"type":"function_call","call_id":"\#(id)","name":"\#(name)","arguments":\#(json(arguments))}"#
        return AgentResponsesTests.sse([
            #"{"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":\#(input),"output_tokens":10},"output":[\#(item)]}}"#
        ])
    }

    static func json(_ text: String) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: text, options: .fragmentsAllowed), as: UTF8.self)
    }

    static let finishStream = call("finish", id: "call_f", arguments: #"{"answer":"Friday"}"#)

    static func runner(_ transport: MockAgentTransport, state: AgentProbeState) throws -> AgentRunner {
        let client = OpenAIAgentModelClient(
            connection: AgentResponsesTests.connection(api: .responses), transport: transport, memory: AgentAPIMemory())
        return AgentRunner(
            model: client, tools: try AgentToolRegistry([AgentProbeTool(state: state), AgentCoreTests.finish]))
    }

    static func quickLimits() -> AgentLimits {
        var limits = AgentLimits()
        limits.retryDelay = .milliseconds(1)
        return limits
    }

    @Test func aServerErrorOnALateTurnIsRetriedAndEarlierWorkIsKept() async throws {
        let transport = MockAgentTransport([
            .init(body: Self.call("probe", id: "call_1")),
            .init(body: Self.call("probe", id: "call_2")),
            .init(status: 503, mimeType: "application/json", body: #"{"error":{"message":"Overloaded"}}"#),
            .init(body: Self.finishStream),
        ])
        let state = AgentProbeState()
        let run = try await Self.runner(transport, state: state).start(AgentCoreTests.task(limits: Self.quickLimits()))
        let events = await AgentCoreTests.collect(run)
        let outcome = await run.outcome.value
        #expect(outcome.ending == .finished)
        #expect(outcome.result?["answer"]?.stringValue == "Friday")
        #expect(outcome.turns == 3)
        // Each tool ran once; the retry re-sent turn 3's request unchanged.
        #expect(await state.calls == 2)
        #expect(transport.requests.count == 4)
        #expect(transport.requests[2].httpBody == transport.requests[3].httpBody)
        #expect(events.contains(.modelRetrying(turn: 3)))
        #expect(
            events.filter {
                if case .turnStarted = $0 {
                    true
                }
                else {
                    false
                }
            }.count == 3)
        // The failed attempt reported no usage, so only the three replies count.
        #expect(outcome.usage.inputTokens == 300)
        #expect(outcome.contexts.count == 3)
        #expect(outcome.trace.contains { $0.kind == "retry" && $0.detail.hasPrefix("turn 3: HTTP 503") })
    }

    @Test func rateLimitsWaitForRetryAfter() async throws {
        let transport = MockAgentTransport([
            .init(status: 429, mimeType: "application/json", body: "{}", retryAfter: .milliseconds(300)),
            .init(body: Self.finishStream),
        ])
        let started = ContinuousClock.now
        let run = try await Self.runner(transport, state: AgentProbeState()).start(
            AgentCoreTests.task(limits: Self.quickLimits()))
        let outcome = await run.outcome.value
        #expect(outcome.ending == .finished)
        #expect(started.duration(to: .now) >= .milliseconds(300))
        #expect(transport.requests.count == 2)
    }

    @Test func retryAfterHeadersParse() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(AgentRetry.retryAfter(seconds: "2", milliseconds: nil) == .seconds(2))
        #expect(AgentRetry.retryAfter(seconds: "2", milliseconds: "150") == .milliseconds(150))
        #expect(
            AgentRetry.retryAfter(seconds: "Mon, 12 Jan 1970 13:46:43 GMT", milliseconds: nil, now: now) == .seconds(3))
        #expect(AgentRetry.retryAfter(seconds: "soon", milliseconds: nil) == nil)
        #expect(AgentRetry.retryAfter(seconds: nil, milliseconds: nil) == nil)
        let limited = AgentModelError.httpStatus(statusCode: 429, message: "", retryAfter: .seconds(4))
        #expect(AgentRetry.delay(after: limited, retry: 1, base: .seconds(1)) == .seconds(4))
        #expect(AgentRetry.delay(after: AgentModelError.streamEnded, retry: 2, base: .seconds(1)) == .seconds(2))
    }

    @Test func onlyTransientFailuresAreRetried() {
        for code in [408, 409, 429, 500, 502, 503, 504] {
            #expect(AgentRetry.isTransient(AgentModelError.httpStatus(statusCode: code, message: "", retryAfter: nil)))
        }
        for code in [400, 401, 403, 404, 422] {
            #expect(!AgentRetry.isTransient(AgentModelError.httpStatus(statusCode: code, message: "", retryAfter: nil)))
        }
        #expect(AgentRetry.isTransient(AgentModelError.streamEnded))
        #expect(AgentRetry.isTransient(AgentModelError.providerFailed(code: "server_error", message: "")))
        #expect(!AgentRetry.isTransient(AgentModelError.providerFailed(code: "invalid_prompt", message: "")))
        #expect(AgentRetry.isTransient(URLError(.networkConnectionLost)))
        #expect(AgentRetry.isTransient(URLError(.timedOut)))
        #expect(!AgentRetry.isTransient(URLError(.cancelled)))
        #expect(!AgentRetry.isTransient(CancellationError()))
        #expect(!AgentRetry.isTransient(ServiceError("Choose another effort in Service Providers.")))
        #expect(!AgentRetry.isTransient(AgentModelError.toolsRejected(statusCode: 400, detail: "")))
    }

    @Test func aStreamCutOffMidReplyIsRetried() async throws {
        let cut = AgentResponsesTests.sse([
            #"{"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","call_id":"call_9","name":"probe","arguments":""}}"#,
            #"{"type":"response.function_call_arguments.delta","output_index":0,"delta":"{\"ta"}"#,
        ])
        let transport = MockAgentTransport([.init(body: cut), .init(body: Self.finishStream)])
        let state = AgentProbeState()
        let run = try await Self.runner(transport, state: state).start(AgentCoreTests.task(limits: Self.quickLimits()))
        let outcome = await run.outcome.value
        #expect(outcome.ending == .finished)
        // The cut-off call never ran.
        #expect(await state.calls == 0)
        #expect(transport.requests.count == 2)
        #expect(outcome.usage.inputTokens == 100)
        // The cut-off reply may have been billed without reported usage, so the cost is unknown.
        #expect(outcome.usage.cost == nil)
    }

    @Test func aRejectedRequestIsNotRetriedAndItsMessageIsKept() async throws {
        let rejected = MockAgentTransport.Response(
            status: 400, mimeType: "application/json", body: #"{"error":{"message":"Invalid value for input."}}"#)
        // The first 400 is read as a tools rejection, so JSON replies are tried once; the second ends the run.
        let transport = MockAgentTransport([rejected, rejected, .init(body: Self.finishStream)])
        let run = try await Self.runner(transport, state: AgentProbeState()).start(
            AgentCoreTests.task(limits: Self.quickLimits()))
        let outcome = await run.outcome.value
        #expect(outcome.ending == .failed("The provider rejected the request (HTTP 400). Invalid value for input."))
        #expect(transport.requests.count == 2)
    }

    @Test func retriesNeverWaitPastTheDeadline() async throws {
        let model = ScriptedAgentModel(
            [],
            fallback: { _ in throw AgentModelError.httpStatus(statusCode: 503, message: "", retryAfter: .seconds(5)) })
        var limits = AgentLimits()
        limits.wallClock = .seconds(2)
        let started = ContinuousClock.now
        let run = try await AgentCoreTests.runner(model).start(AgentCoreTests.task(limits: limits))
        _ = await AgentCoreTests.collect(run)
        let outcome = await run.outcome.value
        #expect(outcome.ending == .failed("The provider had a server error (HTTP 503)."))
        #expect(model.requests.count == 1)
        #expect(started.duration(to: .now) < .seconds(1))

        // Backoff that fits retries until the attempts run out.
        let bounded = ScriptedAgentModel([], fallback: { _ in throw AgentModelError.streamEnded })
        let boundedRun = try await AgentCoreTests.runner(bounded).start(
            AgentCoreTests.task(limits: Self.quickLimits()))
        _ = await AgentCoreTests.collect(boundedRun)
        let second = await boundedRun.outcome.value
        #expect(second.ending == .failed("The model stream ended before the reply finished."))
        #expect(bounded.requests.count == 1 + AgentLimits().maxRetries)
    }

    @Test func cancellationIsNotRetried() async throws {
        let model = ScriptedAgentModel(
            [],
            fallback: { _ in
                try await Task.sleep(for: .seconds(30))
                throw URLError(.timedOut)
            })
        let run = try await AgentCoreTests.runner(model).start(AgentCoreTests.task(limits: Self.quickLimits()))
        try await Task.sleep(for: .milliseconds(50))
        run.cancel()
        #expect(await run.outcome.value.ending == .cancelled)
        #expect(model.requests.count == 1)
    }

    // MARK: Smart Search

    @Test func aFailedRunShowsItsErrorInTheAnswerAndTheFailingStep() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let message = "The provider rejected the request (HTTP 400). Invalid value for input."
        let model = ScriptedAgentModel([
            ScriptedAgentModel.calls([("search", ["query": "budget"])]),
            { _ in
                throw AgentModelError.httpStatus(statusCode: 400, message: "Invalid value for input.", retryAfter: nil)
            },
        ])
        let (_, result) = await collectSmartSearch(
            SmartSearchRuntime.start(
                query: "budget", people: [], environment: SmartSearchTests.environment(fixture, model: model)))
        #expect(model.requests.count == 2)
        #expect(result.answer == .failed(message))
        let failing = try #require(result.progress.steps.last)
        #expect(failing.state == .failed("Couldn’t finish"))
        #expect(failing.error == message)
        #expect(failing.help() == message)
        #expect(failing.accessibilityText.hasSuffix(message))
    }

    @Test func aRetryShowsOnTheTurnRowAndDiscardsTheStreamedAnswer() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let model = ScriptedAgentModel([
            { request in
                // The answer starts streaming, then the connection drops.
                request.onToolCall?("finish")
                try await Task.sleep(for: .milliseconds(150))
                throw URLError(.networkConnectionLost)
            },
            { _ in
                try await Task.sleep(for: .milliseconds(300))
                throw AgentModelError.invalidResponse("Synthetic failure.")
            },
        ])
        var limits = AgentLimits()
        limits.retryDelay = .milliseconds(1)
        let (snapshots, result) = await collectSmartSearch(
            SmartSearchRuntime.start(
                query: "budget", people: [],
                environment: SmartSearchTests.environment(fixture, model: model, limits: limits)))
        #expect(snapshots.contains { $0.writing })
        #expect(
            snapshots.contains { snapshot in
                !snapshot.writing && snapshot.steps.map(\.id) == ["turn.1"] && snapshot.steps[0].detail == "Retrying…"
                    && snapshot.steps[0].state == .running
            })
        // The run's end clears "Retrying…" and shows the final error.
        #expect(result.progress.steps.map(\.id) == ["turn.1"])
        #expect(result.progress.steps[0].detail == nil)
        #expect(result.progress.steps[0].state == .failed("Synthetic failure"))
        #expect(result.answer == .failed("Synthetic failure."))
    }

    /// A retried attempt's streamed answer goes away, so a run that then fails shows its error
    /// in place of an answer the model abandoned.
    @Test func aRetryDropsTheDraftItsFailedAttemptStreamed() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let model = ScriptedAgentModel([
            ScriptedAgentModel.calls([("search", ["query": "budget"])]),
            SmartSearchCommitTests.keep([("p1", "Gives the new date")]),
            { request in
                request.onToolCall?("finish")
                request.onToolArguments?(0, "finish", SmartSearchProgressiveTests.partials(fixture)[2])
                try await Task.sleep(for: .milliseconds(300))
                throw URLError(.networkConnectionLost)
            },
            { _ in throw AgentModelError.invalidResponse("Synthetic failure.") },
        ])
        var limits = AgentLimits()
        limits.retryDelay = .milliseconds(1)
        let (snapshots, result) = await collectSmartSearch(
            SmartSearchRuntime.start(
                query: "budget", people: [],
                environment: SmartSearchTests.environment(fixture, model: model, limits: limits)))
        #expect(snapshots.contains { $0.draft?.points.isEmpty == false })
        #expect(result.answer == .failed("Synthetic failure."))
    }

    /// Every call the turn header counts has its own row, and exact text counts as a search.
    @Test func everyCountedCallHasARowAndExactTextCountsAsASearch() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let model = ScriptedAgentModel([
            ScriptedAgentModel.calls([("search", ["query": "budget"])]),
            ScriptedAgentModel.calls([
                ("grep", ["pattern": "budget"]), ("list", ["path": "meetings"]), ("search", ["query": "review"]),
            ]),
            { _ in throw AgentModelError.invalidResponse("Synthetic failure.") },
        ])
        let (_, result) = await collectSmartSearch(
            SmartSearchRuntime.start(
                query: "budget", people: [], environment: SmartSearchTests.environment(fixture, model: model)))
        let steps = result.progress.expandedSteps
        let header = try #require(steps.first { $0.id == "turn.2" })
        #expect(header.title.contains("listed 1 folder"))
        #expect(steps.contains { $0.turn == 2 && $0.title.hasPrefix("Listing") })
        #expect(result.progress.searches == 3)
    }

    // MARK: Rendering

    /// Saves the failed answer and its step list in both appearances for visual review.
    @MainActor @Test(arguments: ["light", "dark"]) func renderFailedState(appearance: String) throws {
        let message = "The provider had a server error (HTTP 503). The service is temporarily unavailable."
        var progress = SmartSearchProgress()
        progress.phase = .failed
        progress.turns = 2
        progress.steps = [
            SmartSearchStep(id: "turn.1", turn: 1, kind: .turn, title: "Planning searches", state: .done),
            SmartSearchStep(
                id: "1.0.0", turn: 1, kind: .search, title: "“quarterly sample”", state: .done, count: 8),
            SmartSearchStep(
                id: "turn.2", turn: 2, kind: .turn, title: "Reviewing 8 results", state: .failed("Couldn’t finish"),
                error: message),
        ]
        let model = SmartSearchModel()
        model.reset()
        model.finish(
            SmartSearchResult(
                ending: .failed(message), results: [], answer: .failed(message), progress: progress,
                outcome: AgentOutcome(ending: .failed(message))),
            status: "")
        let output = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../tmp/smart-search-robustness").standardizedFileURL
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let dark = appearance == "dark"
        let views: [(String, AnyView, NSSize)] = [
            (
                "answer",
                AnyView(
                    SmartSearchAnswerView(
                        model: model, open: { _ in }, play: { _ in }, navigate: { _ in }, retry: {},
                        searchWithQuickSearch: {})), NSSize(width: 340, height: 360)
            ),
            (
                "steps", AnyView(SmartSearchSteps(model: model, downloadQuickSearchModel: {}).padding()),
                NSSize(width: 520, height: 200)
            ),
        ]
        for (name, view, size) in views {
            let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
            host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            host.frame = NSRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try #require(bitmap.representation(using: .png, properties: [:]))
                .write(to: output.appendingPathComponent("failed-\(name)-\(appearance).png"))
        }
        #expect(model.answer == .failed(message))
    }
}
