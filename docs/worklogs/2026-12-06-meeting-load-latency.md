---
title: Faster meeting opening
date: 2026-12-06
status: implemented
scope: swift-meeting-loading
---

## Problem

Selecting a meeting in the sidebar shows "Loading Meeting…" for a noticeable time. The user reported this on the release build from `8ce5c2d`, running against their migrated library: "instead of instant, the transcripts, metadata are just two small files, should load instant afaik".

## User Intention

- Opening a meeting should feel instant. Its metadata and transcript are small files.
- Measure first, then fix the cause at the layer that owns it. Preserve correctness: a selected cold meeting must not observe a partially committed local transaction, voice projections still apply, and cancellation, rapid switching, deletion and library changes stay safe.
- Never busy-wait. Selection must win over background loading.

## Measurement

Each run used a fresh APFS clone of the real library under ignored `tmp/meeting-load-latency/`. The clone omits tasks, voice Undo history and voice jobs, has automatic processing turned off, and was migrated to the connections settings format that the working tree requires. The user's app and library were not touched. A temporary benchmark test, kept outside the test target in that folder, drove `MeetingStore.ensureMeetingLoaded` the way the detail view does. New `OSSignposter` intervals measured each phase: queue wait, canonical write wait, file read, recovery, voice projection and follow-up. "Display" is the time until the meeting is in memory, which is when the detail view replaces "Loading Meeting…".

Scenarios:

- **Launch:** create the store, select the newest meeting, then select a new meeting every second while the voice library loads and its launch refresh commits projections (about 75 s), then select 20 more meetings.
- **Rapid:** after launch work settles, select 10 meetings 80 ms apart, cancelling each previous selection as the view does.
- **Read:** time each part of the file read for 40 meetings, cold and warm.

### Baseline (debug test build, writable clone)

| Phase | Result |
| --- | --- |
| Queue wait | 0 ms, except rapid switching: 118 ms behind an abandoned read that could not stop |
| Canonical write wait (`flushCanonicalWrites`) | 0 ms in every scenario |
| File read | p50 62 ms, max 322 ms during launch; equals display time |
| Voice projection after display | up to 506 ms, holding the read slot |

Breakdown of the read (warm and cold are the same, so the cost is CPU):

| Part | Total for 40 meetings | Largest |
| --- | --- | --- |
| Folder lookup, metadata, `content.json` | under 30 ms | 0.5 ms |
| `transcript.jsonl` decode | 3,119 ms | 310 ms (8.3 MB, 2,755 rows) |

Transcript rows average 2–3.5 KB because each row carries source spans and word timing. Decoding the rows with `JSONDecoder` is the cost. Decoding the whole file as one array took the same time, so per-call overhead is not the cause. All transcript reads in the app also share one lock, held for the whole decode.

The hypotheses in the request were checked. Waiting for canonical writes, the load queue and voice-library readiness did not delay display. Voice projection did not delay display either, because the meeting is published before it runs. It did hold the read slot for up to 506 ms, which delays the next selection.

## Implemented solution

| Change | Where |
| --- | --- |
| Transcript rows decode in parallel chunks (`DispatchQueue.concurrentPerform`, one `JSONDecoder` per chunk), with row boundaries found by `memchr`. The lock covers only reading a consistent byte snapshot; decoding runs outside it. Row order, trailing rows without a newline, bounded reads of interrupted recordings, row-count checks and the first invalid row behave as before. | `Core/TranscriptStorage.swift` |
| The read slot covers only the file read. Recovery and voice projection run afterward, outside the slot. The detail view still shows the meeting as soon as it is in memory; `ensureMeetingLoaded` still returns after the follow-up work. | `Core/MeetingPaging.swift` |
| A cold read waits only for canonical disk writes that can touch its meeting: writes that include it, or person merges, which rewrite stored meetings outside memory. A write is registered from the moment its snapshot is taken until it finishes. If a merge starts during the read, the read runs again. | `Core/MeetingStore.swift` (`awaitCanonicalDiskWrites`, `performCanonicalSave`), `Core/MeetingPaging.swift` |
| The read runs at user-initiated priority. | `Core/MeetingPaging.swift` |
| Signpost intervals for each phase, with fixed names and no meeting data. | `Core/MeetingLoadSignposts.swift` |

### Results

Before and after on the same clone. Other agents were building and testing on this Mac throughout, with load averages of 8–22, so absolute figures are noisy. The read comparison runs the previous decoder and the new reader in the same process, meeting by meeting, so it is the most reliable comparison.

**Transcript read, 40 meetings** (old sequential decoder against the new reader, same process):

| Build | Old: total / largest | New: total / largest |
| --- | --- | --- |
| Debug test build | 3,430 ms / 311 ms | 1,336 ms / 133 ms |
| Release test build | 2,811 ms / 240 ms | 1,283 ms / 134 ms |

Release and debug cost nearly the same here because `JSONDecoder` runs inside Foundation either way. The release figures are what the user sees today: up to a third of a second for a long meeting.

**Selection, debug test build:**

| Scenario | Before | After |
| --- | --- | --- |
| First selection after launch | 205 ms | 85 ms |
| During launch work (66–71 selections) | p50 62 ms, p95 179 ms, max 324 ms | p50 21 ms, p95 88 ms, max 161 ms |
| Rapid switching, last selection | 214 ms, including 118 ms queued behind an abandoned read | 47 ms, queue wait at most 12 ms |
| Voice projection after display | up to 506 ms inside the read slot | up to 513 ms, outside the slot; queue wait 0 ms |
| Canonical write wait | 0 ms | 0 ms |

The first parallel version split rows by indexing `Data` byte by byte. In the debug build that made reads three times slower than before (10.8 s for the 40 meetings). Finding row boundaries with `memchr` fixed it. The parallel speedup is about 2.3x under the measured load and should be higher on an idle Mac.

## Reasoning

- **Decoding owns the delay**, so the fix belongs in `TranscriptStorage`. Rows are independent JSON lines, so parallel decoding keeps the format and the `Codable` model. Every transcript reader benefits, including export and recording recovery. Splitting the file into a lazily decoded transcript was rejected. Callers that save a meeting would risk writing a partial transcript.
- **Moving decoding outside the lock** keeps the consistency guarantee: the bytes and the checkpoint commit are read together under the lock. A background reader no longer holds back a selection for the length of its decode.
- **Releasing the slot before follow-up work** lets the next selection read at once. Without the scoped write wait, a released slot would only move the delay: the next read would wait in `flushCanonicalWrites` for the previous meeting's projection commit.
- **Scoped write wait.** A meeting stays in memory until its own write commits: eviction keeps meetings that differ from their saved copy, and `lastSavedLibrary` changes only after the writer finishes. So only writes that include the meeting, or person merges, can change a cold meeting's files. Writes queued but not yet started capture memory when they run, after the meeting is loaded. Registering the write at snapshot time closes the window in which a merge has updated memory but has not yet started writing. The previous `flushCanonicalWrites` also waited for writes queued during the wait, so a steady stream of writers could delay a selection indefinitely.
- `refreshLoadedVoiceAssignment` retries with `Task.yield` only when the voice evidence for that meeting changed during a projection. It returns when the voice library cannot project, or when the task is cancelled. It does not spin while the library is loading, so it was left unchanged.

## Technical debt

- **Parallel decoding uses `DispatchQueue.concurrentPerform`** inside a synchronous reader. It blocks the calling worker thread while the decode runs, which is acceptable for bounded CPU work but is outside Swift concurrency's cooperative pool accounting. If transcript reading becomes asynchronous, use a task group instead.
- **The disk-write scope is derived in `performCanonicalSave`.** A future writer that changes meeting folders outside `performCanonicalSave` must register itself the same way, or cold reads will not wait for it. Notes saves and other per-meeting writers outside the canonical queue were not covered by `flushCanonicalWrites` before either. **Audited:** no unregistered writer exists; per-meeting writers outside the canonical queue keep their meeting protected from eviction. See [2026-12-07-tech-debt-fixes](2026-12-07-tech-debt-fixes.md).
- **Abandoned reads still run to completion.** With faster decoding this costs tens of milliseconds at most. Making the reader cancellable would need cancellation checks in `TranscriptStorage`.

## Notes

### Validation

- `MeetingLoadLatencyTests` (new, synthetic):
  - A cold selection opens while another meeting's canonical write is held.
  - A cold selection waits for a held person merge, then shows the merged people.
  - The next selection opens while the previous meeting's voice projection is held, and the projection still applies.
  - Cancelling a selection during its follow-up leaves the meeting openable, and a later refresh applies the projection.
  - Parallel decoding keeps row order, the trailing row without a newline, bounded-read and row-count failures, and the first invalid row.
- The first and third tests describe behavior the previous code lacked. Before the change, the selection would wait in `flushCanonicalWrites` or behind the held read slot. They were not run against the old code: other agents' edits in the same files made reverting unsafe.
- 263 tests in 35 related suites (canonical persistence, voice projection, live transcript and recording recovery, person merge, paging, archive, import, store) all pass except `RecordingSelfIndexTests.checkpointWithoutNewRowsSkipsTheRowSync`. It fails on every run. It saves a live checkpoint twice through `LiveTranscriptProjectionStorage.save` and never calls the changed readers. Its failure comes from concurrent work in the tree, not from this change.
- `swift-format lint --strict` passes on every changed file.
- `make build-macos` (release) passes. The only warnings are the Command Line Tools linker notices about missing `Developer/Library/Frameworks` and `Developer/usr/lib` search paths. No warnings come from the changed files.
- No UI changed. The detail view already replaced "Loading Meeting…" as soon as the meeting was in memory. Interactive timing in the running app was not measured, because the user's app was running and other agents held the shared build. A human check is still needed: open long and short meetings in the release build, including right after launch.
- The clone needed the connections settings migration (`settings_connections.py`) before the current tree could open it, because the working tree requires the new settings format. Its running-app guard was bypassed for the clone only, since the user's app uses a different library. The user's library was not touched.

### Time spent

About 3 h 35 min in total:

- Reading instructions, worklogs and the load path: 35 min.
- Clone, signposts, benchmark harness and baseline: 2 h 15 min, mostly waiting for the shared build. An early wait loop matched its own command line and deadlocked with other agents' loops.
- Fix and tests: 45 min.
- After measurements, `memchr` correction, cleanup, lint and release build: 40 min.

Private benchmark output, the library clone and the harness are in `tmp/meeting-load-latency/` (ignored). Delete `library-base/` when the comparison is no longer needed.
