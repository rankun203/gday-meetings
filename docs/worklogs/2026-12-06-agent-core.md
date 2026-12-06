---
title: Agent core and live search evaluation
date: 2026-12-06
status: implemented
scope: swift-agent-core
---

## Problem

The app had no shared agent infrastructure. Smart search, and later agent features, needed a loop that calls tools, a model client that supports tool calls, and generic access to the whole library: meetings, people, tags, voice library, AGENTS.md and history. The existing LLM streaming handled text only.

## User Intention

- "build an lightweight agent core and in the future when we do agent related stuff we should use this core. it should support standard tools, reading all meetings data just like files (for audio/transcript snippets it should be able to read by time start/end), search. try to have generic tools that support future data formats(or easy to integrate themselves in) as well."
- "make sure the agent can touch all data in the library, not just search for transcripts, reading passages, but also tags, people, even agents.md (it should load the same agents.md, just executs a search specific sub task)"
- "we want to the whole search process to be fast, and input tokens processing is faster than generating output tokens, so the agent (maybe just in system prompt) should try to use more input tokens, while producing less (avoid generating too long reasoning for a candidate, just a few words is fine)"
- "test the agent core you built with different kinds of search queries, from vague, distant queries to long clear queries, specific ones, wide range ... budget is US$10 dollars for your tests, you should test different models as well, I'd suggest to aim for a good result with gpt-6-luna. iterate and improve your design"

## Implemented solution

New files under `apps/client-macos-swift/Sources/GdayMeetings/Agent/`:

- `AgentLoop.swift`: `AgentRunner` actor. A newer run cancels the older one, and a consumer that stops listening cancels its run. The turn loop has limits for turns, tool calls, wall time, output tokens per turn, and malformed replies. The last allowed turn offers only finish. Calls from one turn run concurrently up to a bound and return in call order. Finish must come alone. The loop emits a typed `AgentEvent` stream and returns an `AgentOutcome` with a trace that has no content.
- `AgentModel.swift`: `OpenAIAgentModelClient`, a Chat Completions client with streamed tool-call deltas, usage, a sorted-key request body for prompt caching, `reasoning_effort`, and provider error detail on rejected tools. It reuses `ServiceHTTP.consumeStream`, `ProviderEndpoint.base`, and `ProviderDataOperation.perform`.
- `AgentPrompt.swift`: the system prompt, ordered rules → AGENTS.md → task. Also the JSON reply fallback protocol and its parser.
- `AgentTools.swift`: the tool protocol and registry, read/write/finish capabilities (write tools need an approval hook), and `AgentFinishTool` with a validation hook.
- `AgentLibrary.swift`, `AgentReaders.swift`, `AgentLibraryTools.swift`, `AgentSearch.swift`: library tools `list`, `read`, `find`, `grep` and `search`. `read` uses a pluggable reader registry with transcript, audio, JSON, Markdown and text readers. Selectors cover lines, bytes, JSON path, heading and time range. The files also enforce containment and secret redaction, adapt any `SearchProvider` for `search`, and include a Data Privacy recorder.

Tests: `AgentCoreTests.swift` and `AgentLibraryToolTests.swift`, with 41 tests on synthetic data and a scripted model. `AgentSearchLiveEvaluation.swift` is an opt-in live harness that runs only when `AGENT_EVAL_CONFIG` and `OPENAI_API_KEY` are set. The experiment is in `experiments/agent-search/`.

## Reasoning

- One generic `read` tool with a reader registry, instead of tools per data type, so new formats need a reader and no new tool or prompt change.
- The loop runs in a detached task with sequential turns. Only one turn's tool calls run concurrently, which keeps state ordering simple.
- Data Privacy records each meeting once per run, at the request that first sent its files, like context chat. Resending the same content within a run isn't a new disclosure.
- Evaluation-driven changes, with measurements in `experiments/agent-search/RESULTS.md`:
  - Sorted request keys: cached input rose from 0% to 70%, and cost fell by 62%.
  - Tag and people names in meeting listings: structure MRR rose from 0.80 to 1.00.
  - `|` alternatives in literal grep: zero-match greps fell from 63% to 44%.
  - Finish alone and finish validation: these prevent observed early or wrong finishes.
- Rejected: automatic retry with `reasoning_effort: none` after a rejection. That is provider-specific; the task's connection sets it instead, and the generic JSON fallback remains.

## Technical debt

- `AgentLibrary` joins model-supplied relative paths after validation. They can't use typed `LibraryPaths` cases. Top-level names come from `LibraryPaths` and `MeetingFile`. Accepted because agent paths are open-ended. Remediation: none needed unless `LibraryPaths` gains a validated generic resolver.
- No library-level Data Privacy journal exists. Requests that send only library-wide files (AGENTS.md, People, tags) reach the recorder but aren't saved. Remediation: add a library-level journal if Data Privacy should show them.
- Tool calls start after the full model reply. Starting them while the reply streams would save a little latency; deferred until measured with real Smart search.

## Notes

- Validation: 41 agent unit tests pass, and the opt-in live harness is skipped without its config. `make lint-macos` passes. The live evaluation ran 51 queries per configuration. Release build not run (instruction from the coordinator).
- Live spend: $6.60 of the $10 budget. Only synthetic data was sent. The key was loaded from the ignored `.env` into the test process environment only.
- Findings for Smart search integration: use native tools with `reasoning_effort: "none"` for gpt-6/5.6 models, the v2 instructions, and a finish validator for meeting folders.
- One formatter run early in the task also reformatted another agent's untracked `Tests/GdayMeetingsTests/ZZDesignRenderTmp*.swift` (formatting only). Later runs formatted only agent files.
