---
title: Declarative pipeline steps, search-index gate and task timeouts
date: 2026-12-06
status: implemented
scope: swift-tasks
related:
  - docs/worklogs/2026-12-04-sleep-retry-battery-diarize.md
  - docs/worklogs/2026-12-05-search-quality.md
---

## Problem

- Search indexing ran as soon as a recording's transcript saved. The summary and speaker labels saved minutes later, so each save superseded the running index attempt. The Tasks list showed several "attempts" for one meeting, and the same passages were embedded more than once.
- Pipeline rules were spread across switches in `RecordingPipeline.swift` and `ManagedTasks.swift`. Adding a step meant editing several places.
- Automatic diarization on battery waited for the power adapter, which could hold the summary and index for hours.
- A task that never finished stayed queued or running forever.

## User Intention

- "for each meeting, we can check its pending non-recurring tasks and only index after they are all done (success or fail), this sounds like a tasks composition, we need a declarative way to maintain it in code. for example after recording, if we didn't transcribe, we need to, if we had live transcription ready, we can just do next step which is diarization, if enabled, then regardless of success or fail, we do summary, and index, and no task should ran twice, please research the best practice and propose a solution, and have codex with astra 6 high to propose a solution as well, a pattern, for easier future maintain."
- "for the pipeline, please delegate the work and finish the works."
- "diarization should not wait for power adapter, if it's not enabled, it should be skipped, don't you think so? also a task should have timeouts, like 24h or something (of wake time, sleep not count, if possible), to ensure eventually it will be processed"

## Implemented solution

### Declarative steps

- `Core/PipelineStep.swift`: `PipelineStep` declares each step's needs (`.settled` or `.succeeded`), the content it writes, whether it is enabled, and a `prepare` result (`.run`, `.alreadySatisfied`, `.skip`). `PipelineDefinition` validates unique IDs, known references and no cycles, and materializes the steps into the existing `ManagedTaskRecord` batch.
- `RecordingPipeline.recording` declares finalize → transcribe → diarize → associate → summarize → extract to-dos once. A finalized live transcript makes transcription `.alreadySatisfied`. Stored dependencies equal the previous edges exactly; an equivalence test compares all 256 settings combinations with the old builder.

### Search-index gate

- A meeting is indexed only when no content-writing task for it is unsettled. Content writers are the steps with non-empty `writes`, including standalone and manual tasks of those kinds. "Settled" includes success, skip, terminal failure and cancellation.
- The scan, admission and the queued → running transition check the gate. The final check and the start are one journal operation (`saveManagedTask(_:requiringSettledContent:)`), so a writer admitted in between keeps indexing queued.
- When the last writer for a meeting settles, a wake-up schedules indexing. A burst of settlements runs one check per meeting.
- The status never says "up to date" while meetings wait: "1 meeting will be indexed after its processing finishes."
- A superseded attempt ends with "Meeting changed. Indexing restarted."

### Diarization on battery

- An automatic diarization task that starts on battery with **On Battery** off finishes as "Skipped on battery." It is not retried automatically when the Mac is plugged in; **Rerun Diarization** still works. This reverses the 2026-12-04 wait rule.

### Timeouts

- `Core/ManagedTaskAwakeTime.swift`: one library-wide awake-time ledger advanced by `SuspendingClock`, which stops while the Mac sleeps. Time while recording, loading, quitting or changing library is excluded. It is saved in `.task-awake-time.json` every 10 minutes, before sleep and at quit.
- Each task stores `awakeBudgetStart`, written only on rows already being written. A task fails with "Timed out after 24 hours without finishing." when the ledger passes its start by 24 hours, then needs attention with Retry.
- Exempt: search indexing, recording finalization, previews, and queued tasks whose dependencies are unsettled (their budget starts when they run).
- Expired tasks that aren't running fail in one journal batch.

## Reasoning

- Claude and Codex (gpt-6-astra, high) proposed the same pattern independently: a declarative step table materialized into the existing journal, plus level-triggered reconciliation for indexing. Proposals: `tmp/task-composition/proposal.md`, `tmp/task-composition/codex-proposal.md`.
- An index step at the end of the pipeline would miss later edits and manual tasks, so indexing stays a reconciler that checks durable state; events only request a check.
- No waiting index row is created for gated meetings: it would carry a stale revision and be superseded by each later save, which recreates the extra attempts.
- A ledger replaced a per-task awake counter, which appended one journal line per unfinished task every 10 minutes.

## Technical debt

- A writer that never settles holds indexing for its meeting. This is the requested semantics; the 24-hour timeout bounds it for non-exempt tasks.
- Audio import is a background job, not a managed task, so it does not hold the gate. Remediation: make import a managed task with `writes`.
- `PowerSourceMonitor.onChange` has no caller after the battery change. Remove it when the monitor is next touched.
- Sleep exclusion relies on `SuspendingClock`; tests use an injected clock, and real sleep was not exercised.

## Notes

- Codex integrated review items 5 (awake time charged twice around sleep) and 6 (gate race) are fixed, with tests `sleepAccountingDuringATickChargesEachIntervalOnce` and `writerAdmittedAfterSelectionKeepsIndexQueued`.
- 300 simultaneous timeouts take a few seconds; the test asserts under 20 s.
- Validation: full suite 2001 tests passed; `make lint-macos` clean; release build passed after fixing two Swift 6 concurrency warnings in the timeout batch.
