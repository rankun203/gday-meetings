---
title: Meeting deletion progress and index contention
date: 2026-12-08
status: implemented
scope: swift-meeting-list
related:
  - apps/client-macos-swift/Sources/GdayMeetings/Core/MeetingStore.swift
  - apps/client-macos-swift/Sources/GdayMeetings/Core/QuickSearchController.swift
  - apps/client-macos-swift/Sources/GdayMeetings/Core/LibraryIndex.swift
  - apps/client-macos-swift/Sources/GdayMeetings/UI/NativeMeetingList.swift
  - docs/worklogs/2026-09-28-meeting-trash-keyboard.md
---

# Problem

Moving a short meeting with no transcript to the Trash showed no progress. The row stayed selected and the detail stayed unchanged until the deletion finished, possibly tens of seconds later. Quick Search indexing was running at the time ("1 running · 5 queued"), and a recording may have been finishing.

# User Intention

"It should be fast, but if it takes some time, it should also show a deleting icon indicating status."

Design follow-up from the user: a pending deletion shows only an animated icon in the row (a small spinning progress indicator), with no visible text. "Moving to Trash" is its accessibility label only, so VoiceOver still announces it.

# Implemented solution

- **Library index waits its turn.** `LibraryIndex.remove`, `upsert`, and `quarantine` now take the SQLite write lock first (`BEGIN IMMEDIATE`, then their savepoint) when no transaction is open. Inside an outer transaction they still use only a savepoint.
- **Search index cleanup no longer blocks deletion.** `deleteMeeting` calls `QuickSearchController.scheduleRemoval(_:)` instead of awaiting the semantic index removal. Removals run in order on a chained task. `awaitRemovals()` waits for them, and `shutdown()` calls it first, so quitting or changing libraries finishes cleanup while the index is still open.
- **Rows show a pending deletion.** `deletingMeetingIDs` is now `@Published`. `NativeMeetingList` takes `deletingIDs`. A deleting row shows a small spinning `NSProgressIndicator` in the status slot, replacing any playback symbol, with the accessibility label "Moving to Trash" and no visible text. For that row, **Play**, **Export Meeting…**, and **Move to Trash…** are disabled; the Delete key and double-click playback are ignored. **Reveal in Finder** stays available. `LibraryView` and `ContextDetailView` each pass `store.deletingMeetingIDs` (one line each).

# Reasoning

## Measurements

The measurements used a temporary instrumented `deleteMeeting` and synthetic libraries in tests (debug build). The instrumentation and probe tests were removed afterward.

| Scenario | Meeting left the list | `deleteMeeting` returned |
| --- | --- | --- |
| No contention | 45 ms | 51 ms |
| Indexing running (1 running, 5 queued, slow synthetic encoder) | 4.5 ms | 7 ms |
| Another connection holds the index database's write lock for 3 s | 13 ms, then listed again | 2.88 s |

- **Indexing alone did not slow deletion.** Indexing uses its own `SemanticSearchIndex` actor, and embedding runs outside it.
- **A concurrent index writer caused two faults.**
  1. `LibraryIndex.remove` failed at once with "database is locked". Its savepoint opens a deferred transaction, and the full-text delete reads before it writes. SQLite returns busy immediately when a read transaction must become a write transaction while another connection writes; the 5-second busy timeout is not used. The meeting folder was already in the Trash, so `refreshMeetingPagesAfterSave` read the stale index row and listed the meeting again, with the "index couldn't be updated" status. This matches the report that the row stayed.
  2. The semantic index removal waited about 2.85 s for the same lock. That wait happened inside the canonical queue and before `deleteMeeting` returned, so selection and detail stayed unchanged and every later canonical save waited too.
- **Suspected, not measured:** in the user's library, `SemanticSearchIndex.remove` on the search actor can be much slower. After indexing writes a graph checkpoint, the search actor's graph is stale, and `remove` reloads or rebuilds the whole graph (`refreshGraph`), then may save it. This scales with library size and could explain tens of seconds. Deferring the removal takes it off the deletion path in either case.
- The canonical queue still orders deletion after saves that were already admitted. While the deletion waits there, the row shows the spinner.

## Correctness of deferred search cleanup

- Search already skips meetings whose folder is missing and purges their rows (`SemanticSearchIndex+Search`), so a trashed meeting cannot appear in results before cleanup runs.
- Indexing rechecks the folder fingerprint inside its write transaction before committing, so in-flight indexing cannot add the meeting back after its folder moves.
- The scan pages the library index, whose row is removed before the meeting leaves the list.

## Rejected alternatives

- **Remove the row from memory right after the trash move, then update the library index.** A page refresh or prefetch during that wait could list the meeting again from the stale index. Keeping both steps together keeps the list consistent; the bounded wait (at most the 5-second busy timeout) is covered by the spinner.
- **Retry loops or fixed delays around busy errors.** Taking the write lock up front lets SQLite's existing busy timeout do the waiting.

# Technical debt

None added.

Retained: if a writer holds the index database for longer than the 5-second busy timeout, the library index removal still fails. The existing status message reports it, and the stale row remains until the library is reconciled. If someone restores the folder from the Trash before a deferred search cleanup runs, the cleanup can drop the restored meeting's search rows. The next index scan rebuilds them. Both are pre-existing classes of behavior.

# Notes

## Validation

- New `MeetingDeletionProgressTests`:
  - The search index actor is busy (a long SQL statement), and deletion returns before that work ends. The row is gone; the search rows are removed after `awaitRemovals()`; the other meeting's rows are kept.
  - Another connection holds the write lock: the deletion stays pending (`deletingMeetingIDs` contains the meeting, row still listed), then completes after release with no index error. The library index entry and search rows are gone.
  - Deletion queued behind an admitted canonical save shows as pending, then clears.
  - Moving to the Trash fails (read-only parent folder): it returns false with the existing error, the pending state clears, and the row and folder remain.
  - Cell check: spinning indicator visible, accessibility label "Moving to Trash", no visible text mentioning the Trash; the playback symbol returns once the deletion clears.
- Renders (ignored `tmp/meeting-delete/`): `before-light.png` shows the row before the change; `before-dark.png` is blank because its background resolved in the light appearance. The `after-rest-*` and `after-deleting-*` renders in light and dark show the spinner in the top-right status slot, aligned with the title, with no added text. They match the design.
- Focused suites (`MeetingDeletionProgressTests`, `BackgroundJobTests`, `CanonicalPersistenceTests`, `LibraryIndex*`, `NotesTests`, `MissingManagedTaskMeetingTests`, `VoiceLibraryStartupTests`, `NotesIndexingBoundaryTests`, `SearchIndexRebuildTests`): 74 tests passed. `swift-format lint --strict` passes on the changed files. Full `scripts/test-macos.sh` (debug): 2152 tests in 322 suites passed. No release build was run in this task.
- The first version of the busy-actor test bound its recursion limit as text, which SQLite orders after every integer, so the statement never ended. It hung a concurrent full-suite run until its test helper was stopped. The bound is now cast to an integer, and the test takes about 5 s.

## Limits

- The user's actual slow path was not reproduced with the real library or real embeddings. The graph-reload cost is inferred from code.
- No live app interaction check; the rows were rendered offscreen.
- There is no in-app Undo for deletion. Restoring from Finder uses the existing library monitor (see the 2026-09-28 worklog).

# Time spent

- Investigation and measurement: about 45 minutes, including three probe test runs.
- Implementation and tests: about 40 minutes.
- Validation: focused suites about 2 minutes and the full suite about 6 minutes of test time. Waiting for the shared `.build` lock and the hung run described above added about 60 minutes.
- Worklog: about 10 minutes.

## Independent review (Codex gpt-6-astra, high effort)

- Quit shut Quick Search down before flushing queued writes, so a deletion waiting behind a save scheduled its search-index cleanup after shutdown's drain. `finalizeForQuit` now awaits `quickSearch.awaitRemovals()` after `flushCanonicalWrites()`. Test: `quitFinishesCleanupForADeletionQueuedBehindASave`.
