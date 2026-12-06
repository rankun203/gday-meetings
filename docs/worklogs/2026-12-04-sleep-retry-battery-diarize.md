---
title: Sleep-interrupted task retry and power-aware automatic diarization
date: 2026-12-04
status: implemented
scope: swift-managed-tasks-settings
---

## Problem

After two long recordings ended on battery, automatic Speaker Diarization failed with "Unable to compute the asynchronous prediction using ML Program. It can be an invalid input data or broken/unsupported model." The following summary steps failed with network errors. Each task showed **Needs Attention** with **Retry**. Retrying both meetings at once ran two full diarization passes, which kept the app above 170% CPU for several minutes.

Evidence from `pmset -g log` and the task journal, with times in local time:

| | Recording A | Recording B |
|---|---|---|
| Diarization started, on battery | 15:30:46 | 14:44:50 |
| Lid closed (Clamshell Sleep) | 15:30:52 | 14:45:29 |
| DarkWake | 15:32:16 | 14:47:33 |
| Core ML prediction failed | 15:32:41 | 14:47:43 |
| Summary failed with `URLError` | 15:39:20 (waking) | 15:02:50 (DarkWake) |

Sleep notifications showed the Neural Engine driver powering down (`H11ANE … SetState to 0`). The same input succeeded on retry, so the model and audio were valid. The generic failure branch in `ManagedTasks.swift` assigns `recovery: .manual` to every failure except remote transcription with a network error, so these transient interruptions required manual retry.

## User Intention

- Investigate the "Needs Attention" failures and fix their cause.
- Add two switches for automatic diarization, because it loads an extra local model and costs more on battery: **On Power Adapter** and **On Battery**, in place of one switch.
- On battery with **On Battery** off, automatic diarization waits until power is connected; it does not skip the meeting. **Superseded 2026-12-06:** it now finishes as "Skipped on battery." See `2026-12-06-pipeline-steps-and-timeouts.md`.
- Implement both parts. Delegate implementation to an Opus 5.5 sub-agent.
- Keep disk usage low during macOS builds.

## Implemented solution

Implementation was delegated to an Opus 5.5 sub-agent and integrated after review. It ran in two rounds; the second round addressed review findings 1–3 below.

### Sleep-interrupted task retry

- `ManagedTaskWakeObserver` also observes `NSWorkspace.willSleepNotification`. `MeetingStore` tracks `systemSleepGeneration` and `isSystemAsleep`. A full wake clears the asleep flag; a dark wake posts nothing, so the flag stays set.
- `runManagedTask` records the generation and asleep flag at start. A generic failure whose run overlapped a sleep, or started during a dark wake, is recorded as `failed` with `.automatic` recovery and "Interrupted when the Mac went to sleep." Cancellation, missing-meeting, receipt, `sourceChanged`, and remote-transcription rules are unchanged.
- Wake recovery waits up to 30 seconds for `NWPathMonitor` to report a satisfied path (`NetworkReadiness`), then resumes automatic-recovery tasks. A new sleep or wake cancels a pending wait. If the failure is recorded after the wake, recovery starts through the same wait.
- Wake recovery used to convert any non-queued diarization or summary record into a manual "interrupted" failure. It now leaves `failed` records alone, because those already carry their recovery decision.
- `ManagedTaskRecord.attentionReason` already excludes `failed` + `.automatic`, so these tasks do not appear in **Needs Attention**. A retry that fails without a sleep overlap uses manual recovery and does appear there.
- `startManagedTasks` and wake recovery used to drop a call that arrived during a running pass. They now record one coalesced rerun, which runs when the pass finishes. Power, setting, and recovery triggers are no longer lost.

### Power-aware automatic diarization

- Settings: `autoDiarizeOnPowerAdapter` keeps the saved `autoDiarize` key. `autoDiarizeOnBattery` is new. An existing settings file without the battery key copies its `autoDiarize` value, so current behavior is preserved. Fresh installs default to adapter on and battery off. **On Battery** applies only while **On Power Adapter** is on; its stored choice is kept while the adapter switch is off.
- `PowerSourceMonitor` uses `IOPSCopyPowerSourcesInfo`, `IOPSGetProvidingPowerSourceType`, and `IOPSNotificationCreateRunLoopSource`. A Mac without a battery counts as on its power adapter.
- `startManagedTasks` holds automatic diarization (pipeline and standalone) while on battery without battery permission. Held tasks are filtered inside the paged query, so a manual diarization task behind them still starts. Held tasks show "Waiting for power adapter" and return to "Waiting to start" when released. A power change or a change to either switch triggers scheduling. Manual tasks are never held, and a task that is already running finishes.
- UI: **Automatically Diarize** heads the provider status, followed by indented **On Power Adapter** and **On Battery** switches. Accessibility labels: "Automatically Diarize on Power Adapter" and "Automatically Diarize on Battery". **On Battery** is disabled while **On Power Adapter** is off.
- Docs: `apps/client-macos-swift/docs/UI_DESIGN.md`, `UI_PREVIEW.md`, `docs/design/live-transcription-research.md`.

## Reasoning

- macOS always sleeps on lid close on battery without an external display; idle-sleep assertions cannot prevent it, and blocking idle sleep would cost battery. Retrying after wake fixes the cause of the manual step without fighting the platform.
- A task is retried automatically only when a sleep overlapped its run. A later failure without sleep uses manual recovery, which bounds retries.
- DarkWake does not post `NSWorkspace.didWakeNotification`, so retries wait for a full wake.
- The power source is checked when an automatic diarization task starts, not when the pipeline is created, so a meeting recorded on battery is labeled after the Mac is plugged in.

## Technical debt

- **Pipeline summary waits with diarization (retained by design).** The pipeline's summary depends on its diarization step, so on battery without battery permission, summary and to-dos also wait for the power adapter. This keeps speaker labels in summaries and avoids a second paid summary request. A separate summary-without-labels path would remove the wait but would require resummarizing later.
- **Coalescing test uses a simulated pass.** The test sets the scheduling flag and calls the real finish path instead of suspending a real pass. Deterministic interleaving would require a test hook; add one if scheduling races recur.
- **Duplicate summary request possible.** Automatically retrying a summary after a sleep-time `URLError` can send a second paid request if the provider completed the first. Manual Retry had the same consequence. Remediation would need provider-side idempotency keys.
- No schema debt. Only one new settings key was added, and it has a migration default.

## Notes

### Review

- First-round review found three issues: **On Power Adapter** had no effect with the adapter off and battery on; summary retries at full wake could fail before Wi-Fi returned (as in the real incident); scheduling triggers were dropped during a running pass. Each was fixed with tests in the second round.
- A forced-battery run of the full suite found one real bug: with both switches off, standalone tasks were held instead of cancelled. It was fixed. Two summary tests were also made independent of the host's power source.

### Validation (source `a957ef2` + uncommitted diff)

- `make lint-macos`: clean.
- `make test-macos`: 1,809 tests in 288 suites; 1 failure, `NativeTranscriptGeometryTests.sourceReplacementDuringColumnSettlingHasNoStaleRowGaps` (table width at line 239). It fails deterministically, 3 of 3 runs. No transcript or table sources changed. Scroll bars are set to Automatic with a pointing device attached, which can change scroller width, so this failure likely depends on the environment. It was not run on a clean HEAD because the agent must not create a separate checkout.
- New tests: `ManagedTaskSleepRecoveryTests` and `DiarizationPowerSourceTests`; updated settings, policy, scheduling, pipeline, and summary tests.
- `make build-macos` (release): succeeded. No source warnings. Existing warnings: Command Line Tools `ld` search paths and the `wait` call in `StreamingPlaybackTests.swift:86`.
- UI: the production `GeneralSettingsView` was rendered offscreen to `tmp/battery-diarize/settings-{before,after,after-battery-off,after-adapter-off}.png`. Layout and wording match the design. Offscreen rendering omits switch tint and surfaces. Keyboard, VoiceOver, and live Preview interaction were not checked, because the agent shell has no Accessibility or Screen Recording permission.
- Not verified end to end: real lid close during diarization, real plug and unplug transitions, and wake with delayed Wi-Fi. These need a manual test on the release build.
- Disk: builds ran in place; `.build` is 6.2 GB with 66 GB free.

- Before-change UI evidence: screen capture and Accessibility control are unavailable to the agent shell, so Settings is rendered offscreen from the production view to PNG under ignored `tmp/battery-diarize/`.
