---
title: Idle search indexing and repeated clone events
date: 2026-12-16
status: implemented
scope: macos-library-search
---

## Problem

Repeated APFS clone events caused idle CPU spikes while Tasks showed no work. Every scan fingerprints eligible meetings before checking whether search is current. A fixed 512-entry cache evicted each next folder on ordered scans of 513 or more meetings. Every miss decoded the canonical transcript, often on multiple cores.

## User intention

Investigate the spikes independently with Claude Code, apply the fixes and run the macOS installer target.

## Implemented solution

Each warm pass reads the set of catalog IDs on the cache actor. It prunes removed meetings before paging, so cancelled scans cannot accumulate obsolete folders. Each ID retains one fingerprint and the path and stamps needed to verify it. Search shutdown clears the cache. The monitor forwards the first file clone and checks stamps before suppressing another clone of the same unchanged file. Mixed events, replacements and recovery scans continue through reconciliation. Failed and pending imports clear the remembered clone stamps. The event cursor still advances after a successful check.

## Reasoning

A larger fixed cache would move the same threshold. A synthetic release probe on 5f5f86a measured 0, 0, 513 and 1,024 canonical reads on the second ordered pass over 511, 512, 513 and 1,024 meetings. Keeping the working set reduced second-pass reads to zero in both larger cases. At 1,024 meetings the test process used about 0.33 MiB more heap. Source stamps preserve atomic replacement detection. Only the content projection determines search freshness.

## Technical debt

Full passes still check file attributes for every eligible folder. Cache memory scales with the working set. If those costs become significant, measure a change-driven scan with a complete recovery path for dropped events. Clone suppression keeps at most 4,096 recent file stamps and conservatively forwards events after that history is cleared.

## Notes

Claude Code identified two risks in the first implementation. Pruning at the end of a pass could retain obsolete folders after repeated interruptions. A failed import could also hide the next clone notification. The tests cover both cases. The observed source event flags were exactly 0x410000. Requiring that exact combination preserves coalesced edits and newly created destinations.

Claude’s follow-up review confirmed the retry and retention changes. A real APFS check in a synthetic library observed two source clone batches, one document notification and a separate notification after an atomic save. An initial probe assumed that every clone would produce a pure clone event. The recovery probe also observed 0x411800, which combines clone, rename and modification. The monitor correctly forwarded both of those events.

All 70 targeted Swift tests across seven suites passed. Formatting, strict lint and diff checks passed. The build reported missing Command Line Tools linker search paths and existing Swift concurrency warnings in other tests.

A debug harness using the updated cache and production catalog returned zero second-pass reads at all four sizes. An edit required one fingerprint reread at both larger sizes. At 1,024 meetings, the search provider with a synthetic encoder returned the updated passage, preserved it on forced refresh and excluded it after deletion. An overlapping write raised `sourceChanged`, then a quiet retry and cache hit succeeded. The installer target succeeded. The application in Applications passed strict signature verification and its executable matched the release build byte for byte.

## Time spent

Investigation and reproduction took about 15 minutes. Implementation, independent review and validation took about 19 minutes, including a five-minute release build.
