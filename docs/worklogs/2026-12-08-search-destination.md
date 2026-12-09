---
title: Search destination in the sidebar
date: 2026-12-08
status: implemented
scope: swift-ui
related:
  - apps/client-macos-swift/Sources/GdayMeetings/UI/NativeLibrarySidebar.swift
  - apps/client-macos-swift/Sources/GdayMeetings/UI/LibraryView.swift
  - apps/client-macos-swift/Sources/GdayMeetings/UI/LibrarySearchResultsView.swift
  - apps/client-macos-swift/Sources/GdayMeetings/Core/LibrarySearch.swift
---

# Problem

Search results were an overlay on top of the sidebar destinations. While results showed, the sidebar had no selection; after leaving the results through the sidebar, only **Back to Search Results** (shown after opening a result in Meetings) led back to them. With no search, there was no Search screen at all.

# User Intention

"can we have a Search menu on the sidebar? so I can navigate back to it after navigating away. then it should have a landing screen that asks user to search something on top right search bar."

# Implemented solution

- **Sidebar:** `LibraryDestination` gains `search` as the first row, titled **Search** with the `magnifyingglass` symbol. Meetings stays the default destination at launch.
- **Search is a destination:** the `showsSearchResults` overlay flag is gone. Search shows results when the session has a query and the landing screen when it has none (`showsSearchResults` is now a computed property with that meaning). Submitting a search from any screen selects Search. Selecting another destination keeps the session, results, scroll position, selection and the Smart Search answer inspector state. Selecting Search again, or **Back to Search Results**, shows the kept results and restores the field text, without searching again.
- **Landing screen:** a `ContentUnavailableView` titled “Search Your Meetings” with “Type in the search field at the top right.” and a **Find Meetings…** button that focuses the field (the same action and label as Edit ▸ Find Meetings…, ⌘F). The window title is **Search**; results keep **Search Results**.
- **Clearing:** emptying the field while Search shows, or pressing Escape on results when no Smart Search is running, ends the search: `LibrarySearchSession.clear()` cancels all session work (preparation, name resolution, search, Smart Search run) and forgets the query and results, and Search shows the landing screen. Escape during a Smart Search still stops it first. Emptying the field on another destination keeps the session; returning to Search restores the field.
- **Answer inspector:** the automatic opening of the Smart Search answer now happens once per run (`SmartSearchModel.answerOpenedRunID`). Previously it re-ran each time the results view was recreated, which could reopen an inspector the person had collapsed.

## `showsSearchResults` mapping

| Former use | New model |
| --- | --- |
| `@State showsSearchResults` | Computed: `destination == .search && !searchSession.query.isEmpty` |
| `showMeeting`, `showTag`, task dock, `showManagedTask`, `navigateToSearchResult`: set `false` | Removed; setting `destination` is enough |
| Detail `if showsSearchResults` | `destination == .search`: landing with no query, otherwise results |
| Open person from results: `false` and clear the field | `destination = .people`; the field keeps the query, like other navigation away from Search |
| Escape on results: `false` and clear the field | `endSearch()`: clear the field and session, show landing |
| Sidebar binding `get: showsSearchResults ? nil : destination`; `set` clears the flag | `get: destination`; selecting Search calls `showSearch()` |
| Toolbar: back button when `!showsSearchResults && openedSearchResult != nil …` | `destination != .search && …` |
| Toolbar: meeting tabs when `!showsSearchResults && destination == .meetings` | `destination == .meetings` |
| **Back to Search Results**: set `true`, restore the field | `showSearch()` |
| Recording strip: `showsSearchResults \|\| destination != .meetings` | `destination != .meetings` |
| People change: `preparesProviders = showsSearchResults && …` | Unchanged, computed property |
| `onChange(of: showsSearchResults ? nil : destination)` (sidebar reveal) | `onChange(of: destination)`; leaving Meetings for Search reveals the sidebar as results did |
| `onChange(of: showsSearchResults)` (prewarm on return) | Unchanged, computed property |
| `selectSearchProvider` reruns while results show | Unchanged, computed property |
| `submitSearch`: set `true` | `destination = .search` |

# Reasoning

- **Search first:** search spans every other destination, and Apple’s Music and TV apps place Search at the top of their sidebars. Meetings remains the launch default, so the change adds one row above it without changing where people start.
- **Session state as the source of truth:** keying Search’s content on the session query avoids a second flag that could disagree with the session. The session already owns scroll offset and selection for returning from a meeting, so returning from any destination reuses that path.
- **What clearing means:** before, emptying the field changed nothing and Escape left the results, which were then unreachable. Now both return to the landing screen and stop running work, so an empty field never shows stale results on Search. Clearing applies only on Search, so editing the field elsewhere cannot discard the kept search.
- **Escape stays on Search:** with Search as a destination there is no overlay to dismiss, so Escape clears the search like the field’s own Escape, and the sidebar stays on Search.
- **Rejected:** keeping the results view mounted while hidden (more memory and background observation for no gain over the existing scroll restoration); persisting the destination across launches (no destination was persisted before; see Notes).

# Technical debt

None. The answer-inspector run flag lives on `SmartSearchModel` next to `stepsExpanded`, which already holds per-run view choices.

# Notes

- **Restoration:** the selected destination was never persisted (plain `@State`; no scene storage). `ListWidthPersistence` stores list widths per page only; Search has no list column. A new window starts on Meetings; selecting Search with no session shows the landing screen (tested).
- **Keyboard shortcuts:** sidebar destinations have none. ⌘F (Find Meetings…) and ⌘[ (Back to Search Results) are unchanged.
- **Results:** full suite 2135 tests in 320 suites passed; focused suites (search destination, sidebar, Smart Search: 84 tests) passed again after a concurrent edit to LibraryView; swift-format strict lint clean on changed files.
- **Tests:** new `LibrarySearchDestinationTests` drives a hosted library window through its own sidebar table and toolbar search field with Text Search over a synthetic library: searching from Tasks selects Search; leaving and returning keeps the results, restores the field and writes no new search log lines; clearing the field shows the landing screen and stays there after navigating; Search with no search shows the landing screen; `clear()` cancels a running provider preparation. `LibrarySidebarTests` now counts rows from `LibraryDestination.allCases` and includes Search in its navigation sequence.
- **Renders** (ignored `tmp/search-destination/`): before (`before-meetings-light.png`, `before-results-light.png`); after, light and dark (`sidebar-search-*.png`, `landing-*.png`, `results-restored-*.png`). Cached bitmaps do not draw glass: the sidebar column and toolbar field show blank or white, so the sidebar is rendered alone.
- **Validation limits:** no interactive run of an app build; Smart Search navigation (running agent kept across destinations, inspector restored) was reviewed in code, not exercised; the hosted window cannot press Escape on the results view.

# Time spent

- Planning and reading code: 20 min
- Coding: 25 min
- Tests and renders: 30 min
- Worklog: 10 min
