---
title: macOS 27 hang when hiding a meeting tab
date: 2026-12-13
status: implemented
scope: swift-meeting-tabs, macos-27-compatibility
---

## Problem

On macOS 27.2.1, Gday Meetings stopped responding at 100% CPU about a minute after launch. A sample of the process showed the main thread stuck in one stack for over 40 seconds:

1. `NSHostingView.layout()` flushes SwiftUI transactions and calls `NativeTranscriptView.updateNSView`.
2. `updateNSView` sets `scroll.isHidden = true` because the Transcript tab is mounted but no longer selected (`meetingContentHidden`).
3. The table holds first responder, so AppKit searches the key view loop (`nextValidKeyView`). It asks each `NSHostingView` for its focus candidates.
4. `NSHostingView.responderNode` updates the view graph that is already updating. AttributeGraph reports a cycle (`print_cycle`) and never returns.

The user also asked for a check of other macOS 27 compatibility issues.

## User Intention

> "meeting notes is stuck, please investigate"

> "yes force quit, and do a fix, this happened only in this new OS, please check other compatibility issues"

> "and have codex astra 6.3 high to do code review"

## Implemented solution

| Change | Where |
| --- | --- |
| `MeetingContentScrollView` applies `meetingContentHidden` on the next main-queue turn, after SwiftUI finishes its update. It keeps only the latest request, so a quick hide-then-show leaves the view shown. `willConceal` runs before hiding. | `UI/MeetingDetailView.swift` |
| The transcript scroll view subclasses it; hiding still commits an open edit and closes the speaker picker, now through `willConceal`. A queued edit or speaker-picker activation that arrives after the tab is hidden does nothing. | `UI/NativeTranscriptView.swift` |
| Both representables cancel a pending request when dismantled. | `UI/NativeTranscriptView.swift`, `UI/NativeMarkdownReadingView.swift` |
| The retention test requires the transcript table to hold first responder before switching tabs, so it keeps exercising the hang's precondition. | `Tests/GdayMeetingsTests/MeetingTabRetentionTests.swift` |
| The Summary reading view uses it too; it hid its scroll view the same way. This change is preventive: only the transcript hang was reproduced. | `UI/NativeMarkdownReadingView.swift` |
| The live-input delivery test hands `AppleLiveAudioInput` an Int16 analyzer format. | `Tests/GdayMeetingsTests/LiveTranscriptDeliveryTests.swift` |

## Reasoning

- **Defer instead of removing the hide.** Hiding at the AppKit layer is still the supported way to leave the key view loop and resign first responder (see `2026-12-08-tab-switch-latency.md`). Only its timing was wrong: outside the SwiftUI update, the same key view search completes normally.
- **One scroll view base class.** Both representables had the same pattern and the same risk. A shared subclass keeps the latest-request rule in one place.
- **Rejected: `makeFirstResponder(nil)` before hiding.** Resigning inside the update can also publish focus changes back into SwiftUI, so it would not remove the re-entrancy.
- **Visibility guard instead of an activation generation counter.** An activation that runs before the deferred hide is committed by `willConceal`; one that runs after finds the cell hidden. The guard covers both orders with one check at the point of activation.

## Compatibility check

| Check | Result |
| --- | --- |
| Other `updateNSView` methods changing visibility or focus | Only the two hides above. `NativeLibrarySearchField` calls `makeFirstResponder(nil)` in an update when its focus binding turns off; that path does not search the key view loop and did not hang in tests. `MarkdownNotesEditor` resigns only when editing turns off. Left unchanged. |
| Speech `AnalyzerInput` | On macOS 27 it traps (`EXC_BREAKPOINT`) for a Float32 48 kHz buffer. It accepts the format `SpeechAnalyzer.bestAvailableAudioFormat` returns (Int16, 16 kHz), which the app uses for live and recorded transcription, and Int16 at 48 kHz. Only the test used Float32. |
| Full test suite | 2,234 tests: one failure, `LibrarySidebarTests.sidebarTransitionKeepsWorkspaceInsideWindow`. It also fails with this task's UI changes removed. The overflowing view is SwiftUI's private `KeyViewProxy` (126.5 × 24 pt, ending 10 pt past the window at 900 pt wide), a focus proxy rather than drawn content. Left unchanged; see Technical debt. |
| Release build (`make build-macos`, macOS 27.2 SDK) | Succeeds. No compiler or deprecation warnings; only four linker warnings about missing Command Line Tools search paths. |

## Technical debt

- **Added:** none. The deferred hide is the designed behavior, documented on the type.
- **Retained:** the sidebar overflow test fails on macOS 27 because it measures every descendant view, including SwiftUI's invisible `KeyViewProxy`. Excluding views by a private class name would be fragile. Remediation: measure only views that draw (for example, views with layer contents or an accessibility role), after confirming on screen that no visible content overflows during the sidebar transition.

## Notes

- **Reproduction:** `MeetingTabRetentionTests` focuses the transcript table and switches to Summary. With the previous `NativeTranscriptView.swift`, the test process ran at 99% CPU for 8 minutes in the same stack as the app, until the timeout ended it. With the fix it passes in 0.55 s. A minimal synthetic window that hides a focused table inside `updateNSView` did not hang, so the cycle depends on the app's nested hosting views.
- **Tests:** after the review fixes, 121 tests in 17 tab, transcript, Markdown, notes, and live-delivery suites passed. `LiveTranscriptDeliveryTests` crashed in `AnalyzerInput.init` before the format change. `make lint-macos` passed.
- **Independent review:** Codex `gpt-6.3-astra`, high effort, read-only. It judged the deferred hide essential and the shared subclass sound. Accepted: guard queued edit and picker activation after hiding (an older race), cancel pending requests on dismantle, require the test's first-responder precondition, complete this record. Not taken: an activation generation counter (the visibility guard covers both orders) and further test cases for rapid cancellation and open pickers. A follow-up review confirmed the guard reasoning and found no regression for visible edits or pickers. It noted two non-blocking gaps, left as follow-ups: a queued activation is not invalidated if the view is shown again before it runs, and the test does not cover grouped-row activation, cancelled hides, or a focused Summary.
- **Not verified:** VoiceOver, and interactive use of the installed build on macOS 27.

## Time spent

- Investigation (sampling, code reading, reproduction): about 30 minutes.
- Fix and compatibility checks (full suite, Speech format probe, sidebar diagnosis, release build): about 45 minutes, mostly test and build time.
- Review and follow-up fixes: about 20 minutes.
