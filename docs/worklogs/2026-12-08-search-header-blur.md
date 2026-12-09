---
title: Blurred Search Results header after playback
date: 2026-12-08
status: parked
scope: swift-ui
related:
  - apps/client-macos-swift/Sources/GdayMeetings/UI/LibrarySearchResultsView.swift
  - apps/client-macos-swift/Sources/GdayMeetings/UI/LibraryView.swift
  - apps/client-macos-swift/Sources/GdayMeetings/UI/MeetingDetailSheet.swift
  - apps/client-macos-swift/Sources/GdayMeetings/UI/SmartSearchViews.swift
---

# Problem

On Search Results with Smart Search, after playback started from a citation and the playback bar appeared, a blurred band covered the results header: the status line, **Show Ranking Details**, and **Show Steps**. The band ended in a hard horizontal line just below **Show Steps**, and the text under it was washed out. Before playback, the same screen looked normal.

# User Intention

"Also notice that the layout here has some issue": the header above the results must stay readable after playback starts, as it is before playback.

# Implemented solution

None. The failure did not reproduce in an isolated build, so no code changed. The evidence below narrows the cause for the next attempt.

# Reasoning

## Reproduction setup

- A copy of the current working-tree build ran with a separate bundle identifier and `GDAY_SWIFT_DATA_DIR` pointing to a synthetic library under ignored `tmp/header-blur/`. The library held 47 synthetic meetings, two with silent audio. The installed app and its library were left alone.
- Smart Search ran against a scripted OpenAI-compatible server on `127.0.0.1`. The server searched for exact text, read one transcript, kept three passages, and finished with a cited answer listing every synthetic meeting. No data left the Mac.
- Accessibility actions aimed at the app's process ran each search, played audio, scrolled, and toggled controls. Screenshots captured only the isolated window.

## Cases tried (none showed the band)

| Search | Playback start | Header state | Other variations |
| --- | --- | --- | --- |
| Text Search, 91 matches | **Open and play**, then **Done** | Status only | Results scrolled |
| Smart Search, 47 results | Citation (sheet, then **Done**) | **Show Steps** collapsed | Results scrolled |
| Smart Search | Timeline segment (plays in place) | Collapsed | First playback after launch |
| Smart Search, 9 turns | Timeline segment | Steps expanded and scrolled, then collapsed | Window 1200×800 and 1127×949 |
| Smart Search | Timeline segment | Collapsed | Window key and not key; answer hidden and shown; sidebar hidden and shown |

The dark-appearance attempt ignored the launch argument and rendered light, so dark mode remains untested.

## View-hierarchy findings (lldb, isolated build)

- AppKit draws the toolbar's scroll edge effect above each column as an `NSScrollPocket` inside `NSTitlebarBackgroundView`. Above the results column it uses the hard variant (`NSHardPocketView`) and is exactly as tall as the toolbar (52 pt). It does not cover the header.
- The results `NSScrollView` has `automaticallyAdjustsContentInsets` on, with content insets and safe-area insets of zero. Its top edge sits below the SwiftUI header.
- Setting a 120 pt top content inset on the results scroll view did not change the toolbar pocket. The pocket follows the toolbar and column, not the results scroll view's insets. Disabling automatic insets would not affect it.
- The hard pocket has a dimming layer that extends 52 pt below the toolbar, over the top of the header. Its opacity stayed at 0.01 in every case tried. If this layer became opaque, or the hard pocket grew taller, it would produce the reported band, but neither was observed.
- The Meetings list uses the same hard pocket. The workspace's `.scrollEdgeEffectStyle(.soft, for: .top)` does not reach these AppKit pockets.

## Why no fix

The repository requires fixing the cause, not hiding the symptom. Without a reproduction, changes such as hiding the top edge effect on the results column, moving the header into a `safeAreaBar`, or changing inset behavior are guesses. Each one could also remove the toolbar edge effect people expect.

# Technical debt

None. No code changed.

# Notes

- **Remaining unknowns:** dark appearance; the exact window state at the time of the report; whether a Quick Search model or a longer run is involved; whether playback started from the citation's **Play from** context menu item, which plays in place.
- **Next useful evidence:** when the band appears, a screenshot without private content (or a description of whether it covers the toolbar strip), plus whether resizing the window or toggling **Show Steps** clears it. With the band visible, an lldb dump of `NSScrollPocket` frames in the affected window would show whether the toolbar pocket grew or its dimming layer turned on.
- **Tests and lint:** not run; no code changed.
- **Process note:** an early attempt sent global key events through System Events before automation switched to process-targeted Accessibility actions. Two keystroke sequences, and later one mouse click intended for the isolated app's menu, may have reached another app. The installed app's search field kept its original query afterward.

# Time spent

- Setup, synthetic library, and isolated build: about 15 minutes, including a 3-minute preview build.
- Reproduction attempts and view-hierarchy probing: about 25 minutes.
- Worklog: about 5 minutes.

## Resolution

The user confirmed on 2026-12-08 that the latest build no longer shows the header covering Show Steps. The build made no direct header change; the likely fix is the scroll-edge behavior after the round's layout changes (the compact answer panel and the wider inspector). Not confirmed which change fixed it.

## Reopened (2026-12-08)

### User report

"oh this one comes back, when I clicked on a search result, then close the window, then this issue shows up." After the person opened a result and closed it, the results header (status line and **Show Ranking Details**) sat under a dimming band with a hard edge near **Show Steps**. The playback bar was showing, and the answer inspector column was also shifted down.

A second screenshot showed the answer inspector's **Answer** header centered in its column above **No answer found.** when Smart Search found meetings but wrote no answer.

### Findings so far (code reading only)

- Clicking a result calls `openSearchResult` in `LibraryView`. It sets `presentedSearchResult`, which presents `MeetingDetailSheet` as a window sheet (800×650, a **Done** button, a full `MeetingDetailView`), and it starts playback. Playback adds `MeetingPlayerBar` below the workspace, so the `GeometryReader` around `NavigationSplitView` gets shorter. "Close the window" most likely means **Done** or Escape on this sheet. The context menu's navigate action switches to Meetings and adds the principal toolbar group (meeting tabs, **Back to Search Results**). That path is a second candidate.
- So the reported sequence combines three changes to the window: a sheet that hosts its own `MeetingDetailView`, the toolbar redrawn behind the sheet, and a shorter detail column after the player bar appears. The first investigation tried playback and the sheet (**Open and play**, then **Done**) with Text Search and did not see the band. It never tried Smart Search with the answer inspector open while the sheet was presented, and never tried the navigate path followed by returning through **Back to Search Results**.
- Suspected cause, not yet measured: after the sheet closes or the toolbar changes, the toolbar's `NSHardPocketView` dimming layer stays visible, or the pocket keeps a height measured for a different toolbar. Both the results column and the inspector column were affected, which points to the window's titlebar or toolbar layer and away from the results `NSScrollView` insets.

### Answer-panel empty state

The main agent's change in `SmartSearchAnswerView.body` (`content.frame(maxWidth: .infinity, maxHeight: .infinity)`) keeps the **Answer** header at the top when the run has no answer. That change is kept. Round 3 verified it with renders (see **Answer panel empty states** below).

### Reproduction attempts (round 2, paused)

Setup: a release build of the working tree, copied under ignored `tmp/header-blur-2/` with its own bundle identifier and `GDAY_SWIFT_DATA_DIR` pointing to a fresh clone of the synthetic library from round 1 (47 meetings). Smart Search used the scripted local server and finished with a cited answer, so the answer inspector was open. Input went only to the app's process ID, through Accessibility actions. Screenshots captured only that window. An lldb script (`tmp/header-blur-2/pockets.lldb`) dumped every toolbar background (`NSTitlebarBackgroundView`), scroll pocket, hard pocket, dimming view, and scroll view frame after each step.

| Sequence | Band seen |
| --- | --- |
| Open a result (sheet and playback start), then **Done** | No |
| Same, with the player bar already showing | No |
| Close the sheet right after it opens, before playback loads | No |
| Play from an answer citation (sheet), then **Done** | No |
| **Show in Meetings**, then **Back to Search Results** | No |
| Sidebar: Meetings, then Search, with the player bar showing | No |
| Hide and show the answer | No |
| Close the main window, then reopen it (the same window comes back with its results) | No |
| **Show in Meetings**, close the window, reopen it, then **Back to Search Results** | No |

In every visible case, the results and answer columns kept 52 pt toolbar pockets at the window top, and the dimming view stayed hidden at 0.01 opacity.

### Measured stale state

- **Sidebar column:** when the player bar appears, the window's `NSSplitView` moves up 72 pt and gets 72 pt shorter, so its top stays at the window top. The sidebar's toolbar background keeps its old split-relative position and ends up 72 pt above the window (`{0, 820}` in a window 800 pt tall). It is off screen, so nothing is visible. A minimal hosted window shows the same behavior: `NavigationSplitView` plus a 72 pt bottom bar, with or without the `GeometryReader` wrapper. When the bar is removed again, the background returns to the right position.
- **Content column:** after **Show in Meetings**, closing the window, reopening it, and returning to Search, the results column's toolbar background spanned x 0 to 800, the old Meetings layout, though the column runs from 208 to 800. The sidebar draws over the extra width, so nothing is visible.
- **Reading:** AppKit doesn't always move a split column's toolbar background when the split view's frame changes under it. It moves the background only when that column lays out again. The report would match the same staleness in the detail columns in the opposite direction: a background placed while the split view was 72 pt shorter (player bar showing), then left there after the split view grew. The background would then sit 72 pt below the toolbar, and its hard bottom edge would land on the **Show Steps** row, about 124 pt below the window top. That is still a hypothesis. No sequence above moved a detail column's background.

### Hosted-window experiment (round 3)

A hosted window held a `NavigationSplitView` (sidebar, detail with a toolbar item, and an inspector) above a gray bottom bar. Each step logged every toolbar background frame and the split view frame. The window was 700 pt tall, so a correct toolbar background starts at y = 648.

| Layout | Bar sequence | Sidebar background y | Detail and inspector |
| --- | --- | --- | --- |
| Stacked bar, `GeometryReader` or plain frame | None → 72 → 120 → 72 → none | 648 → 720 → 768 → 720 → 648 | 648 throughout |
| Stacked bar, shown when the window opens | 72 → 120 → 72 → none | 648 → 696 → 648 → **576** | 648 throughout |
| Bar as a bottom `safeAreaInset` on the split | Any of the above | 648 throughout | 648 throughout; the split stays 700 pt tall |

- The sidebar's toolbar background keeps the split-relative position from its first layout. When the split later grows, as when a bottom bar that was present at first layout goes away, the background sits below the toolbar. 576 means a 52 pt band starting 72 pt below the window top, the same geometry as the report.
- In this harness the detail and inspector backgrounds always followed the split. In the app, round 2 showed the results column keeping an old width, so detail columns can latch too. No sequence in the app has yet shown it in the vertical direction.
- With the bar as a bottom safe-area inset, the split's frame never changes, and every background stays correct. The scroll views reported no bottom content inset, though. Whether the AppKit tables (results, meeting list, Tasks) would scroll their last rows clear of the bar is not established.

### Bottom-bar height changes in the isolated build

- **Player bar appearing:** tested in round 2; the detail columns stayed correct.
- **Task row:** a launch with the search index deleted rebuilt the index without showing a task row. No other synthetic task could be started without the speech-recognition permission prompt.
- **Recording:** not tried. Starting a recording in a new bundle identity would trigger a system microphone permission prompt.

So the app's bottom bar was never made to shrink after the results column laid out, which is the case the experiment flags.

### Answer panel empty states

Rendered `SmartSearchAnswerView` at 400×600 for no answer, failed, and stopped, in light and dark (`tmp/header-blur-2/renders/`, combined in `tmp/header-blur-2/answer-states-sheet.png`). **Answer** and **Copy Answer** sit at the top in all six. The empty states center below the divider, and the stopped message starts at the top left. The main agent's `content.frame(maxWidth: .infinity, maxHeight: .infinity)` fix is verified and kept.

### Status

- **Not reproduced in the app:** no app code changed, and no regression test was added. A test without a reproduction in the app would only cover the harness. The experiment test lives at `tmp/header-blur-2/TransportPocketExperimentTests.swift`, outside the test target. The isolated app and local server were stopped by process ID.
- **Likely cause (supported by the harness, not yet by the app):** AppKit places each split column's toolbar background when that column lays out, relative to the split view. `LibraryView` shrinks the split from below whenever the bottom dock (player, recording strip, or task row) appears or changes height. A column laid out while the dock was taller keeps its background too low after the dock shrinks.
- **Candidate fix:** give the dock its space with `.safeAreaInset(edge: .bottom, spacing: 0)` on the navigation split, replacing the current `VStack` sizing. This changes LAYOUT-03's "allocates space for persistent playback/recording controls" design. AppKit tables would need their bottom content insets checked so rows stay reachable above the dock, and the user would need to validate list widths and sidebar animation.
- **Next useful evidence from the user:** when the band appears, whether a task row or the recording strip had just left the bottom bar, and whether resizing the window clears it. Resizing would relayout the columns and clear a latched background.

### Time spent

- Reading worklogs, guides, and code: about 10 minutes.
- Worklog update: about 3 minutes.
- Round 2: release build about 6 minutes; isolated app setup and probe script about 20 minutes; reproduction sequences and layer dumps about 45 minutes; hosted experiment about 10 minutes; worklog about 10 minutes.
- Round 3: hosted experiments about 15 minutes (three test runs); isolated task-row attempt about 5 minutes; answer renders about 10 minutes; worklog about 10 minutes.

## Parked

The user could not reproduce the band again and asked to skip it until it recurs; they will supply reproduction steps then. The bottom `.safeAreaInset` candidate fix is not implemented. On recurrence, check first whether resizing the window clears it and whether the bottom bar had just shrunk (task row, recording strip, player).
