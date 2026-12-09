---
title: Faster meeting tab switching
date: 2026-12-08
status: implemented
scope: swift-meeting-tabs
---

## Problem

Switching between Transcript, Notes, and Summary takes noticeably long instead of feeling instant.

## User Intention

> "I don't know why, but switching tabs usually take 0.5s or more, not instant, what's waiting there?"

"Tabs" most likely means the meeting tabs in the toolbar. Sidebar destinations (Search, Meetings, People, Tags, Tasks, Agents) were measured too, in case they are what the user means. The intent is to measure first, then fix the cause at the layer that owns it. The fix must preserve tab restoration, the Notes editor state, accessibility, and selection persistence.

## Measurement

### Setup

- **Library copy:** `tmp/tab-switch/library-base/` (ignored), made by `tmp/tab-switch/prepare.py`. It holds APFS clones of the latest 20 completed meetings, plus people and tags. Active captures, live checkpoints, transcription attempts, tasks, the voice library, Undo history, and indexes are omitted. Automatic processing is off and connections are removed. Before copying, the script checked for a pending transaction and confirmed the source files did not change during the copy. Each run used a fresh clone of this copy.
  - Transcripts: 60 MB in total, 176–2,755 rows per meeting (median 1,179).
  - Eight meetings have notes, all under 2 KB. Summaries are up to 12 KB.
- **Synthetic meeting:** 3,000 transcript rows, about 100 KB of notes and 50 KB of summary, with four 1600×900 images.
- **Harness:** `TabSwitchLatencyTests` (opt-in with `GDAY_PERFORMANCE=1`). It mounts the real `LibraryView` in an `NSHostingController` window with its native toolbar. Tabs are switched by sending the toolbar segmented control's action; destinations are switched by selecting rows in the sidebar table. Each meeting starts on Transcript, then cycles Notes, Summary, Transcript. Each switch records four times:
  - **ready:** until the selected tab's AppKit view is visible, holds its content, and has been laid out and drawn;
  - **settled:** until the window is quiet (no layout and no main-actor gap over 4 ms for 8 polls);
  - **main-thread CPU;**
  - **longest gap.**
- **Builds:** debug test build, and a release-like test build (`-c release -Xswiftc -enable-testing`). Release numbers below are the ones that count. Apple Silicon, macOS 26.6, Command Line Tools Swift 6.4. Other agents were building at times.
- **Profile:** Time Profiler through `xctrace`, on the release test bundle with the library copy (2 rounds). Main-thread samples were attributed to the harness's "Tab Switch" signpost intervals. Summaries are in `tmp/tab-switch/before-profile-*.txt`. The trace bundle and its 61 MB export were deleted after summarizing.

### Baseline, release build, library copy (p50 ready / settled, ms)

| Switch to | Ready | Settled | Main-thread CPU |
| --- | ---: | ---: | ---: |
| Transcript | 82–90 (p90 123) | 130–135 | 125 |
| Notes | 59 | 60 | 57 |
| Summary | 59 | 61 | 48 |
| Meetings (from another destination) | 173 | 246 | 236 |
| People | 182 | 339 | 267 |
| Tags, Tasks | 62–72 | 96–100 | 92–100 |
| Search, Agents | 44 | 76 | 65 |

On the synthetic meeting, Notes took 168 ms to ready and Summary 130 ms, with only 50–68 ms of main-thread CPU. The rest was waiting for the off-main Markdown render of a newly created view. Debug numbers had the same shape; Transcript took about 50% longer.

### Measured causes

1. **Every switch rebuilds the tab.** `MeetingDetailView` switched on `tab`, so each switch destroyed the previous tab and created the new one.
   - Transcript: per switch, the profile shows a new `NSTableView` with its cells (about 11 ms in `TranscriptNativeTable.layout`, 6 ms in cell creation, 4.5 ms in `settleLayout`). It also shows `refreshRows` running twice (about 11 ms), passage grouping, and the SwiftUI layout of the new subtree. A new `TranscriptHistoryReader` reread every saved transcript revision, and the labeling history and scan readiness loaded again.
   - Summary and Notes: a new `MarkdownReadingTextView` rendered the whole document again before any text appeared. Block reuse was lost.
2. **The whole library window was evaluated on every tab change.** `meetingTab` was `@Published` on `LibraryWorkspaceState`, which `LibraryView` observes, so every change re-evaluated the window: sidebar, list, split view, and toolbar. Most main-thread samples during a Notes or Summary switch were generic SwiftUI layout (`NSHostingView.layout`, `sizeThatFits`, toolbar item layout), not app code.

Ablations, measured one at a time on the release build and library copy (repeat visits, p50 settled):

| Variant | Transcript | Notes | Summary |
| --- | ---: | ---: | ---: |
| Baseline | 130 | 61 | 61 |
| Keep visited tabs mounted | 48 | 50 | 36 |
| Keep mounted, and only the tabs observe the selection | 28 | 29 | 14 |

## Implemented solution

| Change | Where |
| --- | --- |
| A visited saved Transcript and a visited Summary stay mounted for the selected meeting and are hidden when another tab is selected. Notes and the live transcript are still rebuilt on each visit. | `UI/MeetingDetailView.swift` (`keepsMounted`, `MeetingTabVisibility`) |
| A hidden tab has zero opacity, takes no hit testing, is hidden from accessibility, and is disabled, so its controls leave keyboard focus. Its AppKit scroll views are set `isHidden` through the `meetingContentHidden` environment value. AppKit then removes them from the key view loop and resigns first responder. | `UI/MeetingDetailView.swift`, `UI/NativeTranscriptView.swift`, `UI/NativeMarkdownReadingView.swift` |
| Hiding the transcript commits an open row edit and closes the speaker picker, as removing it did. | `NativeTranscriptView.Coordinator.conceal()` |
| The selected tab lives in its own `MeetingTabSelection` object. Only the toolbar tabs and the meeting detail observe it, through `ObservedMeetingTab`. `LibraryWorkspaceState.meetingTab` forwards to it, so restoration and `selectMeeting` behave as before. | `UI/LibraryWorkspaceState.swift`, `UI/MeetingContentTabs.swift`, `UI/LibraryView.swift` (two call sites) |
| Opt-in timing harness and a regression test. | `Tests/GdayMeetingsTests/TabSwitchLatencyTests.swift`, `Tests/GdayMeetingsTests/MeetingTabRetentionTests.swift` |

### Results, release build (p50 settled, ms; ready in parentheses)

| Switch to | Library before | Library after | Synthetic before | Synthetic after |
| --- | ---: | ---: | ---: | ---: |
| Transcript (return visit) | 130 (82) | 37 (21) | 117 (75) | 30 (18) |
| Summary (return visit) | 61 (59) | 21 (14) | 132 (130) | 21 (13) |
| Summary (first visit) | 61 (59) | 55 (53) | 149 (147) | 181 (179) |
| Notes | 61 (59) | 41 (41) | 171 (168) | 142 (140) |
| Sidebar destinations | 66–339 | 66–291 | 61–237 | 61–249 |

Main-thread CPU per Transcript switch fell from 125 ms to 35 ms. For a return to Summary it fell from 47 ms to 19 ms. Notes improved because the window no longer re-evaluates; its content is still rebuilt. The Summary first visit and the sidebar destinations are unchanged within noise.

## Reasoning

- **Keeping views mounted** removes the rebuild cost at the layer that creates it. Caching rows or rendered documents separately would duplicate state that the views already own. The table and text view also keep their scroll position, row heights, and rendered blocks. Retention is bounded to one meeting: `MeetingDetailView` has `.id(meetingID)`, so changing meetings releases everything.
- **Notes stays rebuilt.** Its Read/Edit mode is set on entry, and leaving the tab finishes an editing session and resumes search indexing (`closeNotes`). Keeping it mounted would change both behaviors. Notes' rebuild cost is small for realistic notes (41 ms settled after this change). Large notes remain a follow-up below.
- **The live transcript stays rebuilt** so continuous recording updates don't run while it is hidden.
- **Hiding at the AppKit layer** is the supported way to remove views from the key view loop and first responder. SwiftUI opacity alone would leave a hidden table focusable.
- **Scoping the observation** follows the existing pattern of narrow observable objects (`NotesDraft`, `SummaryDraftState`). The tab still lives in the window-local workspace, so it survives destination changes.
- `TranscriptHistoryReader` reading every saved revision on each mount was not changed. It no longer runs on tab switches, only when a meeting is opened.

## Technical debt

- **Hidden tabs keep observing the store.** A hidden Transcript still re-derives rows when that meeting's transcript or speakers change. A hidden Summary still renders streamed partials off the main actor. This was accepted because it is bounded to the selected meeting and matches what a visible tab does. If it shows up in profiles during long summaries, pause renders while `meetingContentHidden` is true.
- **The Notes rebuild remains.** On the synthetic 100 KB note with images, Notes still needs 140 ms, mostly waiting for the off-main render. The remedy is to keep Notes mounted once its entry and exit behavior is tied to visibility rather than to view lifetime.

## Notes

### Validation

- **New regression test:** `MeetingTabRetentionTests`. Switching to Summary keeps the transcript table instance, hides it, and leaves it without first responder. Notes is rebuilt on each visit. Returning shows the same transcript and summary views, with no duplicates. It passes on the new code. With the previous code it fails because the transcript table is removed; that follows from the code, but the test was not run against the reverted tree.
- **Targeted suites passed:** `MeetingContentTabsLayoutTests`, `WorkspaceStateTests` (tab reset on meeting change), `MeetingSelectionTests`, `LibrarySearchDestinationTests` (search results open their tab), `NotesViewModeTests`, `NotesLazyEditorTests`, `NativeTranscriptTests`, `LiveNativeTranscriptTests`, and `MarkdownReadingTests`.
- **Full suite:** `bash scripts/test-macos.sh` passed all 2,222 tests in 330 suites (363 s, debug).
- **Lint:** `swift-format lint --strict` passes on every changed file.
- **Release build:** the release-like test build compiled and was measured. `make build-macos` was not run, to avoid extra load on the shared build.
- **Limits:**
  - The harness measures layout and draw passes that it drives itself, not frames presented by the real app. It runs in a test window without the voice library, task journal, or the full 500-meeting catalog.
  - Before the change, the harness measured 60–135 ms, below the user's report of 0.5 s or more. Part of the user's delay may come from library size or background work not reproduced here, such as voice-library load or a large task journal. It could also be presentation timing that the harness does not capture.
  - No isolated app build was driven interactively. A check in the release app is still needed.
- The user's app and library were not touched. Nothing was committed or installed.

### Time spent

About 3 h 45 min: reading and code study 45 min; library copy and harness 30 min; baseline runs, profile and analysis 1 h 15 min (much of it waiting on the shared build); ablations and fix 45 min; tests, after runs and worklog 30 min.
