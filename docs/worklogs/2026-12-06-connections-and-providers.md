---
title: Connections and feature providers
date: 2026-12-06
status: implemented
scope: swift-settings, swift-storage
related:
  - docs/design/2026-12-06-providers-and-smart-search.md
  - docs/design/2026-12-06-library-storage-contract.md
  - docs/worklogs/2026-12-06-quick-search-rename.md
  - docs/worklogs/2026-12-06-smart-search.md
---

# Connections and feature providers

## Problem

One provider record held both an endpoint with its credentials and the settings of the feature that used it. An OpenAI-compatible provider owned the Summary Prompt and image support, so Smart Search had nowhere to keep its own settings and couldn't share the connection. RunPod and website providers mixed endpoint, upload and capability settings, and This Mac was a special case outside the provider list. General called its column "Capability Providers" and had no Search row.

## User Intention

From the design request: "smart search is a provider that's added by default, providing search capability, settings configured by user, it also uses the OpenAI-compatible LLM connection, inherit or override with its own endpoint url or model. if OpenAI-compatible LLM is configured, then smart search should already work by default. the OpenAI-compatible LLM should only configure the connection, while summarization is a separate provider, with its own settings, like prompt." And: "consistent, at a given layer of the app stack, similar features should be configured similarly."

Decisions after design review, which override the design text:

- RunPod and the Gday Meetings website each split into a connection and a provider.
- No Chat provider.
- Smart Search limits (turns, tool calls, time, and in round 2 Max Tokens for input plus output across the run) are set in its pane, with defaults from `AgentLimits` (6, 32, 90 seconds, 100,000 tokens).
- Text Search stays built in, controlled by `isTextSearchEnabled`, off by default.
- Search symbols: `bolt` for Quick Search, `sparkles` for Smart Search, `text.magnifyingglass` for Text Search.
- Testing must not read API keys or passwords from the Keychain; the app moves Keychain items on its first launch after migration.

Round 2, after review:

- Provider keys: "provider keys should be unique, so "openai" is not good, "openai_compatible_llm" is better, and for providers that can be added twice, each one needs a stable hex appended to it as the provider instance key and when named as lib folder." Keys keep the existing kebab-case style for consistency (`quick-search`, `summarization-3a2bcf`).
- Default worker provider names: "RunPod Transcription" for the provider and "RunPod" for the connection; the same pattern for the website.
- Sidebar subtitles return for providers, such as This Mac's "Live and Recorded Transcription", aligned with the title to the right of the icon.
- Smart Search Limits gain **Max Tokens**, default 100,000.

Round 3, after review:

- Summarization: "just one summarization, but can switch model". One Summarization provider with the key `summarization`; the migration merges every former OpenAI-compatible provider into it and points queued work at it.
- Validity: "if it doesn't have a key, leave it there, user might come back to fill in later, but they shouldn't be able to be used in other places until they are valid. only valid providers can be used."
- Detected API: "upon add the endpoint and save, or refresh, that info is actually determined." Saved per connection and custom endpoint; the agent client reads it and corrects it at run time.
- Sidebar subtitles in the lighter secondary color, like other macOS sidebars.

## Implemented solution

**Model** (`Core/Models.swift`, `Core/ProviderResolution.swift`, `Core/SearchProviderChoice.swift`)

- `ServiceConnection` (`ConnectionKind`: OpenAI-Compatible LLM, RunPod, Gday Meetings Website, Filedrop) holds name, enabled state, endpoint, API key, model, `modelFacts` and, for RunPod, `uploadConnectionID`.
- `ServiceProvider` gains kinds `summarization` and `smartSearch` and uses `connectionID` (nil means Automatic). On LLM providers, `endpoint`, `model` and `apiKey` are overrides; empty means "use the connection".
- `AppSettings.resolved(_:)` produces the provider the services run with: endpoint, key and model from the connection, the upload connection for RunPod, and disabled when the connection is off unless the provider has its own endpoint. `connectionIssue(for:)` explains what is missing.
- This Mac is a provider record with a fixed ID and key. Settings require `connections` and `providers`, unique IDs and keys, and exactly one This Mac record; Quick Search and Smart Search are restored when missing.
- `defaultProviders` holds every General choice, including Search. Search choices list Quick Search, Smart Search and, while enabled, Text Search. The first-provider rule never chooses Smart Search.
- Keychain accounts are `provider-<id>-<sha256(kind + endpoint)>` for connections and for providers with a custom endpoint. `pendingCredentialMoves` lists items to move; `MeetingStore` moves them on launch and clears the list.
- Model lists are kept in memory only; image facts live on the connection.

**Settings UI** (`UI/ServiceProvidersView.swift`, `UI/ProviderPane.swift`, `UI/ConnectionPanel.swift`, `UI/SummarizationProviderView.swift`, `UI/SmartSearchProviderView.swift`, `UI/WorkerProviderView.swift`, `UI/ProviderDraftCoordinator.swift`, `UI/GeneralSettingsView.swift`)

- The sidebar lists Providers, then Connections. The Add menu offers the four connection kinds, Summarization, and Speaker Diarization when none exists. Adding a RunPod or website connection adds its provider. Removing a connection removes its worker providers and returns LLM providers to Automatic.
- Provider panes share one scaffold: header, Connection (Automatic or a connection; Endpoint URL and Model each Use Connection or Custom; a custom endpoint has its own API key), feature settings, Readiness, Used in General, Save.
- Summarization has Summary Prompt with Restore Default and Image Input. Smart Search has Limits with Restore Defaults and states what it sends.
- Connection panes have Name, Enabled, endpoint and key, model list for LLM connections, Audio Uploads for RunPod, status with Check Connection, and Used By.
- General's right column is **Default Providers**, with a Search row and **Configure Providers**.
- Drafts cover connections and providers; leaving with changes asks once for both.

**Features** — summaries, image input, data privacy routes, language lists, server archive and health checks use resolved providers. Data Privacy names receivers "Provider (Connection)" and adds a Smart Search route.

**Migration** — `scripts/migrations/settings_connections.py` with `test_settings_connections.py`, documented in `scripts/migrations/README.md`.

**Round 2** (Codex review and user decisions)

- Keys: `ProviderKey.make(kind:id:taken:)` in `Services/ServiceProviders.swift` replaces the `-2` rule. Summarization and RunPod Transcription keys are `summarization-<6 hex>` and `runpod-transcription-<6 hex>` from the ID; single-instance kinds keep `this-mac`, `speaker-diarization`, `quick-search`, `smart-search`, `text-search`, and the website provider becomes `gday-meetings-website`.
- Default names: RunPod and website providers are "RunPod Transcription" and "Gday Meetings Website Transcription"; their connections keep "RunPod" and "Gday Meetings Website". Data Privacy names a RunPod or website receiver by the provider only, because its connection adds nothing ("RunPod Transcription (api.runpod.ai)"); LLM providers still show "Summarization (Connection)".
- Sidebar: `SidebarItemLabel` (in `UI/ProviderReadinessRow.swift`) puts the subtitle under the title, beside the icon, for providers, Text Search and connections. Provider subtitles list enabled capabilities, such as "Live and Recorded Transcription", or Disabled, and are hidden when they would repeat the name.
- Smart Search **Max Tokens** (20,000–500,000 in steps of 10,000, default 100,000) maps to `AgentLimits.maxTotalTokens` and is included in Restore Defaults.
- Credential moves (P2): a destination that already holds a key wins, so a retry after a failed source removal never overwrites a key saved since.
- Image Input (P2): the choice lives in `ProviderDraftCoordinator`, scoped to the provider's connection, endpoint and model. Leaving the pane with only an Image Input change asks to save; after the model or connection changes, the earlier choice no longer applies and the new model's saved fact shows.
- Migration (P1): every OpenAI-compatible provider becomes a Summarization provider with the same ID; keys follow `ProviderKey.make`; folders are renamed in each meeting and in the library, and `providerKey` is rewritten at any depth in every JSON file of each meeting.

**Round 3** (user decisions and Codex follow-up)

- Summarization is single-instance: `ProviderKey.hasInstances` covers only RunPod, so its key is `summarization`. It can't be removed, is restored when a settings file lacks it, and is no longer in the Add menu. `AgentGuides`, the storage contract and UI_DESIGN use `summarization` and `runpod-transcription-3f9a2c` as examples.
- Validity (`Core/ProviderResolution.swift`): `ServiceConnection.missingRequirement` names a missing or invalid endpoint or a missing API key; the website needs no key, and an LLM on this Mac (`ProviderEndpoint.isLocal`) may have none. `connectionIssue(for:)` reports it ("OpenRouter: Enter the API key.") and requires a key for a custom endpoint unless it is local. Automatic picks the first enabled, complete connection. Because every consumer already gates on `connectionIssue` — General's pickers and the first-provider rule (`ProviderConfigurationEligibility`), Smart Search configuration and so the search switch, summaries, Data Privacy routes, readiness — one rule covers all of them; `transcriptionProvider(for:)` now checks it too, and connection checks report the missing field without a request. Incomplete items stay saved and editable, and the pane's Readiness shows the reason.
- Detected API (`Services/ModelAPIProbe.swift`): `ModelFact` gains `api` (`responses` or `chatCompletions`) and `apiCheckedAt`; `supportsImages` becomes optional so either fact can exist alone. `ModelAPIProbe.detect` sends one Responses request with the word "OK" (16 output tokens, `store: false`, no meeting data) and records it as a data flow; success means Responses, a missing-endpoint answer means Chat Completions, anything else stores nothing. It runs after saving or checking a connection (`refreshConnection`) and after saving or refreshing an LLM provider (`refreshProviderHealth`), skipping a model checked in the last minute. Readiness fingerprints ignore the API fields, so saving one keeps readiness results.
- Agent client (`Agent/AgentModel.swift`, minimal edit): `AgentAPIMemory` can be seeded with saved APIs and reports when a request learns a different API (`onAPIChange`); `memoryKey` uses the normalized base endpoint. `MeetingStore.followDetectedModelAPIs()` seeds it at launch and after each settings save, and saves corrections on the matching connection.
- Sidebar subtitles: the code already used hierarchical `.secondary`. Offscreen renders of a sidebar list show the subtitle identical with `.secondary` and with `secondaryLabelColor`, while the title renders lighter than on screen, because `cacheDisplay` doesn't composite sidebar vibrancy. The earlier "as dark as the title" render was this artifact, so the code keeps `.secondary`, which also follows a selected row's colors.
- Migration (`scripts/migrations/settings_connections.py`): one Summarization provider takes the default LLM's ID, prompt, switch and connection (or the first LLM's); that connection gets a new ID and a Keychain move. Other LLMs stay connections with their IDs and Keychain items, and the summary names any Summary Prompt not kept. `providerID` values naming another former LLM are rewritten in `tasks.jsonl` (line by line; unchanged lines keep their bytes) and in meeting JSON such as prepared summaries. Each meeting's LLM folders merge into `providers/summarization/` file by file: records already there first, then sources in key order; a record found twice is kept once when identical after rewriting, else the run stops naming both files; nothing is overwritten; emptied folders are removed. `check` requires exactly one `summarization` provider.
- Codex final review (round 4):
  - P1: a prepared summary keeps its endpoint fingerprint, so pointing it at the merged provider would fail the endpoint check or send meeting text to another connection. The migration now stops while unfinished summary tasks (queued, running or paused, after replaying `tasks.jsonl` including deletions) name a non-default LLM, and counts the prepared requests those tasks own; it reports counts only. Follow-up review: a cancelled or discarded request keeps its prepared file, so the guard first refused even after the user followed its instructions. A prepared request now blocks only while an unfinished task references it; others move with their folder and keep their old provider ID (now a connection ID), so they can never run on another connection. Finished records and tasks are still rewritten. Preserving per-connection routing for those requests was rejected: with one Summarization provider there is no provider left to carry it.
  - P2: Automatic now considers the provider's effective model (`automaticConnection(for:)`): a provider without its own model skips connections without one, so a complete connection with a model wins and Smart Search stays available.
- Codex P2: every planned path is checked before backup and again before applying; a symlinked folder above a source or destination, or a path resolving outside the library, stops the run.

**Docs** — UI_DESIGN.md, UI_PREVIEW.md, the app README, the summarization and transcription protocols, docs/writing.md (connection term), both storage layout documents (no `models.json`), and the design's Part 1 status.

## Reasoning

- **Resolve once.** Services keep taking one `ServiceProvider`. `resolved(_:)` fills it from the connection, so transports, health checks and privacy routes need no connection logic of their own, and every surface agrees on the effective endpoint.
- **Keep provider IDs where history refers to them.** Queued tasks (`tasks.jsonl`), prepared summary requests and summary records name provider IDs. Round 1 kept only the default OpenAI provider's ID, so a queued summary on another OpenAI-compatible provider would have named a connection after migration (Codex review, P1). Round 2 turns every OpenAI-compatible provider into a Summarization provider with the same ID, prompt and Summarization switch, and gives each connection a new ID instead. RunPod and website providers keep their IDs. Every ID a task can name therefore still names a provider, and `tasks.jsonl` needs no rewrite. A library with several LLM connections gets one Summarization provider per connection, which matches what each could do before.
- **Kind keys with ID-derived hex.** Single-instance kinds use the kind key (`quick-search`). Summarization and RunPod Transcription add the first 6 hex digits of the provider ID, extended by 2 while taken. Deriving the digits from the ID makes the key stable, testable, identical in Swift (`ProviderKey.make`) and the script, and the same on every run of the script, which keeps an interrupted migration resumable. Connections own no folders, so they have no keys; adding an unused key field would be dead data.
- **Key changes rewrite every reference.** RunPod transcriptions are named by key in `content.json`, transcript revisions and records, not only in summary files. The script now renames `providers/<old>/` in each meeting and in the library and rewrites `providerKey` at any depth in every JSON file of each meeting.
- **Migration as a script.** The storage contract requires verified scripts run while the app is stopped, with no legacy readers. The script never sees secrets: Keychain items move inside the app, which created them, so macOS asks for no permission and tests never read the Keychain.
- **Limits in the pane.** The design kept limits fixed; the user chose to expose them with bounds, so very small or very large values can't make a search useless or unbounded.
- **Round 3: merge instead of one provider per LLM.** The user chose a single Summarization provider. Round 2 kept every LLM ID as a provider so tasks needed no rewrite; with one provider, the other IDs become connections, so the script rewrites the `providerID` references that named them. The default's ID is kept so most references stay.
- **Round 3: one validity rule.** Consumers already asked `connectionIssue` before using a provider, so making it check required fields made every surface agree instead of patching each one. Local LLM servers keep working without a key, as before.
- **Round 3: API stored on the connection, memory as the run-time cache.** The existing `AgentAPIMemory` already handled fallback; seeding it from settings and reporting corrections keeps the agent code change small and leaves `UI/LibraryView.swift`, which builds the agent connection, untouched.
- **Rejected:** keeping summary settings on the connection (the original confusion), a Swift `SettingsMigration` with dual decoding (violates the storage contract), and a Chat provider (chat was removed).

## Technical debt

- **Image Input with a custom endpoint and no connection.** Image facts are stored on a connection, so a Summarization provider that uses only its own endpoint can't save Image Input; the control is disabled and Automatic applies. Consequence: such a provider can't force Text Only. Remediation: store facts keyed by endpoint and model if this case is used.
- **Image Input with a stale draft.** A draft for an earlier model is kept in memory until the pane is saved or discarded, but never applied. No consequence beyond a few bytes; it is cleared with the other drafts.
- **Detected API without a connection.** A Summarization or Smart Search provider that uses only its own endpoint, with no connection of the kind, has nowhere to save its detected API; the agent then learns it per session as before. Remediation: the same as for Image Input.
- **Pending summaries block the merge.** A library with unfinished summary work on a non-default LLM must finish or cancel it before migrating. Consequence: one extra step for such libraries (the user's library has one LLM). Remediation: none planned; the migration is one-time.
- **Dropped Summary Prompts.** Merging LLMs keeps only the default's prompt. The summary lists dropped prompts and the backup keeps them; the user can copy one back by hand.
- **Pending Keychain moves.** `pendingCredentialMoves` is a one-time bridge between the script and the Keychain. It stays empty after the move and should be removed with the migration script once the real library is migrated.
- Otherwise none.

## Notes

- **Contract for the Smart Search agent.** `SearchProviderChoice`, `SmartSearchConfiguration`, `availableSearchChoices`, `defaultSearchChoice` and `resolvedSmartSearch()` keep their names and signatures. `selectedSearchProvider` now means the Quick Search provider that owns the index.
- **Migration on a fresh clone** of the real library (round 2, `tmp/connections-migration-r2/library`; the real library was not touched): the dry run listed 3 connections, Summarization provider `summarization-3a2bcf` with its prompt, RunPod provider key `runpod-transcription-caf7af`, a Smart Search provider, 2 Keychain moves, 1 library folder archived, 118 meeting folders renamed to the Summarization key and 1 to the RunPod key, and `providerKey` updated in 7 `content.json`, 119 summary histories, 3 transcript revision files, 147 summary records and 1 transcription record. Apply verified the backup and the result; a repeated run reported nothing to change; `settings.json` stayed 0600; no `providerKey` in the clone names an old key. The app's decoder read the migrated settings (keys `this-mac`, `runpod-transcription-caf7af`, `speaker-diarization`, `quick-search`, `summarization-3a2bcf`, `smart-search`; 3 connections; 2 moves; Smart Search configured). No Keychain item was read.
- **Tests.** Settings fixtures that list only some keys now go through `AppSettings.decoding(_:)` (test support), which adds the required `connections` and This Mac record and still leaves other keys missing. Legacy-decoding tests moved to the migration script's tests. Worker fixtures get a connection with `addConnected(_:)`. A test pitfall: `store.settings.resolved(store.settings.addConnected(x))` reads `store.settings` before the argument adds the connection; tests add and resolve in two statements.
- **Offscreen renders** (synthetic data) are in `tmp/connections-ui/after-*.png` and, for round 2, `tmp/connections-ui/round2-*.png` (sidebar subtitles beside the icon, Max Tokens, "RunPod Transcription"); the earlier screens are `tmp/agent-core/design/current-*.png`. They match the design: Providers above Connections, shared pane sections, Summary Prompt and Image Input on Summarization, Limits on Smart Search, Audio Uploads and Used By on the RunPod connection, and Default Providers with Search in General. Comparing them found one defect, now fixed: the upload connection status showed a warning symbol while checking. Interaction (switching Custom, saving, removing a connection) was checked by unit tests, not in the running app.
- **Migration on a fresh clone (round 3)**, `tmp/connections-migration-r3/library`: the dry run listed 3 connections, the Summarization provider on the default connection with its prompt, 2 Keychain moves, 1 library folder archived, 118 meeting folders moved to `providers/summarization/` and 1 to `providers/runpod-transcription-caf7af/`, and provider references updated in 7 `content.json`, 119 summary histories, 3 transcript revision files, 147 summary records and 1 transcription record. The clone has one LLM, so no `providerID` needed rewriting and no folders merged; merging, ID rewrites, collisions and resuming are covered by the script's tests. Apply verified the backup; a repeated run reported nothing to change. The app decoder read the result: keys `this-mac`, `runpod-transcription-caf7af`, `speaker-diarization`, `quick-search`, `summarization`, `smart-search`; 3 connections; 2 moves. With no Keychain item read, the validity rule reports "OpenRouter: Enter the API key." and Smart Search is not offered, as intended. The real library's `settings.json` and `tasks.jsonl` hashes matched before and after.
- **Checks (round 3).** `make lint-macos` clean; migration tests passed (24); targeted provider, privacy, managed-task and summary suites passed after fixture updates (RunPod fixtures without an endpoint or key, and a retired-key test that now uses RunPod). The full suite ran 2,057 tests in 315 suites with 2 failing tests: `QuickSearchConfigurationTests.textSearchSwitchRoundTripsAndQuickAndSmartSearchAreRestored`, which now expects Summarization to be restored too (fixed), and `AgentCoreTests.tokenBudgetReservesAFinishTurnAndNeverOverspends`, which belongs to the Smart Search agent's in-progress `AgentLoop` work and doesn't touch the API memory. Offscreen sidebar renders: `tmp/connections-ui/round3-sidebar-subtitle-*.png`. `make build-macos` (release) built and signed the app in 7 min 51 s; it warned once in this task's code (a closure capture in `ModelAPIProbe.swift`, fixed; `swift build -c release` then compiled in 244.7 s with no warning there). Remaining release warnings belong to other work: `Core/MeetingPaging.swift` closure captures and the toolchain's missing linker search paths. The final `make lint-macos` failed only on another agent's temporary `MeetingLoadBenchmarkTemporary.swift`.
- **Checks (round 2).** `make lint-macos` clean; the full test suite passed (2,044 tests in 314 suites); the migration tests passed (20). The release build was not rerun in round 2 (round 1: no warnings). While the Smart Search agent was editing its files in parallel, the shared test target briefly failed to compile in `Agent/AgentLoop.swift`, `Agent/SmartSearchRuntime.swift` and `SmartSearchTests.swift`; those were its in-progress edits, and the final build compiled.
- **Checks (round 1).** `make lint-macos` clean; `make test-macos` passed (2,017 tests in 311 suites); `make build-macos` (release) built with no warnings; the migration tests passed (18). An earlier full run had LibrarySidebarTests failures while the screen was locked (`CGSSessionScreenIsLocked`), the known screen-lock failure; they passed in the final run.

## Time spent

Wall-clock time by phase. Round 1 and 2 times are estimates reconstructed after the fact; round 3 command durations are measured unless marked.

| Phase | Round 1 | Round 2 | Round 3 |
| --- | --- | --- | --- |
| Planning (reading design, code, review findings) | ~1 h (estimate) | ~25 min (estimate) | ~20 min (estimate) |
| Coding | ~4 h (estimate) | ~1.5 h (estimate) | ~1.5 h (estimate) |
| Reviewing (checks below, fixture fixes, renders) | ~2 h (estimate) | ~1 h (estimate) | ~1.5 h (estimate), including ~30 min waiting for other agents' builds |
| Cleanup (docs, worklog, temporary harnesses) | ~40 min (estimate) | ~20 min (estimate) | ~20 min (estimate) |

Round 4 (Codex final review fixes): planning ~10 min, coding ~25 min, reviewing ~15 min (estimates); migration tests 0.4 s (26 passed after the follow-up); targeted Swift suites 69 tests in 0.4 s plus build (measured); `make lint-macos` clean. The full suite and release build were not rerun for round 4; the coordinator's combined run covers them.

Round 3 commands:

- Test target builds: 106.6 s and 81.3 s (measured); one build failed on the Smart Search agent's in-progress `AgentModel.swift`, then passed after waiting.
- Targeted test runs: 258 tests in 29.3 s (measured), then single suites under 1 s each.
- Full suite: 23:33:08–23:40:35, 7 min 27 s, of which 323.8 s running tests (measured).
- Migration tests: 0.3–0.4 s per run (measured). Clone dry run, apply and repeat: about 1 min in total (estimate).
- Lint and format: under 1 min each (estimate).
- Offscreen render and decode harnesses: under 1 min each after build (estimate).
- Release build: `make build-macos` 00:46:03–00:53:54, 7 min 51 s; follow-up `swift build -c release` 244.7 s (measured).
- Waiting for other agents' builds and tests to release `.build`: about 1 h in total (estimate).

