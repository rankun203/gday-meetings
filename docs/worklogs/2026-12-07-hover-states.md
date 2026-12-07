---
title: Hover feedback for clickable controls
date: 2026-12-07
status: implemented
scope: swift-ui
related:
  - apps/client-macos-swift/docs/UI_DESIGN.md
  - apps/client-macos-swift/docs/UI_THEME.md
  - docs/worklogs/2026-09-25-swift-padded-hit-targets.md
---

# Problem

Many clickable controls in the macOS app showed no change when the pointer moved over them. Plain and borderless SwiftUI buttons, borderless menus, colored chips, list rows that act as buttons, and two borderless AppKit buttons gave no hover or pressed feedback. Other controls already had it through `ActionButtonStyle`.

# User Intention

"all buttons should have hover state, I think the application currently, largely lack this, it's a good visual feedback. can you map across the application and find out all places where hover effect is missing and add them?"

Constraints from the task: use one shared, reusable treatment; leave native controls that already have feedback alone; hover must not change layout; respect Reduce Motion and Increase Contrast. Smart Search and Agent files belong to another agent and are listed below for later adoption.

# Design

**Existing evidence.** `ActionButtonStyle` and `ActionHover` (UI/ActionButtonStyle.swift) already defined the app's treatment: a rounded `.primary` fill at 8% opacity on hover and 16% when pressed, inside the control's existing bounds, with a 1 pt outline under Increase Contrast and no animation. UI_DESIGN and UI_THEME name it as the owner of this interaction family; the player bar, disclosure headers, recording strip, source rows, transcript timestamps, and voice sample play button use it. The gaps were controls that bypassed it with `.plain`, `.borderless`, or `.borderlessButton`.

**Decision.** Extend the existing style rather than add a new one:

- `ActionButtonStyle(cornerRadius:overContent:)` for plain, icon, row, and chip buttons; `ActionHover(cornerRadius:overContent:)` for native borderless buttons and borderless menus, which keep native pressed and focus behavior.
- `.row(cornerRadius:)` (`fillsWidth`) makes list rows fill the available width, so hover covers the whole row like macOS list hover. Coordinator review of the first render found a row sample whose fill hugged its text; that sample framed the button outside the style. Production row labels already filled the width; the variant now guarantees it at every row site.
- `overContent: true` draws the fill above the label for chips that paint their own colored background (tag, person, and speaker-assignment chips). A fill behind them would be hidden.
- Corner radius follows the control's shape: 4 pt for compact glyphs and short text, 5–6 pt for rows and 28 pt icon targets, 9 pt or 14 pt to match chip shapes, 0 for the full-width Tasks bar.
- `HoverActionButton` (renamed from `MarkdownActionButton`, UI/MarkdownControlCursor.swift) is the AppKit counterpart. Borderless instances draw the same 8%/16% rounded fill, with the outline under Increase Contrast; bordered ones keep their native bezel. It recomputes hover after tracking-area updates, so reused or scrolled buttons do not keep a stale highlight.
- The `showsActionHover` environment value renders hover without a pointer. Preview **Components…** has a **Show Hover** switch, and render tests use it on production views.

**Not changed (native feedback).** Default and `.bordered`/`.borderedProminent` buttons, toolbar items, default menus and pickers, menu and context-menu items, switches and checkboxes, native list and sidebar selection, and `.link` buttons and `Link` (macOS link convention). `MeetingPlaybackButtonStyle` and the Follow Live surface already had their own hover.

# Inventory

Counts across `Sources/GdayMeetings` (UI, app commands, Preview): 289 `Button` and 17 `Menu` declarations. Most are default, bordered, toolbar, or menu-item controls with native feedback. Controls with custom styles:

| Control | File:line | Before | Treatment |
| --- | --- | --- | --- |
| Connection check info | ConnectionPanel.swift:166 | `.plain`, bare glyph | `ActionButtonStyle(6)`, 28 pt target like the other info buttons |
| Live transcript issues info | LiveTranscriptView.swift:213 | `.plain` | `ActionButtonStyle(6)` |
| Language information | MeetingLanguagePicker.swift:38 | `.plain` | `ActionButtonStyle(6)` |
| Provider readiness info | ProviderReadinessRow.swift:29 | `.plain` | `ActionButtonStyle(6)` |
| Tag chip remove and open | TagNavigation.swift:29, 38 | `.plain` on chip | `ActionButtonStyle(14, overContent)` |
| People chips in search | LibrarySearchResultsView.swift:246 | `.plain` on chip | `ActionButtonStyle(9, overContent)` |
| Speaker assignment chip menu | MeetingAssociationsView.swift:262 | `.borderlessButton` on chip | `ActionHover(9, overContent)` |
| Add tag menu (meeting) | MeetingAssociationsView.swift:39 | `.borderlessButton` | `ActionHover(6)` |
| Add tag menu (person) | PersonTagsView.swift:32 | `.borderlessButton` | `ActionHover(6)` |
| Voice sample status: Waiting… / outcome icon | MeetingAssociationsView.swift:468, 483 | `.plain` | `ActionButtonStyle(4)` |
| Person/Tag Actions menu | ContextDetailView.swift:120 | `.borderlessButton` | `ActionHover(6)` |
| Providers add (+) menu, remove (−) | ServiceProvidersView.swift:185, 82 | `.borderlessButton`, `.borderless` | `ActionHover(4)` |
| Meeting Details | MeetingDetailView.swift:130 | `.borderless` | `ActionHover(6)` |
| Cancel model download | LocalSpeakerProviderView.swift:122 | `.borderless` | `ActionHover(4)` |
| Tasks bar | TaskQueueView.swift:951 | `.plain` | `ActionButtonStyle(0)` |
| Task history filter menu | TaskQueueView.swift:302 | `.borderlessButton` | `ActionHover(6)` |
| Review Library rows | PeopleMatchReviewLauncher.swift:93, 105 | `.plain` list rows | `.row()` |
| Combine Samples rows | VoiceSampleManagementView.swift:265 | `.plain` list rows | `.row()` |
| Speaker picker rows | TranscriptSpeakerPicker.swift:105 | `.plain`; keyboard highlight only | `.row(cornerRadius: 5)` |
| Default provider candidates | GeneralSettingsView.swift:357 | `.plain` rows | `.row(cornerRadius: 5)` |
| Show in Meetings arrow (AppKit) | LibrarySearchResultsView.swift:550 | borderless `NSButton` | `HoverActionButton` |
| Notes timestamp gutter (AppKit) | MarkdownNotesEditor.swift:405 | borderless, cursor only | `HoverActionButton` hover fill |

Already had hover: player transport, menus, mute, and disclosure (MeetingPlayerBar.swift), AppDisclosureStyle, RecordingStripTitle, recording source rows and settings header (RecordingWorkspaceView.swift:429, 557), transcript timestamps (TranscriptRow.swift:26), voice sample play (VoiceSamplePlaybackControl.swift), waveform (WaveformTimeline.swift), meeting title play (MeetingPlaybackButtonStyle), Follow Live, search timeline segments, transcript and sidebar rows (AppKit tracking areas).

Intentionally without a hover fill: the track name in the player bar (Command-click reveal is a shortcut, not a button) and the meeting title (double-click edits the text).

**Left for the Smart Search owner** (files not edited here):

- SmartSearchViews.swift:187 **Copy Answer**, `.borderless` icon: add `.modifier(ActionHover(cornerRadius: 4))`.
- SmartSearchViews.swift:394 citation chip, `.plain` with its own capsule fill: `ActionButtonStyle(cornerRadius: <capsule radius>, overContent: true)`, or keep the owner's planned citation hover consistent with it.
- No clickable views in `Agent/`.

# Implemented solution

- UI/ActionButtonStyle.swift: `overContent` option on `ActionButtonStyle` and `ActionHover`; `showsActionHover` environment value; doc comments name when to use each. `ActionButtonStyle` now dims disabled labels to 45% opacity, matching `.plain`. A render check found that custom button styles showed disabled labels at full contrast. This also fixes existing users such as the player transport while loading.
- UI/MarkdownControlCursor.swift: `MarkdownActionButton` → `HoverActionButton` with borderless hover and pressed drawing; call sites in MarkdownNotesEditor.swift, NativeMarkdownReadingView.swift, and MarkdownReadingTests.swift renamed.
- The 22 sites in the inventory table.
- UI/PreviewComponents.swift: **Show Hover** switch plus a production tag chip, voice sample play button, and transcript timestamp.
- Tests/GdayMeetingsTests/HoverFeedbackTests.swift: renders production controls at rest and on hover in light and dark appearances, checks that size is unchanged and pixels differ, and saves PNGs; checks that a disabled `ActionButtonStyle` label is dimmed like `.plain`; checks the AppKit pressed fill for borderless buttons.
- apps/client-macos-swift/docs/UI_DESIGN.md: one rule naming which controls use which hover treatment.

# Reasoning

- Reusing `ActionButtonStyle` keeps one interaction family, as UI_THEME requires, and keeps the existing look of controls that already had hover.
- `overContent` is a single option instead of a second style because the only difference is the layer that receives the fill.
- An environment flag forces the state on production views. UI_THEME rejects galleries that redraw lookalikes, and pointer-driven checks would move the user's pointer.
- The connection info glyph gained a 28 pt frame to match the three other info buttons; this is the one deliberate size change. Hover never changes size.
- Pointing-hand cursors stay limited to link-like controls, as before.

# Technical debt

None added. `showsActionHover` is a small rendering hook used by Preview and tests; it does not affect normal hover.

# Notes

Validation, on the dirty tree shared with the Smart Search and playback agents:

- Automated tests: `HoverFeedbackTests` (3) and 105 other tests in 21 UI-related suites passed (Markdown, notes gutter, transcript row, UI Preview, settings, tags, voice review, task queue, sidebar, live transcript). Earlier runs were blocked by the other agents' in-progress test files; reruns passed after those compiled.
- Rendered checks: rest and hover PNGs for the tag chip, voice sample play, transcript timestamp, live transcript info, borderless menu, and a `.row()` list row (`tmp/hover-states/row-sheet.png`), in light and dark, under ignored `tmp/hover-states/renders/` with `tmp/hover-states/contact-sheet.png`. Fill stays inside each control's bounds and size is unchanged. `disabled-compare.png` shows the disabled-label difference that led to the dimming fix.
- `swift-format lint --strict` is clean on every file this task changed. Full `make lint-macos` currently reports one line in LibrarySearchResultsView.swift:51, which is the Smart Search agent's in-progress edit.
- `make build-macos` (release) and `make build-macos-preview` passed. The only warnings are the existing Command Line Tools linker search-path warnings; no Swift warnings.

Limits:

- No live pointer check. Window screenshots failed because this shell lacks Screen Recording permission, and moving the pointer would disturb the user's running app. Open Preview **Components…**, turn on **Show Hover**, then hover over real screens: the meeting Tags and Speakers rows, Settings → Service Providers (+/−, info), Tasks bar and filter, Review Library rows, speaker picker, search people chips and the Show in Meetings arrow, and the notes timestamp gutter.
- Not rendered: Increase Contrast (`colorSchemeContrast` cannot be set in tests), the borderless menus inside real screens, and the AppKit hover state (only the pressed state is tested).
- The `@Entry` macro is unavailable with the Command Line Tools toolchain, so the environment key uses `EnvironmentKey`.

# Time spent

- Planning and inventory: ~25 min (guides, worklogs, mapping every button style, menu, gesture, and AppKit button).
- Coding: ~30 min (shared style, 22 sites, AppKit button, gallery, tests, disabled dimming, row variant).
- Validation: ~45 min, mostly waiting for builds shared with other agents (preview build ~4 min, release build ~4 min, five test builds ~4–5 min each, two blocked by other agents' test files).
- Cleanup and worklog: ~10 min.
