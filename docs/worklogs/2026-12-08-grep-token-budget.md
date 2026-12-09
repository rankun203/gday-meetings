---
title: Token budget and overview for Smart Search's exact-text tool
date: 2026-12-08
status: implemented
scope: swift-agent
related:
  - apps/client-macos-swift/Sources/GdayMeetings/Agent/AgentLibraryTools.swift
  - apps/client-macos-swift/Sources/GdayMeetings/Agent/AgentEvidence.swift
  - apps/client-macos-swift/Sources/GdayMeetings/Agent/AgentGrepMatcher.swift
  - apps/client-macos-swift/Sources/GdayMeetings/Agent/AgentReaders.swift
  - apps/client-macos-swift/Sources/GdayMeetings/Agent/SmartSearchRuntime.swift
  - apps/client-macos-swift/Tests/GdayMeetingsTests/AgentGrepToolTests.swift
  - experiments/agent-search/RESULTS.md
---

## Problem

A Smart Search for a common term ran two exact-text searches (`grep`) that returned 100 matching lines each, 230 results in the first turn. The second request grew to 21,000 tokens and the useful lines were buried. `grep` returned 200 matching lines by default (up to 1,000), each cut at 400 characters, within 36,000 characters per call, in file order with no ranking. The two calls showed the same label, so the step list didn't say how they differed.

## User Intention

- The agent gets a small top portion of the matches and can navigate or select more.
- On a proposal of "about 30 lines": "how do you justify 30 lines? what if there is a long line? maybe use tokens number?" The budget is therefore in tokens, not lines.
- Two exact-text calls in one turn both showed as the same pattern. Check whether they were identical; make the step label show the arguments that tell calls apart; if identical, don't pay for the output twice, including concurrent calls in one turn, and return the results again when the earlier output is no longer in the conversation. Measure how often identical repeats happen.

## Implemented solution

**Token budget.** `grep` output is bounded at 2,000 estimated tokens (`AgentGrepTool.tokens`), using the loop's estimator (`AgentLoop.bytesPerToken`, 3 UTF-8 bytes per token). The size is fixed; `limit` is gone, and `cursor` pages, like `list` and `find`. Each line keeps at most 600 bytes (200 tokens); a longer line shows the text around its first match (`AgentGrepMatcher.firstMatch`), with ellipses.

**Overview.** When the matches fit, output keeps its earlier shape: a header, then each file's lines in file order. Otherwise:
1. A header with totals, the lines shown, and how to get more: the next cursor, or a narrower pattern, path or name.
2. Matches by meeting folder (a file outside meetings stands alone), most matches first, then most recent, each with path, count, title and date from `metadata.json` (`AgentMeetingFolderDescriber.metadata`, shared with listings). It uses at most half the budget; the rest is summarized as "N more with M matches".
3. Lines spread across meetings: the first match of each meeting in rank order, then the second, and so on, until the budget is used. A cursor is a position in that order; later pages omit the overview.

Matches form one sequence: files newest first (folder names begin with their date), lines in file order. Counting stops at 200 matching lines (`countLimit`), including within one file, and the header then says "At least N matching lines … counting stopped in the newest X of Y files" and always offers a cursor. A cursor past 200 counts the next block of 200. Each block is ranked and interleaved from its own matches only, and a page ends with its block, so pages never repeat or skip a line. Matches inside redacted secrets still don't count; lines that rule drops are made up from later lines, so the sequence doesn't depend on the limit. The secret check stops at the time limit too, and the time-limit stop is still reported.

**Identical calls.** `AgentEvidence.shared(_:_:)` runs one scan per tool and normalized arguments in a run. An identical call, including one running concurrently in the same turn, waits for the first and returns the same whole output, marked `counts["repeated"]`. A failed call is forgotten, so a repeat runs again. *Superseded:* repeats first got a one-line note pointing to the earlier output, which saved its tokens. Review showed the loop may cut that earlier output to fit the context before the model sees it, and the tool can't tell, so the note could point to text the model never received.

**Labels.** The Smart Search step for exact text shows the file-name glob, regular expression, match case and cursor beside the scope (`SmartSearchRuntime`). The tool summary does the same.

**Tests.** `AgentGrepToolTests` (synthetic): few matches keep the earlier shape; many matches lead with the overview within the budget for ASCII and CJK lines; cursors page through every match once; the count stops at 200, newest first; pages stay stable across the count limit (250 matches in the newest meeting, 200 in an older one); counted matches that fit still say counting stopped and offer more; one large file stops at the count limit with lines the secret rule drops made up; long lines show their match; secrets stay uncounted among many matches; identical calls, sequential and concurrent, share one scan and keep their output. Updated: `grepRendersTranscriptRowsAndHonorsLimits` (cursor instead of `limit`) and `grepOutputIsBoundedInTokens` (from the 36,000-character bound).

## Reasoning

**Default size.** On earlier real-library runs, a search passage takes about 130 estimated tokens: one query's 10 passages take about 1,300, and a typical four-query search call about 5,000. Grep returned a median of 3,800–5,300 tokens per call (p90 about 11,000, at most 24,000), about 70 per matching line. Unlike passages that weren't kept, grep output is never reduced, so it is paid on every later turn: 22–33% of all request bytes in those runs. 2,000 tokens matches one query's 10–15 passages, about 25 average lines.

**Fixed size instead of a parameter.** The first version had a `tokens` parameter (default 2,000, up to 12,000). The model set it in 44 of 46 calls, mostly to 3,000 or 5,000, as it had set `limit` in 87% of earlier calls (mostly 100). The default then rarely applied, so the parameter was removed. Paging and narrowing remain.

**Count limit.** Counting every match ranks all meetings, but a common term then reads the whole library. In evaluation runs with 6 searches at once, turn-1 tools finished at a median of 21.8 seconds instead of 2.7. A time-based cutoff would change the order between calls and break cursors, so the limit is a fixed number. At 1,000, the slowest quarter of replayed calls took 6–14 seconds instead of 1–6. At 200, the earlier default, the replay matched the earlier tool except at p90 (11.4 against 6.4 seconds; the model had usually asked for 100 lines). Newest first keeps the partial overview on recent meetings, which the ranking also prefers.

**Identical calls.** Generic deduplication belongs in the loop's tool execution, but `AgentLoop.swift` was being edited by another agent, so it lives in the run-scoped `AgentEvidence`, the object tools already share in a run. Sharing the scan saves up to 20 seconds of reading for a repeat. Saving the repeat's tokens needs to know what reached the model, which only the loop knows. Search keeps its own mechanism: it labels passages and shows their text again once they are reduced to labels. Identical repeats are rare: about 1 grep call in 320 in earlier runs and 1 of 228 in these. Two calls with the same pattern differed in their arguments in 113 of 114 pairs, so the user's two calls most likely differed in `name` or `path`, which the label now shows.

## Technical debt

- Identical repeats share the scan but still send their output, so a repeat costs its tokens again. A pointer note needs the loop to record which results reached the model whole; add that when `AgentLoop.swift` is free, then return the note only for those.
- Deduplication applies only in runs with passage labels (Smart Search), where `AgentEvidence` exists. Remediation: move it into the loop's tool execution.
- A cursor in a later block rescans the earlier blocks to find where its block starts, so paging deep into a common term costs more each time. Accepted because the agent rarely pages past the first block.

## Notes

**Evaluation** (private dataset, 27 queries: 20 grep-heavy tier 2–4 queries and the 10 smoke queries, 3 overlapping; gpt-6-luna, Responses API, low effort; gpt-6.2-sol judge through the Codex CLI). The baseline ran through a temporary harness switch that swapped in the earlier grep on the same build; the switch, the earlier tool's copy and a replay test were removed afterwards. Full table in RESULTS.md, "Real library: exact-text output budget". Back-to-back pair, earlier grep then the adopted design:

| | MRR | Item recall | Fully supported | Findings left out | Turns | Input tokens per run | Grep tokens per call | Grep share of largest request | Median s | Cost/query |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Earlier (2 runs) | 0.94, 0.94 | 0.12, 0.12 | 0.66, 0.73 | 4.9, 5.7 | 9.1, 8.4 | 148k, 139k | 5,200 | 18%, 21% | 29.5, 26.3 | $0.0088, $0.0086 |
| Adopted (count 200) | 0.93 | 0.12 | 0.72 | 5.2 | 9.1 | 159k | 1,920 | 7% | 36.5 | $0.0097 |

Quality held and grep's share of the largest request fell by two thirds. Whole-run input didn't fall: runs made more search calls, and in 3–5 of 27 runs with the new grep the model listed folders in its first turn, which no earlier-grep run did. That raised turn-2 input at p90 from about 17,000 to 25,000 tokens, though grep's own part stayed near 2,000. Listings are bounded at 36,000 characters, the same problem in another tool; a follow-up could give `list` the same token budget.

**Machine load.** Other agents built and tested on the same Mac throughout (load averages of 4–45 on 10 cores), so latency is comparable only between back-to-back runs. The count-1,000 run coincided with peak load and had 5 time-limit endings. A replay of the 81 distinct recorded grep calls, with the earlier and new tools on the same calls 6 at a time, measured grep alone.

**Tests and checks.** `bash apps/client-macos-swift/scripts/test-macos.sh --filter "AgentGrepToolTests|AgentLibraryToolTests|SmartSearchProgressiveTests"`: 61 tests passed after the review fixes. An earlier wider run (also `SmartSearchTests` and `AgentCoreTests`, 112 tests) passed apart from one fixture assumption, since fixed. `swift-format lint --strict` is clean on every changed file. No release build or install; a tab-switch agent owns builds.

**Spend.** $1.64 in agent runs (6 runs of 27 queries, $1.51, and the smoke run, $0.13), of a $5 cap. Judging ran through the Codex CLI with no API spend.

**Review.** An independent Codex review (gpt-6-astra, high) found four issues, all valid and fixed: pages across the 200 boundary repeated and skipped lines once a new block reranked meetings; capped results that fit one page looked complete, with no continuation; the identical-call note could point to output the loop had cut; and one large file escaped the count limit, since the limit was checked only between files. A smoke run (10 queries) on the fixed version: every run finished, none on a limit; MRR 0.94 (1.00 in the earlier smoke run on an older build), grep at most 2,005 tokens per call and 7% of the largest request, $0.013 per query against $0.015. A follow-up Codex review found one more issue in the per-file refill. Once the count was full, each secret-only match grew the request by one line and re-checked every earlier line, so a long run of such matches could use up the time limit. The request now at least doubles, and each line's secret check runs once; `secretsAfterTheCountLimitStayCheap` covers this case.

**Coordination.** `AgentLoop.swift` and `AgentModel.swift` weren't edited; `bytesPerToken` was already internal. One test build failed on another agent's in-progress `AgentCoreTests` change; it passed once that work landed.

## Time spent

Times local (UTC+8), from command timestamps; approximate.

| Phase | Time |
| --- | --- |
| Reading code, dataset and earlier runs; measuring tool output sizes and repeats | 0:40 |
| Implementation and tests (including the identical-call scope and two redesigns) | 0:50 |
| Evaluation: 6 runs, 5 judge passes, 3 grep replays, analysis | 1:20 |
| RESULTS.md, worklog, cleanup of temporary evaluation code | 0:20 |
