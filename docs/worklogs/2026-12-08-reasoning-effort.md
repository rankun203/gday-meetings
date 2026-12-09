---
title: Reasoning Effort on connections and providers
date: 2026-12-08
status: implemented
scope: swift-settings, swift-search
related:
  - docs/design/2026-12-06-providers-and-smart-search.md
  - docs/worklogs/2026-12-06-smart-search.md
  - docs/worklogs/2026-12-06-connections-and-providers.md
  - experiments/agent-search/RESULTS.md
---

# Problem

Reasoning effort was fixed in code: Smart Search sent `low` on the Responses API (`AgentConnection.responsesReasoningEffort`) and `none` on Chat Completions for gpt-6 and gpt-5.6, and Summarization sent none. People couldn't choose a higher effort for harder searches or a lower one for speed, on the connection or per feature.

# User Intention

"we should have it, in the llm config and when overriding": a Reasoning Effort setting on the OpenAI-compatible connection, whose choice features inherit like its model, and on the providers that can override the connection (Smart Search, Summarization), following the Model row's **Use Connection** pattern.

# Implemented solution

- **Model** (`Services/ServiceProviders.swift`). `ReasoningEffort` (`none`, `low`, `medium`, `high`, `xhigh`; titles None, Low, Medium, High, Extra High). `ServiceConnection.reasoningEffort` and `ServiceProvider.reasoningEffort` (stored in the provider's `connection` reference), both optional: nil is Automatic or Use Connection, written only when chosen and only for OpenAI-compatible connections and LLM providers. Absent and unknown stored values decode as nil.
- **Resolution** (`Core/ProviderResolution.swift`). `resolved(_:)` sets provider ?? connection; `SmartSearchConfiguration.reasoningEffort` carries it (`Core/SearchProviderChoice.swift`).
- **Agent requests** (`Agent/AgentModel.swift`). `AgentConnection.selectedReasoningEffort` holds the person's choice beside the task's `reasoningEffort`. `responsesEffort` and `chatEffort` give what each API sends: the choice, else the task default (Responses `low`; Chat Completions `none` for gpt-6/gpt-5.6, else nothing). A chosen effort is sent even when this session remembered the model as rejecting reasoning, and a rejection throws "<model> doesn’t accept Reasoning Effort <level>. Choose another effort in Service Providers." instead of retrying without it. Each reply's usage records the effort sent (`AgentUsage.reasoningEffort`).
- **Summarization** (`Services/ServiceSupport.swift`, `Services/LLMStreaming.swift`). `LLMService.body` adds `reasoning_effort` only when chosen; `OpenAISummaryProvider` passes the resolved provider's choice.
- **UI.** Connection pane: **Reasoning Effort** menu (Automatic, then the levels) below the model status; the caption now reads "Features that use this connection use this model and reasoning effort unless they choose their own." (`UI/ConnectionPanel.swift`). Provider pane: **Reasoning Effort** menu below Model, first item "Use Connection: <connection's choice or Automatic>" (`UI/ProviderPane.swift`).
- **Show Steps.** Run details name the effort: "gpt-6-luna · high effort · …", "reasoning off" for None, nothing when none was sent (`Agent/SmartSearchProgress.swift`, also in the VoiceOver label).
- **Design doc.** New "Reasoning Effort" section and field rows in `docs/design/2026-12-06-providers-and-smart-search.md`.

# Reasoning

- **Levels offered.** OpenAI's Responses API reference lists `none`, `minimal`, `low`, `medium`, `high`, `xhigh` and `max`, and the reasoning guide says support is model-dependent (some gpt-6 models reject `none`, others `minimal`). OpenRouter normalizes `reasoning.effort` to `none` through `xhigh` across providers (checked 2026-12-08). The menu offers None, Low, Medium, High and Extra High: the levels both accept for current models. `minimal` applies only to older GPT-5 models and sits between None and Low; `max` isn't in OpenRouter's OpenAI mapping. Either can be added as a case if needed.
- **Menu, not radio buttons.** Five levels plus Use Connection don't fit one radio row; a menu matches Image Input and Connection. The first item keeps the Model row's "Use Connection: <value>" wording. No description was added; the connection caption already explains inheritance.
- **Independent of the model override.** A provider can keep the connection's model and change effort (for example the connection's model at High for Smart Search only). The connection's effort applies to a provider's custom model the same way the connection's model fills an empty custom-endpoint model; the menu names that value.
- **Automatic keeps today's behavior exactly.** The harness's per-run `reasoningEffort` (the task effort) is untouched, and it never sets a selected effort, so evaluation overrides still apply.
- **Chat Completions with tools.** gpt-6 and gpt-5.6 reject function tools on Chat Completions unless effort is `none` (experiments/agent-search). With a chosen effort other than None, the request is sent as chosen; the model returns HTTP 400, and the agent loop's existing fallback continues with JSON replies, which send the same effort. So the effort does apply, at the cost of one rejected request per run, and the run's trace records the fallback. Rejected alternatives: silently sending `none` (claims an effort that wasn't used) and forcing the Responses API (endpoints routed to Chat Completions are there because Responses failed or the person chose it). Automatic already prefers the Responses API, where effort and tools work together.
- **No silent drop on the Responses API.** Automatic still retries without reasoning for models that reject it; for a chosen effort that retry would hide the choice, so the request fails with a message naming the level and where to change it.

# Technical debt

None added. The one rejected Chat Completions request per run with a chosen effort on gpt-6/gpt-5.6 is documented behavior of an existing fallback; remembering it per session would save the request and can be added to `AgentAPIMemory` if the case proves common.

# Notes

- **Smart Search call site.** Added by the main agent after the Search destination work finished: `LibraryView.submitSmartSearch` passes `selectedReasoningEffort: configuration.reasoningEffort`.
- **Renders** (offscreen, synthetic settings, production views): before `tmp/reasoning-effort/before-*.png`, after `tmp/reasoning-effort/after-*.png` (connection, Smart Search, Summarization with a custom model; light and dark).
- **Not checked:** live requests at each level against OpenAI or OpenRouter (no paid calls); the rejection message text for every provider (detection relies on the error mentioning "reasoning", as the existing retry did); interaction in a running app (menus were rendered, not clicked).
- **Tests.** New `ReasoningEffortTests` (11 tests): Automatic not written and choices round-tripping; older and unknown values reading as Automatic; worker connections and providers never storing an effort; provider → connection → Automatic resolution, independent of the model override; Smart Search configuration carrying the effort; Responses bodies (chosen, task default, the harness's task effort, none); Chat Completions bodies (tools rule kept under Automatic, chosen effort sent); a chosen effort never dropped (rejection names it; a model remembered as rejecting reasoning still receives it); usage and run details naming the sent effort; Summarization bodies. `AgentResponsesTests.responsesRequestIsStatelessAndCarriesReasoning` now expects the sent effort on usage. Targeted run: 117 tests in 9 suites passed (agent, Smart Search, provider validity, progressive and the render harness).
- **Full suite.** The first full run stopped inside another agent's in-progress `MeetingDeletionProgressTests`; three `LibrarySidebarTests` (another agent's sidebar work) also failed there. Rerun with that suite skipped: 2,146 tests in 321 suites, 1 failure, `LiveSourcePlaceholderRecoveryTests.discardsRecoveryAfterRelevantChanges("generation")`, in live-source recovery, which this change doesn't touch. The sidebar tests passed on the rerun.
- **Lint.** `swift-format lint --strict` is clean on every changed file. No new warnings in changed files. No release build was run (the caller owns handoff and concurrent agents share `.build`).

# Time spent

- Planning and reading (instructions, design, worklogs, code, API docs): ~25 min (estimate)
- Coding and tests: ~35 min (estimate)
- Renders: ~5 min per offscreen run, mostly build time
- Test runs: targeted ~5 min each (3 runs, one aborted by another agent's deleted file); full suite ~35 min and ~12 min
- Docs: ~15 min (estimate)

## Independent review (Codex gpt-6-astra, high effort)

- The named rejection existed only on the remembered Responses route; an endpoint URL ending in `/responses` and Chat Completions (including the JSON fallback without tools) returned a generic HTTP error. `effortRejection(status:message:)` now names a chosen effort on every route when the provider's message concerns reasoning and not tools; a tools rejection keeps its JSON fallback. Test: `chosenEffortRejectionIsNamedOnChatCompletionsToo`.
