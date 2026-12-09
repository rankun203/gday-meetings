---
title: Stop recording on screen lock and sleep
date: 2026-12-08
status: implemented
scope: swift-recording-settings
---

## Problem

A recording kept running after the person locked the screen or the Mac went to sleep. Sleep paused capture without saving, and a locked Mac could record a room nobody was attending.

## User Intention

> auto stop a recording when screen is locked or going to sleep (both should be a setting in General that defaults to true)

## Implemented solution

- Settings: `stopRecordingOnScreenLock` and `stopRecordingOnSleep` in `AppSettings` (`Core/Models.swift`). A settings file without the keys decodes both as on.
- General → Recording: **Stop When Screen Locks** and **Stop When Mac Sleeps** after the live transcription rows (`UI/GeneralSettingsView.swift`). Accessibility labels: "Stop Recording When Screen Locks" and "Stop Recording When Mac Sleeps". The switches stay editable during a recording and apply to it.
- `Core/RecordingAutoStopObserver.swift` observes `com.apple.screenIsLocked` on `DistributedNotificationCenter` and `NSWorkspace.willSleepNotification` on the workspace center. `MeetingStore` creates it beside `ManagedTaskWakeObserver`, with both centers injectable (`sessionNotifications` is new). Releasing the observer removes both observations.
- `MeetingStore.stopRecordingAutomatically(_:)` checks the matching setting and calls `stopRecording()`, the **Stop & Save** path, so finalization and automatic steps follow existing rules. Then it shows "Recording stopped when the screen locked." or "Recording stopped when the Mac went to sleep." through the existing `errorMessage` alert. A problem from the stop becomes the alert's detail.
- States:
  - No recording: nothing happens.
  - Starting (`isStartingRecording`, from the first line of `startRecording` until it returns): the event is saved as `pendingRecordingAutoStop`, and a pending permission prompt is cancelled (as on quit). When the start returns, its `defer` stops the recording if one was created, or drops the event if the start failed. **Superseded:** the first version waited in a 100 ms polling loop on `captureTransition`. A Codex review found that `captureTransition` is set only after the indexing-suspension `await`, so a lock during that `await` skipped the wait, saw no recording, and capture then started and kept running while the screen was locked.
  - Already saving (`isFinalizingRecording`): nothing happens and no alert appears.
  - Lock and sleep together: `recordingAutoStop` admits the first event only, so the recording stops once and the alert names the first reason.
- `apps/client-macos-swift/docs/UI_DESIGN.md` describes the switches and behavior under General.

## Reasoning

- **Display sleep is excluded.** Capture keeps working while only the display sleeps. If display sleep locks the screen, macOS posts the lock notification and the lock setting applies. A screen saver counts only when it locks.
- **Screen lock signal.** macOS has no public lock API or constant. `com.apple.screenIsLocked` is the long-standing distributed notification. Polling `CGSessionCopyCurrentDictionary` would only add latency.
- **No sleep delay.** `NSWorkspace.willSleepNotification` cannot postpone sleep. Postponing would need IOKit power callbacks (`IORegisterForSystemPower`/`IOAllowPowerChange`) and new infrastructure. It is unnecessary: the writers append audio to their files as it arrives, and sleep keeps the process's memory. A stop that sleep interrupts continues on wake. `AudioCapture.stop` already bounds Core Audio teardown (`stopBound`, 3 s), and the host-time clock used for track ends does not advance during sleep, so tracks are not padded with sleep time. Pipeline tasks that sleep interrupts use the existing automatic retry after wake (see `2026-12-04-sleep-retry-battery-diarize.md`).
- **Notice.** The app has no non-error banner. The existing alert is shown in the main window when the person returns, which fits a one-time event that changes what they expect. A new notification surface (for example `UNUserNotificationCenter`) would add a permission prompt.
- **Placement.** The writing guide groups behavior during capture under **Recording**. The switch labels are short verb phrases; the accessibility labels add "Recording" for context.

## Technical debt

- **Undocumented lock notification (accepted).** No public alternative exists. If Apple removes it, the lock switch silently stops working. A future remediation could poll `CGSessionCopyCurrentDictionary`'s `CGSSessionScreenIsLocked`, which is also undocumented.
- **Alert for an informational event (accepted).** It reuses `errorMessage` instead of a dedicated notice. If more automatic notices appear, introduce one notice surface and move this message there.
- **Concurrent manual stop (accepted).** If the person selects Stop & Save during the same instant as a lock, both calls enter `stopRecording`; one stops it and the auto-stop alert can still appear. Remediation: have `stopRecording` report whether it performed the stop.
- **Test hook and simulated start (accepted).** `recordingStartHook` is a nil-by-default seam in `startRecording`, matching existing hooks. `AudioCapture` cannot be replaced in tests, so the "start reaches recording" case sets `recordingID` during a no-source start. Remediation: a capture protocol with a fake would let tests drive a real successful start.
- No schema debt: two settings keys with defaults for older files.

## Notes

### Validation

- Renders (offscreen production `GeneralSettingsView`, ignored): `tmp/auto-stop/general-before-{light,dark}.png`, `tmp/auto-stop/general-after-{light,dark}.png`. The temporary render test was removed afterward.
- Tests: `RecordingAutoStopTests`, 9 tests (13 cases): settings defaults and round trip, lock and sleep each stop when on and not when off, no recording, lock then sleep stops once, an event while saving does nothing, a lock during a start (both outcomes), notice composition with an earlier message, and observer delivery and removal (display sleep ignored). The first run failed because it waited for `recordingID == nil`, which clears before the stop finishes; the tests now wait for the notice.
- `xcrun swift-format lint --strict` on the changed Swift files: clean.
- Full suite and release build: not run by this agent (resource limit during parallel work); the main agent runs them.
- The offscreen render omits switch tint, matching earlier renders. The switches are left-aligned with existing rows in light and dark.
- Simulated only: lock and sleep are posted on injected `NotificationCenter` instances, and recording is represented by `recordingID` without capture. A real screen lock, lid close, menu sleep, and wake mid-finalization were not exercised; they need a manual check on the release build.
- Starting state: `recordingStartHook` (test-only, like `canonicalWriteHook`) holds the start right after indexing suspension. The test posts a lock during the hold. Starting with no sources fails before devices open, so the test sets `recordingID` to stand in for a capture that reached the recording state; a real successful start would record audio. Both branches are covered: a start that reaches recording is stopped once with the lock notice; a failed start keeps its own message and a later recording is unaffected.
- Not covered by an automated test: a stop error combined with the notice (covered by composing with an earlier message instead).
- Independent review: a read-only Codex review found the start-transition gap above (P2). It was fixed, with a regression test.

## Time spent

- Planning and reading: ~20 min. Coding: ~20 min. Tests and renders: ~25 min, mostly waiting for other agents' builds to compile.
