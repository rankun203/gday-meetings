---
title: Resolve recorded macOS technical debt
date: 2026-12-07
status: implemented
scope: swift-macos
related:
  - docs/worklogs/2026-12-05-search-quality.md
  - docs/worklogs/2026-12-05-smoothness-pass.md
  - docs/worklogs/2026-12-06-search-latency.md
  - docs/worklogs/2026-12-06-smart-search.md
  - docs/worklogs/2026-12-06-meeting-load-latency.md
---

# Problem

Recent worklogs recorded technical debt that was still open in the macOS app. Six items were worth fixing:

1. Each Notes keystroke serialized the whole document on the main actor.
2. The search results header kept showing "Searching…" after provider preparation failed.
3. Tag-only edits might not reach meaning search's excluded-tag filter.
4. An agent read from a notes or summary passage could start at the top of the file.
5. The search rebuild record was rewritten in full every 200 queued meetings.
6. Writers outside `performCanonicalSave` might race cold meeting reads.

# User Intention

Review recent worklogs for unresolved technical debt in the macOS app. Fix each item using the conventions and practices of recent development, test fully, and install the app. Update AGENTS.md so every new change follows recent conventions and practices.

# Implemented solution

| # | Change | Where |
| --- | --- | --- |
| 1 | Typing marks the draft as edited (`NotesStorage.scheduleEdited`). The save, an external-change check, a canonical snapshot or a flush asks the editor for its Markdown once (`NotesDraft.commitEdits` → `NotesTextView.publishIfEdited`). Eviction and external reload treat unpublished keystrokes as unsaved (`unsavedIDs`, `hasUnsavedEdits`). | `Core/NotesStorage.swift`, `UI/MarkdownNotesEditor.swift`, `Core/MeetingStore.swift` |
| 2 | The session owns the header text (`LibrarySearchSession.status`). A search that failed before counting shows no status; the error shows where results would be. | `Core/LibrarySearch.swift`, `UI/LibrarySearchResultsView.swift` |
| 3 | Already resolved: the fingerprint includes sorted tag IDs, and persisting rewrites the tag table. Added a regression test from tag edit to filter. | `Tests/.../SemanticHNSWTests.swift` |
| 4 | The Markdown reader resolves a passage quote against the same rendering the index stores (`NotesReadingDocument.sourceLine(ofSearchableQuote:in:)`) and reads from that source line. `searchableText` and the resolver share `searchableInline`. | `Core/LibrarySearch.swift`, `Agent/AgentReaders.swift` |
| 5 | `SearchIndexRebuild.children` is held in memory only. Every indexing scan restores it from the task journal (`refreshSearchIndexRebuild`) before admitting work, so the scan no longer writes the record per 200 children. | `Core/SearchIndexRebuild.swift`, `Core/QuickSearchController.swift` |
| 6 | Audit only. Meeting metadata, content, transcript and summary are written only by `CanonicalLibraryWriter`, library folder import (new folders) and previews. Notes, recording checkpoints and audio import keep their meeting in memory through eviction protection, so cold reads do not race them. The one new gap (unpublished notes) is closed by #1's eviction change. | — |

AGENTS.md now requires every new change to follow the conventions and practices of recent development.

# Reasoning

- **#1** reuses the editor's existing preparation hook pattern (`registerPreparation` → `prepareForSave`) and keeps one owner for the 500 ms delay: `NotesStorage`. The worklog's earlier proposal, appending to the file, was not needed. The file write already ran off the main actor; the measured cost was serialization. Every reader of the latest notes commits first, so the "pending drafts win" rule still holds. Undo, Set Time and paste still publish immediately; they are not per-keystroke paths.
- **#2** puts the derived display state on the session, next to `canLoadMore` and `displayResults`, so tests can check it without rendering.
- **#4** keeps the index unchanged. The earlier proposal stored character offsets in the index, which needs a schema change and reindexing. Resolving at read time uses the file the reader already loads. `NotesDocument` merges standalone timing comments into the next line, so the resolver counts newlines in each line's Markdown to report true file lines.
- **#5** follows the existing recovery model: the journal is the source of truth for children. Older records that contain `children` still decode; the key is ignored.

# Technical debt

None added. Item 6 remains a convention: a future per-meeting writer outside `performCanonicalSave` must register a disk-write scope or keep its meeting protected from eviction.

# Notes

## Measurements

Per keystroke, `NotesWorkMeasurementTests` (synthetic notes, debug build):

| Size | Line visits before | After | Markdown serializations before | After |
| --- | ---: | ---: | ---: | ---: |
| 10 KiB | 204 | 2 | 1 | 0 |
| 100 KiB | 1,966 | 2 | 1 | 0 |
| 500 KiB | 9,719 | 2 | 1 | 0 |

## Tests

New or extended:

- `LibrarySearchTests`: `providerPreparationFailureEndsTheSearchingStatus`, and `missingIndexHasRecoverableError` now checks the status.
- `NotesAsyncPersistenceTests`: unpublished edits commit once and win over an external change (conflict copy kept); the delayed save and canonical snapshot commit them; unpublished notes keep their meeting loaded. The eviction test failed with the previous eviction rule.
- `NotesWorkMeasurementTests`: `typingDefersMarkdownSerializationToTheSave`; the work report now measures the deferred path.
- `AgentLibraryToolTests`: `passageQuotesResolveToTheirSourceLine` (Markdown syntax, timing comments, a quote across a line break, a label read).
- `SemanticHNSWTests`: `tagOnlyEditReachesTheExcludedTagFilter`.
- `SearchIndexRebuildTests`: the written record omits children; reload restores the rest.


## Validation

- Targeted suites passed: Agent (core, tools, search), Smart Search (3 suites), Library search, Semantic search, HNSW, Search rebuild, Notes async persistence, Notes lazy editor, Notes work measurement.
- Full suite (`make test-macos`): 2,116 tests in 319 suites passed in 330 s. All 34 Notes suites (118 tests) passed again after the last editor change (`load` clears unpublished edits).
- `make format-macos` and `make lint-macos` passed.
- `make install-macos` (release build) passed and opened the installer. The only warnings are the existing Command Line Tools linker search-path warnings; there are no Swift warnings.
- No screenshot or live interaction check. The search header change only hides its text, and a session test covers that state. Typing in Notes still needs a live check in the installed app.

# Time spent

- Planning and code mapping: ~25 min.
- Coding and tests: ~50 min, including about eight targeted test builds of 1–3 min each.
- Full suite ~6 min, Notes rerun ~2 min, release build and install ~5 min.
