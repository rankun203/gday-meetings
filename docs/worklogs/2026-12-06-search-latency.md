---
title: Search latency, rank from the index alone
date: 2026-12-06
status: implemented
scope: swift-search
---

## Problem

Searches took 4–10 s from Enter to results. In the search log, query embedding took 8–26 ms and the HNSW lookup 4–9 ms. Nearly all the time was `candidateScoringAndFreshness`. Before ranking, each search read and hashed the canonical files (`SemanticSource.fingerprint(folder:)`) of every meeting among the 1,000 candidate windows, to reject index rows from meetings changed since indexing. The cost grew with the library.

## User Intention

- Sub-second searches; a test search took about 7 s.
- Use the standard search design: get result positions from the index, then display them, without re-checking every candidate meeting.
- The index is rebuilt after content changes (file changes), so search can rely on it.

## Implemented solution

- `SemanticSearchIndex+Search.swift` ranks from the index alone: one HNSW lookup, one reused prepared statement for candidate vectors, no meeting file reads.
- Only displayed rows are checked: a meeting whose folder or `metadata.json` no longer exists is skipped and the next row fills its place.
- Orphaned rows are removed when a search finds them, then the search runs again, so rows from meetings deleted outside the app cannot fill the 1,000-candidate budget. Removal is skipped when the `meetings` folder itself is unreadable, such as an unmounted volume. A meeting restored later is reindexed by the next scan. The trace records `removedMeetings`.
- Every committed document change from the library monitor now schedules the indexing scan, including `content.json` speaker edits that the catalog ignores. The scan compares content fingerprints, so unchanged meetings are not reindexed.
- The trace timing `candidateScoringAndFreshness` is now `candidateScoring`. Every logged candidate is `accepted`.
- Two tests asserted that a meeting changed on disk but not yet reindexed is hidden. They now assert the new contract: search serves the index until indexing catches up. A new test covers a meeting folder removed outside the app.

## Reasoning

Indexing already keeps the index current. The library monitor calls `scheduleSearchIndexing()` when meeting files change. After 2 s of quiet, the scan compares each meeting's content fingerprint with its indexed revision and queues reindexing for changed meetings. In-app deletion removes index rows directly (`localSearch.removeMeeting`). The per-search check was added in October as a guard while durable freshness tracking was missing (`2026-10-05-search-provider-index.md`).

## Technical debt

- Displayed passages come from index metadata. While indexing is deferred (recording, notes editing, stopped indexing), a changed transcript can show its previous excerpt and timestamps until reindexing. Accepted per the user's decision that reindexing follows file changes; remediation if needed: validate displayed transcript windows against current segments.
- Tag-only edits do not change the content fingerprint, so an excluded tag added in the app may not reach the semantic tag table until the meeting is reindexed for another reason. This predates the change (the old check compared the same fingerprint). Remediation: include tags in the indexed revision or update semantic tags directly on tag edits. **Resolved:** the fingerprint already included tags; a regression test now covers tag edit to filter. See [2026-12-07-tech-debt-fixes](2026-12-07-tech-debt-fixes.md).

## Notes

Measured with a synthetic 400-meeting library (48,000 transcript windows, Granite 97M dimensions, debug build), 5 searches each:

| Code | First search | Later searches |
| --- | --- | --- |
| Before | 14.9 s | 3.0 s |
| After | 0.14 s | 0.14 s |

Search and library monitor suites: 65 tests in 10 suites pass.

Codex review (gpt-6-astra, high): "ship after fixes".
- Accepted and fixed: external `content.json` edits did not schedule reindexing; orphaned rows from external deletions could fill the candidate budget and return no results; folder existence alone allowed a meeting without `metadata.json` to appear.
- Recorded as debt: tag-only edits (pre-existing) and stale excerpts while indexing is deferred.

The macOS CI release run for `90c25ba` was cancelled by the workflow's 30-minute job limit while compiling the app module; earlier runs took 18–26 minutes. The limit is now 45 minutes. At the user's request the macOS release workflow is disabled on GitHub for now (`gh workflow enable "Build macOS release"` restores it).
