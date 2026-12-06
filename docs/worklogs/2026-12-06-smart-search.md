---
title: Smart Search runtime, provider switch and answer panel
date: 2026-12-06
status: implemented
scope: swift-search
---

## Problem

The agent core could run a search sub-task only in the live evaluation harness. The app had no Smart Search runtime, no way to switch search providers from the search field, no progress display for a multi-turn search, and no answer. Text Search could be enabled in Service Providers, but nothing could run it.

## User Intention

- Build the Smart Search runtime on the existing agent core, and Parts 2–4 of [the providers and Smart Search design](../design/2026-12-06-providers-and-smart-search.md): progress steps, the provider switch in the toolbar search field, and the answer panel. The design's Decisions section overrides earlier text.
- **Answer panel:** accepted as proposed:
  - An `.inspector` that opens automatically on windows at least 760 points wide.
  - An answer whenever there are results, without streaming. *Superseded in round 2: the answer streams.*
  - Fixed limits of 5 points, 30 words and 3 citations.
  - A citation opens the meeting and plays. **Copy Answer** is the only export.
- **Stop:** shows the results found so far, without a partial answer. *Superseded in round 2: Stop keeps the answer shown so far, marked incomplete.*
- **Search field symbols:** `bolt` for Quick, `sparkles` for Smart, `text.magnifyingglass` for Text.
- **Switch:** returns to the General default at each launch, keeps the choice while the app runs, and stays in memory only.
- **Agent core and threading:**
  - The core stays in the app module and runs entirely off the main actor.
  - The main actor receives only coalesced, immutable snapshots.
  - Animation uses SwiftUI and Core Animation built-ins, with no per-frame main-thread work.
- **Model API:** OpenAI Chat Completions with any OpenAI-compatible endpoint. Use `reasoning_effort: "none"` for gpt-6 and gpt-5.6 models. The target model is gpt-6-luna. *Extended in round 2: the Responses API first, with fallback.*
- **Tools:** one registry, written so a local MCP server could expose it later; no MCP now.
- **Token policy:** favor input tokens; keep output brief.
- **Agent practices:** bounded loops, cancellation, tool-call and citation validation, a stable cache-friendly prefix, secret redaction, containment, and Data Privacy events per meeting.
- Synthetic data only, in the repository and in API requests.
- Live runs capped at US$2.
- Quick Search behavior stays unchanged.
- Text Search becomes runnable from the switch.
- Do not commit.
- List unclear conventions as questions instead of guessing.

### Round 2

Review fixes (Codex): read selectors must not trap on huge or non-finite numbers; excluded tags must hide meetings from every tool, in one place; Data Privacy must record requests that fail or are cancelled after sending; Stop must work during preparation.

User decisions, quoted where available:

- **Unavailable Smart Search in the switch:** "it should be minimum, something like an (i) icon that hovers to "Requires an LLM provider" is enough".
- **Markdown:** "is the answer rendered using the same markdown component? and did we test the markdown stream rendering performance?"
- **Progressive results and answer:** "as the results list is ready they should be shown as soon as possible, in fact, anything new things that would help user answer should show as soon as possible, if smart search finds some first glance info, show some glance as soon as they appears in answer block and keep digging the details and make sure the final answer is correct." Later: "the answer should stream where it's possible in latest design, just like search results appeared as they are deemed relevant, we want to let the user progressively have better coverage of the answer." Citations show only once complete and checked; Stop keeps what is shown, marked incomplete.
- **Turns:** "for complex queries I prefer more turns if it keeps digging out more info." Limits stay.
- **Token budget:** "smart search limit should include a max tokens, by default give it 100,000. and the agent should be aware of this, just like remaining turns, seconds and tool calls."
- **Parallel and batched search:** "make sure the agent know when to issue parallel search queries … search tool should also support a list of queries that get embeded in a batch and searched in a batch to speed up."
- **Responses API:** "it seems luna only supports response api to support reasoning, so we probably want to use responses api where possible. is it possible for us to support both and detect? fallback to chat completions?"
- **Time:** "each date time we can also add (last friday morning) or something like that, also current time (including day of week, user computer's time zone, and briefly mention to agent to pay attention to time), but again, do not hard code these instructions … we should use the least amount of instructions to help them behave."
- **Evaluation:** no paid evaluation this round; a smoke run under $0.10 on both API paths. A separate evaluation agent tunes behavior and instructions on a real-library clone, so the harness must accept any library and query file, API path, reasoning effort, the Quick Search backend, and an injected clock with a `timeContext` ablation.

## Implemented solution

**Run-scoped evidence (Agent/AgentEvidence.swift, AgentLoop, AgentSearch, AgentReaders).**
- A task with `labelsPassages` gets an `AgentEvidence` table, bound to the run through a `@TaskLocal`.
- Labels `p1, p2, …` are stable within a run: a repeated passage keeps its label.
  - `search` prefixes each passage.
  - Transcript reads prefix each row.
  - Notes and summary reads prefix each section heading.
- Each entry keeps the meeting, file, time range, segment, speaker ID and section. The tool registry is unchanged and stays MCP-friendly; tools outside a labelling run print what they printed before.

**Finish checks and repair (AgentTools, SmartSearchTask).**
- `AgentFinishTool` takes a `check` that returns accepted, possibly normalized arguments. It can throw `AgentFinishRejection` with repaired arguments.
- While turns remain, the rejection goes back to the model. On the last turn the loop accepts the repaired arguments instead of ending without results.
- `SmartSearchTask.check` handles each problem as follows:
  - Drops unknown meeting folders.
  - Trims to 5 points and 3 citations per point.
  - Drops citations that are unknown or point at another meeting.
  - Drops points left without citations, and the answer when no points remain.
  - Appends point meetings that are missing from the items.
  - Counts dropped citations in the repaired arguments.

**Streaming signal (AgentModel).** The streaming decoder announces each tool call's name as soon as it arrives (`AgentModelRequest.onToolCall`). The loop turns this into `.modelCalling(turn:tool:)`, which drives **Writing answer** before the arguments finish streaming.

**Runtime (Agent/SmartSearchRuntime.swift, SmartSearchProgress.swift, SmartSearchTask.swift).**
- `SmartSearchRuntime.start` builds the task:
  - The v2 search instructions plus three answer lines.
  - The date and query, plus the people the query names, with their IDs.
  - The standard tools and finish.
  - Excluded tags merged into every search.
- The run, the reducer and file reads stay off the main actor.
- The `SmartSearchReducer` actor turns events into step rows:
  - Turn rows: **Planning searches** for the first turn, then **Reviewing N results**.
  - One row per search phrasing, showing its constraints.
  - **Exact text** rows for grep, **Reading** rows for reads, and **Writing answer from N passages**.
  - Earlier turns fold into a summary row past 6 rows.
- The reducer publishes at most every 120 ms through a newest-only stream. It publishes immediately at turn starts, at answer streaming and at the end.
- At the end, the reducer marks rows by how the run ended and orders results:
  - Finished runs follow the finish items. Each meeting's passages come nearest its start first, with a title fallback that shows the item's reason.
  - Stopped, failed and limited runs show gathered passages by reciprocal rank fusion.
- The answer resolves titles, times, sections and speakers. Speakers come from saved person associations, with transcript palette color keys.
- `SmartSearchRun.stop()` cancels only the agent, so gathered results remain. `discard()` cancels everything.

**Session and models (Core/LibrarySearch.swift).**
- `SearchProviderSwitch` (`@Observable`, in memory) holds the session choice:
  - `active(listed:default:)` returns the choice while it is available, otherwise the General default.
  - `reconcile` forgets a choice that disappears.
  - `reset` clears it.
- `SmartSearchModel` (`@Observable`) holds the progress, answer phase and step expansion. It applies snapshots with `.snappy` animation, or a short ease under Reduce Motion, and announces turns, the end and **Answer ready** at low priority.
- `LibrarySearchSession` gains `submitSmart`, `stopSmart`, `provider` and `smartFailure`.
  - A generation check ignores stale runs, and a newer search discards the older run.
  - The session finishes with a `smart_search_finished` search log event that has counts only.
- `SearchCompletionSummary` gains stopped wording, and its Smart Search wording now leads with the work done.

**UI.**
- **LibrarySearchField:**
  - A custom cell reserves the trailing edge for a provider symbol button. The symbol changes with an `NSImageView` replace content transition.
  - The native **Search With** menu has checkmarks, disabled items with a subtitle naming the missing setup, and **Search Settings…**.
  - Each provider has its own placeholder.
  - Accessibility: label **Search Provider**, value, help, and custom actions **Search with …**.
  - The field's accent strip shows Smart Search progress.
- **LibrarySearchResultsView / SmartSearchViews:**
  - The status line shows a spinner and **Stop**, then the completion line.
  - The step list collapses into **Show Steps** 0.4 s after a finished run.
  - Failure offers **Try Again** and **Search with Quick Search**. A note offers **Download…** when the Quick Search model is missing.
  - The answer inspector opens automatically at 760 pt and wider. Narrow windows show a one-line summary row.
  - **Show Answer** and **Hide Answer** appear in the toolbar and the View menu.
  - Citation buttons open the meeting and play from the passage. Their context menu offers **Play from …** and **Show in Meetings**.
  - Citations to deleted meetings are disabled. Missing meetings are computed off the main actor.
  - The answer header has **Copy Answer**, which copies Markdown.
- **LibraryView:**
  - Routes **Search With**: Quick Search unchanged, Text Search through the library index with excluded tags, and Smart Search through `resolvedSmartSearch()`.
  - Builds the connection with `AgentConnection.defaultReasoningEffort(model:)`, which returns `none` for gpt-6 and gpt-5.6.
  - Prepares the Quick Search provider for the meaning-search tool. A missing model leaves exact text and reads.
  - Escape stops a running Smart Search.
  - People changes don't rerun Smart Search.

**Docs and experiment.**
- `docs/UI_DESIGN.md` gains a Smart Search section, and the search-results paragraph now describes the switch.
- `experiments/agent-search`:
  - The harness's `"task": "smart"` mode runs `SmartSearchTask` and records the text shown under each cited label.
  - `instructions/v5-answer.md` matches the app's instructions, and a unit test keeps them equal.
  - 28 queries gained `facts`.
  - `judge.py` scores citation support, fact coverage and format limits.
  - `score.py` reads `items`.

### Round 2 implementation

**Review fixes.**
- `AgentSelector.parse` (AgentReaders) checks numbers before converting: NaN, infinite starts and reversed ranges are tool errors; huge values clamp. Time labels and citation times clamp too, and `SmartSearchTask.check` drops an unusable `start`.
- **Exclusions at one boundary.** `AgentLibrary.hidden` (`AgentHiddenPaths.scan`) lists the folders, People files and IDs of meetings with excluded tags. `components()` reports hidden paths as missing and `children()` skips them, so `list`, `read`, `find`, `grep` and the finish check all agree. When tags are excluded, `history/` and `voice-library/` are hidden too, because search logs quote excerpts. Search results are also filtered by path.
- **Data Privacy on failure.** `OpenAIAgentModelClient` reports a receipt through `onUnfinishedTransfer` when a request fails or is cancelled; the loop records its files like a completed request.
- **Stop during preparation.** `stopSmart` without a run ends the search at once as stopped, cancels people resolution and preparation, and advances the generation so a run that finishes preparing discards itself.

**Model API (AgentModel).** One `AgentModelClient`, two paths over an injectable `AgentHTTPTransport`:
- Responses API first: `store: false`, `include: ["reasoning.encrypted_content"]`, reasoning effort from the connection (default `low`, `AgentConnection.responsesReasoningEffort`). Reasoning items return on the assistant message (`AgentMessage.reasoning`, IDs stripped) so turns keep their reasoning without server state, and the prefix stays byte-stable.
- `AgentAPIPreference` (`automatic`, `responses`, `chatCompletions`). Automatic falls back to Chat Completions on 404, 405 or 501, or a 400/422 naming an unknown URL, and `AgentAPIMemory` remembers the choice per endpoint and model for the app session. A 400 about reasoning retries once without reasoning and is remembered. Authentication and other errors never switch APIs.
- Chat Completions keeps its behavior, including `reasoning_effort: "none"` for gpt-6 and gpt-5.6.
- A shared `AgentSSEParser` feeds both decoders; `AgentStreamReporter` reports call names and growing arguments.

**Loop (AgentLoop).**
- `AgentLimitKind.tokens`: the loop stops before a request that would exceed `maxTotalTokens` (last input plus the output cap), with one finish-only turn when a finish tool exists.
- The budget line `[Budget: turn 3 of 6; 20 tool calls, 61 seconds and 72000 tokens left.]` ends the newest message each turn. Earlier messages keep their bytes; the system prompt never carries it.
- `.modelWriting(turn:tool:arguments:)` streams the arguments of tools with `streamsArguments` (finish and glance).
- `AgentTask.time` binds an injected `AgentTimeContext` to the run.

**Batch search.** `SemanticEmbedding.embedQueries` batches queries through the passage batcher when query and passage formats match (they do for the shipped models). `QueryEmbeddingCache` reuses stored vectors, batches the rest and tracks the batch so unload waits for it. `SemanticSearchProvider` adopts `BatchedSearchProvider.searchBatch` (one embedding batch, one index search per vector, logged per request). `AgentSearchBackend.searchBatch` defaults to concurrent single searches; `AgentProviderSearchBackend` and `SmartSearchExcludingBackend` override it.

**Time (AgentEvidence, AgentReaders, SmartSearchTask).** `AgentTimeContext` (now, time zone, style `full`/`absolute`/`none`) is the only clock agent code uses. Task input opens with `Now: 2026-12-06 Sun 14:05 (Australia/Sydney).`; listings and search hits show `2026-12-04 Fri 10:00, last Friday morning`; `after` and `before` filters read dates in that zone. Outside a run, tools show plain UTC dates as before. The app injects `Date()` and the current time zone at the `SmartSearchEnvironment` boundary.

**Instructions (`instructions/v7.md`, `SmartSearchTask.instructions`).** Two additions only: "in queries … Call independent tools together in one turn." and "Mind the current time when the search mentions dates." The glance tool's description carries its own guidance.

**Progressive results and answer (SmartSearchRuntime, SmartSearchProgress, AgentPartialJSON, LibrarySearch, SmartSearchViews).**
- Each finished search republishes provisional results (reciprocal-rank fusion) in the snapshot with a revision; the session shows them at once, and the final ranking replaces them.
- `glance` tool: answer-shaped arguments, checked by `SmartSearchTask.check`; invalid citations are dropped and reported back.
- Streamed glance and finish arguments are parsed once per snapshot by `AgentPartialJSON`, which closes open containers and marks unfinished strings. Text shows as it arrives; a citation shows only when its label is complete and matches a passage from that meeting.
- Answer phases gain `.draft` and `.incomplete(answer, ending)`. Point IDs are positions in the model's list (`positionKey` survives the check), so the final answer replaces the draft in place. A new stream with only a lead keeps the shown points.
- `SmartSearchModel.apply` sends the draft to `answer` and strips draft and results from the stored progress, so the step list and results table don't re-evaluate for each other.
- Answer text uses `SmartSearchMarkdownText`, a non-scrolling `NSTextField` filled by `MarkdownReadingRenderer.render` (the summary renderer); it renders only when its text changes.

**Switch.** An unavailable provider is a disabled item with an `info.circle` after its title and the tooltip "Requires an LLM provider".

**Harness (AgentSearchLiveEvaluation, run.sh, README).** Per-model `api` and `reasoningEffort` (unset follows the app default; `default` leaves the provider's); `AGENT_EVAL_LIBRARY`, `AGENT_EVAL_QUERIES`, `AGENT_EVAL_DIR`; instructions `app`; `backend: "quick"` (the app's Quick Search provider, local model and batch search over the library's own index, `quickModel`, `indexDirectory`); `timeContext` and `timeZone`, with the clock from the query file's `today`. Records add `firstResultSeconds`, `firstGlanceSeconds` and `firstAnswerTextSeconds`, and each model, API and effort writes to its own folder.

**Docs.** Design Parts 3 and 4 (progressive answer and results, budget, batch search, time, lifecycle), `UI_DESIGN.md` Smart Search, and the experiment README.

### Round 3 fixes (follow-up review)

- **Selector bounds (AgentReaders).** Both `lines`/`bytes` bounds clamp into `0...Int.max/2` before conversion; `start: -1e100, end: -1e99` reads as an empty range instead of trapping.
- **Provider data (AgentLibrary).** `providers/` is unavailable to agents in every tool, with or without excluded tags. Search logs there carry result excerpts of any meeting, and no agent task needs provider data. The path reads as missing, like other hidden paths.
- **Token budget (AgentLoop).** The next request is estimated as the last reported input plus the conversation appended since (tool results included, 3 bytes per token). A turn runs only when it fits; an ordinary turn also needs room for a finish turn of the same estimated size, otherwise the turn offers only finish. A reply without usage counts its request and reply by size, at least a quarter of the output cap.
- **Cut-off streams (AgentModel).** A Responses stream counts only after `response.completed` or `response.incomplete`; a Chat Completions stream only after `[DONE]` or a finish reason. A stream that ends earlier throws "The model stream ended before the reply finished.", so partial tool calls never run.

### Round 4: library-wide grep

- **Problem (from the real-library evaluation).** All 10 time-limit endings were a single library-wide `grep` that didn't return within 90 seconds. The old tool redacted every whole file (one regular expression pass per secret pattern) and then ran a case-insensitive Foundation `range(of:)` per line per alternative, after a whole-file pre-check.
- **Implemented.** `AgentGrepMatcher` (new): literal patterns fold case once per file and find hits with `memmem`, one hit per line; regular expressions compile once and run over the whole file with progress callbacks. `AgentGrepTool` matches the stored text (`AgentLibrary.unredactedText`), redacts only the lines it shows, and drops a line whose match disappears after redaction, so grep can't probe secret values. `settings.json` is still searched in its structurally redacted form. Each call stops after `timeLimit` (20 seconds) or on cancellation and reports the files searched.
- **Measured.** On 8.4 MB of synthetic CJK transcripts (40 meetings), the old algorithm compiled with `-O` in an ignored scratch program took 2.2–3.1 seconds per call (0.45 seconds of it redaction). The new tool in a debug test build takes 0.36 seconds for a three-way literal, 0.14 seconds for no match and 0.02 seconds for a regular expression stopped at 50 lines. The real library's 90-second calls were not reproduced at that scale.

### Round 5: bounded reads and passages

- **User intention.** "We should give it a piece and it can seek forward and backward with arbitrary letters (auto detect edge of course, don't cut transcripts in between)… transcript → summary is already done once, transcript is not meant to be read by LLM as a whole over and over again." Also: "the read result should make read position clear to help agent decide read more front/back or not." The token budget stays at 100,000.
- **Implemented.** `AgentSelector.around(AgentAnchor, before:after:)` with line, time, label and text anchors; `AgentPiece` picks whole units around an anchor, always moving at least one unit, and prefers paragraph edges for text. Reads default to 3,000 characters, cap at 12,000 per file and 36,000 per call; `lines` and `time` ranges share the cap. Headers state the position (rows, times and total length, rows or lines before and after) and give `Earlier`/`Later` selectors. A label resolves through the evidence table (`AgentEvidenceEntry.anchor`); notes and summary passages record the start of their shown excerpt so a read can find it.
- **Search.** At most 500 characters per passage; notes and summary passages show the window with the most query words (CJK words as character pairs); a passage already shown in the run is named without text; the default is 10 passages per query. The payload keeps full passages, so Quick Search and provisional results are unchanged.
- **Measured.** A default read of a synthetic 2,000-row transcript returns 3,110 characters, down from 60,112. A 23,457-character summary passage shows 501 characters around the best match.
- **Reasoning.** Trimming at the agent layer leaves the index and Quick Search unchanged. Line numbers are the shared position: grep reports them, transcript rows keep their file line, and continuations use them, so seeking can't skip or repeat rows.

### Round 6: evaluation follow-ups

- **Grep output bound.** Up to 1,000 lines of 400 characters could fill the token budget in two turns. Grep output now shares the read tool's per-call cap (36,000 characters); past it, grep stops and says how many matches in which file and from which line were left out, and how to narrow or continue.
- **Week phrases.** `AgentTimeContext.firstWeekday` (default: the system setting; the evaluation harness accepts `firstWeekday`) sets the calendar used for relative phrases. On a Sunday with Monday-start weeks, the Wednesday four days earlier reads "Wednesday afternoon"; with Sunday-start weeks it reads "last Wednesday afternoon".
- **Plain-text answers.** When the model replies with text and no tool call while finish is offered and turns remain, the loop asks once: "Call finish with your answer." A second plain reply ends the run as `.answered`; Smart Search shows that text as the answer's lead, marked incomplete ("Smart Search couldn't finish the answer."), with the gathered results.

### Round 7: final review fixes

- **Time selector bounds.** Both time bounds clamp into 0 to 1e9 seconds at parse time (an infinite end still means the end), and `AgentText.time` clamps before converting, so `{"time":{"start":-1e100,"end":-1e99}}` can't crash the tool summary or any later formatting.
- **App files at the library root.** Agents now see only library content at the top level: `AGENTS.md`, `meetings/`, `people/` and `tags/` (`AgentLibrary.contentNames`). The task journal, settings, search logs, history, voice examples and models are hidden in every tool, whether or not tags are excluded. This replaces the round 3 `providers/` rule and the excluded-tag `history`/`voice-library` rule with one allowlist. Secret redaction stays for content files.
- **Oversized transcript rows.** A row longer than a default piece (3,000 characters) is read in parts at fixed character offsets, each marked "(characters a-b of n)". Continuations carry an `offset`, so caps hold and seeking stays gap-free inside a 200,000-character row.
- **Phrases across parts (follow-up).** An `around` text anchor is found in the whole row text (and speaker name), then mapped to the part holding the phrase's first character, so a phrase crossing a 3,000-character part boundary still resolves.

## Reasoning

- **Labels in tool output, with a task-local table.** The model cites what it saw by short label. Validation stays exact (label → meeting) without asking the model to copy long IDs. The tools stay generic: they label only when the run asks, so the registry and its descriptions remain one stable, cacheable prefix.
- **Repair on the last turn.** Rejecting an answer with no turns left would discard good items over one bad citation. Earlier turns still get the error, because a corrected answer is better than a trimmed one.
- **Reducer actor with newest-only buffering.** Event bursts, such as parallel searches, never queue main-actor work. Each publication is one immutable value applied in one animation transaction. Turn starts and the end publish at once, so the visible state never lags at transitions.
- **Stop cancels only the agent.** The design says Stop shows results so far. Gathered passages are already in the reducer, so the runtime finishes the result without an answer.
- **Observable models separate from the session.** Smart Search progress changes often. `@Observable` limits invalidation to the views that read each property. The existing `ObservableObject` session publishes only coarse changes.
- **AppKit symbol button in the native field.** SwiftUI's `.searchable` can't host a trailing control. The native field already owns loading. A cell-reserved rect keeps text and the clear button clear of the symbol.
- **Glance tool plus streaming (round 2).** Streaming alone starts only at the final turn; a cheap glance call lets the agent show what early passages say while it keeps searching, and both reuse the same check. A separate answer turn was rejected: it adds a full turn of latency.
- **Partial JSON parsed in the reducer, once per snapshot.** Parsing each delta would repeat work dozens of times per second; the reducer already coalesces to 120 ms, so the parse cost follows the publish rate.
- **Budget line on the newest message.** Putting it in the system prompt would break the cached prefix every turn; appending keeps every earlier byte stable.
- **Responses API with remembered fallback.** gpt-6 allows tools with reasoning only on the Responses API. Statelessness (`store: false` with encrypted reasoning) keeps the privacy model and caching unchanged. The fallback is learned per session; persisting it on the connection would save one failed request per launch on Chat-only endpoints and could be added with the providers work.
- **Injected clock.** Reproducible evaluation and the `timeContext` ablation need the agent to read time only from its context.
- **Markdown in a text field.** The summary renderer keeps typography identical to summaries; a non-scrolling field per text block keeps citation chips as SwiftUI buttons. The full `NativeMarkdownReadingView` is a scrolling document view and can't interleave chips.
- **Rejected:** answer streaming in round 1 (superseded), a new full-text tool for Smart Search (grep already finds exact text), and persisting the switch (explicit decision).

## Technical debt

- **Session-only API detection.** `AgentAPIMemory` forgets the fallback at quit, so a Chat-only endpoint costs one failed request per launch. Accepted because the connection schema belongs to the providers work this round. Remediation: store the detected API on the connection.
- **Endpoint heuristics.** Telling a missing Responses API from a rejected request relies on status codes and a few error phrases. A compatible server with unusual errors falls back late (as a tool rejection) or not at all. Remediation: widen the phrases from field reports, or let the connection pin the API.
- **Temporary Quick Search provider lookup.** Smart Search's meaning search uses `store.selectedSearchProvider`, which the settings work now defines as the single Quick Search provider. If the settings work renames this, LibraryView needs a one-line change. No other debt was added.
- **Passage read positions (round 5).** A notes or summary passage records the first 24 characters of its shown excerpt, and a label read searches for them in the file. The index's passage text can differ from the stored Markdown (formatting), so such a read may start at the top of the file. Accepted to keep the index unchanged. Remediation: store passage character offsets in the index and carry them in search results.
- Rounds 3 and 4 added no debt.

## Notes

### Validation

- **Format:** `swift-format lint --strict` is clean on every file this task changed. `make lint-macos` still reports errors in files owned by parallel work: `ZZDebugTmp.swift`, `ZZConnectionsRenderTmp.swift`, `SmartSearchProviderView.swift`, `ConnectionPanel.swift`, `ProviderPane.swift` and several provider tests.
- **Unit tests:** 85 tests in 8 suites pass: `SmartSearchTests`, `AgentCoreTests`, `AgentLibraryToolTests`, `AgentGuideTests`, `SearchPipelineTests` and related suites. The new `SmartSearchTests` cover:
  - Citation validation and repair: unknown and foreign labels, limits, point meetings joining the items, and last-turn acceptance.
  - Passage labels: stable within a run, and absent outside labelling runs.
  - The runtime: finished with a cited answer and speakers, the Writing answer row and a rejected answer, Stop with results so far, failures before and after searches, the time limit, the missing Quick Search model, and turn folding.
  - Reducer coalescing: 81 events become at most 4 snapshots.
  - Session behavior: a newer search discards the older run, stopped status wording, and setup failure.
  - Switch persistence: the default until chosen, fallback while unavailable, reconcile, and reset at launch.
  - Reasoning effort per model, early tool names from the stream decoder, and the evaluation prompt matching the app.
- **Full suite:** `make test-macos` ran 2019 tests in 313 suites; 2018 passed. The one failure, `LiveSourcePlaceholderRecoveryTests.discardsRecoveryAfterRelevantChanges(generation)`, is unrelated to search and passed in two isolated reruns.
- **Release build:** the final `make build-macos` succeeded with no Swift warnings. Only the existing linker search-path notices remain. The earlier build's one warning came from my code (a non-`@Sendable` closure in `AgentFinishTool`) and is fixed.
- **Renders:** offscreen, synthetic data, in `tmp/smart-search/renders/` (ignored):
  - Before: `before-*`.
  - After: `after-*`, covering the field for each provider, steps running, stopped, failed and expanded, answer finished (light and dark), writing, and the narrow summary row.
  - They match the mockups in `tmp/agent-core/design/` and `tmp/agent-core/design/answer/`.
  - The `.inspector` column draws as a placeholder in offscreen `cacheDisplay`, so the answer panel was rendered separately (`after-panel-*`). Inspector placement, toolbar and View menu commands, menu presentation and live animation remain for an interactive check.
- **Deliberate differences from the mockups:**
  - **Stop** sits beside the spinner, as decided after the mockups.
  - Model turn rows have no “Searching…” label, because a model turn isn't a search.

### Round 2 validation

- **Format:** `swift-format lint --strict` is clean on every file this round changed.
- **Unit tests:** 85 tests in 8 suites pass (`SmartSearchTests`, `SmartSearchProgressiveTests`, `AgentResponsesTests`, `AgentCoreTests`, `AgentModelClientTests`, `AgentLibraryToolTests`, `AgentSearchLiveEvaluation` without a config). New coverage: selectors with NaN, infinity and 1e100; exclusions across list, read, find, grep, search and the finish check; failed and cancelled requests recorded for Data Privacy; Stop during preparation; the budget line and the token limit; batched search; the Responses request shape, stream decoding, argument streaming, fallback and memory, reasoning retry, forced Chat Completions and failed events; partial JSON; dates and time styles; the streamed draft with only complete checked citations; glance; Stop keeping the draft; results before the answer.
- **Streamed Markdown render cost** (`streamedAnswerRenderCost`, debug build, offscreen `NSHostingView` 340×720): 25 snapshots for a lead and five points growing at 4 words per 120 ms snapshot (3 s). Per snapshot: mean 4.55 ms, median 2.77 ms, max 45.5 ms (the first, which builds the view); total 113.6 ms of main-thread time across the stream. Each snapshot includes apply, layout and drawing.
- **Release build:** `make build-macos` succeeded with no Swift warnings.
- **Renders:** offscreen, synthetic data, `tmp/smart-search/renders/round2-answer-{draft,incomplete,final}{,-dark}.png` (ignored): the draft with a complete point, a growing point without chips and the "Still searching" note; the stopped answer with its note; the final answer. Markdown (bold, inline code) renders like summaries in both appearances. Not rendered: the menu item's info symbol and tooltip (menus don't draw offscreen), and live animation.
- **Not run this round:** the full suite, and the paid evaluation (moved to the evaluation agent).
- **Smoke run** (synthetic library, queries v1 and p1, gpt-6-luna, app instructions; about $0.01): all three variants finished with the right meeting first (MRR 1.00) and a cited answer.

  | Variant | Seconds (v1, p1) | First result (s) | First answer text (s) | Output tokens |
  | --- | --- | --- | --- | --- |
  | Responses, effort low | 12.6, 11.3 | 6.8, 6.5 | 10.6, 10.4 | 468, 504 |
  | Chat Completions (reasoning off) | 13.5, 10.2 | 5.8, 4.5 | 12.7, 9.5 | 710, 709 |
  | Automatic, provider default effort | 27.8, 26.5 | 22.2, 20.6 | 25.6, 25.5 | 736, 892 |

  The automatic row ran before the harness defaulted to the app's `low` effort, so it used the provider's default effort; it shows that effort, not the API, drives latency. No run called glance; whether and when the model should is for the evaluation. One Responses run sent finish twice in one turn and was asked to repair "Cite at most 3 passages per point."

### Live evaluation

See `experiments/agent-search/RESULTS.md`, section Answer faithfulness. gpt-6-luna with the app's v5 instructions, over two runs:
- MRR 0.99–1.00, at $0.0009–0.0010 per query.
- No unsupported answer points; 71% fully supported and 29% partly supported.
- 90% of labelled facts covered.
- All no-answer queries empty.

A stricter attribution variant (v6) was within noise, so the app keeps v5. Spend was $0.55 of the $2 budget. The key was loaded into process environments only.

### Interactive checks for the user

1. Choose Smart Search from the field's symbol and search.
2. Watch the steps, then stop one search with Escape.
3. Narrow the window below 760 pt and check the summary row.
4. Click a citation and check that playback starts at the passage.
5. Use View > Hide Answer.
6. Quit and relaunch to check that the switch returns to the General default.

## Time spent

All times are local (AWST) on 2026-12-06. Round boundaries and foreground command durations are measured from agent transcript timestamps. A foreground duration includes any wait for another agent's build. Background commands show only when they started; their end times weren't recorded, so their durations are marked "est." Phase splits inside a round are estimates.

### Round 1: 19:18 to 21:15 (1 h 57 min)

| Phase | Wall clock | Work |
| --- | --- | --- |
| Planning | 19:18–19:30 (est.) | Brief, design doc, existing agent core and search providers |
| Coding | 19:30–20:45 (est., interleaved with runs) | Smart Search runtime, task, views, switch, harness |
| Reviewing | 19:45–21:05 (est., interleaved) | Tests, renders, release build, smoke evaluation |
| Cleanup | 21:05–21:15 (est.) | Lint, worklog, handback |

| Run | Duration |
| --- | --- |
| Baseline renders | 1 min 46 s |
| Targeted tests, 6 runs | 2 min 0 s, 31 s, 10 s, 1 min 23 s, 1 min 46 s, 1 min 1 s |
| Release build (`make build-macos`) | over 3 min (background, est.) |
| Targeted tests with renders, 3 runs | 1 min 32 s, 2 min 34 s, 59 s |
| Render test (background) | over 3 min (est.) |
| Smoke evaluation (`run.sh`) | 3 s failed start, then over 3 min (background, est.) |
| `make lint-macos` | 11 s |

### Round 2: 21:40 to 22:47 (1 h 7 min)

| Phase | Wall clock | Work |
| --- | --- | --- |
| Planning | 21:40–21:48 (est.) | Round 2 brief and user decisions |
| Coding | 21:48–22:20 (est., interleaved with runs) | Responses API, streaming draft, provisional results, batch search, time context, harness options |
| Reviewing | 21:48–22:45 (est., interleaved) | Tests, debug build, smoke evaluation, renders, release build |
| Cleanup | 22:28–22:47 (est.) | Format, lint, docs, worklog, handback |

| Run | Duration |
| --- | --- |
| Targeted tests, 2 runs | 1 min 50 s, 2 min 14 s |
| Token-budget tests, 2 runs (background) | 1 min 44 s, then over 2 min 22 s (est.) |
| `swift build`, 2 runs | 1 min 2 s, then over 3 min (background, est.) |
| Targeted tests (85 tests) | 1 min 57 s |
| Smoke evaluation (`run.sh`, about $0.01) | over 3 min (background, est.) |
| swift-format lint | 2 s |
| Renders | 2 min 53 s, then over 3 min (background, est.) |
| Release build (`make build-macos`) | over 3 min (background, est.) |

### Rounds 3 to 5: 23:09 to about 01:20 (Dec 7)

| Phase | Wall clock | Work |
| --- | --- | --- |
| Planning | 23:09–23:12, then about 10 minutes each for rounds 4 and 5 (est.) | Review findings, evaluation notes, read and search paths |
| Coding | 23:12–23:20 (round 3); about 23:40–00:55 (rounds 4 and 5, est.) | Fixes, grep matcher, bounded reads, passage excerpts, tests |
| Reviewing | interleaved | Tests, baseline, release build |
| Cleanup | about 00:55–01:20 (est.) | Format, design doc, worklog |

| Run | Duration |
| --- | --- |
| Targeted tests, 4 attempts that never ran | Two waited forever on a `pgrep -f` pattern that matched the waiting shell itself; one was stopped to fold in rounds 4 and 5; one failed to build on another agent's temporary test file |
| Targeted tests, first complete run (95 tests, 3 failures in new tests) | about 2 min (est.) |
| Grep baseline, scratch program (`swiftc -O`), 2 runs | about 30 s each (est.) |
| Targeted tests, 95 tests passed | 2 min 2 s |
| swift-format format and lint | under 10 s each (est.) |
| Release build (`make build-macos`), after waiting for other builds | 6 min 50 s; passed. No warnings in Smart Search files; 2 Swift warnings in another agent's `meetingLoadQueue` code and linker search-path warnings |

### Round 6: 02:00 to 02:15 (Dec 7)

| Phase | Wall clock | Work |
| --- | --- | --- |
| Planning | 02:00–02:03 | Grep output path, time context, loop text replies, runtime ending |
| Coding | 02:03–02:10 | Grep character cap, `firstWeekday`, ask-once for finish, plain answer shown incomplete, tests |
| Reviewing | 02:10–02:14 | Targeted tests, release build |
| Cleanup | 02:14–02:15 | Worklog |

| Run | Duration |
| --- | --- |
| Targeted tests, 98 tests passed | 22 s after waiting for other builds |
| Release build (`make build-macos`) | 7 min 7 s; passed, no Swift warnings |


### Round 7: 03:09 to 03:24 (Dec 7)

| Phase | Wall clock | Work |
| --- | --- | --- |
| Planning | 03:09–03:11 | Review findings, library layout, transcript windowing |
| Coding | 03:11–03:17 | Time clamping, root allowlist, row parts with offsets, tests |
| Reviewing | 03:17–03:23 | Targeted tests, release build |
| Cleanup | 03:23–03:24 | Worklog |

| Run | Duration |
| --- | --- |
| Targeted tests, 108 tests passed | 1 min 46 s |
| Release build (`make build-macos`) | 4 min 16 s; passed, no Swift warnings |

### Round 7 follow-up: 03:26 to 03:45 (Dec 7)

| Run | Duration |
| --- | --- |
| Targeted tests, 3 runs (first two failed on the test's own expected text at the part edge) | 1 min 41 s, 2 min 14 s, 23 s; final run 108 passed |
| Release build (`make build-macos`) | 4 min 15 s; passed, no Swift warnings |
