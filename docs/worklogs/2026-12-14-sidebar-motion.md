---
title: Resize the meeting list with the sidebar
date: 2026-12-14
status: implemented
scope: macos-library-layout
---

## Problem

In the installed release based on f2d8cde, switching the list preference from 360 to 250 pt moved the transcript 110 pt left before the sidebar started opening. At 920 pt the toggle moved into overflow, detail controls ran offscreen, and the list jumped the last 90 pt even with both preferences set to 250 pt. In the first replacement, the sidebar background stopped at the bottom of the title bar.

## User intention

Build a version with one native controller for the sidebar, meeting list, and detail. Resize continuously between the user's widths without a flash. Keep the native sidebar visually continuous behind the window controls. Preserve navigation, focus, and the player. Review the completed code for runtime risks, including safety while the main app is running. Commit and push once review findings are resolved and run the standard installer target.

## Implemented solution

One AppKit split controller owns the columns. The window owns the toolbar and bottom dock. People, Tags, and Tasks keep their existing workspace splits. The window receives sidebar and inspector commands. The playback shortcut respects focused controls in the window and the hosted detail.

The list width follows the space the sidebar reveals. A temporary Auto Layout constraint relates the list width to its leading edge. Reversals reuse the constraint. Cleanup checks that the same transition still owns the layout, then restores native divider handling. Dragging the list cancels the constraint. Dragging the sidebar through its collapse threshold keeps the width linked through the last resize notification. Reduce Motion uses immediate native collapse.

The meeting list starts at 300 pt with the sidebar closed and 250 pt with it open. Saved widths override both defaults, including equal widths. Only user divider drags save changes. The sidebar starts collapsed and uses its own width preference. The split extends to the top of the window. Each column uses AppKit's safe area for content.

## Reasoning

The nested split restored its divider before the sidebar moved. Two independent animations still drifted during reversal. A single spatial relationship keeps both boundaries synchronized while allowing live text reflow. Native split autosave also restored the open state, so the new sidebar stores its width independently. Extending the split gives AppKit room to draw its [native material](https://developer.apple.com/videos/play/wwdc2025/310/). A window probe measured the full 52 pt toolbar inset in the columns, with the first row below the controls.

## Technical debt

People, Tags, and Tasks retain the native width marker for nested SwiftUI splits. Their layout depends on the generated hierarchy until they migrate to an owned split or a supported divider binding. See the [layout audit](../macos-layout-technical-debt.md). Hosting the three columns separately requires explicit command and focus routing. Retest those boundaries when changing toolbar actions or the SDK. Remove the extra routing if a single SwiftUI hierarchy can coordinate the native dividers and preserve these behaviors.

## Notes

All recordings used synthetic content. The main app stayed running. Its installed executable matched the previous local release, whose table and tab changes were committed as 93786ff. The manually disabled macOS release workflow provided no CI runs.

Independent review identified native animated collapse, stale completions, focus scope, and the sidebar drag path. Isolated AppKit drags reproduced the list settling at 250 pt after collapse and confirmed restoration to 360 pt after the correction. Reading focus at the window root caused a toolbar update loop during search navigation. A separate focus reporter removed that dependency. The existing containment check now measures split columns, rendered views, scroll views, and controls to exclude an invisible focus guide. The motion tests also sample the displayed meeting and transcript tables.

Claude Fable 5.2 reviewed the completed source. A hosted sheet probe confirmed that leaving People while merging could reopen the sheet on return. Clearing the request on departure fixed the probe. The window now supplies the People and Tags titles. Fable cleared the follow-up. The diagnostic control only reads its bindings. A native split probe retained a 230 pt sidebar across a return to Meetings and 20 toggles with divider changes. Neither check supported adding another binding setter or width override.

### Validation

- On macOS 27.2.1, the signed release candidate `93786ff-sidebar-fe0574a22f` targeted macOS 26.0 with SDK 27.2. This measurement preceded the Merge sheet and redundant title cleanup. The separate Preview bundle used temporary data, a synthetic 10,000-segment transcript and no preview header.
- The 1200 pt recording showed a 110 pt change in one step in the old build. The repeat run of six toggles in the new build showed 10–11 changes over 225–260 ms per toggle. The largest change between recorded frames was 23 pt. The detail marker moved in one direction on each toggle. A prior capture during compilation skipped 255 ms, so the repeat check used a recording with no interval over 20 ms.
- At 920 pt, six toggles kept equal 250 pt preferences within the same measured width. With unequal widths the list changed in 10–14 steps. The sidebar toggle remained available. Checked light and dark appearance, keyboard toggling, sidebar width restoration across preview launches, and the title bar inset. The first accessibility lookup sometimes found no rows until the preview updated. Full VoiceOver navigation, live capture and hardware playback remain unverified.
- The upper-right search field can still disappear at narrow widths with meeting tabs shown. This also occurred in the installed baseline. The separate search destination remains available.
- Formatting, lint, and all 26 focused tests passed after review. They cover containment, focus, tab retention, search navigation, Space routing, divider persistence, native visibility changes, reversals, and Reduce Motion. Existing Swift 6 concurrency diagnostics appeared in unrelated tests. Command Line Tools reported missing linker search directories. No new source deprecations were reported.

## Time spent

About 50 minutes through review and focused validation, including about five minutes of initial review, 24 minutes of implementation and native probes, 15 minutes of build and test checks, and six minutes of review and follow-up. Several checks ran concurrently.
