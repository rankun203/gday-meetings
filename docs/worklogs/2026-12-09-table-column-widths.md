---
title: Markdown table column widths
date: 2026-12-09
status: column widths implemented and accepted; blank bands unresolved
---

# Markdown table column widths

## Problem

Summary and notes tables gave every column the same width. A number column used as much space as a long description, so text columns wrapped into tall rows. The user also reported a table where parts of rows were left blank: only the first lines of long cells were visible, followed by empty space and missing borders.

## User Intention

"are there smarter table column sizing approaches? 编号 column is quite narrow, it should stay narrow to give space to other columns, after rendering a table, to balance column width and row height, the priority is for the table to take the smallest height"

"but without sacrificing rendering performance, we've spent a lot of time optimizing markdown rendering performance, also take streaming rendering into consideration, performance is key."

## Implemented solution

- `UI/MarkdownTableColumns.swift`:
  - `MarkdownTableLayout` holds one table's cell blocks by column, plus content widths measured when the block is rendered. For each cell it records the single-line width and the widest piece that cannot wrap. Breaks are allowed at spaces and around CJK characters.
  - `MarkdownTableColumns.widths` chooses content widths that fill the table and minimize the estimated number of wrapped lines.
  - A cache keyed by cell source and font keeps streaming from measuring finished rows again.
- `MarkdownReadingRenderer` measures cells while building the `NSTextTable` and attaches the layout to the rendered block. Blocks still start with equal percentage widths, so the synchronous `render` callers, such as the Smart Search answer field, are unchanged.
- `MarkdownReadingTextView` fits new tables to the text container before inserting them. Block widths include the container's line padding on both sides, because TextKit insets each cell's text by that padding. The first build missed it, and the "编号" header wrapped. It refits shown tables from `setFrameSize` when the container width changes. Widths are set as absolute block widths. The view then marks the table's characters as edited, the same way it updates image thumbnails.

## Reasoning

- AppKit's `.automaticLayoutAlgorithm` was measured first. With no width hints it produced the same equal columns as the fixed algorithm (200/200/200 points at 620 points), so it does not size by content.
- **Off the main actor:** measurement uses Core Text. One `CTLine` per cell gives the single-line width and caret offsets for the unbreakable pieces.
- **On the main actor:** the arithmetic needs only those numbers and the available width. Width changes therefore never re-render or re-measure.
- **Column sizing:**
  - The chooser starts each column at its widest unbreakable piece. A short header also sets the minimum, capped at an equal share; without that, "编号" split one character per line when that cost no height.
  - It then spends the remaining width in 96 equal steps, each going to the column that removes the most lines. Lines are counted fractionally, so a step's saving is visible even before a whole line disappears.
  - When every cell fits on one line, columns share the space in proportion to their content, so the table keeps its full width.
- **Rejected:** an exact breakpoint search over whole-line counts. It took about 460 ms per fit on a 61×6 table in a debug build. The fixed-step greedy takes about 10 ms there, and its work is bounded by steps × cells.
- **Streaming:** the table block re-renders on each update, which already re-parses every cell. Cached measurements limit new measuring to changed cells. Columns can shift as rows arrive, because each new row changes the best widths.

## Technical debt

- `MarkdownRenderedBlock` was documented as immutable. Table blocks now carry `NSTextTableBlock` objects whose widths the view changes on the main actor.
  - **Why accepted:** NSTextTable only offers absolute or percentage widths, and the best widths depend on the view width. `MarkdownPendingImage` already updates rendered attachments the same way.
  - **Consequence:** the renderer must never read widths from reused blocks.
  - **Remediation:** none planned while tables use NSTextTable.

## Notes

### Measurements

Synthetic tables were shaped like the reported one, using the same cell lengths and no library text. Height is in points, laid out by the reading view.

| Width | Table | Equal columns | Fitted columns |
| --- | --- | --- | --- |
| 420 | 3 columns, 8 rows | 1493 | 1011 |
| 420 | 2 columns, 6 rows | 1536 | 939 |
| 620 | 3 columns, 8 rows | 988 | 667 |
| 620 | 2 columns, 6 rows | 962 | 618 |
| 900 | 3 columns, 8 rows | 667 | 483 |
| 900 | 2 columns, 6 rows | 687 | 480 |

### Cost

| Work | Where | Cost |
| --- | --- | --- |
| Choosing widths for a 61×6 table of long wrapping cells | Main actor, per width change | 0.11 ms release, 10 ms debug |
| Measuring one cell of about 120 mixed CJK and Latin characters | Render task, once per cell source | about 0.22 ms |
| Parsing the same cell's inline Markdown (existing work, for comparison) | Render task, every table render | about 0.13 ms |

Core Text line creation accounts for most of the measuring cost, and that cost is the same in debug and release builds. Caret offsets are collected in one enumeration, because querying each break separately doubled the cost. During streaming, cached measurements leave only changed cells to measure.

### Blank row regions (unresolved)

This fault predates the column change. The user's first screenshot showed it with equal columns. After round 2 the user reported: the table draws correctly when the summary first opens. After scrolling down and back up, one row shows only its first line, and the rest of the row is a blank band with no text or borders.

**Round 2, superseded.** Two changes targeted possible causes. The user's test showed that neither fixed the bands, so both were removed in round 3:

- **Explicit switch to TextKit 1:** asking for `layoutManager` before inserting a table. A probe showed AppKit already switches by itself before the first table is drawn, so the call changed nothing.
- **Eager table layout:** laying out the document through its last table after each render.

**Round 3 probes, all synthetic:**

| Check | Result |
| --- | --- |
| Glyph lookup for a thin strip covering only the second line of a cell whose neighbor has one line | Correct glyphs, with and without additional layout |
| View and layer tree after the switch | The TextKit 2 views are removed. An earlier probe that seemed to show them left over used `\| - \|` separators, which the renderer does not treat as a table. |
| Live window, programmatic scrolling down and back in small steps, captured with `CGWindowListCreateImage` (loaded at run time) | Drawn correctly |
| Same, with the production SwiftUI wrapper in an `NSHostingView` | Drawn correctly |
| Trackpad-style scroll events posted to the test process | Not possible. The test runner exits during event delivery. One attempt crashed (`NSEvent.subtype` read on a mouse event in the probe), and macOS showed the user a crash report. |

The remaining difference from the user's app is real trackpad scrolling. It uses responsive scrolling: AppKit draws areas outside the visible rect ahead of time and reuses them. The strip edge in the screenshot, cutting through the second line of the cell, fits a pre-drawn region that was drawn empty or never drawn. This is unconfirmed.

**Next evidence:** a build that lets the user reproduce the bands with real scrolling, logging each rect the text view draws and what it drew there; or a test harness that runs the full AppKit event loop.

### Validation

- `MarkdownTableColumnsTests` (6 tests) pass. They cover column choice, measurement, fitting and refitting in the reading view after a width change, and a streaming render that matches a full render.
- The Markdown, Notes, tab switching, tab retention, and Smart Search view suites pass: 173 tests.
- Full suite: 2,232 tests and 6 failures, all in `LibrarySidebarTests` (sidebar collapse and focus). The same failures occur with this change stashed, so they come from the existing code or this test environment.
- Lint passes for the changed files.
- `make build-macos` (release) succeeds with no warnings from the changed files. `make install-macos` staged the app in the installer folder.
- **Rendered check:** offscreen layer snapshots of the reading view showed a narrow number column, a one-line header, and correct drawing after streaming and resizing.
- **Round 3:** with the round 2 changes removed, `MarkdownTableColumnsTests`, `NativeMarkdown*`, `MarkdownReading*` and `NotesReading*` pass (48 tests). They include a document without tables staying on TextKit 2 and a one-line "编号" header.
- **Not done:** an isolated Preview check. This terminal cannot capture the screen, and the user has not yet viewed the change in the real app.

## Time spent

- Investigating the blank rows: about 60 minutes
- Implementation and performance passes: about 45 minutes
- Tests, release build, and worklog: about 30 minutes
- Round 2, blank bands and capture attempts: about 50 minutes
- Round 3, live-window probes and removing round 2: about 90 minutes
