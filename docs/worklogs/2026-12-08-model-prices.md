---
title: Model prices from LiteLLM for cost estimates
date: 2026-12-08
status: implemented
scope: swift-settings, swift-search
related:
  - docs/design/2026-12-06-providers-and-smart-search.md
  - docs/worklogs/2026-12-06-smart-search.md
  - docs/worklogs/2026-12-08-reasoning-effort.md
---

# Problem

OpenAI's API returns token counts but no cost; only OpenRouter adds `usage.cost`. Smart Search runs on a direct OpenAI connection therefore showed no cost in run details.

# User Intention

"let's have a price table for some official models, their pricing don't change often. we should have their price at the moment of model selection in settings, "pnpm dlx ccusage --since 20261201" is using litellm pricing source, we can use that as well. but only updated at the moment of retrieving model list from endpoint api models"

# Implemented solution

- **Price source** (`Services/ModelPrices.swift`, new). `ModelPriceList` downloads LiteLLM's `model_prices_and_context_window.json` (checked 2026-12-08: about 5.4 MB, 7,345 entries; fields `input_cost_per_token`, `output_cost_per_token`, `cache_read_input_token_cost`, `litellm_provider`). The request sends no user data or credentials and goes through `ServiceHTTP` so it appears in the network log ("LiteLLM", "model prices"). `ModelPriceSource` (actor) shares one download among panes and reuses a list retrieved within the last hour; a failure returns nil.
- **Matching** (`ModelPriceList.match`), exact names only: on `api.openai.com`, the bare ID with LiteLLM provider `openai`; on `openrouter.ai`, LiteLLM's `openrouter/<id>` entry, else for `vendor/name` or `~vendor/name` the entry `name` (or `vendor/name`) whose provider is that vendor. Other endpoints get no price.
- **When**: only in `MeetingStore.retrieveModelList`, which replaces the direct `ProviderModelList.fetch` calls in the connection pane, the provider pane's custom model list and Summarization's image check (the latter only when image support is unknown, and then with `downloadingPrices: true`, superseding the earlier no-download rule: that check is itself a model-list retrieval). Health checks, launch and searches never fetch prices. Without a snapshot (not requested or failed), listed models keep their previously known price.
- **Storage**: `ProviderModel.price` (in-memory model list cache, every listed model with a match) and, in settings.json, a price only for models settings use, on the record that owns the endpoint: `ModelFact.price` on the connection, or `ServiceProvider.customModelFact` for a custom endpoint. `withModelPrices(_:)` computes the update; `saveConnection`, `saveProvider` and the leave-with-changes save apply it in their single write, and `recordModelPrices()` applies it after a list retrieval, restoring the previous settings if the write fails. Prices of models no longer used are dropped. `ModelPrice` holds input, cached input (optional), output per token and `retrievedAt`.
- **Model list ownership** (`AppSettings.modelListID(for:)`). It used to receive a resolved provider, whose endpoint is always filled from its connection, so it always returned the provider's own ID: the provider pane and Summarization never shared the connection's list, and price recording looked in the wrong list for a provider's custom model. It now takes the provider as stored or drafted: the connection's list when the provider inherits the connection's endpoint and key, otherwise the provider's own (see the Codex review, finding 6).
- **Image support** (added at the coordinator's request after a summary failed on a direct OpenAI connection). OpenAI's `/v1/models` returns only `id`, `object`, `created` and `owned_by`, so official models had unknown image support and a summary of notes with images failed with "This model’s image support is unknown…". The price lookup now also reads LiteLLM's `supports_vision` (`ProviderModel.listImageSupport`, `ModelFact.learnedImageSupport`), with the same matching, timing and keep-on-failure rules as prices. `SummaryImageSupport.resolution` applies the person's choice, then the endpoint's modalities, then the price list, else unknown. The Summarization pane's Image Input description adds "Detected from the endpoint’s model list." or "Detected from the LiteLLM model list." when automatic.
- **Drafts keep facts**: `ServiceConnection.keepingFacts(of:)`; connection drafts, `hasChanges`, `applied(to:)` and `saveConnection` keep the saved connection's model facts, because the app records facts (APIs, prices) while a draft is open and the pane edits none. Provider health's configuration fingerprint now keeps only image support, so recording prices doesn't discard readiness.
- **Settings UI**: `ModelPriceText` (in `UI/ModelComboBox.swift`) below the connection's Model and the provider's Custom Model: "USD 1.25 in · 0.125 cached · 10 out per 1M tokens"; the source and retrieval date are in the tooltip; VoiceOver reads "Price per million tokens in US dollars: …". No price, no row.
- **Cost**: `AgentUsage.costIsEstimate`. `OpenAIAgentModelClient` estimates a reply's cost from `AgentConnection.price` when the reply reports none: uncached input × input + cached × (cached price or input price) + output × output (output includes reasoning tokens). Billed cost wins per reply. A total is an estimate when any part is; unknown when any part has neither (unchanged). Run details show "≈ $0.035", VoiceOver "estimated cost $0.035". `smart_search_finished` logs `cost` (billed) or `estimatedCost`. `SmartSearchConfiguration.price` carries the stored price; `LibraryView.submitSmartSearch` passes it.

# Reasoning

- **Only used models in settings.json.** The caller's design stored prices for every listed model. OpenRouter lists hundreds and gateways up to 5,000, which would bloat settings.json; the in-memory list already carries prices for every listed model, which is what the pane shows at selection time. Settings keep the chosen models' prices, which the estimate needs.
- **Known hosts only.** Other OpenAI-compatible endpoints (Azure, gateways, local servers) may charge different rates; no price is better than a wrong one.
- **Hour-long reuse.** The list is about 5 MB and panes list models on open; reuse avoids repeated downloads while still updating only at list retrieval.

# Codex review

A Codex review (gpt-6-astra, high effort, run by the main agent) raised six P2 findings; the main agent confirmed them, and each is fixed at its owning layer with a regression test in `ModelPriceTests`.

| Finding | Fix | Test |
| --- | --- | --- |
| 1. A failed price download, or a summary's retrieval, erased a used model's price when the list lacked a price for it. | `ProviderModel.priceChecked` marks values looked up in a fresh price list. Only a checked result replaces a stored value; carried-over values fill gaps; a model the list omits keeps its value. | `discoveryWithoutAFreshPriceListKeepsUsedPrices` |
| 2. After switching a provider's custom endpoint, the pane could show the previous endpoint's price. | `DisplayedModelList` tags the shown list with its owner and endpoint, clears it when that changes, ignores late results for the old list, and supplies a price only for the current identity. | `displayedListsBelongToOneEndpoint` |
| 3. A provider with its own endpoint and no connection couldn't keep a price. | The record that owns the endpoint owns the price: `ServiceProvider.customModelFact` for a custom endpoint, persisted in its connection reference. `AppSettings.listFact(for:)` reads it. | `standaloneCustomEndpointsKeepTheirPrice` (save, settings round-trip, another model) |
| 4. A padded model name failed exact matching and could lose its price. | Model names (and provider endpoints) are trimmed on save, in the leave-with-changes save and when older settings are decoded. Matching stays exact. | `paddedModelNamesAreStoredTrimmed` |
| 5. A failed price write was kept in memory as if saved. | Saves apply prices in their single write; a retrieval's write that fails restores the previous settings (the error shows through `errorMessage`), so a later retrieval tries again. | `failedPriceWritesLeaveSettingsUnchanged` |
| 6. A provider at the connection's URL with a different key shared the connection's list. | A provider shares the connection's list only when it inherits both endpoint and key, that is, when it has no custom endpoint. Cache keys stay IDs and endpoint hashes. | `providersShareTheConnectionsListOnlyWhenInheritingEndpointAndKey` |

A second Codex pass raised two more P2 findings, both confirmed against the code and fixed:

| Finding | Fix | Test |
| --- | --- | --- |
| 7. A Text Only choice made while the model name was padded was lost: the image draft held the padded name, and both the leave-with-changes save and the pane's Save matched or stored it against the trimmed provider, so automatic detection could turn images on. | `ProviderDraftCoordinator.imageTarget` trims the provider before resolving, so image drafts are created, matched and saved with the trimmed endpoint and model. | `paddedModelKeepsTextOnlyThroughLeaveWithChangesSave`, `paddedModelKeepsTextOnlyThroughPaneSave` |
| 8. With no list in memory and a failed price download, the carried-over value came from any owner with the same endpoint and model (first in array order) and replaced the list owner's newer fact. | The fallback reads only the list's own owner (`ownedListFact(listID:…)`), and without a checked result the owner's stored values win; carried-over values only fill gaps. | `failedRefreshKeepsEachOwnersOwnFacts` |

Provider drafts now keep the saved provider's recorded fact (`keepingRecorded(of:)`), as connection drafts keep facts, so a recorded price never makes a draft look changed or gets overwritten by one.

# Technical debt

- ~~**Image support learned only through settings retrieval.**~~ Resolved by the main agent: when a summary finds image support unknown, its model-list retrieval also refreshes the price list (reused within the hour), so official OpenAI models resolve on the first summary.
- **Tiered prices not modeled.** LiteLLM's `*_above_272k_tokens` and priority or flex tiers are ignored. Accepted because default Smart Search requests stay well below 272k tokens. Consequence: a request above that size on a tiered model (Context Limit allows 500k) is underestimated. Remediation: store the above-threshold prices in `ModelPrice` and apply them per request when the input exceeds the threshold.

# Notes

- **Design doc.** New "Model prices" section and the `modelFacts` row in `docs/design/2026-12-06-providers-and-smart-search.md`. The Smart Search worklog's "Prices are never estimated" is marked superseded.
- **Renders** (offscreen, synthetic, connection disabled so nothing is contacted; temporary harness deleted): `tmp/model-prices/before-*.png` and `after-*.png` for the connection and Smart Search panes (light and dark) and run details with an estimate. `after-run-details-unknown-*` shows a run with no cost, which looks as before. The test process's locale formats the estimate as "≈ USD 0.03"; en_US shows "≈ $0.03". `before-run-details-dark` lacks a background (harness bug, fixed for the after renders).
- **Tests.** New `ModelPriceTests` (14 tests): parsing a synthetic LiteLLM excerpt (skipping entries without token prices or provider, booleans, negatives); matching on OpenAI, OpenRouter (own entry, vendor prefix, `~` alias) and other hosts, with negatives for similar names, `:free`, bare IDs on OpenRouter and other vendors; pricing with and without a snapshot; retrieval storing prices for listed models and recording only used ones, with one download reused; failed price download and failed model list keeping prices; saving recording a provider's chosen model and dropping an unused one; provider lists sharing the connection's list; nothing but list retrieval downloading prices; decoding older facts and round-tripping prices; drafts and readiness ignoring recorded facts; estimate math with cached and reasoning tokens; billed cost winning in the client and unknown without a price; estimated totals and text; per-million text. Targeted run: 145 tests in 12 suites passed (price, agent, Smart Search, provider, Reasoning Effort, summary image, progressive suites and the render harness).
- **Full suite:** before the review fixes, 2,168 tests in 323 suites passed (about 6 minutes plus a 35-second build). Not rerun after them: the coordinator asked for targeted runs only (fan noise) and will run the full suite once at the end.
- **After the review fixes and image support:** `ModelPriceTests` has 22 tests (the six review regressions, plus `officialOpenAIModelsGetImageSupportFromThePriceList`, `imageSupportPrecedence` and `failedPriceListKeepsLearnedImageSupportAndSummariesDontDownload`). Targeted run (price, summary image, provider model, provider validity, Reasoning Effort, agent Responses, Smart Search commit suites): 110 tests in 10 suites passed. A first run failed in `SummaryImageTests` because the new `priceChecked` key was required when decoding a model list; it is now left out of `ProviderModel`'s coding, because it describes only this session's retrieval. After that run, swift-format reflowed two files and one `guard` was wrapped for line length (formatting only, not rebuilt). After the second review: `ModelPriceTests` has 25 tests; the same targeted run passed 113 tests in 10 suites, and strict lint is clean on the changed files.
- **Lint.** `swift-format lint --strict` is clean on every changed file.
- **Price list checked 2026-12-08:** about 5.4 MB, 7,345 entries, served with `max-age=300` and an ETag.
- **Not checked:** a live download inside the app, a real OpenAI or OpenRouter run, interaction in a running app, VoiceOver. No release build (the caller owns handoff).

# Time spent

- Reading instructions, design and code: ~25 min (estimate)
- Coding: ~30 min (estimate)
- Builds and renders: ~4 runs, ~3–5 min each
- Resume: bug fix, tests, lint and docs ~30 min; targeted test run ~3 min; full suite ~7 min
- Worklog and design doc: ~15 min
- Codex review fixes and image support: ~45 min coding; targeted runs ~3–4 min each (3 runs, one stopped by another agent's deleted file)
