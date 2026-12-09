---
title: Smoothness pass across the macOS app
date: 2026-12-05
status: implemented
scope: swift-performance
---

## Problem

A read-only review on 2026-12-04 (five Claude Opus 5.5 reviewers and Codex gpt-6-astra) ranked the app's remaining stutter risks. Three patterns recurred: one broad `MeetingStore` publishes routine activity to the whole window; results reach the main actor and trigger document-wide or library-wide work there; and many paths rescan or reload in full instead of applying deltas. The active recording also re-indexed itself about once a second.

## User Intention

- Goal: a high-quality, elegant, smooth macOS app that stays fast at any load; interactions and animations never stutter.
- Implement, in parallel where possible, with Opus 5.5 sub-agents:
  1. Quick wins: unused speaker-label decode, global labeling-history reload key, unthrottled download progress, SQLite in view bodies, Undo files named by ID, checkpoint saves only when content changed, no fixed 250 ms wait at Stop.
  2. Split task progress and list paging out of the shared store.
  3. Stop a recording from re-indexing itself; index it once at finalization.
  4. Move voice and diarization saves off the main thread, batched, updating only what changed.
  5. Make notes editing and Markdown rendering incremental.
- Review with Codex (gpt-6-astra, high). Test the big gains in isolation. Mind disk usage; CPU and RAM are available. Commit meaningful batches.
- Never read API keys or passwords from the Keychain during testing. The screen is locked: verify UI without screenshots or Accessibility-driven clicks.

## Implemented solution

| Commit | Change |
| --- | --- |
| `c1f0fc6` | **Recording.** The library monitor exempts the active recording and replays its held paths at finalization. The event cursor waits until that replay succeeds. Live checkpoints skip unchanged content, and Stop no longer sleeps before saving. |
| `99348d2` | **Quick wins.** Download progress is throttled to 100 ms and playback updates are coalesced (`CoalescingMailbox`). Search rebuild tracks children in a `Set` and submits manifest writes in order on the main actor. Scan enqueue reads meeting IDs from the index instead of loading meetings. |
| `b56c38e` | **Store split.** Task progress (`TaskActivity`) and list paging (`MeetingListState`) are separate `@Observable` models. Menu enablement reads an `AppCommandState` snapshot. The meeting list reloads changed rows only. |
| `3e0658d` | **Notes.** Line starts use prefix sums. Normalization and Undo are incremental, with long lines stored as head, tail and changed middle. Markdown blocks render off the main actor and reuse unchanged blocks. The editor mounts on first Edit. |
| `626408a` | **Search rebuild cancellation.** While a cancellation is being written, the rebuild's children are paused instead of cancelled. They are cancelled after the write succeeds. |
| `147c4b3` | **Notes fixes.** A failed thumbnail always shows its fallback, even when another render was running. Split and join edits keep only the changed span in Undo. |
| `060cf8e`, `b6e10fd` | **Voice.** Voice library writes run through one ordered owner (`VoiceLibraryStore.perform`) and are saved in batched background transactions. Meeting writes take the meeting queue first, then the voice queue. Decisions are saved as deltas with stable Undo filenames. Preparation checkpoints save each batch in one transaction and record a receipt only with a valid vector or a skip reason that still holds. Diarized projection is indexed. Live adoption re-reads the meeting after admission, merges only its change and keeps current notes. Write ownership belongs only to the task running a command, and shutdown closes preparation admission before it waits. |
| `c946114` | **Test fixture.** The transcript geometry fixture pins overlay scrollers, so legacy scrollers (a mouse with Show scroll bars set to Automatic) no longer change its column width. |

### Measurements

These figures come from a release test bundle, as the median of 3 fresh processes, comparing baseline `d115b8b` with `3e0658d`.

| Case | Size | Slowest update (p95) | Main-thread CPU per update |
| --- | --- | --- | --- |
| Streaming summary | 100 KiB | 172.7 → 15.7 ms | 164 → 21 ms |
| Streaming summary | 500 KiB | 771.7 → 18.0 ms | 760 → 21 ms |
| Notes, typing at end | 500 KiB | 56.1 → 27.5 ms | 84 → 59 ms |
| Notes, typing in middle | 500 KiB | 57.8 → 36.1 ms | 86 → 64 ms |

These are work counts from the agents' tests:

- **Recording:** a 300-update recording ran 301 → 1 reconcile passes, 602 → 1 index opens and 27 → 1 fsyncs, and `finish()` went from 0.553 s to 0.0096 s.
- **Store split:** a progress burst sent 39 → 0 `objectWillChange` deliveries from the store.
- **Voice:** each decision now does 0 main-thread writes. The "before" fsync count comes from analysis, because a baseline run was blocked by the shared build.

## Codex review

Codex (gpt-6-astra, high) reviewed each batch, then re-checked the fixes.

- **Recording:** the event cursor could acknowledge held recording events before their replay. Fixed.
- **Quick wins:** a rebuild write could overtake a cancellation, rebuild creation blocked behind pending writes, and a cancellation that failed to save could leave children cancelled. All fixed.
- **Store split:** scan history could stay stale for tasks outside the cache. Fixed with per-meeting history revisions.
- **Notes:** six findings were fixed across two rounds: stale checkbox writes, clipboard normalization, whitespace in code-block reuse keys, thumbnail fallback, long-line Undo memory, and Undo coalescing coverage.
- **Voice:** round 1 found a possible deadlock between the meeting and voice queues, writers that bypassed the queue, receipts without vectors, and stale discovery. Round 2 found that live adoption could overwrite edits (a regression from the rework), a stuck second scan start, receipts for skipped items, and cancellation that did not cross queues. All of these are fixed. Round 3 found that adoption could still restore older notes, that work started by a command inherited its write ownership, and that shutdown left admission open. All three are fixed (`b6e10fd`). Item 6 is deferred; see Technical debt.

## Reasoning

- Five agents share one checkout with disjoint file ownership and the shared `.build`, which avoids extra checkouts and build directories on a constrained disk.
- Parallel compilation makes wall-clock timing noisy, so each agent records deterministic work counts before and after its change. Timing comparisons run serially on a quiet machine against a release test bundle built from the baseline commit (`d115b8b`) and saved as an APFS clone.
- Isolated runs set `GDAY_SWIFT_DATA_DIR` or use Preview, which disables the Keychain (`KeychainStore.isIsolated`).

## Technical debt

- **Forwarding properties on `MeetingStore`.** They keep existing call sites compiling after the store split. Remove them as views move to `TaskActivity` and `MeetingListState` directly.
- **`downloadOrigin` test parameter** on `LocalModelManager`. It lets tests run without network access. Replace it with an injected downloader if more cases need one.
- **Notes saves rewrite the whole file.** Saves are debounced by 0.5 s, but each one re-reads and rewrites `notes.md`. At 500 KiB, main-thread CPU is still about 60 ms per edit because the whole Markdown is converted once per edit. Next step: append when the change only extends the file, rewrite otherwise, and make the conversion incremental. **Resolved:** typing marks the draft, and the delayed save serializes once. See [2026-12-07-tech-debt-fixes](2026-12-07-tech-debt-fixes.md).
- **Search rebuild manifest.** It is written in full every 200 children, so total serialization still grows quadratically with library size. **Resolved:** children are memory only and restored from the task journal. See [2026-12-07-tech-debt-fixes](2026-12-07-tech-debt-fixes.md).
- **Voice, deferred items.**
  - Write ownership is tied to the task running a command. A structured child (`async let`, task group) that calls `perform` while its parent command awaits it would deadlock. None exist today; keep queued entry points separate from owned primitives if one is needed.
  - `awaitPendingWrites` waits for the queue to empty and could starve under back-to-back writers. Readers must tolerate an in-flight canonical commit before it can wait for the captured tail only.
  - A receipt for an example skipped as excluded stays valid if the example is restored later. This predates the batch.
  - The version-2 Undo fixture is derived from current records.
  - `PersonMatchReviewView` still builds whole-library dictionaries.
- **Undo history byte budget.** Notes Undo has no total budget because the window shares its `NSUndoManager`. Per-edit memory is bounded.

## Notes

### Validation

- Final `make lint-macos`, `make test-macos` (1,898 tests in 300 suites, all passing) and `make build-macos` pass at `b6e10fd`, on an unlocked screen.
- An earlier full run failed only `sourceReplacementDuringColumnSettlingHasNoStaleRowGaps`, caused by legacy scrollers; fixed in `c946114`.
- `LibrarySidebarTests` failed while the screen was locked and pass on an unlocked screen, including with all batches applied.
- `make build-macos` (release) passes. The only warnings are Command Line Tools linker notices about missing `Developer/Library/Frameworks` and `Developer/usr/lib` search paths, from the toolchain installation.
- UI checks used tests and work counters only: no screenshots or Accessibility-driven clicks, as the screen was locked. A human check is still needed for scrolling the meeting list during task progress, typing in a long note, reading a streaming summary, and stopping a recording.


Review artifacts: `tmp/perf-review/` (ignored). Agent notes: `tmp/perf-work/` (ignored).
