---
title: Shorter Smart Search completion line
date: 2026-12-09
status: implemented
---

# Shorter Smart Search completion line

## Problem

The finished Smart Search line wrapped to two lines in the results header: "Searched in 10 turns and 13 searches, found 23 matches in 57.075 seconds."

## User Intention

"shorten this, keep the numbers"

## Implemented solution

`SearchCompletionSummary.text` in `Core/LibrarySearch.swift` now writes "Found 23 matches in 57.075 seconds (10 turns, 13 searches)." With no matches: "No matches found in 4.120 seconds (1 turn, 1 search)." Tests and the design document use the new wording.

## Reasoning

The line now begins with the same sentence as Quick Search, so the result count comes first. The turn and search counts follow in parentheses because they add detail to that sentence. The Stopped and failure lines stay as they are because their counts explain why the search ended.

## Technical debt

None.

## Notes

- `swift test --filter "SmartSearchTests|SearchPipelineTests"`: 37 tests passed.
- The header wasn't checked in the running app, and no release build was run.

## Time spent

About 5 minutes coding, 2 minutes testing.
