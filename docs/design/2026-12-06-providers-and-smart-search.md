---
title: Connections, feature providers and Smart Search progress
date: 2026-12-06
status: part 1 implemented; parts 2–4 proposed
scope: swift-settings, swift-search
related:
  - docs/design/2026-12-06-library-storage-contract.md
  - docs/worklogs/2026-12-05-search-quality.md
  - apps/client-macos-swift/docs/UI_DESIGN.md
---

# Connections, feature providers and Smart Search progress

This design covers three requests from 2026-12-06:

1. Make provider settings consistent. Separate connections from the features that use them, add Smart Search as a default provider, make Summarization its own provider, and rename Local Search to Quick Search everywhere.
2. Show Smart Search progress on the results page, collapse the steps when the search finishes, and keep main-thread work small.
3. Add a provider switch inside the toolbar search field.
4. Show a short, cited answer beside Smart Search results (Part 4).

No app source has changed. Screens were captured offscreen from the production views with synthetic data; see [Evidence](#evidence).

## User intention

Recorded verbatim from the request (`tmp/agent-core/request.md`) and follow-up messages:

- "smart search is a provider that's added by default, providing search capability, settings configured by user, it also uses the OpenAI-compatible LLM connection, inherit or override with its own endpoint url or model. if OpenAI-compatible LLM is configured, then smart search should already work by default. the OpenAI-compatible LLM should only configure the connection, while summarization is a separate provider, with its own settings, like prompt. rename local search (from every where, all code) to quick search."
- "consistent, at a given layer of the app stack, similar features should be configured similarly. for other features I haven't pointed out if they have issues, propose and update them too."
- "the search interface should show agent execution progress, what keywords is it searching, how many results returned and reviewing, once completed search collapse the steps. elegant, animated, and take as little main thread resource as possible while elegant and beautiful, use apple's built in animation instead of asking main thread to do the work."
- Status line: "Found 36 matches in x.xxx seconds (3 turns, 8 searches)."
- "each search provider should have a very small icon on the right, inside the search bar, I can switch between them, default can be adjusted in general capability providers"
- "a switch should go back to the default selected in general for the next start (if I didn't close the app the choice should stay). if user wants to change the selected in general they can do it too"
- Smart Search answer, with the person's name replaced by a synthetic one: "however our smart search at the moment only shows a list of candidate results, just like quick search, but we should probably provide a design to show an answer as well. so for example if I ask \"Mira talks about user study topics\", it should just list show Mira talked about user study topics, maybe as a side panel? like AI Overview. with links to trigger play."

---

# Part 1: Connections and feature providers

Status: implemented on 2026-12-06; see [the worklog](../worklogs/2026-12-06-connections-and-providers.md). Decisions made after review take precedence over the text below:

- No Chat provider, Chat row or Chat default; Chat paragraphs below are superseded.
- RunPod and the Gday Meetings website each split into a connection and a provider.
- Smart Search has a **Limits** setting (turns 1–12, tool calls 4–64, time 30–300 seconds; defaults from `AgentLimits`: 6, 32, 90 seconds), replacing "Settings: none at first".
- Text Search stays a built-in provider with its **Enabled** switch, off by default; General's Search row lists it when it is on.
- The settings migration is the script `scripts/migrations/settings_connections.py`, run while the app is stopped, instead of `Core/SettingsMigration.swift`. The app moves the renamed Keychain items on its next launch.
- Provider keys are kebab-case kind keys (`this-mac`, `quick-search`, `summarization`). Only RunPod Transcription, which a library can hold more than once, adds 6 hex digits of its ID (`runpod-transcription-3f9a2c`).
- A library has one Summarization provider with the fixed key `summarization`; it switches connection and model and can't be removed. The migration merges every former OpenAI-compatible provider into it, keeping the default's ID, connection and model, and points queued work and prepared summaries at it. Other LLMs stay connections.
- Only complete connections and providers are used. One missing its endpoint, API key or model stays saved and editable, but General, Automatic resolution, the search field and the pipeline skip it, and its pane shows the reason.
- The API each model answers on (Responses or Chat Completions) is detected with one short request when a connection or custom endpoint is saved or refreshed, and saved with its date in the connection's model facts. The agent client starts with the saved API, falls back at run time if it is wrong, and saves the correction.

## Current inventory

### Provider kinds

| Kind (`ServiceProviderKind`) | Title | Capabilities | Added | Stored | Pane |
| --- | --- | --- | --- | --- | --- |
| `appleSpeech` | This Mac | Live Transcription, Transcription | Built in | Top-level `AppSettings` fields (`thisMacCapabilities`, `thisMacFavorAccuracy`, `thisMacCapabilityVersion`), not in `serviceProviders` | `ThisMacProviderView` |
| `speakerLabeling` | Speaker Diarization | Speaker Diarization | By default; one allowed | `serviceProviders` | `LocalSpeakerProviderView` |
| `localSearch` | Local Search | Search | By default (`searchDefaultsVersion` migration) | `serviceProviders` | `LocalSearchProviderView` |
| — | Library Text Search | Text search (not selectable in General) | Built in | Not stored | `LibraryTextSearchProviderView` |
| `openAICompatible` | OpenAI-Compatible LLM | Summarization | Manually | `serviceProviders` | `ServiceProviderPanel` |
| `runpod` | RunPod | Transcription, Speaker Diarization | Manually | `serviceProviders` | `ServiceProviderPanel` |
| `gdayWebsite` | Gday Meetings Website | Transcription, Speaker Diarization | Manually; one allowed | `serviceProviders` | `ServiceProviderPanel` |
| `filedrop` | Filedrop | File Transfer | Manually | `serviceProviders` | `ServiceProviderPanel` |

### Settings and where they live

| Setting | Stored on | Configured in | Scope | Default |
| --- | --- | --- | --- | --- |
| Endpoint URL, API key (Keychain), model | Provider | Provider pane, Connection | Per provider | Empty |
| Image Input (Automatic, Supports Images, Text Only) | OpenAI provider (`summaryImageOverride`, scoped to endpoint and model) | OpenAI pane, Connection section | Per provider | Automatic |
| Summary Prompt | OpenAI provider (`summarizationPrompt`) | OpenAI pane | Per provider | `SummaryPrompt.defaultInstructions` |
| Upload provider | RunPod provider (`uploadProviderID`) | RunPod pane, Audio Uploads | Per provider | None |
| Voice matching thresholds | RunPod and Speaker Diarization providers (`voiceMatching`) | Provider pane, Advanced | Per provider | 0.55 / 0.80 / 0.08 |
| Search model, Speaker Match Boost | Local Search provider (`localSearch`) | Local Search pane | Per provider | Granite 97M, 0.1 |
| Favor accuracy (live) | `AppSettings.thisMacFavorAccuracy` | This Mac pane | App | Off |
| Enabled capabilities | Provider (`enabledCapabilities`); This Mac in `AppSettings` | Provider pane, Capabilities | Per provider | All supported |
| Enabled | Provider (`isEnabled`) | Provider pane | Per provider | On |
| Default provider per capability | `liveTranscriptionProviderID`, `transcriptionProviderID`, `diarizationProviderID` (key `speakerDiarizationProviderID`), `summaryProviderID`, `searchProviderID` | General, Capability Providers | App | This Mac; none; Speaker Diarization; none; Local Search |
| Automatic steps | `showLiveTranscript`, `autoTranscribe`, `autoTranscribeEvenWithLiveTranscript`, `autoDiarize`/`autoDiarizeOnBattery`, `recognizeSpeakers`, `autoSummarize`, `autoExtractTodos` | General, Recording and After Recording | App | Mixed |
| First-provider bookkeeping | `initializedProviderCapabilities`, `explicitlyDisabledFeatures` | Implicit | App | — |

### How features choose a provider

- Recording pipeline steps name a key path: `PipelineStep(provider: \.summaryProviderID)`, and the same for transcription and diarization.
- `MeetingStore.summaryProvider()` resolves `summaryProviderID` for summaries **and** for meeting chat and People or Tag chat (`sendChat`, `sendContextChat`).
- To-do extraction parses the saved summary locally (`RecordingPipeline.actionItems`). It needs no provider, yet General shows it with Summarization health.
- Search uses `AppSettings.selectedSearchProvider`, which accepts only `localSearch` kinds. The results page has no mode override.
- `assignInitiallyHealthyProvider` fills an empty capability with the first healthy provider, except Search.

### Inconsistencies

1. **Feature settings on a connection.** The Summary Prompt and Image Input live on the OpenAI connection. A second LLM feature, such as Smart Search, would either inherit the summary prompt's home or need another copy of the connection.
2. **Hidden consumers.** Chat silently uses the Summarization provider. Turning off Summarization in the provider's capabilities also breaks chat, with an error that names summaries.
3. **Three storage shapes for providers.** This Mac lives in top-level `AppSettings` fields, Library Text Search is not stored, and the rest are in `serviceProviders`.
4. **Built-ins added inconsistently.** This Mac and Library Text Search are built in, Speaker Diarization and Local Search are added by default and removable, and LLM features need manual setup.
5. **Filedrop is a connection presented as a capability.** "File Transfer" appears as a capability toggle, but no feature chooses it; only RunPod references it.
6. **Health coverage differs.** `checkSelected` skips Search, and `assignInitiallyHealthyProvider` skips Search.
7. **Search provider list in General accepts any provider with `.search`, but submission accepts only `localSearch`.** A future search provider would show as selectable and then fail.
8. **Naming.** The kind is `localSearch`, the key is `quick-search`, the title is "Local Search", the header comment says "fast", and the worklog says "Fast search". `ProviderKey.localSearch` holds `"quick-search"`.
9. **Pane shapes differ.** OpenAI, RunPod, Gday website and Filedrop share `ServiceProviderPanel`, which branches by kind. Local panes each have their own layout, Save placement and readiness section.
10. **To-dos appear as a provider-backed feature.** "Automatically Extract To-Dos" shows Summarization readiness although it only needs a saved summary.

## Proposed model

Three layers, each configured the same way across its members.

| Layer | Answers | Lives in | Members |
| --- | --- | --- | --- |
| **Connections** | Where requests go and how they are authorized | Settings → Service Providers, Connections section | OpenAI-Compatible LLM, RunPod, Gday Meetings Website, Filedrop |
| **Providers** | How a feature is done | Settings → Service Providers, Providers section | This Mac, Speaker Diarization, Quick Search, Smart Search, Summarization, Chat, RunPod Transcription, Gday Meetings Website Transcription |
| **Behavior** | What happens automatically, and which provider is the default for each capability | Settings → General | Record, Recording, After Recording switches; Default Providers |

Rule for each layer: a connection never carries feature settings, a provider never carries credentials of a shared connection, and automatic switches live only in General.

### Connections

Every connection has the same fields:

| Field | Notes |
| --- | --- |
| `id`, `kind`, `name`, `isEnabled` | Same meaning as today |
| `endpoint` | Validated by `ProviderEndpoint` per kind |
| API key | Keychain, keyed by connection ID |
| `model` | OpenAI-compatible only: the default model features inherit |
| `reasoningEffort` | OpenAI-compatible only: the default reasoning effort features inherit; absent means Automatic (see [Reasoning Effort](#reasoning-effort)) |
| `modelFacts` | OpenAI-compatible only: image support, detected API and price per model, keyed by endpoint and model (replaces `summaryImageOverride`; see [Model prices](#model-prices)) |
| `uploadConnectionID` | RunPod only: a Filedrop connection |

The connection pane contains Name, **Enable This Connection**, Connection (endpoint, API key, model with the model list, **Reasoning Effort**), a status line with **Check Connection**, and **Used By**, which lists providers that use this connection and links to them. Checks send credentials only, as today.

Connections own no library folders, so they have no provider key.

### Providers

Every provider has the same shape:

| Field | Notes |
| --- | --- |
| `id`, `key`, `kind`, `name`, `isEnabled` | Key rules from the storage contract |
| `capabilities` | Capabilities this provider offers, from its kind. One provider may offer several when they run as one job, such as This Mac (live and recorded) and RunPod (transcription with diarization). |
| `connection` | `nil` for providers that run on this Mac. Otherwise a reference: `connectionID` (`nil` means **Automatic**, the default connection of the required kind), optional `endpoint` override, optional `model` override, optional `reasoningEffort` override. An endpoint override also needs its own API key, stored in Keychain under the provider ID. |
| `settings` | Kind-specific, typed |

Every provider pane uses the same sections, in this order. Sections without content are omitted.

```
┌ Provider pane ─────────────────────────────────────────────┐
│ [symbol] Summarization                                      │
│ Name            [Summarization                ]             │
│ Enabled                                           [on]      │
├ Connection ─────────────────────────────────────────────────┤
│ Connection      [Automatic (Office LLM)       ▾]            │
│ Endpoint URL    (•) Use Connection  ( ) Custom [         ]  │
│ Model           (•) Use Connection: model-a  ( ) Custom [ ] │
│ Reasoning Effort [Use Connection: Automatic   ▾]            │
├ <Feature settings> ─────────────────────────────────────────┤
│ …prompt, model downloads, ranking…                          │
├ Readiness ──────────────────────────────────────────────────┤
│ ✓ Ready                                        [Refresh]    │
├ Used in General ────────────────────────────────────────────┤
│ Default for Summarization · Automatically Summarize: On     │
│ [General Settings…]                                         │
├─────────────────────────────────────────────────────────────┤
│ [Save]                                                      │
└─────────────────────────────────────────────────────────────┘
```

Local providers show "Runs on this Mac" in Connection, followed by their model downloads. Worker providers (RunPod, Gday website) show their connection picker without overrides, because the worker defines the endpoint.

### Reasoning Effort

Added 2026-12-08 ([worklog](../worklogs/2026-12-08-reasoning-effort.md)). OpenAI-compatible connections and the LLM providers (Smart Search, Summarization) have a **Reasoning Effort** menu below Model.

| Where | Choices | Stored |
| --- | --- | --- |
| Connection | **Automatic**, then None, Low, Medium, High, Extra High | `reasoningEffort` on the connection, written only when chosen |
| Provider | **Use Connection: <connection's choice>**, then the same five levels | `connection.reasoningEffort` on the provider, written only when chosen |

- **Resolution.** Provider, then connection, then the task's own default. The effort override is independent of the model override, so a provider can run the connection's model at its own effort. `AppSettings.resolved(_:)` puts the effective choice on the resolved provider.
- **Automatic** keeps each task's default: Smart Search sends `low` on the Responses API, and on Chat Completions `none` for gpt-6 and gpt-5.6 (tools need it there) or nothing for other models. Summarization sends nothing.
- **Values** are the API values `none`, `low`, `medium`, `high` and `xhigh`, which OpenAI's Responses and Chat Completions APIs and OpenRouter accept. Each model accepts a subset. `minimal` (older GPT-5 models only) and `max` are not offered. An unknown stored value reads as Automatic.
- **A chosen effort is always sent.** On the Responses API, Automatic retries without reasoning when a model rejects it; a chosen effort instead fails with "<model> doesn’t accept Reasoning Effort <level>. Choose another effort in Service Providers." On Chat Completions, gpt-6 and gpt-5.6 reject tools with any effort other than None, so Smart Search continues with JSON replies at the chosen effort after one rejected request. Summarization declares no tools, so its Chat Completions requests take any effort the model accepts.
- **Show Steps** names the effort each run sent in its run details, such as "gpt-6-luna · high effort · 33k in · 842 out", or "reasoning off" for None.

### Model prices

Added 2026-12-08 ([worklog](../worklogs/2026-12-08-model-prices.md)). OpenAI reports tokens but no cost; OpenRouter reports `usage.cost`. To show a cost for direct OpenAI runs, the app keeps prices from LiteLLM's public price list (`model_prices_and_context_window.json`, the source ccusage uses).

- **When.** Only when the app retrieves an endpoint's model list (`MeetingStore.retrieveModelList`): the connection pane and a provider's Custom Model list. Panes share one download, and a list retrieved within the last hour is reused (the file is about 5 MB). Summarization's image check retrieves the model list without prices. Launch, health checks and searches never download prices. If the download fails, models keep their stored prices and the model list still loads.
- **Matching.** Exact names only. On `api.openai.com`, the listed ID with LiteLLM provider `openai`. On `openrouter.ai`, LiteLLM's `openrouter/<id>` entry, else for `vendor/name` or `~vendor/name` the entry for `name` whose provider is that vendor. Other endpoints get no price, because gateways and other hosts may charge their own rates.
- **Storage.** The in-memory model list carries a price for every listed model that matches. Settings store input, cached input and output prices per token with the retrieval date, only for models settings use (the connection's model and each LLM provider's resolved model), on the record that owns the endpoint: the connection's `modelFacts`, or the provider's own fact for a custom endpoint. Prices are written in the same settings write as a save, so a newly chosen model gets the price retrieved with the list it was chosen from; after a retrieval, a failed write restores the previous settings.
- **No erasing without a fresh answer.** Only a model looked up in a freshly retrieved price list can lose its stored price. A failed download, a summary's retrieval or a list that omits the model keeps it.
- **Model list ownership.** A provider shares its connection's model list only when it inherits the connection's endpoint and key; a custom endpoint, even at the same URL, has its own list. Model names are stored trimmed.
- **Image support.** The same lookup reads LiteLLM's `supports_vision` and stores it as a learned fact beside the price, under the same rules. Summarization's Image Input resolves: the person's choice, then the endpoint's model list (OpenRouter's input modalities), then the learned fact, else unknown. Its description adds "Detected from the endpoint’s model list." or "Detected from the LiteLLM model list." for automatic results. A summary's own model list retrieval never downloads the price list; it uses one retrieved within the hour, if any.
- **Settings.** Below the connection's **Model** and a provider's **Custom Model**: "USD 1.25 in · 0.125 cached · 10 out per 1M tokens". The tooltip names the source and retrieval date. No price, no row.
- **Run details.** A reported charge wins for each request. Otherwise the request's cost is estimated from the configured model's stored price: uncached input × input price, plus cached input × cached price (the input price when none), plus output × output price (output includes reasoning tokens). A run with any estimated request shows its total as an estimate, "≈ $0.035" (VoiceOver: "estimated cost $0.035"); a request with neither leaves the run's cost unknown. `smart_search_finished` logs `cost` or `estimatedCost`.
- **Limits.** Tiered prices above 272k tokens and priority or flex service tiers are not modeled.

### Provider catalog

| Provider (kind) | Key | Added | Connection | Settings | Readiness |
| --- | --- | --- | --- | --- | --- |
| This Mac (`appleSpeech`) | `this-mac` | Built in, not removable | This Mac | Live: Favor Accuracy. Speech models. | Speech assets installed |
| Speaker Diarization (`speakerLabeling`) | `speaker-diarization` | By default, one allowed | This Mac | Community-1 model. Voice matching thresholds. | Model installed |
| Quick Search (`quickSearch`) | `quick-search` | By default, not removable | This Mac | Search model. Speaker Match Boost. | Model installed |
| Smart Search (`smartSearch`) | `smart-search` | By default, not removable | OpenAI-compatible, Automatic | None at first (see below) | Connection ready and model set |
| Summarization (`summarization`) | `summarization` | By default | OpenAI-compatible, Automatic | Summary Prompt. Image Input for the resolved model. | Connection ready and model set |
| Chat (`chat`) | `chat` | By default | OpenAI-compatible, Automatic | None | Connection ready and model set |
| RunPod (`runpod`) | `runpod` | With a RunPod connection | That RunPod connection | Transcription languages (built in). Voice matching thresholds. | Connection and upload connection ready |
| Gday Meetings Website (`gdayWebsite`) | `gday-website` | With the website connection | That connection | Transcription languages | Signed in, capability present |

Notes:

- **Default-added LLM providers work out of the box.** Smart Search, Summarization and Chat exist from the first launch with connection **Automatic**. When the person adds an OpenAI-compatible connection with a model, all three become Ready, and the first-provider rule (below) makes them the defaults. Until then, each is Not Ready with "Add an OpenAI-compatible LLM connection." and a link that adds one.
- **Automatic** resolves to the only enabled connection of the kind, or the first one in the list when there are several. The pane shows which one it resolves to: "Automatic (Office LLM)".
- **Library Text Search** leaves the Service Providers list. Its FTS index remains and becomes a Smart Search tool (exact text). **Rebuild Text Index** moves to Data, beside the search index. This follows the 2026-12-06 decision that keyword search belongs to Smart Search.
- **To-dos** are not a provider. "Automatically Extract To-Dos" stays in After Recording, depends on "Automatically Summarize", and shows that prerequisite rather than Summarization readiness.
- **Voice matching thresholds** stay with the providers that produce speaker embeddings (Speaker Diarization, RunPod), because thresholds depend on the embedding space. They move from Advanced to a **Speaker Association** section, so the label says what they affect.
- **Filedrop** becomes a pure connection; the File Transfer capability toggle is removed.

### Smart Search

- Connection: OpenAI-compatible, Automatic by default. Endpoint URL and Model each offer **Use Connection** or **Custom**. A custom endpoint shows its own **API Key** field. **Reasoning Effort** offers **Use Connection** or a level.
- Tools: the Quick Search provider chosen as default, exact text search, and library reads (meetings, transcripts by time range, notes, summaries, people, tags, AGENTS.md), as defined by the agent core.
- Readiness: Ready when the resolved connection is enabled and a model is set. When Quick Search is not ready, Smart Search still runs and reports "Searching by meaning needs the Quick Search model." in its pane and as a step note.
- Settings: none at first. Turn, tool-call and time limits stay fixed in the agent core (`AgentLimits`: 6 turns, 32 tool calls, 90 seconds), because the person can stop a search at any time and the status line reports what it used. Add a setting only if logs show people need different limits. The search sub-task uses the library's AGENTS.md; no separate prompt field.
- Data privacy: Smart Search sends the query, People names (up to 300), and the passages it reads to the connection. The pane states this under Connection, matching Summarization's disclosure.

### Summarization

- Connection: OpenAI-compatible, Automatic, with endpoint, model and reasoning effort overrides.
- **Summary Prompt** editor with **Restore Default**, moved from the connection.
- **Image Input** (Automatic, Supports Images, Text Only), moved from the connection. It applies to the resolved endpoint and model and is stored in the connection's `modelFacts`, so another feature that uses the same model sees the same fact.
- Automatic behavior: "Automatically Summarize" and "Automatically Extract To-Dos" stay in General. The pane's **Used in General** section shows their state.
- Hold-Option **with Notes…** generation is unchanged.

### Chat

Chat gets its own provider so that turning off Summarization no longer breaks chat, and so errors name the right feature: "Choose a Chat provider in General settings." It has no settings now. Future chat work should run on the agent core.

### General: Default Providers

Rename the right column from "Capability Providers" to **Default Providers**. Rows: Live Transcription, Recorded Transcription, Speaker Diarization, Summarization, Chat, **Search**. Search lists Quick Search and Smart Search (any provider with the search capability that the app can run). **Configure Providers** opens Service Providers.

The first-provider rule applies to every row, including Search and Chat: a newly ready provider fills a capability that has never had a choice, and enables its related automatic step when the person has not turned it off. Search defaults to Quick Search; it does not switch to Smart Search automatically, because Smart Search sends data to a connection.

`checkSelected` checks every default, including Search and Chat.

### Service Providers list

Two sections in the existing sidebar list: **Providers** first, then **Connections**. The add menu (+) offers connections (OpenAI-Compatible LLM, RunPod, Gday Meetings Website, Filedrop) and providers that may have more than one instance (Summarization, Chat). Removing a connection asks for confirmation and lists the providers that use it; worker providers created with it are removed too, and LLM providers set to that connection return to Automatic.

## Quick Search rename

"Quick Search" replaces "Local Search", "Fast search" and "local semantic search" everywhere a person or a developer reads it.

| Area | From | To |
| --- | --- | --- |
| Kind raw value | `localSearch` | `quickSearch` |
| Provider key | `quick-search` (already) | unchanged |
| Kind title, default name | Local Search | Quick Search |
| `ProviderKey.localSearch` | — | `ProviderKey.quickSearch` |
| Provider config | `LocalSearchConfiguration`, field `localSearch` | `QuickSearchConfiguration`, field `quickSearch` |
| Controller | `LocalSearchController`, `store.localSearch` | `QuickSearchController`, `store.quickSearch` |
| Views | `LocalSearchProviderView` | `QuickSearchProviderView` |
| Search descriptor and data-flow target names | "Local Search" | "Quick Search" |
| UI copy | "Open Local Search Settings", "Add Local Search in Service Providers to search by meaning." | "Open Quick Search Settings", "Add Quick Search in Service Providers to search by meaning." |
| Tests | `LocalSearchConfigurationTests`, test names containing `LocalSearch` | Quick Search names |
| Docs | `UI_DESIGN.md` "Local Search setup", `UI_PREVIEW.md`, `README.md`, `docs/protocols/search.md`, search-quality worklog "Fast" | Quick Search |

`SemanticSearchProvider`, `SemanticSearchIndex` and similar names describe the retrieval method, not the product, and stay. Dated design documents and worklogs keep their historical wording, except the search-quality worklog, which is still in progress. Inventory at the time of writing: 211 `localSearch`, 21 `LocalSearchController`, 6 `LocalSearchConfiguration`, 2 `LocalSearchProviderView` occurrences in `Sources` and `Tests`.

`docs/writing.md` gains **connection** beside provider and capability: "Use **connection** for an endpoint and its credentials, **provider** for a configured way of doing a feature, and **capability** for the feature."

## settings.json migration

Pre-1.0: one migration step, run once inside the storage-contract migration, with no legacy decoders afterwards. The step needs the app because API keys move between Keychain items.

### New shape

```json
{
  "connections": [
    { "id": "…", "kind": "openAICompatible", "name": "Office LLM", "isEnabled": true,
      "endpoint": "https://llm.example.invalid/v1", "model": "model-a",
      "modelFacts": [{ "endpoint": "…", "model": "model-a", "supportsImages": true }] },
    { "id": "…", "kind": "runpod", "name": "RunPod", "isEnabled": true,
      "endpoint": "…", "uploadConnectionID": "…" },
    { "id": "…", "kind": "filedrop", "name": "Filedrop", "isEnabled": true, "endpoint": "…" }
  ],
  "providers": [
    { "id": "…", "key": "this-mac", "kind": "appleSpeech", "name": "This Mac", "isEnabled": true,
      "capabilities": ["liveTranscription", "transcription"], "settings": { "favorAccuracy": false } },
    { "id": "…", "key": "quick-search", "kind": "quickSearch", "name": "Quick Search", "isEnabled": true,
      "capabilities": ["search"], "settings": { "semanticModel": "granite97M", "speakerMatchBoost": 0.1 } },
    { "id": "…", "key": "smart-search", "kind": "smartSearch", "name": "Smart Search", "isEnabled": true,
      "capabilities": ["search"], "connection": { "connectionID": null } },
    { "id": "…", "key": "summarization", "kind": "summarization", "name": "Summarization", "isEnabled": true,
      "capabilities": ["summarization"], "connection": { "connectionID": "…", "model": null, "endpoint": null },
      "settings": { "prompt": null } },
    { "id": "…", "key": "chat", "kind": "chat", "name": "Chat", "isEnabled": true,
      "capabilities": ["chat"], "connection": { "connectionID": null } }
  ],
  "defaultProviders": {
    "liveTranscription": "…", "transcription": "…", "diarization": "…",
    "summarization": "…", "chat": "…", "search": "…"
  },
  "initializedCapabilities": ["…"],
  "explicitlyDisabledFeatures": ["…"],
  "autoTranscribe": false, "autoDiarizeOnPowerAdapter": true, "autoDiarizeOnBattery": false, "…": "…"
}
```

`prompt: null` means the default prompt, so default-prompt users get prompt improvements.

### Field mapping

| Current | New |
| --- | --- |
| `serviceProviders[]` kind `openAICompatible` | `connections[]` with the same `id`, `name`, `endpoint`, `model`, `isEnabled`. Keychain item stays (same ID). |
| … its `summarizationPrompt` | `settings.prompt` of the Summarization provider that uses this connection |
| … its `summaryImageOverride` `{endpoint, model, supported}` | `modelFacts[]` entry on the connection |
| … its `enabledCapabilities` without `summarization` | Summarization provider for it created with `isEnabled: false` |
| `serviceProviders[]` kind `filedrop` | `connections[]`, same `id`; `enabledCapabilities` dropped |
| `serviceProviders[]` kind `runpod` | Provider keeps `id`, `key`, `name`, `enabledCapabilities` → `capabilities`, `voiceMatching` → `settings.voiceMatching`. New connection (new UUID) gets `endpoint`, `isEnabled`, `uploadProviderID` → `uploadConnectionID`; the API key moves to the new connection's Keychain item. |
| `serviceProviders[]` kind `gdayWebsite` | Same split as RunPod; the website session is unchanged |
| `serviceProviders[]` kind `speakerLabeling` | Provider; `model` → `settings.model`; `voiceMatching` → `settings.voiceMatching` |
| `serviceProviders[]` kind `localSearch` | Provider kind `quickSearch`; `localSearch` → `settings`; name "Local Search" → "Quick Search" when unchanged |
| `thisMacCapabilities`, `thisMacFavorAccuracy` | This Mac provider record (`id` = `ThisMacProvider.id`, key `this-mac`) |
| `thisMacCapabilityVersion`, `searchDefaultsVersion` | Removed; the migration applies their effect |
| `liveTranscriptionProviderID` | `defaultProviders.liveTranscription` |
| `transcriptionProviderID` | `defaultProviders.transcription` |
| `speakerDiarizationProviderID` | `defaultProviders.diarization` |
| `summaryProviderID` (an OpenAI connection ID) | `defaultProviders.summarization` = the Summarization provider created for that connection |
| (none) | `defaultProviders.chat` = Chat provider using the same connection as the old `summaryProviderID`, when it was set |
| `searchProviderID` | `defaultProviders.search` |
| `initializedProviderCapabilities` | `initializedCapabilities`; add `chat` when `summarization` is present |
| key `autoDiarize` | `autoDiarizeOnPowerAdapter` |
| Other behavior fields | Unchanged |

### Summarization provider creation

1. For the connection named by `summaryProviderID`, create Summarization with key `summarization`, the old provider's **ID** (so queued tasks and the default stay valid), `connectionID` set to that connection, and its prompt.
2. For every other OpenAI connection whose prompt differs from the default and from step 1's prompt, create another Summarization provider (`summarization-2`, …) that uses it, so no custom prompt is lost.
3. When no connection was the default, create one Summarization provider with connection Automatic.
4. Connections that keep the old provider ID in step 1 receive a new UUID; their Keychain item moves.

### Library data

Summary generation records live in `providers/openai/summaries/` today and reference key `openai`. The migration renames that folder to `providers/summarization/` and rewrites references in `content.json` and history indexes, in the storage migration's transaction. Folders of other OpenAI connections with summary records move to the matching `summarization-N` folder. Quick Search keeps `providers/quick-search/`.

### Code sites

| File | Change |
| --- | --- |
| `Services/ServiceProviders.swift` | Split `ServiceProvider` into `Connection` and `ServiceProvider`; kinds `quickSearch`, `smartSearch`, `summarization`, `chat`; `ProviderKey.quickSearch`, `smartSearch`, `summarization`, `chat`; remove `ProviderKey.libraryTextSearch` from built-ins when Library Text Search leaves the list (keep the folder name reserved for its log); `OpenAISummaryProvider` takes a resolved connection; `ProviderConnectionChecker` checks connections |
| `Core/Models.swift` | `AppSettings`: `connections`, `providers`, `defaultProviders`; remove This Mac fields, `searchDefaultsVersion`, legacy decode branches |
| `Core/GeneralSettingsPolicy.swift` | Selection by capability through `defaultProviders`; first-provider rule includes Search and Chat |
| `Core/SettingsMigration.swift` (new) | One-off mapping above, Keychain moves, folder rename |
| `Services/ProviderCredentialPersistence.swift` | Keychain items for connections and for providers with a custom endpoint |
| `Services/ProviderHealth.swift` | Provider health resolves its connection; `checkSelected` covers all defaults |
| `Services/ProviderConfigurationEligibility.swift` | Eligibility per provider via its resolved connection |
| `Services/ProviderModels.swift`, `ProviderMetadataCache.swift` | Model lists per connection |
| `Core/SummaryPrompt.swift`, `Core/SummaryImages.swift` | Read prompt from the Summarization provider; image facts from the connection |
| `Core/MeetingIntelligence.swift` | `summaryProvider()` and new `chatProvider()`; chat stops using the summary provider |
| `Core/RecordingPipeline.swift`, `Core/ManagedTasks.swift`, `Core/ProviderTranscription.swift`, `Services/ProviderLanguages.swift` | Read defaults through `defaultProviders`; RunPod upload through its connection |
| `Core/DataPrivacy.swift` | Data-flow targets name the provider and its connection |
| `Core/LocalSearchController.swift` → `QuickSearchController.swift`; `Services/LocalSearchConfiguration.swift` → `QuickSearchConfiguration.swift`; `Services/SemanticSearchProvider.swift`; `Core/SearchIndexRebuild.swift`; `Core/ManagedTaskCommands.swift`; `Core/MeetingStore.swift` | Rename |
| `Core/LibrarySearch.swift`, `Services/SearchCoordinator.swift`, `UI/LibraryView.swift` | Submission chooses the session's active search provider (Part 3); Smart Search progress (Part 2) |
| `UI/ServiceProvidersView.swift` | Two list sections; `ConnectionPanel` extracted from `ServiceProviderPanel`; shared `ProviderPane` scaffold |
| `UI/LocalSearchProviderView.swift` → `QuickSearchProviderView.swift`; new `SmartSearchProviderView.swift`, `SummarizationProviderView.swift`, `ChatProviderView.swift` | Provider panes on the shared scaffold; Library Text Search view removed |
| `UI/ThisMacProviderView.swift`, `UI/LocalSpeakerProviderView.swift` | Shared scaffold; Speaker Association section |
| `UI/GeneralSettingsView.swift` | Default Providers column, Chat and Search rows, to-do prerequisite |
| `UI/DataSettingsView.swift` | Rebuild Text Index; Quick Search copy |
| `UI/LibrarySearchField.swift` | Provider switch (Part 3) |
| `UI/TaskQueueView.swift` | Rename |
| `Core/UIPreview.swift`, `Core/GeneralSettingsPreview.swift` | Synthetic connections and providers |
| `Core/AgentGuides.swift` | AGENTS.md text: provider keys `summarization`, `smart-search` |
| Tests | Settings decoding, policy, migration (each row above), rename |
| Docs | `UI_DESIGN.md` (Provider capabilities, Local Search setup, search sections), `UI_PREVIEW.md`, `README.md`, `docs/protocols/search.md`, `docs/writing.md` |

---

# Part 2: Smart Search progress

## Current screen

The results header holds the status line with a small spinner, **Show Ranking Details**, People chips and provider failures. While loading with no results, the table shows a centered "Searching…" spinner. `LibrarySearchSession` is an `ObservableObject`; every `@Published` change re-evaluates the whole `LibrarySearchResultsView`, including the `NativeSearchResults` representable. The status line already supports turns and searches (`SearchCompletionSummary`), currently worded "Found 36 matches in 4.120 seconds, using 3 turns and 8 searches."

## Layout

The step list sits directly under the status line, above People chips, inside the existing header. Results stay below. While Smart Search runs and no results exist, the table area is empty; the centered "Searching…" spinner is not shown, because the steps already show progress.

Running:

```
Searching…  2 turns · 5 searches   ◌                  ☐ Show Ranking Details   [Stop]
  ✓  ✦  Planning searches
  ✓  🔍 “budget review”                                           24 results
  ✓  🔍 “launch checklist” · Zora Vale                            18 results
  ◌  ❝❞ Exact text “Q3 budget”                                    Searching…
  ◌  📄 Reviewing 42 results
People: [Zora Vale]
──────────────────────────────────────────────────────────────────────────────
(results appear here when the search finishes)
```

Finished (collapsed):

```
Found 36 matches in 4.120 seconds (3 turns, 8 searches).   ☐ Show Ranking Details
› Show Steps
People: [Zora Vale]
──────────────────────────────────────────────────────────────────────────────
1  Synthetic planning meeting 1 …
```

Rendered mockups: `tmp/agent-core/design/mock-steps-running.png`, `mock-steps-collapsed.png`, and `mock-steps-failed.png` (a time limit reached during the last turn, shown expanded).

### Step rows

One row per agent event that a person can understand. Rows keep stable identities (tool call IDs), so updates change counts in place.

| Event | Row | Trailing text while running | Trailing text when done |
| --- | --- | --- | --- |
| Turn 1 started | ✦ "Planning searches" | — | — |
| Later turn started | ✦ "Reviewing *N* results" (results returned since the last turn) | Spinner only | — |
| Quick Search tool call | 🔍 query in quotes, followed by constraints such as a person or a date range | "Searching…" | "*N* results" |
| Exact text tool call | ❝❞ "Exact text “…”" | "Searching…" | "*N* results" |
| Read tool call (passages, transcript range, notes, people, tags) | 📄 "Reading *meeting title*, 12:30–14:10", "…, rows 40–80", "…, summary" or "Reading People"; a label read names the passage's meeting and time | — | "*N* passages" when counted |
| Commit tool call | ✓ "Kept from *meeting* and *meeting*" | — | "*N* passages" |
| Finished | Status line changes; no row | | |
| Failed | The running row shows ⚠︎ and a short reason | | "Timed out", "Couldn’t connect" |

Query text and titles truncate to one line in the middle (`truncationMode(.middle)`) with the full text in help. Symbols are SF Symbols: `sparkles` for model turns, `magnifyingglass` for Quick Search, `text.quote` for exact text, `doc.text` for reads. Status uses `checkmark.circle.fill`, a small native progress indicator, `exclamationmark.circle.fill` and `minus.circle`.

At most six rows are visible. When a seventh arrives, the earliest completed turn folds into one summary row that names what the turn did across its calls, such as "Turn 1 · 3 searches, 42 results", "Turn 2 · read 3 passages · kept 2" or "Turn 3 · exact text, 4 matches". A turn without searches never reads "0 searches". When summaries alone would pass six rows, the earliest ones combine into one, such as "Turns 1–19 · 40 searches, 400 results · kept 9". A wide current turn shows its first calls and then one "+N more" row. **Show Steps** still lists every row. The list never scrolls on its own.

**Show Steps** lists every row: each finished turn row carries that summary and its context size, followed by one row per call (each search query, each read with its meeting and range, each exact-text pattern with its scope, each commit). The rows scroll in an area of at most 260 points, shorter for a short run and laid out lazily, so Hide Steps and the results stay visible and resizing lays out only the visible rows.

### Status line

| State | Text |
| --- | --- |
| Running | "Searching… 2 turns · 5 searches" (counts update in place) |
| Finished | "Found 36 matches in 4.120 seconds (3 turns, 8 searches)." |
| Finished, no matches | "No matches found in 4.120 seconds (3 turns, 8 searches)." |
| Stopped | "Stopped after 2 turns and 5 searches. Showing 14 matches found so far." |
| Failed | "Couldn’t finish Smart Search after 2 turns and 4 searches." with **Try Again** and **Search with Quick Search** |
| Quick Search | Unchanged: "Found 100 matches in 0.412 seconds." |

Singular forms follow `SearchCompletionSummary` ("1 turn", "1 search", "1 match"). The finished Smart line repeats the Quick Search sentence and adds the turn and search counts in parentheses. It replaces the earlier "Searched in 3 turns and 8 searches, found 36 matches in 4.120 seconds."

### Collapse and expand

- When the search finishes, the step list collapses into **Show Steps**, using `AppDisclosureStyle` like other labeled expandable sections. The collapse starts after a 0.4-second delay in the animation itself, so the final checkmark is visible; no timer runs.
- **Show Steps** / **Hide Steps** toggles the list. The choice belongs to that search and survives Back to Search Results; a new search starts expanded.
- Failed, stopped and limit-reached searches stay expanded, so the step that ended the search is visible.
- **Stop** appears beside the spinner while Smart Search runs. Escape also stops when focus is in the results page. Stopping cancels the agent run; results gathered so far appear in Quick Search order.
- A newer submission cancels the running search; its steps are replaced without a cancelled state.

### Failure and cancellation

| Situation | Steps | Results | Actions |
| --- | --- | --- | --- |
| Model request fails before any search | One row "Planning searches" with ⚠︎ reason | None; error view with the reason | **Try Again**, **Search with Quick Search**, **Open Smart Search Settings** |
| Fails after some searches | Completed rows keep counts; failing row shows ⚠︎ | Results from finished searches in Quick Search order, with the failed status line | **Try Again**, **Search with Quick Search** |
| Time, turn or tool-call limit reached (`AgentOutcome.Ending.limit`) | Completed rows keep counts; the running row shows ⚠︎ "Timed out" or "Search limit reached", with a note | Results from finished searches in Quick Search order; the finished status line | — |
| Stopped by the person | Running rows show `minus.circle` "Stopped" | Results so far | — |
| Replaced by a new search | Removed | Replaced | — |
| Quick Search model missing | Note under the list: "Searching by meaning needs the Quick Search model." with **Download…** | Exact-text and read results only | — |

## Accessibility

- The step list is one accessibility container labeled "Search Steps". Each row combines its parts: "Searched “budget review”, 24 results", "Searching exact text “Q3 budget”".
- Announcements use `AccessibilityNotification.Announcement` at low priority, only at milestones: when a turn starts ("Searching for budget review and 2 more") and when the search ends (the status line text). Count changes are not announced.
- **Show Steps** exposes Expanded or Collapsed, per the disclosure rules.
- Reduce Motion: no row slide or collapse animation; rows and the collapsed state appear with an opacity change. Symbol effects are off; numbers change without the numeric transition.
- Status uses symbols and text, never color alone. Increased Contrast and Reduce Transparency need no special handling, because the list uses plain text on the reading surface.

## Animation and main-thread budget

The goal is a handful of small SwiftUI updates per second while the search runs, with all interpolation done by Core Animation in the render server.

### Event pipeline

```
AgentRun.events (background)       Progress reducer (actor)               Main actor
────────────────────────────       ────────────────────────               ──────────
turnStarted(turn:)        ──►      fold into SmartSearchProgress   ──►    progress.apply(snapshot)
toolStarted(activity)              (immutable value: rows, counts)        inside withAnimation
toolFinished(activity, result)     emit at most every 120 ms,             (one per emission)
finished / cancelled / failed      immediately at turn start and end;
                                   AsyncStream bufferingNewest(1)
```

- **Coalescing.** The reducer runs off the main actor and publishes whole snapshots through an `AsyncStream` with `.bufferingNewest(1)`. Bursts of tool results become one update. Turn starts and the final event publish at once.
- **Scoped observation.** The snapshot goes to a separate `@Observable` `SmartSearchProgressModel`, not to `LibrarySearchSession`'s `@Published` properties. Only `SmartSearchStepsView` and the status-line counts read it, so progress never re-evaluates the results table or People chips. The session publishes once when final results arrive, as it does today.
- **Stable identity.** `ForEach` uses tool call IDs; an update changes counts on existing rows and inserts at most a few rows.
- **No timers.** No `TimelineView`, no elapsed-seconds counter, no repeating main-actor task. The collapse delay is part of the animation.

### System animations

| Change | API | Notes |
| --- | --- | --- |
| Row appears | `.transition(.push(from: .bottom).combined(with: .opacity))` inside `withAnimation(.snappy)` | Opacity only with Reduce Motion |
| Count changes | `Text(count, format: .number).contentTransition(.numericText(value:))` | Also for turns and searches in the status line |
| Running → done | `Image(systemName:)` with `.contentTransition(.symbolEffect(.replace))` from the progress symbol to `checkmark.circle.fill` | Render-server symbol animation |
| Running indicator | Native small `ProgressView` (AppKit spinner) | No custom drawing |
| Collapse | `withAnimation(.smooth(duration: 0.35).delay(0.4))` toggling the disclosure | Immediate with Reduce Motion |
| Search field | Existing accent strip in `LoadingSearchField`, driven by Core Animation | Indeterminate while Smart Search runs |

`PhaseAnimator` and indefinite symbol effects such as `.pulse` are not used; the native spinner already signals activity, and repeating effects add work for little value.

### Event contract with the agent core

The agent core (`Sources/GdayMeetings/Agent/AgentLoop.swift`, in progress) already emits ordered `AgentEvent` values through `AgentRun.events`. The UI maps them as follows.

| `AgentEvent` | Fields used | UI effect |
| --- | --- | --- |
| `started(runID:)` | `runID` | Reset the progress model for this submission |
| `turnStarted(turn:)` | `turn` | "Planning searches" (turn 1) or "Reviewing *N* results" (later turns); turn count |
| `modelReplied(turn:toolCalls:usage:)` | `toolCalls` | Marks the turn row done; not shown otherwise |
| `toolStarted(AgentToolActivity)` | `id`, `name`, `summary` | New row; `summary` is the display text (query, constraints, target) |
| `toolFinished(activity, AgentToolResult)` | `count`, `summary`, `isError`, `payload` | Row count or error; searches count; reviewing count; `payload` passages kept for Stop and failure |
| `finished(AgentOutcome)` | `turns`, `toolCounts["search"]`, `result`, `duration` | Status line, final results, collapse |
| `cancelled(AgentOutcome)` | `turns`, `toolCounts` | Stopped status line; results from collected payloads |
| `failed(AgentOutcome)` | `ending`, `turns`, `toolCounts` | Failed status line; results from collected payloads |

Unknown tool names show `doc.text` and their `summary`, so new tools need no UI change. **Stop** cancels the run (`AgentRun.cancel()`); results gathered so far come from `toolFinished` payloads, so the core needs no extra command. The searches count in the status line uses the search tool's calls only.

---

# Part 3: Search provider switch in the toolbar field

## Design

A small provider symbol sits at the trailing edge inside the toolbar search field, left of the clear button. It shows the active search provider for this app session.

| Provider | Symbol | Placeholder |
| --- | --- | --- |
| Quick Search | `bolt` | "Quick Search" |
| Smart Search | `sparkles` | "Smart Search" |

Mockup: `tmp/agent-core/design/mock-search-field.png` (Quick Search, Smart Search with a query, open menu, Smart Search unavailable).

```
┌───────────────────────────────────────┐
│ 🔍 Quick Search                  ⚡︎  │   default
└───────────────────────────────────────┘
┌───────────────────────────────────────┐
│ 🔍 budget review with Zora     ⓧ  ✦  │   Smart Search, query entered
└───────────────────────────────────────┘
                     ┌──────────────────────────────┐
                     │ Search With                  │
                     │ ✓ ⚡︎ Quick Search             │
                     │   ✦ Smart Search ⓘ           │  (disabled; ⓘ hover: "Requires an LLM provider")
                     │ ──────────────────────────── │
                     │   Search Settings…           │
                     └──────────────────────────────┘
```

- **Interaction.** Clicking the symbol opens a native menu titled **Search With**, listing every search provider in the Default Providers Search row, with a checkmark on the active one. **Search Settings…** opens Service Providers at the active provider. Choosing a provider changes the symbol and placeholder; if the field has a query and Search Results is showing, the query runs again with the new provider.
- **Unavailable providers** stay in the menu, disabled, with a small `info.circle` after the title. Hovering shows "Requires an LLM provider". User decision (2026-12-06): keep the note minimal. There is no automatic fallback.
- **Help and accessibility.** Help: "Search With: Quick Search". The symbol is a button in the key view loop, labeled "Search Provider" with the provider name as its value; Space or Return opens the menu. The field also offers accessibility custom actions "Search with Quick Search" and "Search with Smart Search".
- **Implementation.** `LoadingSearchField` gets a custom `NSSearchFieldCell` that reserves trailing space in `searchTextRect(forBounds:)` and `cancelButtonRect(forBounds:)`, and a small borderless accessory control at the trailing edge. The symbol is an `NSImageView` updated with `setSymbolImage(_:contentTransition: .replace)`, so the change animates in the render server. The menu is an `NSMenu`; an unavailable item has an attributed title with the symbol and the reason as its tooltip. The loading strip is unchanged.

## Persistence

User decision (2026-12-06): the switch is session state.

- The active search provider starts as the General **Search** default at launch.
- A switch in the field stays for the rest of the app session, across searches, Search Results, back navigation and windows. It is kept in memory only and never written to settings.
- On the next launch, the field returns to the General default.
- Changing the default in General saves the default. If the person has not switched in the field during this session, the field follows the new default at once. If they have switched, their session choice stays until relaunch.
- If the active provider is removed or disabled, the field returns to the General default.
- Retry and Back to Search Results use the provider that ran that search, shown by its status line.

The session state lives on the object that already owns search for the app session (the `LibrarySearchSession` owner in `LibraryView`, or `MeetingStore` if windows share it), as `activeSearchProviderID: UUID?` with `nil` meaning "follow the default".

---

# Part 4: Smart Search answer

Status: implemented, with progressive results and a streamed answer (user decisions of 2026-12-06, round 2). Instruction tuning and the evaluation on a real-library clone belong to a separate evaluation pass.

## Current screen

Smart Search returns ranked meetings, like Quick Search. The finish arguments already carry a reason of at most 8 words per meeting and the start of its best passage, but the page shows only the result rows. A person who asks "Mira talks about user study topics" must open each meeting to learn what was said.

## Layout

The answer lives in a native trailing **inspector** on Search Results, titled **Answer**. The results list keeps its place and width rules; the answer sits beside it, so people can read the summary and still scan, play and open results.

```
┌ Search Results ───────────────────────────────── [🔍 Mira user study topics ⓧ ✦] [▯] ┐
│ Found 9 matches in 4.120 seconds (3 turns, 4 searches) ☐ Show Ranking │ ✦ Answer          ⧉ │
│ › Show Steps                                                          │ Mira Castell discussed │
│ People: [Mira Castell]                                                │ user studies in 3      │
│ ───────────────────────────────────────────────────────────────────── │ meetings.              │
│ 1  Onboarding research sync     ▬▬■▬▬▬  Mira: I'd like five…          │ Onboarding research…   │
│ 2  Design review: setup flow    ▬■▬▬▬▬  Mira: Three of five…          │ Mira Castell proposed… │
│ 3  Weekly product sync          ▬▬▬▬■▬  Mira: Can we repeat…          │ [▶ 12:34 Mira Castell] │
└───────────────────────────────────────────────────────────────────────┴────────────────────────┘
```

Mockups: `tmp/agent-core/design/answer/mock-answer-finished.png`, `mock-answer-writing.png` and `mock-answer-narrow.png`.

| Aspect | Design |
| --- | --- |
| Component | SwiftUI `.inspector(isPresented:)` on `LibrarySearchResultsView`, with `.inspectorColumnWidth(min: 280, ideal: 340, max: 440)`. The system supplies the divider, resizing, the toolbar placement and the show/hide animation. |
| Toggle | A toolbar button with `sidebar.trailing`, labeled **Show Answer** / **Hide Answer**, shown only on Search Results while the active provider is Smart Search. The **View** menu gets the same command. No new shortcut is proposed. |
| Who sees it | Smart Search only. Quick Search and Text Search have no answer, so the inspector and its toolbar button are absent. |
| Visibility | The inspector opens automatically when a Smart Search starts, if the detail column is at least 760 points wide and the person has not hidden it. **Hide Answer** is remembered for the app session, like the provider switch in Part 3; **Show Answer** restores it. |
| Narrow windows | When the detail column is narrower than 760 points (for example, the 900-point window with the sidebar showing), the inspector stays closed. The results header shows one row: the answer's lead sentence, truncated, and **Show Answer**, which opens the inspector over the results at its minimum width. The result rows then use their stacked layout below 580 points, as today. |
| Progress steps (Part 2) | Steps stay in the results header. The inspector does not repeat them. A final step row, "Writing answer from 5 passages", covers the finish turn. |
| Opened result | Opening a result or citation presents the shared meeting dialog as a sheet over the window. The inspector stays mounted behind it, so closing the dialog returns to the same answer and scroll position. **Show in Meetings** leaves Search Results; **Back to Search Results** restores the inspector state with the results. |
| Surface | The inspector uses the standard inspector background; answer text sits on it without cards or extra glass, following the quiet reading-surface rule in `UI_DESIGN.md`. |

Rejected: a card above the results. A card of three to five points pushes the first result below the fold in common window heights and competes with the step list for the header. It remains the narrow-window fallback as a single row.

## Answer content

```
✦ Answer                                              ⧉ Copy Answer
Mira Castell discussed user studies in 3 meetings.           ← lead, one sentence

Onboarding research sync                         18 Nov 2026 ← meeting, in result order
Mira Castell proposed five moderated sessions with new users
and a two-week recruiting window.
[▶ 12:34 (Mira Castell)]  [▶ 15:02 (Mira Castell)]           ← citations

Design review: setup flow                        25 Nov 2026
She shared study findings: three of five participants missed
the import step.
[▶ 04:10 (Mira Castell)]
…
Based on 5 passages that Smart Search read.
```

- **Shape.** One lead sentence, then one point per meeting. Each point has the meeting title (one line, middle truncation, full title in help), its date, one or two sentences, and one to three citations.
- **Order.** Points follow the meeting order of the result list, so the answer and results agree.
- **Citations.** Each citation is a button: `play.fill`, the passage start time (`12:34`, or `1:02:34` past an hour), and the transcript-style speaker chip of the person speaking at that time. The chip comes from the cited passage's saved speaker association, with the same deterministic color, border style and name as the transcript. Notes and summary citations show "Notes" or "Summary" instead of a time and chip.
- **Names in text.** The model writes names as they appear in the People Library, because the tools show resolved names. The app does not rewrite claim text; speaker chips come from library data, so a wrong name in the text is visible next to the correct chip.
- **Click.** A citation builds a `SearchDisplayResult` (meeting ID, passage kind, start, segment ID) and calls the existing `openSearchResult`: the meeting dialog opens at that passage and `playSearchResult` starts playback at its start. Recording in progress or missing audio opens without playback, as for results. The context menu offers **Play from 12:34**, **Show in Meetings** and **Copy Link**.
- **Footer.** "Based on *N* passages that Smart Search read." states the evidence. Dropped citations add "1 citation was removed because it didn't match a passage that was read."
- **Copy Answer** copies Markdown: the lead, then a bullet per point with citations written as `[Onboarding research sync 12:34]`.
- **No answer.** When Smart Search finds no relevant passage, the inspector shows `ContentUnavailableView` with "No answer found." and "Try different words, or search with Quick Search." with **Search with Quick Search**.

## Agent contract

### Citation references

The model can only cite passages it received. The run keeps a passage table, filled by tools as they return text:

- `search` labels each returned passage `p1`, `p2`, … in its text, in return order across the run. The label is added to the existing line, such as `p12. meetings/<folder>/transcript.jsonl [12:30-12:45] …`.
- `read` with a transcript time range labels each returned row the same way. Summary and notes reads get one label per heading section.
- Each entry records meeting ID, file kind, start, end, segment ID and speaker person ID. Text stays in the tool result only; the table never stores model text.
- A label is also a read position: `read` with `{"around":{"label":"p7"}}` returns the text around that passage, without a path.

### Bounded reads and passages

A transcript is summarized once; the agent reads pieces of it, never the whole file again.

- `read` returns about 3,000 characters by default and at most 12,000 per file (36,000 per call). `{"around":{…}}` anchors a piece at a line, time, label or text, with `before` and `after` sizes in characters.
- Pieces end at whole transcript rows and at whole lines elsewhere, preferring paragraph edges.
- Each read starts with its position: rows (or lines), times and length of the whole file, how much lies before and after, and ready-to-use `Earlier` and `Later` selectors that continue without gaps or overlap.
- `search` shows at most 500 characters per passage. Notes and summary passages show the part that matches most of the query's words. A passage already shown in the run is named without its text. The default is 10 passages per query.
- `grep` matches files as stored with a byte search, redacts only the lines it shows, and stops after 20 seconds with the matches found and the number of files searched.
- `list`, `read` and `grep` share the 36,000-character per-call cap; past it, `list` gives a cursor and suggests narrowing.
- Excerpts start and end at words: a window never begins or ends inside a word, and index text that itself starts mid-word skips to the next word.

### Staged and kept passages

User intention (round 9): "many of the search results were removed later, if we use commit results, they appear in search results list slightly later, but much more accurate." Modelled on the TREC-RAG agent's `commit_context`.

- **Commit tool.** `commit` takes passage labels, each with a few words on what it adds, and runs alongside other tools in a turn. A call is all or nothing: an unknown label or a missing reason returns an error and keeps nothing. Any label the run has shown can be kept, including one reduced to its label (round 10). Repeating a kept label is accepted and changes nothing; the first reason stays.
- **Staging.** Passages a search or read returns are staged. They stay in full for the next turn; before the turn after that, the loop replaces passages that weren't kept with one line per run of them, such as `[p51, p52 not kept; commit or read a label to restore]`. Kept passages keep their text. Committing a label the conversation no longer holds restores it: `AgentEvidence` keeps each passage's text from the moment a tool creates the label (a search hit, a transcript row, a notes section), as parts: a part is a range within the passage (characters of a search excerpt or of an oversized transcript row, lines of a Markdown section). A longer reread replaces the parts it contains, and for the same range the longer text stays, so a complete line replaces a capped read of it. Visibility and in-turn repeats key by part: a part counts as shown only when a retained segment covers its range, a covered part shown again in the same turn is named as `(text shown before)`, and commit restores only the parts the conversation doesn't hold. Visibility is separate: after each turn's results are fitted and after compaction, the loop tells `AgentEvidence` which labels the retained results show in full. A mention such as `p1 (text shown before)` doesn't count, and neither does a restored passage that fitting cut, so the next commit restores it again. Reading a label, or a search that returns the passage again, also shows its text again. Tool results carry their text in labelled segments (`AgentToolResult.segments`) so the loop can rebuild them; only tasks with `stagesPassages` do this.
- **Results.** The list shows only kept passages, in commit order, each with its reason above the excerpt. Raw search hits never show. When the answer arrives, its finish items order the list; meetings the answer left out drop out, and a listed meeting without a kept passage shows as the meeting itself. Stop and limits keep the kept passages. A run that kept nothing falls back to the passages it found, so Stop never shows an empty list after searching.
- **Citations.** An answer may cite only kept passages: the finish check rejects others with "Passage p2 wasn't kept…", the last turn drops them, and streamed drafts never show their chips. Instructions stay on v7; the commit tool's description carries the rule.
The table lives in the Smart Search task (a `SmartSearchEvidence` value built from `toolFinished` payloads), so the agent core needs only a way for tools to emit labels. Labels are short to keep output tokens low; IDs never repeat within a run.

### Finish arguments

The finish tool gains an optional `answer` beside the existing `items`:

```json
{
  "items": [{ "meeting": "meetings/<folder>", "reason": "Proposed study plan", "start": 754 }],
  "answer": {
    "lead": "Mira Castell discussed user studies in 3 meetings.",
    "points": [
      { "meeting": "meetings/<folder>",
        "text": "Mira Castell proposed five moderated sessions with new users and a two-week recruiting window.",
        "cite": ["p3", "p7"] }
    ]
  }
}
```

Instructions added to `v2.md` (subtractive; three lines):

- "When items are found, add an answer: one lead sentence, then one point per meeting, best first, at most 5 points."
- "Each point is one or two sentences under 30 words and cites 1–3 passage labels that support it. Cite only passages you read."
- "State only what the cited passages say. Omit answer when no passage answers the search."

### Budget, parallel search and time

- **Budget.** Context size and time are the working limits; turns and tool calls are safety nets (defaults 24 and 128, settable up to 50 and 256). Each turn ends its newest message with what remains, such as `[Budget: context 8200 of 100000 tokens; 61 seconds left. Safety limits: turn 3 of 24, 120 tool calls left.]`. Earlier messages keep their bytes, so the cached prefix holds; the system prompt never carries it.
- **Context limit.** `maxTotalTokens` (default 100,000, shown as **Context Limit**) bounds each request: the last reported input, plus what was appended since, plus the output cap. It is never summed across turns, as in the TREC-RAG harness. An ordinary turn leaves a quarter of the limit for its results, and a turn's results together, cut notes included, never take the room a finish turn needs (the output cap plus a small margin). Commit results are fitted first, so kept passages survive a full context, then the rest in call order, keeping room for each later call's short note; the first cut result says how to narrow the request, later ones read "[Cut to fit the context limit.]", or are empty when even that doesn't fit; when less remains, or when less than 15 seconds (a sixth of a short time limit) remain, the next turn offers only finish, so a run that reaches a limit still answers from its kept passages. The ending names the limit: "Context limit reached", "Time limit reached", "Turn limit reached" or "Tool call limit reached".
- **Settings.** Each limit is a number field with its unit and a stepper; typed values clamp into the range when the field commits, and help states the range. Context Limit and Time Limit come first; Turns and Tool Calls follow as safety limits.
- **Context profile.** Each request records its reported input, cached and output tokens and its bytes by part (`instructions`, `tools`, `input`, `calls`, `results.<tool>`, `notes`) in `AgentOutcome.contexts` and the trace. Show Steps adds each turn's context after its title, such as "8.2k tokens".
- **Parallel and batched search.** Instructions ask for independent tool calls in one turn. `search` takes `queries`; the Quick Search backend embeds them in one batch (`embedQueries`) and searches each vector, returning grouped results with shared passage labels.
- **Time.** The task input states the current local date and time with weekday and time zone (`Now: 2026-12-06 Sun 14:05 (Australia/Sydney).`). Dates in listings and search hits carry a relative phrase computed locally, such as `2026-12-04 Fri 10:00, last Friday morning`. One instruction line asks the model to mind the current time.

### Validation

The existing finish `validate` hook checks the answer before the run ends:

| Check | On failure, turns remain | On failure, last turn |
| --- | --- | --- |
| Every label exists in the passage table | Error back to the model: "Unknown passage p40." | Drop the label; drop a point left with none |
| Every label was kept with `commit` | Error back: "Passage p2 wasn't kept." | Drop the label |
| A point's labels belong to its meeting | Error back | Drop mismatched labels |
| At most 5 points, at most 3 labels each, lead present | Error back | Keep the first 5 points and 3 labels |
| Each point's meeting is in `items` | Add it to `items` after the last item | Same |

Text length is not rejected: it is enforced by instructions and measured in evaluation, because a rejection costs a full turn. The panel clamps nothing; if evaluation shows long points, the display limit becomes an open decision. Claims are not checked against passage text in the app; that is what the evaluation measures.

### Token policy

The user asked for brief output, and the measured design already favors input over output (about 21,000 input against 211 output tokens per run). Five points of at most 30 words plus a lead is about 170 words, roughly 230 output tokens. At observed gpt-6-luna speeds, this adds about 1–2 seconds to the last turn and about $0.0001 per search. Five points cover the result count that people scan at once; meetings beyond five stay in the results.

### Progressive answer

User decision (2026-12-06): "anything new things that would help user answer should show as soon as possible", and "the answer should stream where it's possible … we want to let the user progressively have better coverage of the answer." This supersedes the earlier "not streamed" proposal.

| Source | When it shows | How it is checked |
| --- | --- | --- |
| **Glance** | The agent calls the `glance` tool mid-run, in the same turn as further searches, when early passages already answer part of the search. Its arguments have the answer's shape. | The same citation checks as finish. Invalid citations are removed and reported back to the model ("Not shown: Unknown passage p40."). |
| **Streamed answer** | While the model writes glance or finish arguments, the reducer parses them with a tolerant partial-JSON reader (`AgentPartialJSON`) once per coalesced snapshot. | Text shows as it arrives. A citation chip appears only when its label is complete, exists in the passage table and belongs to the point's meeting. |
| **Final answer** | The finish answer after validation. | Full validation; points without valid citations are dropped. |

- **Why a tool and streaming.** Streaming alone starts only at the last turn; the glance tool lets the agent show what it knows after its first searches and keep digging. Both API paths stream function-call arguments, so streaming costs no extra request.
- **Identity.** Each point's identity is its position in the model's list. The final answer keeps the positions of the points it kept, so it replaces the draft in place. A new stream replaces a shown draft only once it has a point, so the answer never blanks between glance and finish.
- **Marking.** A draft shows "Still searching. This answer may change." with a small spinner at its end. **Copy Answer** is enabled for the final or kept answer only.
- **Animation.** Snapshots arrive at most every 120 ms. The answer change uses `.smooth(duration: 0.2)`; new points use `.opacity` combined with `.move(edge: .top)`, and new chips use `.opacity`. Reduce Motion turns these off.

### Progressive results

Results appear as the agent keeps passages (see Staged and kept passages), in commit order with their reasons. The final ranking (finish items) reorders them when the run ends. Provisional results are carried in the snapshot with a revision number, so snapshot comparison stays cheap and the step list doesn't re-evaluate for result changes.

### Results and answer together

The result list always shows when the run ends, as Part 2 defines. The answer adds to it and never replaces it. Results without an answer (model omitted it, or every point was dropped) show the inspector's "No answer found." state while the results remain.

## Lifecycle

| State | Results (Part 2) | Answer inspector |
| --- | --- | --- |
| Search starts | Steps expanded | Empty, with "Searching…" and a small spinner |
| First search returns | Provisional results appear | Unchanged |
| Glance shown, or answer streaming | Results re-rank as searches finish | Draft answer with checked citations and "Still searching. This answer may change."; VoiceOver announces "First answer shown" once |
| Finish turn running, nothing streamed yet | Step "Writing answer from *N* passages" | "Writing answer…" with placeholder lines |
| Finished with answer | Final ranking; steps collapse | Final answer replaces the draft in place; VoiceOver announces "Answer ready" |
| Finished, no answer | Results or empty state | "No answer found." |
| Stopped | Results so far (decided) | The draft so far, marked "Stopped before the answer was finished."; without a draft, "Stopped before an answer was written." |
| Stopped while preparing | Ends at once, before any request | "Stopped before an answer was written." |
| Limit reached | Results from finished searches | Answer if the forced finish produced one; otherwise the draft marked incomplete, or "Smart Search reached its limit before writing an answer." |
| Failed | Part 2 failure states | "Couldn’t write an answer." with **Try Again** |
| Try Again | Reruns the search | Resets with the run |
| New query | Replaced | Replaced; the old answer disappears without a cancelled state |
| Provider switched to Quick Search | Reruns with Quick Search | Inspector and its toolbar button are removed |
| Back to Search Results, or closing the meeting dialog | Retained | Retained, with scroll position, for the same search |
| Library changed since the search | Unchanged until a new search, as today | A citation whose meeting was deleted shows as disabled with help "This meeting is no longer in the library." |

The answer is held in memory on the search session with its results and is never written to the library. Stale-result protection reuses the run ID: an answer applies only when its run ID matches the session's current submission.

### Main-thread budget

Partial-JSON parsing, validation and evidence lookup run in the progress reducer off the main actor (Part 2), at most once per 120 ms snapshot. The main actor receives immutable `SmartSearchAnswer` values. The inspector observes a separate `@Observable` answer model, so a growing draft does not re-evaluate the results table or the step list. Answer text renders through the app's Markdown reading renderer (`MarkdownReadingRenderer`, the summary renderer) in a non-scrolling text view per lead and point; each renders only when its own text changes, so a snapshot re-renders only the growing point. The measured cost is in the Smart Search worklog.

## Accessibility

- The inspector is a landmark region labeled "Answer". The lead, each point and each citation are separate elements in reading order.
- A citation's label reads "Play Onboarding research sync at 12 minutes 34 seconds, Mira Castell speaking"; its hint: "Opens the meeting and plays from this point."
- Citations are buttons in the key view loop; Tab moves between them, Space or Return activates.
- "Answer ready" is announced once at low priority, after the Part 2 completion announcement.
- Reduce Motion: the answer appears without the opacity transition. Placeholder lines do not shimmer in any mode.
- Text uses system styles and supports larger text sizes without truncating claim text.

## Data privacy

The answer adds no new data flow. It is produced in the same run's finish call, from passages already sent and already recorded per meeting by `AgentMeetingDataRecorder`. The finish turn sends the conversation again, which the recorder already treats as the same disclosure within a run. The search log records answer counts (points, citations, dropped citations, output tokens) and never answer text. The Smart Search provider pane's disclosure gains: "Smart Search also asks the model to write a short answer from the passages it read."

## Evaluation plan

Extend `experiments/agent-search/` on the synthetic library with gpt-6-luna, native tools, reasoning off. No paid calls have run for this part.

| Addition | Detail |
| --- | --- |
| Labels | For person-and-topic, specific, hard and Chinese queries (about 25), add `facts` (2–4 short gold statements) and `support` (meeting key and time range per fact) to `queries.json`. No-answer queries expect no answer. |
| Generator | Add one synthetic person whose topic spans three meetings, with one decoy meeting where another person discusses the same topic, to test speaker attribution. |
| Citation validity | Share of cited labels found in the passage table before validation; dropped and corrected citations per query. |
| Citation support | Share of citations whose passage overlaps a gold `support` range, and judge-rated support: does the cited passage text entail the claim? |
| Faithfulness | Share of claims fully supported by their cited passages, judged by a stronger model (gpt-6-sol) from claim and passage text only. |
| Coverage | Share of gold facts stated in the answer. |
| Attribution | Share of claims about a named person whose cited passages are spoken by that person. |
| No answer | Share of no-answer queries with no answer. |
| Cost of brevity | Words and output tokens per answer, finish-turn seconds, and cost and MRR against v4 without answers. |
| Ablations | Answer in finish versus a separate answer turn; with and without validation errors sent back; at most 3 versus 5 points. |

Estimated spend: about $0.001 per agent run and $0.01 per judged query; two runs of 51 queries plus ablations stay under $3. Results go into `RESULTS.md` as an integrated update.

## Open decisions

1. **Inspector or top card.** Proposed: trailing inspector, with a one-row summary in narrow windows. Alternative: a collapsible card above results everywhere.
2. **Open automatically.** Proposed: open on each Smart Search when the window is wide enough, unless hidden this session. Alternative: open only on **Show Answer**.
3. **Answer for every query.** Proposed: answer whenever results exist. Alternative: answer only for question-like queries (who, what, why, talks about), saving the finish-turn time on keyword searches.
4. **Streaming.** Decided (round 2): stream the answer, show a checked glance mid-run, and show results as searches return.
5. **Limits.** Proposed: 5 points, 30 words each, 3 citations each. Should these follow the Smart Search limits setting from Decision 3, or stay fixed?
6. **Citation click.** Proposed: open the meeting dialog and play, matching result rows. Alternative: play in place without opening the dialog, and offer **Open Meeting** in the context menu.
7. **Copy and keep.** Proposed: **Copy Answer** only, never saved. Alternative: save to a meeting's notes or keep answers in search history.

---

# Decisions

Answered by the user on 2026-12-06:

1. **RunPod and Gday website as provider plus connection.** Accepted.
2. **Chat as its own provider.** Rejected. The user's direction: "I don't really want to chat provider, instead, i want a button to launch a local preferred terminal with codex / claude, or gui application focusing on the library, users can ask from there. in the future the website will provide an mcp server which can be used by more mobile agents easier." Follow-up: "yes, we should remove the in app chat completely." The in-app chat and its storage (`context-chats.json`) are removed; a launcher replaces them. Its design is pending.
3. **Smart Search limits.** Limits stay, with a setting in the Smart Search provider pane ("yes we should limit and provide a setting in provider"). Defaults remain `AgentLimits` (6 turns, 32 tool calls, 90 seconds).
4. **Search field symbols.** `bolt` for Quick Search and `sparkles` for Smart Search. Accepted.
5. **Stop behavior.** Stop shows the results gathered so far. Accepted.
6. **Library Text Search.** Kept and renamed **Text Search**. The user: "if it can search normally and show the results, it should be kept, with an enabled checkbox in library, when not enabled, it won't show in the switch, when enabled it shows up. yes call it text search." Text Search stays in the Service Providers list with an **Enabled** checkbox; the search-field switch lists it only while enabled. Its rebuild stays in its pane.

# Evidence

Rendered offscreen from production views with synthetic data, light appearance, under ignored `tmp/agent-core/design/`:

| File | Content |
| --- | --- |
| `current-search-results.png` | Search Results header and rows |
| `current-general.png` | General settings with synthetic RunPod, Filedrop and LLM providers |
| `current-provider-openai.png` | OpenAI-compatible pane: connection, Image Input, Summary Prompt, Capabilities |
| `current-provider-runpod.png` | RunPod pane |
| `current-provider-this-mac.png` | This Mac pane |
| `current-provider-library-text.png` | Library Text Search pane |
| `mock-*.png` | Mockups for Parts 2 and 3, drawn with SwiftUI for this document only |
| `answer/mock-answer-*.png` | Part 4 mockups: finished answer, finish turn in progress, narrow window. Drawn offscreen with production-style SwiftUI by `answer/render.swift`; synthetic people and meetings |

The Local Search pane was not rendered, because the synthetic provider settings replace the default providers; its layout is described from `LocalSearchProviderView`. The ⌘1 and ⌘2 labels in `mock-search-field.png` are illustrative; this design proposes no shortcuts, because the library window may already use them.

Limits: offscreen rendering omits switch tint and some surfaces, shows no animation, and was not checked in Dark appearance, with VoiceOver, or with Reduce Motion. The mockups are static; motion, timing and main-thread cost need checking in the implementation.
