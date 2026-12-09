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
  - Fixed limits of 5 points, 30 words and 3 citations. *Superseded in round 17: no point limit or word guideline; 3 citations stay.*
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

### Round 17

- **Complete answers:** Claude, reading one meeting directly, listed 8 open issues, while Smart Search answered with 2 points on both gpt-6-luna and gpt-6-sol. On the point limit: "no fixed cap, are there other caps in the smart search agent? besides the ones in settings".
- **Run details:** "steps should show some details, like model used, input/output tokens" and "if there is cost in response, show them as well".
- **Ruled out or missed:** the user wasn't sure whether earlier meetings on the topic were ruled out because the search said "现在" (now) or weren't found.
- **Instructions:** "try to not hard code cases, use general rules that comes from the essence of better usability and communication."
- **Evaluation:** up to $5 on the private library copy; "for evaluation please use codex with sol 5.6, instead of calling api" (applied to the judge; the agent under test calls the provider API).
- **Design:** asked to reflect on a guide to unmotivated UI elements (context leakage, filler copy, telemetry badges, tooltips that repeat their row).
- **Handoff:** after building and testing, a Codex review with gpt-6-astra at high effort, then `make install-macos`.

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
  - ~~The field's accent strip shows Smart Search progress.~~ Superseded 2026-12-08: the strip shows only Quick Search model loading; Smart Search progress lives in its steps (user decision).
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

### Round 9: kept passages, limits and context

- **User intention.**
  - Commit step: "right now I can see many of the search results were removed later, if we use commit results, they appear in search results list slightly later, but much more accurate."
  - Steps: "some turns have 0 results, what are they doing? btw for search turns I should see their search queries when expanding that show steps." Excerpts must not start mid-word.
  - Citation chips: "hover effect, also when hovering, native tooltip should show the meeting extracted title (from summary)".
  - Limits: "what limit was reached? please relax it if it wasn't the context, I primarily care about only context and time limit, the other limits can go higher, just acting as a safe net." Then: "the context calculate is wrong, we should correct it. 100,000 is pretty enormous, we should check our context usage at each step, don't waste tokens."
  - Settings: "these can't be easily set to an arbitrary value, is it intentional? if yes keep it, if not, follow best practices."
  - Deeper research without case-by-case rules (a topic renamed partway through its meetings): fix the limits first; one general line goes into an evaluation-only instruction file.
- **Commit and staging** (`Agent/AgentCommit.swift`, `AgentEvidence`, `AgentLoop`, `AgentTools`, search and read tools). `commit` keeps labelled passages with a reason, all or nothing; unknown or reasonless labels are errors; repeats are idempotent. *Superseded in round 10: compacted labels were errors too.* Search and read results carry labelled segments. Passages stay in full for one more turn; then the loop replaces those not kept with `[p2, p3 not kept; commit or read a label to restore]` (round 10 wording). Reading a label, or a search returning it, shows the text again. Only Smart Search sets `stagesPassages`.
- **Results and citations** (`SmartSearchRuntime`, `SmartSearchTask.check`, `LibrarySearchResultsView`). The list shows kept passages in commit order with the reason above the excerpt; raw hits never show. Finish items reorder them and drop meetings the answer left out. Stop and limits keep them; a run that kept nothing falls back to the passages it found. Citations must be kept (check, last-turn repair and streamed drafts). The app stays on v7 instructions; the commit tool description carries the rule.
- **Steps** (`SmartSearchProgress`). `steps` now keeps every row; `visibleSteps` folds earlier turns while running, and `expandedSteps` (Show Steps) retitles each finished turn with what it did, such as "Turn 2 · read 3 passages · kept 2", followed by one row per call. Reads name the meeting and the time, rows, section or label target; exact text names its scope; commits name the meetings kept from. Turn rows show the context of their request ("8.2k tokens", matching the budget wording).
- **Excerpts.** Windows start and end at word boundaries, and index text that starts mid-word skips to the next word. Results show the same excerpt the agent saw, chosen for the query that found the passage.
- **Citation chips.** Chips use the app-wide `ActionButtonStyle(cornerRadius: 12, overContent: true)`, which draws hover and press feedback over the chip's own fill and handles Increase Contrast; Copy Answer uses `ActionHover(cornerRadius: 4)`. *Superseded: a local `SmartSearchChipHover` modifier, removed once the shared style landed.* Help and VoiceOver lead with the title extracted from the meeting's summary, then the action: "Budget review moves to Friday — Play from 01:05, Alex Sample speaking"; the meeting title is the fallback.
- **Limits** (`AgentLoop`, `ServiceProviders.SmartSearchLimits`, `SmartSearchProviderView`). The token limit is now a per-request context limit, never summed: the last reported input plus appended text (compaction lowers the estimate, counted at 4 bytes per token so it still errs high) plus the output cap. A turn whose context leaves less than a quarter of the limit, or that starts with under 15 seconds left, offers only finish. Defaults: 24 turns (up to 50) and 128 tool calls (up to 256). Endings name the limit ("Context limit reached"). The budget line states context used and the limit, seconds left, then the safety limits. `list` shares the 36,000-character cap with a cursor and a hint to narrow.
- **Context profile.** `AgentOutcome.contexts` records each request's reported input, cached and output tokens and bytes per part; the trace gets one `context` line per turn.
- **Settings.** Each limit is a right-aligned number field of one width, a fixed unit column (blank for Turns and Tool Calls) and a stepper, so fields, units and steppers line up (`SmartSearchLimitField`); typed values clamp into the range on commit, and the help states the range. **Max Tokens** is now **Context Limit**, listed first with Time Limit; Turns and Tool Calls follow as safety limits.
- **Instructions.** `experiments/agent-search/instructions/v10.md` is v7 plus one line: "Treat names, renames, and related terms you find while reading as leads, and search for them too." Only the evaluation uses it.
- **Stored settings.** No migration: `smartSearchLimits` keeps its fields and names; a library without saved limits gets the new defaults, and saved custom limits keep their values (Restore Defaults applies the new ones).

### Round 10: commit restores compacted passages

- **Problem (Phase 3 real-library evaluation).** In 27–33 of 105 searches the model committed passages already reduced to labels, got "Not in the current results", and reread them. Those searches took 13.9 turns against 5.6 and 41 s against 15 s (medians), and the first kept passage, the first result shown, arrived at 13 s median against 2.4 s before staging.
- **Implemented.** `commit` accepts any label the run has shown, compacted or not; unknown labels still fail the whole call. When the loop compacts a result it stores each dropped passage's shown text in `AgentEvidence`; committing such a label returns that text after "Kept p2." and makes the passage visible again, so the model can cite it without a read. Results and citations use the run's passage store as before, so the kept passage shows its original source, time and excerpt with the reason. The tombstone now reads `[p2, p3 not kept; commit or read a label to restore]`, and the tool description says that committing a label restores it. The results list still shows only kept passages.
- **Validation.** Targeted tests: 121 passed (32 s), including `committingACompactedLabelKeepsItsTextSourceAndReasonWithoutARead` (original source, time, excerpt and reason; no error; the answer cites it) and the updated all-or-nothing unit test (unknown labels still fail). `swift-format lint --strict` clean. Release build (`make build-macos`): passed in 7 min 25 s including waits for other agents' builds, no Swift warnings. The turn and time effect needs the evaluation rerun on the clone.
- **Reasoning.** The error taught the model nothing it could use except a reread, which cost a full turn per passage; the store already holds everything needed. Returning the text keeps the model's view consistent with what it keeps.

### Round 11: Codex review fixes

Codex (`tmp/integration-review/codex-r9.md`) reported four issues, each with a synthetic probe. All four were valid on reading the code; each now has a regression test.

- **Excerpts dropped a real first word (P2).** A rule treated any untimed passage starting with a lowercase letter as cut mid-word, so "not approved for launch" became "…approved for launch". The excerpt now moves its start only when the cut provably splits a word (a letter on both sides of a start past the passage start). Test: `excerptsKeepAPassageThatStartsAtARealWord`. Tradeoff: index text that itself begins mid-word, such as "ency [90:44]. Flight tracking…", now keeps that fragment, because the source can't prove it was cut; `excerptsStartAndEndAtWords` was updated to expect it. A stray fragment is cosmetic, while a dropped "not" reverses meaning.
- **A mention blocked restoring a passage (P2).** `compactStaged` treated `p1 (text shown before)` as the text still being visible, so it dropped the original without marking it compacted; committing then returned only "Kept p1.". Segments now carry `full` (false for mentions and label-read markers); only full segments keep a passage visible. The loop records each passage's last full text in `AgentEvidence.remember` when a result shows it, independent of later compaction. Test: `aPassageMentionedAgainIsStillRestoredWhenKept` (shown, mentioned, then kept: the commit result carries the text).
- **Several large results could skip finish (P2).** The quarter-context reservation checked the request before a turn, not what the turn's tools returned. Results are now fitted in call order to the remaining context minus the finish room (output cap plus 300 tokens), cut at whole segments or lines with "[Cut to fit the context limit: N characters left out. Narrow the request: …]". Test: `aTurnsCombinedResultsLeaveRoomForFinish` (20,000-token limit, two 36,000-character results: the next turn offers only finish and the run finishes).
- **Folded steps passed the row cap (P3).** Folding kept one summary per turn. The earliest summaries now combine ("Turns 1–19 · …") until the view fits six rows; `expandedSteps` is unchanged. Test: `longRunsFoldWithinTheRowCap` (24 turns).
- **Validation.** Targeted tests: 125 passed (the first run didn't compile because one test still used the removed `compact(_:texts:)`; the second had two expectation fixes in tests: the "ency" case above and a request index). `swift-format lint --strict` clean. Release build (`make build-macos`): passed in 4 min 27 s, no Swift warnings.

### Round 12: one owner for passage text

Codex follow-up (`tmp/integration-review/codex-r11-followup.md`) found three P2 issues and one P3 in the round 11 staging and fitting. The P2 issues had one cause: text and visibility were inferred from where a result showed a passage, and restaging happened inside tools before fitting.

- **Ownership.** `AgentEvidence.record` stores each passage's text when a tool creates the label: search hits, transcript rows, notes and summary sections. Commit returns the stored text for any kept label the conversation doesn't hold. Visibility is set only by the loop (`setVisible`), from the retained results: labels shown in full in results not yet compacted, plus kept labels whose text stayed in compacted results. The loop updates it after fitting each turn's results and after compaction.
- **Removed.** `compact`, `compactedPassage`, `restage`, `remember`, the per-label "shown text", the empty label marker a read around a label added, and `compacted`'s `dropped` list. Tools no longer restage.
- **Order in a turn.** Tools run, results are fitted to the remaining context minus the finish room, then the loop stages them and updates visibility. A restored passage that fitting cut stays not visible, so the next commit restores it.
- **Cut notes.** Fitting is strict: each result gets the room left minus a short note's room for every later call. The first cut result says how to narrow; later ones read "[Cut to fit the context limit.]", or are empty when even that doesn't fit.
- **Wide turns (P3).** After folding and combining, a current turn that still passes six rows shows its first calls and one "+N more" row (`Kind.more`, ellipsis symbol). Show Steps lists every row.
- **Tests.** `aTurnsCombinedResultsLeaveRoomForFinish` runs with 2 and 16 results of 36,000 characters at a 20,000-token limit: the run finishes on a finish-only turn with one detailed note. `aPassageReadAroundAndKeptKeepsItsOwnText`: search, compaction, read around p1, commit p1 (its text returns), compaction, finish citing p1 with its text still in context. `aKeptPassageCutToFitShowsAgainWhenKeptAgain`: a large result and a commit in one turn; the restored text is cut, so p1 is kept, not visible, and its text stays in evidence. `aWideCurrentTurnStaysWithinTheRowCap`: two turns of history and an eight-query turn show six rows, ending "+5 more".
- **Validation.** Targeted tests: 128 passed. `swift-format lint --strict` clean. Release build (`make build-macos`): passed in 4 min 13 s, no Swift warnings.

### Round 13: final review fixes

Codex (`tmp/integration-review/codex-r12-followup.md`) confirmed the round 12 fixes for the earlier findings 1, 3 and 4 and reported three P2 issues. All three were valid.

- **Kept text cut before a finish-only turn.** Commit results now have `fitsFirst`, and the loop fits them before the turn's other results; tool messages keep call order. The strict note bound is unchanged. `aKeptPassageSurvivesAFullContext` (renamed from `aKeptPassageCutToFitShowsAgainWhenKeptAgain`) checks a 60,000-character result and a commit in one turn at a 20,000-token limit: the large result is cut, and the finish-only turn has p1's restored text, with p1 visible. Limit: this generic test checks that the text is in context; it doesn't run Smart Search's citation check.
- **Parts sharing a label.** `record(_:text:offset:)` stores each part at its offset: a transcript part's character offset, or a Markdown segment's file line. `text(_:)` joins all parts in order. Test `aRowReadInPartsKeepsEveryPartUnderItsLabel` reads the last part, then the first, and gets both in row order.
- **Duplicate passages across one turn's searches.** Before fitting, `namingRepeats` changes a labelled passage already shown in full earlier in the turn into a mention: its first line plus "(text shown before)", or its label when the text is one line. Results are checked in fitting order, so a passage restored by a commit keeps its text and a later search names it. Test `overlappingSearchesInOneTurnShowEachPassageOnce`.
- **Validation.** Targeted tests: 129 passed. The first run failed in the new row test, which read the wrong part. `swift-format lint --strict` clean. Release build (`make build-macos`): passed in 4 min 27 s, no Swift warnings.

### Round 14: passage parts

Codex (`tmp/integration-review/codex-r13-followup.md`) found two P2 issues with one cause: several parts of a passage share a label, while dedupe, visibility and storage keyed by label alone. Two reads of different parts of one row in a turn named the second as "text shown before". A longer Markdown reread from the same line was dropped in favour of the shorter first one.

- **Implemented.** `AgentTextSegment.range` gives the part: characters of a transcript row part, lines of a Markdown section, or `wholePassage` for search hits and whole rows. `AgentEvidence` stores `AgentPassagePart`s per label. A part inside a recorded one adds nothing; a longer part replaces the parts it contains. Partly overlapping parts are both kept, since fixed row parts and Markdown pieces don't produce them in practice. Visibility is a set of ranges per label. `namingRepeats` replaces only covered parts, and commit restores `unseenParts`. The per-offset dictionary is gone.
- **Tests.** Two new tests. `partsOfOneRowReadInOneTurnKeepTheirTextAndKeepingRestoresTheUnseenOne`: two parts of one row read in one turn both keep their text; after part 0 is read again, commit restores only part 3000. `aLongerRereadOfASectionIsWhatKeepingItRestores`: reads with after 1500 and 6000 from the same line, and commit returns the longer text once.
- **Validation.** Targeted tests: 131 passed on the first run. `swift-format lint --strict` clean. Release build (`make build-macos`): passed in 4 min 27 s, no Swift warnings.

### Round 15: precise part ranges

Codex (`tmp/integration-review/codex-r14-followup.md`) found two P2 cases where a part's range was less precise than its text. Fixed:
- Search excerpts carry their character range within the passage, so a different query's excerpt is a different part. The per-call dedupe keys by passage and range.
- One rule now decides when a part already covers another (storage, visibility, dedupe): its range contains the other's, and for the same range its text contains the other's text. Storage keeps the longer text for the same range, so a complete line replaces a capped read of it in either order.

Tests: `anotherQuerysExcerptOfAPassageIsShownAndKept` (the omega excerpt shows in full after the alpha excerpt compacts, and commit restores both) and `aCompleteLineIsKeptOverACappedReadOfIt` (both read orders). Targeted tests: 133 passed; the first run didn't compile because one test still used the old `setVisible` form. Lint is clean. Release build skipped at the coordinator's request; `make install-macos` after the commit runs it. Remaining edge cases are listed under Technical debt.

### Round 16: user reports on the installed build (75cb0bb)

- **No kept passages after 16 turns (A).** The model's context never showed how much it had kept, and the commit description read like a final step. Fixed with context only; the app stays on v7. The budget line now says "Kept N passages so far." in runs that keep passages. The commit description now says that the person sees only kept passages, as results while the model searches, and that passages not kept shrink to their label after the next turn. Test: `theBudgetLineSaysHowManyPassagesAreKept`. The real-library evaluation is not rerun: its spend needs the user's approval.
- **Show Steps too tall; slow resize with no way to reach the overflow (B, C).** Expanded steps (`SmartSearchExpandedSteps`) now sit in a scroll area of at most 260 pt (shorter for short runs), with rows in a `LazyVStack`. Hide Steps stays at the top and the results stay below. The steps view still shows its folded six rows while running, so no auto-scroll is needed; Show Steps appears only after a run ends.
- **Renders** (offscreen, synthetic 64-row run, `tmp/smart-search/renders/round16-{before,after}-expanded-{900,640}{,-dark}.png`, ignored). Before: the steps fill the 760-pt view, and the status line, Hide Steps and results are off screen. After: status, Hide Steps, a bounded steps area, the answer summary row (at 640) and the result are all visible, in both appearances.
- **Resize cost** (debug build, the results view laid out at alternating widths, 20 times): median 48.2 ms, max 50.7 ms before; median 8.1 ms, max 20.0 ms after.
- **Validation.** Targeted tests: 134 passed. Lint clean. Release build skipped at the coordinator's request (`make install-macos` runs it). Not checked: live scrolling and trackpad behaviour in the scroll area, VoiceOver navigation into it.

### Round 17: complete answers and run details

#### Run details in steps (delegated to a sub-agent on Opus 5.5)

User report: steps should show the model used and input and output tokens, plus cost when the response includes it. The last row ("Writing answer from 4 passages") had a tooltip that only repeated its title.

- **Implemented solution.**
  - `AgentUsage` (`AgentModel.swift`) gains `model` and `cost`. Both decoders read `usage.cost` (OpenRouter's USD credits) and the response's `model` (Responses API `response.model`; Chat Completions keeps the last chunk's `model`). `OpenAIAgentModelClient` fills in the configured model when a reply with usage names none. `+` keeps the latest model and sums cost only when both sides know it; `AgentUsage.zero` (cost 0) starts totals.
  - `AgentLoop`: the outcome's usage starts at `.zero`, and a reply without usage sets the run's cost to unknown. Two lines, outside `AgentLimits`.
  - The reducer stores each turn's usage on its turn row and, when the provider reported usage on any turn, the run total on `SmartSearchProgress.usage`.
  - Expanded steps end with one plain secondary-text row, aligned with step titles: model · input (cached) · output · cost, such as "openai/gpt-6-luna · 33k in (18k cached) · 842 out · USD 0.0041" (currency follows the locale; "$0.0041" in en_US). It has no icon, label or tooltip. VoiceOver reads whole numbers ("33,100 input tokens, 17,500 cached …").
  - Tooltips: turn rows show only that turn's tokens and cost. Other step rows no longer have a tooltip, because it repeated the row's text.
  - `smart_search_finished` logs `model` and, when known for the whole run, `cost`.
- **Reasoning.**
  - Cost for the whole run shows only when every turn reported one. A sum with missing turns would understate the run, and a note explaining that would add UI copy without helping. Prices are never estimated. (Superseded 2026-12-08: runs without a reported cost show an estimate from stored prices; see `2026-12-08-model-prices.md`.)
  - Model and cost sit in `AgentUsage` because they describe the same billing record as the tokens. This carries them through `AgentEvent.modelReplied` and `AgentOutcome` without new event or outcome fields.
  - The details row goes in the expanded steps. The status line already fills a 640-pt window (round 17 before renders).
  - Token counts reuse the turn rows' short form (`SmartSearchStep.tokenCount`, extracted from `contextText`), so 33,100 shows as "33k", as it does on turn rows. The brief's "33.1k" would mean changing the turn-row format, which has its own test.
  - Removing the repeat tooltips also removes the full text of a long, middle-truncated search query on hover. The coordinator's design rule (a tooltip only adds information) takes precedence.
- **Technical debt.** None added. When turns report different models, only the latest is shown. Fallback routing isn't configured, so this doesn't happen today.
- **Validation.**
  - Renders (offscreen, synthetic 3-turn run, `tmp/smart-search/renders/round17-{before,after}-steps-{900,640}{,-dark}.png`, ignored). Before: the list ends at "Writing answer from 4 passages". After: one secondary row below it, aligned with titles, in both appearances and widths. The status line and Hide Steps are unchanged. A first after render had a `cpu` symbol, removed under the coordinator's design rules.
  - New tests: `responsesUsageCarriesTheReportedModelAndCost`, `chatUsageCarriesTheStreamedModelAndCost` (zero cost is known), `chatUsageWithoutCostLeavesItUnknown`, `usageTotalsKnowTheirCostOnlyWhenEveryPartReportedOne`, `aReplyWithoutUsageLeavesTheRunsCostUnknown`, `runDetailsNameTheModelTokensAndKnownCost`, `reducerKeepsEachTurnsUsageAndTheRunTotal`. `responsesRequestIsStatelessAndCarriesReasoning` now expects the configured model.
  - `bash scripts/test-macos.sh --filter "SmartSearchCommitTests|SmartSearchTests|AgentCoreTests|AgentResponsesTests|SmartSearchProgressiveTests|AgentLibraryToolTests|LibrarySearchTests"`: 144 of 145 passed, including the temporary render test. The failure is `evaluationInstructionsMatchTheApp`, which belongs to the concurrent instructions change in `SmartSearchTask.swift`. It came from a trailing newline in `v12.md`, since removed; the full suite then passed (see Complete answers). Plain `swift test` runs tests in parallel; there, `finishStreamingShowsAWritingRow…` and `resultsShowOnlyKeptPassagesAsTheyAreKept` failed with and without this change. They pass under the script's `--no-parallel`.
  - `swift-format lint --strict` is clean on every file this round changed. Release build and `make install-macos` not run (coordinator's instruction).
  - Not checked: live tooltips, VoiceOver, and a real OpenRouter response (no live request was made; the parsing follows the documented `usage.cost` field).
- **Codex review fixes** (gpt-6-astra, high effort; log in `/tmp`): a request that failed, timed out or was stopped after a priced turn left that partial cost as the run's total; `AgentLoop` now marks the run's cost unknown when a request throws (test: `aReplyWithoutUsageLeavesTheRunsCostUnknown` gains a failing request). Removing every repeat tooltip also hid the full text of cut-off query and file rows; `SmartSearchStep.help()` now gives turn rows their tokens and cost, search, exact-text, read and keep rows their full text, and other rows none. The judge counted findings the lead stated as missed; fixed below.
- **Time spent** (about 07:35 to 08:40, Dec 8).

  | Phase | Work |
  | --- | --- |
  | Planning | Read the brief, recent commits, the usage path from decoders to the log |
  | Coding | Usage fields and parsing, loop total, reducer, details row, tooltips, log, tests |
  | Reviewing | Before and after renders (about 1.5 min each); targeted tests, 6 runs (one with an expectation fix, two blocked by a test-macro plugin error with plain `swift test`, then `scripts/test-macos.sh`); lint |
  | Cleanup | Removed the temporary render test; worklog |


#### Complete answers

- **Cause.** Retrieval found the earlier meetings on the topic: every agent search in the two logged runs ranked them in its top 6. The model set them aside and answered from the latest one. The 2-point answer came from the instructions, not the model: "one point per meeting, at most 5 points", under 30 words each. Both models answered the same way.
- **Caps inventory.** Settings: context limit, time limit, turns, tool calls. In code: 5 points (removed), 3 citations per point, 8-word result reasons, 1,500 output tokens per turn (now derived), 8 search phrasings per call, 500-character search excerpts, 36,000 characters and 12 files per read call, 6 concurrent tools, 60,000-character library guide.
- **Implemented solution.**
  - `SmartSearchTask.instructions` is `experiments/agent-search/instructions/v12.md`. It changes v7's answer lines to general rules: give what the person asked for, complete and without filler; a lead that answers directly and makes its scope clear; one point per distinct finding, most important first; "Write about what the meetings say, not about your search." It adds v11's line on covering a topic across time. `maxPoints` and its check and display cut are removed.
  - `AgentLimits.maxOutputTokens` defaults to a twenty-fifth of the context limit, at least 1,500 (4,000 at the default 100,000), so a long cited answer fits the finish turn. Explicit values still win.
  - `judge.py`: `--judge codex:<model>` runs each verdict in a fresh read-only, ephemeral `codex exec` session; cached verdicts match on judge model; a new count of kept but uncited findings that neither the lead nor any point states; words per answer.
- **Evaluation** (private library copy, aggregates in `experiments/agent-search/RESULTS.md`, "Real library: complete answers"). Two runs each of v7 and v12 on 105 queries: retrieval unchanged (MRR 0.88–0.90 against 0.88–0.91); answers 2.4–2.5 points against 2.0–2.1 and 115–117 words against 83–87; fact coverage and latest state within run-to-run variation; 14% higher cost; median run 26–27 s against 17–21 s. On the user's search, 4 runs each: v12 leads name the date the answer covers, but answers still group the items into 2–4 long points, from kept summary sections that hold every item. Two general granularity lines (`v13.md`, `v14.md`) didn't change that over 4 runs each and aren't adopted.
- **Reasoning.**
  - v12 is the evaluated version with no retrieval loss. It removes the cap the user asked to remove and states scope, which answers "ruled out or missed" in the answer itself.
  - Further prompt rules to force one item per point were rejected: two general wordings had no effect, and a case-specific rule would go against the user's guidance.
  - The output cap is derived from the context limit so it scales with the user's setting instead of adding another fixed number.
- **Technical debt.** None added. The answer still groups related findings; the next lever is the model or its reasoning effort, measured with the same harness.
- **Validation.**
  - Full macOS suite (`bash scripts/test-macos.sh`): 2,123 tests in 319 suites passed, before the review fixes. After them: `SmartSearchCommitTests`, `AgentCoreTests`, `SmartSearchTests` and `AgentResponsesTests` (88 tests) passed; `swift-format lint --strict` clean on changed Swift files.
  - Release build and install: `make install-macos` passed (build 246.8 s, 4 min 17 s in all). Its only warnings are two linker search paths under `/Library/Developer/CommandLineTools`, from the toolchain setup.
  - Not checked: a live run in the installed app with a real OpenRouter response (cost display), the answer panel with many points, and hover tooltips.
- **Time spent** (about 07:20 to 10:10, Dec 8, with a 10-minute laptop sleep).

  | Phase | Work |
  | --- | --- |
  | Planning | Logs and retrieval ranks for the user's two runs, caps inventory, plan (about 25 min) |
  | Coding | v12 and the caps, judge backend and metrics, review fixes (about 25 min) |
  | Reviewing | Full test suite (5.5 min); four evaluation runs (about 6 min each) and a rerun after sleep; Codex judging (about 4 min per run); user-query runs for v7, v12, v13, v14 (about 1 min each); Codex review (about 15 min); targeted tests; release build and install (4 min 17 s) |
  | Cleanup | RESULTS.md, README, worklog |

### Round 18: complete overviews

#### Compact answers

User report: each answer point repeated its meeting's title and date as a heading, so about five points filled the inspector. The user asked for an overview that is complete at a glance: short items merged across meetings, with the citation chips carrying the detail. Decisions: no heading per point; the lead, then a compact list where each item is its text followed by its chips; when the answer cites more than one meeting, each chip starts with that meeting's short date, and its tooltip names the meeting; with one meeting, chips stay as before. A point may cite passages from several meetings.

- **Implemented solution.**
  - Schema and check (`SmartSearchTask.swift`): a point is `{text, cite}` (text: "A few words."). The required `meeting` field is gone. A point's meetings come from its citations: each label must exist, come from a meeting folder that exists, and be kept where the run stages passages. The cited meetings join the result items in citation order. `maxCitations` (3) and the last-turn repair stay. The `instructions` literal (v15) is unchanged.
  - Answer model (`SmartSearchProgress.swift`): each `Citation` carries its meeting ID, title and date; a `Point` has an ID, text and citations. `meetingIDs` lists cited meetings in first-cited order, and `citesSeveralMeetings` decides whether chips show dates. `Citation.dateText` gives a short date, such as "7 Dec", and adds the year outside the current one. Copy Answer writes the lead, then "- text [Title 12:34] [Title Summary]" when several meetings are cited. With one meeting it writes "- text [12:34]" and ends with one "Source: Title, date" line.
  - Resolution (`SmartSearchRuntime.swift`): `buildAnswer` resolves each citation separately (`citation(_:)`), including its title, date, speaker, the kept check and the excluded-tag check. A streamed point shows as soon as its text starts, and gains each citation once its label is complete. The off-reducer transcript details from the streaming-stall fix are unchanged.
  - Panel (`SmartSearchViews.swift`): the lead, then a list with 10-pt spacing. Each item has a secondary bullet, its text, and its chips 4 pt below. Chips start with "30 Nov ·" only when several meetings are cited. Missing-meeting disabling, help, VoiceOver labels and play and open actions now use each citation's meeting. The writing placeholder lines are short items. The narrow-window summary row shows only the lead, so it needed no change.
  - `LibrarySearchResultsView.answerMeetings` now reads `meetingIDs`. This one-line change was needed because the old `points.map(\.meetingID)` no longer compiles; that file belongs to the concurrent header work.
  - `judge.py`: `point_folders` takes a point's meetings from its `meeting` field in older records, and otherwise from the paths of its cited passages. `judge_input` gives one meeting heading per cited meeting, and the "about a gold meeting" metric counts a point when any of its meetings is gold or acceptable. Verified on a synthetic record of each shape.
- **Reasoning.**
  - Identical chips: two citations of the same meeting, kind and label (for example, two summary sections, both "Summary") are merged into the first. A summary or notes citation opens the file without a section anchor, and a transcript citation seeks to its whole second. Two such chips therefore do exactly the same thing, so merging loses nothing. Section names would add width and words for no navigation gain. Merging happens during resolution, so the panel and Copy Answer agree.
  - Chips stay on their own line below the item. Putting them after the text would need the text's natural width, and the Markdown text view always fills its proposed width. Stacking keeps a one-line item with one chip line to about 48 pt.
  - Dates show only when several meetings are cited, as the user decided; one meeting would repeat the same date on every chip. Two meetings on the same day show the same date; the tooltip and VoiceOver label still name each meeting.
  - The check no longer rejects a passage "from another meeting", because merged items are now allowed. A label from outside the meetings folder is rejected with "Passage pN isn't from a meeting."
- **Technical debt.** None added. The one-line change in `LibrarySearchResultsView.swift` is noted above so the header work can merge it.
- **Validation.**
  - Renders (offscreen, synthetic 8-item answer across three meetings, inspector height 760 pt; `tmp/smart-search/renders/round18-{before,after}-{280,340,440}{,-dark}.png`, plus `round18-after-single-{280,340,440}{,-dark}.png` with every citation in one meeting; ignored). Before: each point took about 89 pt, 7 of 8 points fit, and the eighth and the footer were cut off. After: all 8 items and the footer fit at every width, in both appearances, at about 58 pt per item. At 280 and 340 pt, an item with two dated chips wraps to two chip lines. In the single-meeting render, chips have no dates and look as before. The temporary render test is deleted.
  - New tests: `aPointCitingTwoMeetingsPassesAndBothJoinTheItems`, `streamedPointCitingTwoMeetingsShowsEachCompleteCitationWithItsMeeting`, `citationsThatWouldShowTheSameChipMergeIntoTheFirst`, `copiedAnswerNamesMeetingsInCitationsOnlyWhenThereAreSeveral`, `chipDatesAreShortAndNameTheYearOutsideTheCurrentOne`. Updated: `validAnswerPassesAndUnknownCitationsAreRejectedWithRepair` (a citation from another meeting is now kept; an all-invalid point is still dropped), the point fixtures without `meeting`, and the runtime test's Copy Answer and citation title checks. The instruction-text expectation in `finishedRunPublishesStepsResultsAndACitedAnswer` now matches v15 ("cites 1-3 kept passages").
  - `bash scripts/test-macos.sh --filter "SmartSearchTests|SmartSearchCommitTests|SmartSearchProgressiveTests|AgentLibraryToolTests|AgentCoreTests|AgentResponsesTests|…"`: 139 of 140 passed. The failure was that stale v12 instruction expectation, since fixed; the rerun of the affected suites passed (48 tests). Full suite: 2,128 tests in 319 suites passed (5.6 min). `swift-format lint --strict` is clean on every changed Swift file.
  - Not checked: release build (`make install-macos` not run, at the coordinator's instruction), live hover tooltips and VoiceOver in the running app, and a live model run with v15 producing merged items.
- **Time spent** (about 10:05 to 10:45, Dec 8).

  | Phase | Work |
  | --- | --- |
  | Planning | Brief, Rounds 16–17, answer path from check to panel and judge |
  | Coding | Schema and check, model, resolution, panel, judge, tests |
  | Reviewing | Before render (about 4 min with a concurrent build), targeted tests and after renders (about 3 min), rerun (about 1 min), full suite (5.6 min), lint |
  | Cleanup | Removed the temporary render test; worklog |


#### Overview instructions (v15)

- **User intention.** After v12, the user found answers still constrained: "it should say who needs to do what, and aim for a complete list, completeness is important (not just what's shown in the summary, but also what's inferred, across meetings, deduplicated, inferred priority and time urgency)". An answer that shows only part should acknowledge the full list, as learned behavior rather than fixed phrasing. Items can be compressed to a few words, because the references carry the detail. Decisions: compact list with chips carrying the meeting; grounded inference allowed; up to $5 of evaluation.
- **Cause.** Four general constraints: one meeting per point, reading only when relevance was unsettled, "State only what the cited passages say", and one or two sentences per point.
- **Implemented solution.** `SmartSearchTask.instructions` is `experiments/agent-search/instructions/v15.md`: read whatever the answer needs; an overview the person can take in at a glance and act on; combine meetings, merge duplicates, include what follows from the discussion, say who and when where the meetings show it, order by importance and urgency; a few words per point; say what's left out and where; each point cites the passages that show its basis, inference included.
- **Quick check** (private library copy, 3 runs each of the two real overview searches, scored against a hand-made reference list of 12 current to-dos, Codex judge): v12 gave 3.7 points and 138 words per answer and covered 42% of the reference items; v15 gave 5.0 points and 137 words, covered 40%, and took a median of 22 s against 30 s. v15 names owners where the summaries do and adds open items from the earlier meeting, but it still bundles items into some points and no answer acknowledged what it left out. The full comparison waits for the new private dataset (see [2026-12-08-smart-search-real-dataset](2026-12-08-smart-search-real-dataset.md)).
- **Codex review** (gpt-6-astra, high effort; log in `/tmp`), four findings, all fixed:
  - Chip merging used the displayed whole-second label, so two transcript passages within one second merged despite different playback points and segments. `Citation.chipKey` now merges summary and notes citations by meeting and kind, and transcript citations only when start, segment and speaker agree. Test: `transcriptChipsWithinOneSecondStayApartWhenTheyPlayDifferentPlaces`.
  - VoiceOver labels lost the dates that the dated chips show; recurring meetings with one title read the same. The label now includes the long date when chips show dates.
  - The judge listed a point's meetings once, so citations from different meetings were indistinguishable. Each cited passage line now names its meeting and date.
  - The judge's "missed" count covered only uncited kept passages, so an answer that stated one of three actions from its cited summary never counted as leaving anything out. It now counts findings in all passages shown. Judge version bumped.
- **Technical debt.** None added. The remaining gap (bundled points, no acknowledgement) is model behavior; the next lever is the model and reasoning effort, measured on the new dataset.
- **Validation.** Targeted suites after the fixes: 69 passed; `swift-format lint --strict` clean on changed files. The compact-answer sub-agent's full suite: 2,128 passed. `make install-macos`: release build 256 s, no Swift warnings (only the toolchain's two linker search-path warnings). Not checked: a live run in the installed app, VoiceOver.
- **Time spent** (about 10:20 to 12:40, Dec 8, coordinating three sub-agents and a Codex harvest in parallel): planning and design questions about 20 min; v15 and judge changes about 15 min; quick check runs about 2 min each and judging about 3 min each; Codex review about 15 min; fixes and tests about 15 min; release build and install 4.5 min.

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
- **Commit with a one-turn lag (round 9).** As in the TREC-RAG ledger, the model judges a batch while it can still read it, so staged passages stay for exactly one more turn. Compacting in history (not in the tool) keeps the tools generic and lets reads restore text. Rebuilding text from segments keeps tool output byte-identical until compaction, so the cached prefix is unchanged up to the compacted message.
- **Kept-nothing fallback (round 9).** Showing nothing after Stop would hide everything a search found; the fallback applies only when no passage was kept.
- **Per-request context (round 9).** The provider bills and limits each request by its own input; summing across turns ended runs after 4 turns on a 100,000 budget. A quarter of the limit as headroom covers one turn of results (the per-call caps keep a turn's output near that size at default concurrency).
- **Rejected:** answer streaming in round 1 (superseded), a new full-text tool for Smart Search (grep already finds exact text), and persisting the switch (explicit decision).

## Technical debt

- **Session-only API detection.** `AgentAPIMemory` forgets the fallback at quit, so a Chat-only endpoint costs one failed request per launch. Accepted because the connection schema belongs to the providers work this round. Remediation: store the detected API on the connection.
- **Endpoint heuristics.** Telling a missing Responses API from a rejected request relies on status codes and a few error phrases. A compatible server with unusual errors falls back late (as a tool rejection) or not at all. Remediation: widen the phrases from field reports, or let the connection pin the API.
- **Temporary Quick Search provider lookup.** Smart Search's meaning search uses `store.selectedSearchProvider`, which the settings work now defines as the single Quick Search provider. If the settings work renames this, LibraryView needs a one-line change. No other debt was added.
- **Passage read positions (round 5).** A notes or summary passage records the first 24 characters of its shown excerpt, and a label read searches for them in the file. The index's passage text can differ from the stored Markdown (formatting), so such a read may start at the top of the file. Accepted to keep the index unchanged. Remediation: store passage character offsets in the index and carry them in search results. **Resolved** without an index change: the Markdown reader matches the quote against the same rendering and reads from its source line. See [2026-12-07-tech-debt-fixes](2026-12-07-tech-debt-fixes.md).
- Rounds 3 and 4 added no debt.
- **Context estimate after compaction (round 9).** Removed text is counted at 4 bytes per token, so after compaction the estimate errs high until the next reply reports usage. Accepted: one turn of conservative estimate. Remediation: none needed unless evaluation shows early finish-only turns.
- **Tool result text kept twice (round 9).** A staged result holds its text and its segments until compaction. Accepted: at most two turns of results. No other debt was added; settings needed no migration.
- **Part identity edge cases (round 15).** A part counts as shown when a retained part's range strictly contains its range, whatever that text was. So a capped read whose range contains a complete line read elsewhere still hides that line from a commit. Partly overlapping parts are both stored, and a commit can repeat their shared text. Markdown parts are line ranges; a capped line is told apart only by its shorter text. Accepted because these need a capped read that spans more lines than the complete one, or reads with offset windows; neither appears in tests or evaluations so far. Remediation: give Markdown parts character ranges within the file, so a capped line has a shorter range, and merge overlapping parts by offset.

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

### Round 9 validation

- **Targeted tests:** 120 tests in 10 suites passed (`SmartSearchTests`, `SmartSearchProgressiveTests`, the new `SmartSearchCommitTests`, `AgentResponsesTests`, `AgentCoreTests`, `AgentLibraryToolTests`, `AgentModelClientTests`, `AgentGuideTests`). New coverage:
  - Commit: unknown, compacted and reasonless labels fail and keep nothing; repeats keep the first reason; a restaged label can be kept.
  - Compaction text and a full run: turn 2 sees every passage, turn 3 only the kept one with a tombstone; a label read shows the text again and it can be kept.
  - Results show only kept passages, in commit order with reasons; finish items reorder and drop unlisted meetings.
  - Citations of passages that weren't kept are rejected, then the corrected answer is shown.
  - Stop and a turn limit keep kept passages; the limit turn offers only finish and the row reads "Turn limit reached".
  - Expanded steps: queries, read ranges, exact-text scope, label reads, "kept 1", never "0 searches".
  - Context limit: 12 turns at a constant 1,000-token context never trip a 6,000 limit (summed usage exceeds it); a growing context gets a finish-only turn 6; without a finish tool the run stops after 5.
  - Word-boundary excerpts, the `list` character cap with a working cursor, and a synthetic context profile.
- **Renders** (offscreen, synthetic, `tmp/smart-search/renders/round9-*.png`, ignored): the results list with Show Steps expanded and a kept passage with its reason (light and dark), the answer panel at rest and with hover forced through `showsActionHover` (light and dark), folded running steps with context sizes, and the Limits section with number fields. The chip `.fixedSize()` keeps chips whole; hover darkens the capsule without changing its size. Not rendered: native tooltips, live pointer hover, Increase Contrast, focus and commit of a typed limit value.
- **Context profile** (synthetic five-turn run: 3 searches, then commit + 2 searches, commit + summary read, grep, finish; bytes per request part from `AgentOutcome.contexts`):

| Turn | Before: no staging, old read schema | After: staging, trimmed read schema | Biggest change |
| --- | --- | --- | --- |
| 1 | 8,815 | 8,442 | Tool schemas 6,873 → 6,500 |
| 2 | 25,150 | 24,777 | Search results 16,275 (still in full for the commit turn) |
| 3 | 36,174 | 21,008 | Search results 27,149 → 12,356 |
| 4 | 36,661 | 10,964 | Search results 27,149 → 1,737 |
| 5 | 37,028 | 11,136 | Read 347 → 152 (its summary sections not kept) |

  Instructions (1,812 bytes) and input (130) are fixed. Tool schemas are now the largest fixed part (6,500 bytes, cached after the first request); the read tool repeated its selector description for `items`, now sent once (1,445 → 1,072 bytes). Remaining candidates, left for the evaluation to judge because they change what the model sees: the full meeting path and score on every search line, and the answer schema shared by glance and finish.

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

### Round 9: 04:56 to 05:52 (Dec 7)

| Phase | Wall clock | Work |
| --- | --- | --- |
| Planning | 04:56–05:05 | TREC-RAG ledger, loop history, runtime results, step model |
| Coding | 05:05–05:35 | Commit and staging, results and citations, steps and excerpts, chip hover and help, context limit and profile, list cap, limit fields, tests |
| Reviewing | 05:20–05:51 (interleaved) | Four targeted test runs, renders, waste audit, release build |
| Cleanup | 05:40–05:52 | Worklog, design document |

| Run | Duration |
| --- | --- |
| Debug builds, 3 | about 1–3 min each, mostly waiting for other agents' builds |
| Targeted tests with renders, 5 runs (first failed to compile; next three had expectation fixes) | 1 min 47 s, 2 min 21 s, 35 s, 2 min 24 s; final 120 passed |
| Release build (`make build-macos`) | 6 min 50 s, including waits for other agents' builds; passed, no Swift warnings |
| Polish (aligned limit fields, "8.2k tokens", shared hover style, lint): targeted tests | 1 min 54 s; 121 passed. `swift-format lint --strict` clean. Release not rerun (view-only changes) |

### Round 16: about 09:00 to 09:32 (Dec 7)

| Phase | Work |
| --- | --- |
| Planning | Read the reports; traced the steps header and budget line |
| Coding | Kept count in the budget line, commit description, bounded lazy steps area, one test |
| Reviewing | Before and after renders with resize timing (about 1 min each); targeted tests, 1 run, 134 passed |
| Cleanup | Removed the temporary render test; worklog |

### Round 15: about 08:03 to 08:15 (Dec 7)

| Phase | Work |
| --- | --- |
| Coding | Excerpt ranges, one covering rule, keep the longer text, two tests |
| Reviewing | Targeted tests, 2 runs (first didn't compile, second 133 passed); release build skipped |
| Cleanup | Worklog, design document |

### Round 14: about 07:47 to 08:01 (Dec 7)

| Phase | Work |
| --- | --- |
| Coding | Part ranges on segments, part storage and visibility, dedupe by part, two tests |
| Reviewing | Targeted tests, 1 run, 131 passed; release build 4 min 27 s |
| Cleanup | Worklog, design document |

### Round 13: about 07:32 to 07:45 (Dec 7)

| Phase | Work |
| --- | --- |
| Coding | Commit-first fitting, per-offset parts, turn dedupe, three tests |
| Reviewing | Targeted tests, 2 runs: first had 1 failure (the test read the wrong part), second 129 passed; release build 4 min 27 s |
| Cleanup | Worklog, design document |

### Round 12: about 07:12 to 07:31 (Dec 7)

| Phase | Work |
| --- | --- |
| Planning | Read the follow-up; traced text, visibility and restaging across tools and the loop |
| Coding | Evidence ownership, loop visibility and strict fitting, commit segments, "+N more" row, five tests |
| Reviewing | Targeted tests, 3 runs: 32 s (3 failures: two test expectations, one fixture too short to be cut), 1 targeted debug run, final 128 passed; release build 4 min 13 s |
| Cleanup | Worklog, design document |

### Round 11: about 06:40 to 07:10 (Dec 7)

| Phase | Work |
| --- | --- |
| Planning | Read the Codex review; checked each finding against the code |
| Coding | Excerpt boundary, `full` segments and `remember`, result fitting, combined summaries, four tests |
| Reviewing | Targeted tests, 3 runs: 1 min 46 s (compile error), 2 min 38 s (2 failures), 24 s (125 passed); release build 4 min 27 s |
| Cleanup | Worklog, design document |

### Round 7 follow-up: 03:26 to 03:45 (Dec 7)

| Run | Duration |
| --- | --- |
| Targeted tests, 3 runs (first two failed on the test's own expected text at the part edge) | 1 min 41 s, 2 min 14 s, 23 s; final run 108 passed |
| Release build (`make build-macos`) | 4 min 15 s; passed, no Swift warnings |
