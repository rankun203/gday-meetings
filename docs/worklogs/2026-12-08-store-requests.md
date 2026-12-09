---
title: Store Requests on connections and providers
date: 2026-12-08
status: implemented
scope: swift-settings, swift-search, swift-summarization
related:
  - docs/worklogs/2026-12-08-reasoning-effort.md
  - docs/design/2026-12-06-providers-and-smart-search.md
---

# Problem

OpenAI's Logs page lists only requests sent with `store: true`. Smart Search always sent `store: false` on the Responses API, Summarization sent no `store` on Chat Completions (OpenAI's default is false), and the API check sent false. People couldn't turn on storage, for example to debug a request in OpenAI's Logs.

# User Intention

"mark store as an option in llm provider config that can be overwritten when used as well, default to false."

Narrowed later: "we should only enable store param when using openai endpoint." OpenRouter's Responses API rejects `store: true` with HTTP 400, its Chat Completions has no `store` field, and other compatible hosts may reject unknown fields.

# Implemented solution

- **Model** (`Services/ServiceProviders.swift`). `ServiceConnection.storesRequests` (default false; written as `storeRequests: true` only when on, and only for OpenAI-compatible connections). `ServiceProvider.storesRequests: Bool?` in the provider's `connection` reference: nil is Use Connection, written only for LLM providers. Settings saved without the keys read as off and inherit.
- **OpenAI check.** `ProviderEndpoint.isOpenAI(_:)`: the host is `openai.com` or ends in `.openai.com`. The agent's `max_completion_tokens` choice now uses it too, replacing a looser `hasSuffix("openai.com")` check that also matched hosts such as `notopenai.com`.
- **Resolution** (`Core/ProviderResolution.swift`). `resolved(_:)` sets provider ?? connection ?? false; `SmartSearchConfiguration.storesRequests` carries it, and `LibraryView.submitSmartSearch` passes it to `AgentConnection`.
- **Requests.**
  - Smart Search (`Agent/AgentModel.swift`): `AgentConnection.responsesStore` sends the setting to OpenAI and false elsewhere, as before. `chatStore` sends the setting to OpenAI and leaves `store` out elsewhere.
  - Summarization, every path through `OpenAISummaryProvider` (`Services/ServiceSupport.swift`, `Services/LLMStreaming.swift`): `LLMService.body` adds `store` only for OpenAI endpoints, on both the streamed and complete paths.
  - The API check (`Services/ModelAPIProbe.swift`) is unchanged and always sends `store: false`. It sends one fixed word to detect the API, and storing it would only add noise to Logs.
- **UI.**
  - Connection pane: a **Store Requests** switch below Reasoning Effort, shown while the endpoint is OpenAI's. Its subtitle reads "OpenAI keeps the content of each request and response, including meeting text, and lists it in Logs." The caption below now reads "Features that use this connection use these settings unless they choose their own." (`UI/ConnectionPanel.swift`)
  - Provider pane: a **Store Requests** menu below Reasoning Effort with "Use Connection: On/Off", On and Off, and the same subtitle. It is shown while the provider's endpoint (custom, or its connection's) is OpenAI's (`UI/ProviderPane.swift`).

# Reasoning

- **Gate in the request builders.** Resolution keeps the person's choice, and each request builder decides from its own endpoint. A saved On therefore never reaches another host, including after the endpoint changes or when a provider uses a custom endpoint.
- **Responses keeps `store: false` on other hosts.** That was the previous behavior, and OpenRouter accepts only false. Chat Completions sends nothing there because the field is OpenAI-specific and false is its default.
- **Hide the control for other hosts.** I chose hiding over a disabled control with a reason. A disabled switch would need its own explanation, and other hosts control logging in their account settings, so the switch has no meaning for them. The Reasoning Effort row stays visible because it applies everywhere. Hiding keeps the form shorter, as docs/writing.md asks.
- **Menu on providers, switch on connections.** A connection setting is on or off. A provider needs a third state, Use Connection, which follows the Reasoning Effort menu.
- **Subtitle on both panes.** Storing keeps meeting text on OpenAI's servers, so each pane that can turn storage on states that.
- **Encrypted reasoning unchanged.** Smart Search still strips reasoning item IDs and sends encrypted content. With storage on it still doesn't depend on stored responses, so turning storage on changes only what OpenAI keeps.

# Technical debt

None. A provider with a custom OpenAI endpoint inherits the connection's Store Requests even when the connection points elsewhere, as Reasoning Effort does; the menu names the inherited value.

# Notes

- **Renders** (offscreen window in the test process, synthetic settings, production views; the render test was temporary and is deleted): `tmp/store-requests/after-connection-{light,dark}.png` (OpenAI endpoint: switch and subtitle below Reasoning Effort), `after-connection-other-host-light.png` (switch hidden, layout as before), `after-smart-search-{light,dark}.png` ("Use Connection: Off" menu with the subtitle). No separate "before" render; the earlier `tmp/reasoning-effort/after-*.png` show the previous layout. Opening the connection pane starts its automatic check, so the render sent one models request with a placeholder key to the synthetic OpenAI endpoint; it carried no meeting data.
- **Concurrent work.** Another agent was editing `Agent/AgentModel.swift` (retry handling) during this task. This change touches only `AgentConnection` and the two body builders there.
- **Tests.** `StoreRequestsTests`:
  - Storage: defaults and older settings read as off and inherit; worker kinds never store the setting.
  - Resolution: provider, then connection, then off; the Smart Search configuration carries the value.
  - Requests: the OpenAI host rule; OpenAI bodies carry the value on both APIs; another host sends false on Responses and no `store` on Chat Completions; the Summarization body; both Summarization transports omit `store` against a local server with Store Requests on; the API check sends false.
  - `ReasoningEffortTests` was updated for the new `LLMService.body` signature.
  - Targeted run (`StoreRequestsTests|ReasoningEffortTests|AgentResponsesTests|SummaryImageTests|HTTPTransportTests|ProviderValidityTests` plus the temporary render test): 61 tests in 8 suites passed. Two earlier runs stopped while compiling another agent's in-progress files (`SmartSearchRuntime.swift`, `SmartSearchProgress.swift`); neither touched this change. No full suite or release build was run.
- **Lint.** `swift-format lint --strict` is clean on every changed file.
- **Not checked:** live requests to OpenAI with Store Requests on, and that they appear in Logs (no paid calls). The UI's visibility rule is covered by renders, not by an automated view test. Menus and switches were rendered, not clicked.

# Time spent

- Planning and reading: ~15 min (estimate)
- Coding and tests: ~30 min (estimate)
- Test and render runs: ~45 min elapsed, mostly waiting on SwiftPM's lock and two builds broken by another agent's files; the passing run took a few minutes
