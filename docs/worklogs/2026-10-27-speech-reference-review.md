---
title: Speech reference review interface
date: 2026-10-27
status: implemented
scope: experiments/speaker-reference-dataset
---

## Problem

Provider outputs needed a compact comparison and correction workflow before becoming benchmark labels. The previous clustering reviewer used substantial vertical space and did not own these source outputs.

## User intention

Show agreement first, prioritize 10–30 useful disagreements, and keep substantial transcript context visible. Support quick judgments and precise corrections when both systems are wrong. Build toward a fully audited speech-label dataset. Preserve the useful playback cursor across source datasets. Make segment end-time changes direct, including when speech crosses a fixed case boundary.

## Implemented solution

A separate local reviewer presents two compact transcript columns, three aligned timelines, one audio player, a persistent judgment bar, and an optional correction sidebar. A 20-case starter queue mixes disagreements, missing coverage, and agreement controls. Full-recording queues cover every selected interval. URL state preserves selection, context, playback, filters, and scroll positions.

Edits cover text, speaker, start/end, splits, merges, overlapping voices, non-speech, and uncertainty. Browser drafts, explicit disk saves, Undo, revision conflicts, and snapshots support returning and recovery. Verified cases require complete interval coverage, checked clipped text, and explicit listening confirmation. Export includes verified segments, RTTM, UEM, provenance, and separate drafts. Source outputs remain immutable. The end field has Use Playback Time. The earlier case-extension approach is superseded by recording-wide editing: cases now serve as navigation and judgment bookmarks. Final labels span the recording, while explicit verified ranges allow incremental review. Edits invalidate only affected verification. Legacy case drafts migrate on first edit with recovery copies retained and Undo support.

## Reasoning

A separate reviewer avoids coupling benchmark truth to clustering predictions. Recording-local speaker alignment makes agreement meaningful despite arbitrary IDs. Judgments stay distinct from verified labels. The cursor and active-segment highlight show equivalent audio time without inventing word timestamps absent from imported data.

## Technical debt

Legacy case annotation support remains to preserve existing review work. New edits use recording-wide annotations; remove the compatibility reader only after saved reviews have been migrated and their exports checked.

The selected excerpt has weaker source provenance: the original audio differs from the uploaded crop, so selection offsets are used and both that limitation and original audio hash are retained. Obtain and verify the exact uploaded crop before a frozen benchmark release. Cross-recording speaker identity auditing remains a separate dataset stage.

## Validation

Inspected the existing reviewer and captured the new interface. Browser checks exercised playback with matching cursors, copy-to-editor, disk save, and draft restoration in a separate QA state directory. Production review state remains empty. Synthetic tests cover source hashes, time alignment, range serving, revision conflicts, snapshots, exact fractional boundaries, contradictory overlap, clipped text, verification, and exports: 21 Python tests and 5 JavaScript tests passed.

Independent review found and resolved audio identity binding, contradictory non-speech verification, fractional endpoints, preserved draft recovery, empty-queue editing, clipped-text verification, and recovery drafts diverting benchmark exports. Human listening accuracy and full-dataset completion remain pending. No Swift application or main library changes were made.

End-time follow-up: reproduced the 30-second clamp from the supplied screenshot. In an isolated browser state, setting the end to 31.546 seconds expanded the case to 60 seconds; Undo restored 30 seconds. Independent follow-up found no blocking issues. Updated tests: 22 Python and 6 JavaScript passed. The active user draft was left untouched; reload is required to load the new controls.

## Timeline editing and waveform

The user requested calendar-like timeline tiles, fast provider-to-final copying, and an aligned waveform. Final tiles now support selection, edge dragging, keyboard deletion, range marking, source fill/replace, and speaker reassignment without text loss. Range clearing preserves outside fragments, marks trimmed speech text for review, and leaves an unreviewed gap. Pointer cancellation commits nothing; each completed operation has Undo. Zoom is URL-restored. Explicit numeric editing remains available.

A lazy waveform endpoint decodes the selected audio to mono PCM and caches 100 ms peak amplitudes. Per-recording locks coalesce concurrent work, processing is bounded and timed out, failures are retryable, and recording changes cannot display stale results. No audio is modified. A selected excerpt produced 24,000 peaks in 5.24 seconds. Amplitude is displayed without claiming speech activity detection.

Independent review found fractional endpoint rounding and destructive speaker reassignment; both were fixed. Selected-tile reassignment preserves text/timing/other voices; replacing a drawn speech range is explicitly labeled. Automated validation: 25 Python and 15 JavaScript tests passed. Existing screenshot informed the design. Browser connection repeatedly timed out, so post-change rendered and pointer-interaction checks remain blocked. Both local reviewer ports were updated without changing their separate saved state or browser drafts.

Range-action follow-up: the supplied screenshot showed a Final selection with no source-copy actions, while Space was intercepted by the timeline keyboard handler. Source selection and copy-into-gaps/copy-and-replace are now available for every range. The range label names its source and Final destination. Space uses capture-phase playback handling before timeline and button defaults, while text inputs retain normal typing and held-key repeats are ignored.

## Continuous timeline validation

The user requested continuous editing and playback with an aligned, scrollable timeline. Playback uses the recording endpoint; explicit Play Range remains available. Full-source copying fills gaps without replacing corrections. Verification requires a selected range. Migration sorts legacy segments and preserves recovery copies. Verified duration uses interval unions.

The user prefers thin, centered waveform bars. Peak aggregation retains local maxima with at least two pixels between bars; non-scaling strokes preserve their width as the timeline expands. Browser screenshots confirmed the continuous ruler and compact waveform. The obsolete context selector is hidden. Validation: 30 Python and 18 JavaScript tests pass. Browser checks confirmed playback past 30 seconds, Space pause with timeline focus, drag selection beyond 30 seconds, source copying, disk save, and restored recording-wide labels. Independent follow-up confirmed seek cutoff and timeline viewport restoration, with no remaining blocking findings. The main user draft was untouched. Track labels remain pinned during horizontal scrolling.

## Recording navigation and speaker names

User intention: remove the repeated 30-second sidebar entries and name speakers by double-clicking labels wherever they appear. The sidebar lists every recording, with duration and verified progress. Review filters affect markers within the selected recording; recordings remain selectable even when no markers match. The duplicate Recording selector was removed. A compact Review Marker control retains region-specific judgments and old URL links.

Names are recording-scoped aliases stored in the timeline annotation, shared across source and Final displays using stable speaker IDs. Source outputs and benchmark IDs remain unchanged. Double-click and F2 open naming; Cancel, Reset Name, Undo, browser drafts, disk save, and export preserve the lifecycle. Assignment fields resolve display names to IDs. Naming commits pending assignment first; duplicate names and ambiguous assignments are blocked. Aliases retain verification because segment identities remain unchanged.

Validation: 32 Python and 23 JavaScript tests pass. Browser checks covered 18 recording entries, recording navigation and Back, transcript and timeline double-click, pending reassignment followed immediately by F2, alias propagation, Undo, save and reload. Independent review identified stale naming targets and reset collisions; both were fixed with regression coverage, and follow-up found no remaining blocking issues. Intentional playback cancellation during double-click no longer shows a false playback error. Testing used a separate ignored state directory; user review data was untouched. No new technical debt.

Sidebar follow-up: reproduced a recording URL filter hiding other recordings. Removed the duplicate selector and its DOM-dependent routing. URLs retain the selected recording; legacy case links still resolve. Empty marker filters leave playback and editing available, with judgments disabled until a matching marker is selected. Browser checks confirmed all 18 entries under Judged Cases and All Markers, navigation to a recording with no matching markers, and removal of the selector. All 23 JavaScript tests pass.

Segment boundary styling: the supplied screenshot showed adjacent source segments blending together. All timeline segments now use a one-pixel border, matching Final. Border-box sizing preserves the time-aligned widths. This is a visual-only change; playback and editing logic are unchanged. Browser screenshot confirmed visible boundaries in A, B, and Final; diff whitespace checks passed.

Timeline label fitting: labels are centered and measured against their segment widths. Middle truncation preserves the first and last grapheme, including combined Unicode characters; extremely narrow tiles compress that minimum label without changing time geometry. Full names and times remain in native hover titles. Zoom, container resizing, and name changes refit labels. Browser checks confirmed abbreviated labels at 1×, full names at 2×, and full hover-title contents. All 24 JavaScript tests pass; diff checks pass. No data or playback behavior changed.

Scroll zoom: replaced the discrete menu with an accessible range slider (0.5×–8×, quarter steps). Wheel gestures over the Zoom control accumulate normalized deltas and update once per animation frame; ordinary timeline scrolling remains unchanged. Zoom anchors the visible playback position, or the nearest visible edge when playback is offscreen. Modified browser zoom gestures are left to the browser. The URL stores fractional zoom and viewport position. Browser checks confirmed wheel zoom from 1× to 6.25× with the playhead held at the same screen coordinate, keyboard adjustment to 0.75×, and restoration after reload. Existing 24 JavaScript tests and syntax checks pass. User drafts were not edited.

Final speech navigation: the header arrows and N/P now seek to the previous or next speech segment start in Final. Non-speech and unclear ranges are skipped; simultaneous starts are deduplicated. The sorted start list refreshes after Final edits. Empty/end states disable the corresponding button. Navigation reveals the destination in the timeline, source transcripts, and editor, preserves playing/paused state and audio offsets, and updates the URL. Review Marker and automatic advancement after judgment retain their separate marker behavior. No new technical debt.

Validation: all 26 JavaScript tests pass, including silence skipping, overlapping starts, empty Final, boundary behavior, audio offsets, pending metadata, and playback preservation. Browser checks confirmed fractional speech-start jumps in both directions, unchanged judgment marker, paused navigation, and continued playback. Screenshot saved under ignored tmp. User labels and drafts were left unchanged.

Focused playback: when paused, Space on a focused Final tile, transcript row, or segment control starts that segment at its beginning and stops at its end (or loops when Loop Range is enabled). During playback Space pauses. Outside a segment it retains ordinary playback toggling; typing and open dialogs retain their normal behavior. Segment bounds come from the current rendered element, avoiding a stale selection after edits or navigation. No added technical debt.

Validation: 27 JavaScript tests and syntax checks pass. Browser checks confirmed selecting a Final tile then Space seeks to its fractional start, Space pauses, and a short segment stops at its endpoint. User annotations and saved data were unchanged.

Final selection visibility: selecting a Final timeline tile now gives its editor card a persistent blue outline, tinted background, and left accent, and positions the card near the top of the scroll area. This selection is independent of playback highlighting. Keyboard selection uses the same behavior; clearing or replacing the range clears the card selection. Cards expose their segment number and current-selection state to accessibility. No new technical debt.

Validation: browser checks confirmed pointer selection reveals exactly the matching card, Enter changes the selected card, and Cancel Range clears its highlight. All 27 JavaScript tests, syntax checks, and whitespace checks pass. Private review state was not edited.

Shared selection: transcript blocks, source/Final timeline tiles, and Final Labels now derive highlighting from one selected time range. Selecting a Final tile or editor card keeps that exact Final segment selected and reveals overlapping source blocks. Selecting a source transcript reveals every overlapping Final segment when boundaries differ. Clicking or focusing editor controls updates the other views without rebuilding fields or moving the editor's scroll position. Boundary-touching segments are excluded. Cancel clears all highlights; timeline rerenders preserve the selection overlay. Existing transcript click-to-play and focused Space playback remain available. No new technical debt.

Validation: 28 JavaScript tests, syntax, and whitespace checks pass. Browser checks covered selection from Final timeline, editor text-field focus, and source transcript; one source block correctly selected multiple overlapping Final cards. Cancel cleared all views. Screenshot retained under ignored tmp. No user annotations were changed.

Add Segment range fix: + Segment now uses the exact selected interval, sorts the new speech segment into Final, selects and reveals it, and focuses its speaker field. Existing labels remain intact. Without a valid selected interval it asks the user to drag one, replacing the previous playhead-to-recording-end default. Undo removes the addition. No new technical debt.

Validation: all 29 JavaScript tests and syntax checks pass. A disposable browser/server state confirmed a drawn fractional range produced exactly those start/end values, selected the new card, and Undo restored the empty Final. The temporary test server was stopped; 8778 remains the reviewer. Main review data was untouched.

Final playback follow: with Follow Playback enabled, the editor reveals the first active Final segment when its card leaves the viewport. Visible cards remain stationary; oversized cards align at their top without repeated scrolling. All overlapping active cards retain playback highlighting. Paused playback, disabled follow, hidden editor, and an actively focused editing field suppress automatic scrolling. Selection remains independent. No new technical debt.

Validation: 30 JavaScript tests and syntax checks pass. Browser playback from a later time moved Final Labels from the recording beginning to the matching active card, positioned inside its viewport. User labels and drafts were unchanged.

## Whole-meeting completion (supersedes range verification UI)

User intention: once labeling is finished, complete the meeting without dragging verification ranges or repeating a listening confirmation; show a green sidebar checkmark. Finish Review now validates the whole recording and reveals the first concrete issue (gap, missing speaker/text, unclear label, invalid boundary, or conflicting overlap). Complete labels are saved with full-recording coverage using the existing export format. The action confirms timing-adjusted text in one step, clearing historical clipped flags. The separate checkbox is removed. Save remains available for unfinished edits.

The sidebar checkmark and Complete status derive from full recording coverage and survive reload. Label edits invalidate coverage and return the meeting to draft; Undo retains the existing recovery path. Save failures retain the local draft and existing retry/conflict protection. Source outputs and user annotations are never automatically relabeled. No new technical debt; existing interval storage remains the canonical export representation and supports earlier saved reviews.

Validation: 32 JavaScript and 32 Python tests pass. Disposable browser-state checks covered missing coverage, finishing, disk save, reloading the green checkmark, and removal of the checkmark after editing labels. The test used placeholder non-speech labels solely to exercise completion, not as reference data. The main review state was untouched. Screenshot under ignored tmp; temporary server stopped after checks.

Completion snapping: Finish Review now joins gaps and conflicting adjacent overlaps up to 0.5 seconds at their midpoint before validation. Small leading/trailing gaps snap to the recording bounds. Different-speaker speech overlaps, nested intervals, and larger discrepancies remain intact. Text and speaker IDs are preserved; changes use existing Undo and verification invalidation. Snapping also remains in the browser draft if a separate issue blocks completion. No new technical debt.

Validation: 33 JavaScript tests pass, covering midpoint alignment, the 0.5-second threshold, real overlaps, nesting, endpoints, and idempotence. A disposable browser check confirmed Finish Review changed a 0.2-second conflicting overlap into an identical 10.1-second boundary and saved Complete status. Temporary server stopped; main labels were untouched.
