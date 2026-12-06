---
title: Live checkpoint rewritten on every save
date: 2026-12-07
status: verified
scope: swift-recording
related:
  - docs/worklogs/2026-12-06-meeting-load-latency.md
---

## Problem

`RecordingSelfIndexTests.checkpointWithoutNewRowsSkipsTheRowSync` failed on every run. While recording, `LiveTranscriptProjectionStorage.save` should skip the checkpoint write when nothing changed, but it rewrote `transcript-checkpoint.json` about once a second.

## User Intention

Make the combined change set pass every check before it is committed, pushed and built for the user.

## Implemented solution

`Core/LiveTranscriptProjection.swift` encodes the checkpoint with `.sortedKeys`.

## Reasoning

A temporary test saved the same input twice and printed both checkpoints. They held the same values with keys in a different order. The skip compares encoded bytes, and `JSONEncoder` does not keep key order stable between calls. Sorted keys make equal values encode to equal bytes, which fixes the comparison where it happens. Comparing decoded values instead would cost a decode on every save.

## Technical debt

None.

## Notes

- Other byte comparisons of `JSONEncoder` output were not audited in this task.
- Validation: `RecordingSelfIndexTests` (12 tests) passes. The final full suite and release build are recorded in `docs/worklogs/2026-12-06-smart-search.md` and the commit.

## Time spent

| Phase | Time |
| --- | --- |
| Planning: reading the test and the save path | 10 min |
| Reviewing: `test-macos.sh` with a temporary diagnostic test, about 3 min; recording suite rerun, about 2 min | 5 min |
| Coding: the fix | 2 min |
| Cleanup: removing the temporary test | 1 min |
