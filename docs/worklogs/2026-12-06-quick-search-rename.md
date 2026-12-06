---
title: Quick Search rename, Text Search switch and chat removal
date: 2026-12-06
status: implemented
scope: swift-search, swift-settings, swift-storage
related:
  - docs/design/2026-12-06-providers-and-smart-search.md
  - docs/design/2026-12-06-library-storage-contract.md
---

# Problem

Step 1 of the Smart Search work in [the providers design](../design/2026-12-06-providers-and-smart-search.md). The search provider had four names: kind `localSearch`, key `quick-search`, title "Local Search" and "Fast search" in comments. The built-in text search was called Library Text Search and had no way to turn it off. The in-app person, tag and meeting chat silently used the Summarization provider, stored conversations in `context-chats.json` and `content.json`, and the user decided to replace it with an agent launcher.

# User Intention

- "rename local search (from every where, all code) to quick search."
- "yes, we should remove the in app chat completely." A terminal or agent launcher replaces it later; it is not part of this step.
- Library Text Search: "if it can search normally and show the results, it should be kept, with an enabled checkbox in library, when not enabled, it won't show in the switch, when enabled it shows up. yes call it text search."
- Follow-up: "disable text search by default, also, just label it Enabled, not Enable this provider. update library's agents.md, is it auto generated? update the origin."
- Pre-1.0 policy: a temporary verified migration script run while the app is stopped; the app keeps no decode branches for old names.

# Implemented solution

**Quick Search rename.** `LocalSearchController` → `QuickSearchController`, `LocalSearchConfiguration` → `QuickSearchConfiguration`, `LocalSearchProviderView` → `QuickSearchProviderView` (files renamed with them), `store.localSearch` → `store.quickSearch`, kind and provider field `localSearch` → `quickSearch`, `ProviderKey.localSearch` → `ProviderKey.quickSearch` (value `quick-search` unchanged). UI text, the search descriptor and data-flow target names, tests, `UI_DESIGN.md`, `UI_PREVIEW.md`, the app README, `docs/protocols/search.md`, the storage contract and Agent core comments now say Quick Search. `ServiceProvider` lost its decode branches that renamed "Local Voice Search" and turned off retired CLSP worker configurations; the migration applies both.

**Text Search.** `LocalTextSearchProvider` → `TextSearchProvider`, `LibraryTextSearchProviderView` → `TextSearchProviderView` (now in its own file), `ProviderKey.textSearch` = `text-search`, so its search log lives in `providers/text-search/`. `AppSettings.isTextSearchEnabled` (key `isTextSearchEnabled`, default off) is stored in `settings.json`. The Text Search pane has **Enabled**, saved at once and reverted with an inline message if saving fails; the sidebar row shows "Built In" or "Disabled". Search behavior does not read the switch yet; the search-field provider switch (Part 3) will.

**Chat removal.** Removed `ChatMessage`, `Meeting.chat`, `LibrarySnapshot.contextualChats`, `MeetingStore.contextualChats` and its load, save, rollback, merge and delete paths, `sendChat`, `sendContextChat`, `contextChatKey`, `saveContextChat`, the chat data-flow descriptors, `LibraryPaths.contextChats`, background job kinds `chat` and `contextChat`, the job scope `context`, the Tasks **Chat** type filter, the **Ask About Meetings** section of person and tag pages, `chat.json` in server archives, and the Data Privacy **Chat Messages** type. Manual summaries are now described as sending meeting details, notes, transcripts, people and Summary Prompt; the earlier "summaries" entry came from chat, because summary requests never send the existing summary. Agent guide text, README, `UI_DESIGN.md`, the summarization protocol and the storage contract no longer mention chat. `ChatPersistenceTests` was deleted; tests that used chat as "unrelated meeting data" use to-dos instead.

**Migration.** `apps/client-macos-swift/scripts/migrations/settings_quick_search.py` with `test_settings_quick_search.py` (16 tests) and a README section. Dry run by default; `--apply --backup <new folder>` refuses while the app runs or `.document-transaction` exists, copies every file it will change to the backup with APFS clones and verifies their hashes, rechecks that planned files did not change, then:

- settings.json: kind `localSearch` → `quickSearch`, field `localSearch` → `quickSearch`, default names → "Quick Search", retired CLSP configurations turned off, worker fields dropped, `isTextSearchEnabled: false` added when missing. Refuses a stored provider using a built-in key.
- `context-chats.json` → `.archive/context-chats.json`.
- Non-empty `content.json` `chat` → `.archive/meetings/<folder>/content-chat.json` (0600 in 0700 folders) and the field removed.
- `providers/library-text-search/` → `providers/text-search/`.

Writes go through exclusive temporary files with fsync and `os.replace`; a temporary file left by a killed write has a name derived from the target and its bytes, so the next run discards it; settings.json is 0600. After applying it re-plans and requires nothing left. Each step checks what it finds, so an interrupted run finishes on the next apply.

**Provider switch label.** Every provider pane's switch now reads **Enabled**. Messages that pointed at the old label say "Enable this provider to load languages." and "Enable this provider to check its connection."

**Self-updating agent guide.** `AgentGuides.generated(directory:)` ends the generated `AGENTS.md` with `<!-- gday:generated-guide sha256=… -->`, the hash of the text above it. At startup, `ensure` replaces an unedited generated guide whenever the app's guide text changes, and keeps an edited guide, which still only gets missing versioned sections appended. The real library's guide predates the marker; it was checked line by line against every committed version of `AgentGuides.swift` and is unedited apart from the folder commands the app fills in, so the migration run archives it and the app writes the current guide at the next launch.

# Reasoning

- **Archive meeting chat only when non-empty.** Every real meeting has `"chat": []`. Rewriting 495 `content.json` files would change their bytes and timestamps for no data benefit, and the app drops the ignored field on its next save. Non-empty chats are archived so no conversation is lost.
- **Backup of changed files, not the whole library.** The change touches a few small files; a full-library clone with SHA-256 of every audio file adds minutes without protecting anything else.
- **No retired key for `library-text-search`.** Text Search is built in and its only folder moves, so nothing references the old key. `retiredProviderKeys` is unchanged.
- **No chat settings to remove.** `settings.json` never stored chat settings; chat used `summaryProviderID`. The migration has nothing to remove there.
- **Removed chat task kinds.** Old task records with kind `chat` or `contextChat` (none exist in the real journal) would show under **Other Tasks**.
- **Text Search switch without behavior yet.** The user asked for the switch now and the search-field switch later; exposing the stored setting keeps step 3 a UI change only.

# Technical debt

- `library_storage_v2.py` still names `localSearch`, `library-text-search` and `context-chats.json`. It is the previous temporary migration, already applied to the real library, and describes the format before this step; delete it with the other temporary migrations at 1.0.
- `AppSettings` keeps `searchDefaultsVersion` and its decode-time Quick Search insertion. It is not an old-name branch and is scheduled for removal in the connections and providers restructure.
- Guides written before the generated-guide marker are treated as edited and keep stale lines. The real library's guide is replaced during this step's migration run; another older library needs its guide deleted once so the app regenerates it.
- Quick Search and Text Search share the `text.magnifyingglass` symbol until Part 3 assigns search-field symbols.

# Notes

- The search-quality worklog still says "Fast search"; it was left as history per this step's instructions, although the providers design asked to rename it.
- **Codex review (gpt-6-astra, high):** no P0/P1. P2: a killed write left a temporary file that blocked every later run; fixed, with a test that fails without the fix. P2: the Text Search switch has no effect yet; accepted, wired in the search-field step.
- **Lint:** `make lint-macos` clean.
- **Automated tests:** `make test-macos` ran 1,995 tests; the only failures were a `DataEventGroupingTests` label collision introduced by the rename of a synthetic body label (fixed, suite passes) and `LiveSourcePlaceholderRecoveryTests.discardsRecoveryAfterRelevantChanges` ("generation" case). That test also fails intermittently on unmodified `master` (2 of 6 isolated runs), so it is a pre-existing race unrelated to this change. LibrarySidebarTests passed.
- **Release build:** `make build-macos` succeeded. The only warnings are the toolchain's linker search-path warnings for missing Command Line Tools framework folders, present before this change.
- **Migration:** 16 new unit tests plus the existing 71 migration tests pass. On an APFS clone of the real library under ignored `tmp/quick-search-migration/`, the dry run listed the provider kind change, `isTextSearchEnabled`, and the `context-chats.json` move; apply backed up `settings.json` and `context-chats.json`, migrated them and verified; a repeated run reported nothing to change. The real library has no `providers/library-text-search/` and no non-empty meeting chat. The real library was not modified.
- **Rendered UI:** the production Text Search pane (on and off), the Service Providers list with Text Search off, and a person page without **Ask About Meetings** were rendered offscreen with synthetic data to ignored `tmp/quick-search-ui/`. The before state of the Text Search pane is `tmp/agent-core/design/current-provider-library-text.png`; no before render of the person page exists, because the removed code no longer builds. Offscreen rendering omits switch tint; keyboard, VoiceOver and Dark appearance were not checked.
