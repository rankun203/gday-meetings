---
title: Smart Search answer streaming stalls on long transcripts
date: 2026-12-07
status: implemented
scope: swift-smart-search
---

## Problem

During a Smart Search, the streamed answer appeared at about one character every 2 s. The answer cited two long meetings (transcripts of 2,755 and 1,163 rows, 8 MB and 3.2 MB). In the running app, one background thread stayed near 98% CPU while the main thread was idle. The process held 9–12 GB.

Cause: `SmartSearchReducer.buildAnswer` created a new `SmartSearchSpeakers` for each draft snapshot. Its per-meeting transcript cache was discarded every time, so every snapshot reread and reparsed the full `transcript.jsonl` of each cited meeting to find the speaker. The reducer is serial. Model stream events (one per argument delta, each carrying the full arguments so far) queued in the unbounded event stream behind the parse, so draft text advanced only as fast as transcripts could be reparsed. `committedResults` had the same pattern for row text.

The search log confirms the backlog: the agent finished in 18 s, but results appeared 864 s after submission. `sample` was skipped because the user was recording a meeting.

Reproduced with a temporary probe (not committed): a synthetic 8 MB, 2,800-row transcript, one cited passage, and 150 streamed glance updates sent to `SmartSearchReducer` back to back, debug build.

| Code | Time for 150 updates | Peak footprint | Footprint after |
| --- | --- | --- | --- |
| Before | 478 s | 13,547 MB | 703 MB |
| After | 0.003 s | 37 MB while streaming | 121 MB (one background parse, cached for the run) |

The repeated parses, not the queued events, account for the memory: each reparse allocated the whole transcript's JSON objects again faster than they were freed.

## User Intention

- "the streaming should only have its own light streaming work, not affected by transcript."
- Asked why the two remote things conflict. Answer: only the model stream is remote; transcript parsing is local, and both ran on the same serial reducer.

## Implemented solution

- `SmartSearchTranscriptDetails` (actor, `SmartSearchRuntime.swift`) owns one `SmartSearchSpeakers` per run and returns the speaker and row text for cited transcript passages. Each transcript is parsed at most once per run, off the reducer.
- The reducer keeps resolved details by label. Drafts, the checked glance and provisional results only look them up. A missing detail starts a background read and shows without a speaker; when the read finishes, the reducer rebuilds the draft and kept results and publishes.
- Kept passages are read when `commit` finishes, so speakers are usually ready before the answer streams.
- `finish` is now `async` and awaits details for kept passages and every complete citation in the final payload, streamed draft or checked glance, so the final answer and results always have speakers and row text.
- Test: `streamedAnswerDoesNotWaitForTranscriptReads` holds transcript reads open and checks that draft text and the citation still publish, then that the speaker appears once the read completes.

## Reasoning

- Moving the parse off the reducer separates the remote stream from local file work, which matches the user's requirement. Caching alone would still block streaming during the first parse of an 8 MB transcript.
- Event coalescing in `AgentLoop` (a latest-value mailbox for argument deltas) was considered and not done: with transcript reads removed, handling a `modelWriting` event is an assignment plus a throttled publish, so the queue no longer builds up. Revisit if profiling shows event handling cost.

## Technical debt

None added. The `beforeReading` hook on `SmartSearchTranscriptDetails` exists only for the regression test; it defaults to nil.

## Notes

- `make test-macos --filter 'SmartSearch|AgentResponses|AgentCore'`: 103 tests in 7 suites pass, including the new test.
- `make lint-macos`: clean.
- The running app still holds the memory from the slow search (7.6 GB after it finished); it returns when the app restarts.
- `make build-macos` (release): succeeds. The only warnings are 4 linker notices about missing Command Line Tools search paths, unrelated to this change.
- Not installed: the user was recording, and installing would replace the running app. Live check of the streaming speed is pending until after the recording.

## Time spent

- Investigation (logs, CPU, code): ~15 min
- Coding and tests: ~15 min
- Review, lint, build: ~10 min
