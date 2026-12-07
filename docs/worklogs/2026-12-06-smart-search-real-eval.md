---
title: Smart Search evaluation on a real library copy
date: 2026-12-07
status: complete
scope: experiment
---

## Problem

The Smart Search evaluation used 62 invented meetings with findable facts, and scores sat near the ceiling. It couldn't show how the agent handles topics that change across many meetings, time-relative searches, mixed Chinese and English, or vague searches over a library of several hundred long meetings.

## User Intention

- "you have US$10 this round for testing the agent search behavior and optimize it for the ultimate user's search intention and cover topics in a smart way that helps the user understand it better. don't hardcode topic types, but try to use first principle on answering the user's search query. often, the default behavior is good already, but we need proper testing. for the test material, you can use my meetings, since we work on projects, project envolve over time, you can easily discover many topics like that, you can even test recall, coverage of topics, different types, languages of queries."
- "the agent should provide the LLM with good knowledge, for example, each date time we can also add (last friday morning) or something like that, also current time (including day of week, user computer's time zone, and briefly mention to agent to pay attention to time), but again, do not hard code these instructions, the model is very smart and hardcoding hurts their behavior. and we should use the least amount of instructions to help them behave."
- The user authorized using their meetings for this testing, including sending them to OpenAI. Real content stays under ignored `tmp/`; the repository gets aggregate numbers, methods and synthetic examples only.

## Implemented solution

**Phase 1: test set (done).** Everything with real content is under the ignored `tmp/agent-eval-real/`.

- An APFS clone of the library, taken with no pending document transaction.
- A test set of 105 queries built from first principles about what people ask of meeting history:
  1. A small model condensed each meeting's metadata and summary.
  2. A larger model found 30 topics that changed across meetings and wrote queries by type.
  3. Real past searches came from the library's Quick Search log.
- Pooled relevance labels: query sources, a BM25 meeting search over the clone, and a small-model pass over the whole catalog. An LLM judge graded about 23 candidates per query from 0 to 3 and wrote key facts and the latest state. I spot-checked a sample of labels by hand and corrected time phrases and three labels.
- `experiments/agent-search/score.py` gains graded scoring for private query files: capped recall@k, MRR, nDCG@5, coverage, precision with an unjudged count, time to first result and first answer, and breakdowns by category, language and time sensitivity. Folder matching now accepts the app's folder names, which come in several shapes. `AGENT_EVAL_DIR` and `AGENT_EVAL_QUERIES` select the evaluation; `--spend` adds the labelling ledger.
- `judge.py` reads the same query file and checks the labelled latest state and any dates an answer states.
- `README.md` documents the private-copy mode with a synthetic example.

**Phase 2: runs and prompt iteration (done).**
- Ran gpt-6-luna on the clone with the app's Quick Search, batched search and full time context. The runs cover:
  - API and reasoning effort on the earlier tools: Responses at none, low and medium, and Chat Completions.
  - The v7 baseline twice on the final tools (bounded reads and passages, fast grep with a deadline).
  - Three instruction variants that remove lines from v7.
  - A time-context ablation on 31 time-sensitive and evolving queries.
- Graded the meetings the runs returned that the pool missed, and rescored every run against the final labels.
- Recommendation: keep the app's configuration (Responses API, low effort, `v7.md`, full time context). No variant beat it beyond run-to-run variation. The variants that improved ranking or speed returned meetings for searches with no answer, or were less faithful. The app prompt is unchanged, so no Swift file changed.
- `score.py` gained a limit-endings column and an opt-in fallback that scores limit-ended runs by their gathered passages. The variant files are `instructions/v8-nogrep.md`, `v9-nogrep-loose.md` and `v9-nogrep-noloose.md`.
- RESULTS.md integrates everything: findings, the real-library setup and metrics, the tables for API, tools, instructions and time context, latency, spend and limitations.
- Reported for code owners:
  - Grep output needs a character bound; one call can use up the token budget.
  - The relative-time week boundary uses Sunday-start weeks, which mislabels "last Wednesday" and misleads 上周三. The fix is to use the person's calendar `firstWeekday`.
  - About 1% of runs end with a plain-text answer and no finish.
  - `glance` is almost never called.

**Phase 3: kept-passage tools and the leads line (done).**
- The Smart Search agent added a `commit` step: passages are kept by label, and those not kept are reduced to their labels a turn later. It also added a per-request context limit, 24 turns and 128 tool calls, and per-turn context accounting.
- `AgentSearchLiveEvaluation.swift` now runs Smart Search with staged passages, as the app does. Each record holds the kept passages, `contexts` (per-request tokens and bytes by part) and `firstSearchSeconds`. `firstResultSeconds` is now the first successful `commit`, because results show only kept passages.
- `score.py` prints latency (mean, median and p90), limit endings by limit, request size per turn, and what fills each run's largest request. Older runs get request sizes from their recorded replies.
- Recreated the clone (no pending transaction), and added 10 private alias queries (`tmp/agent-eval-real/queries-alias.json`), labelled by the same pipeline.
- Ran v7 and v10 twice each on 105 queries, and once each on the alias queries. Judged the first run of each, and graded 7 newly returned relevant meetings into the labels. Rescored every earlier run against the updated labels; only small coverage cells moved.
- Recommendation: stay on v7. v10's gains (MRR +0.03, about one more empty no-answer search) are smaller than run-to-run variation, and v10 costs 20% more per query. Keep the commit step: it removed limit endings and raised fully supported points from 62% to 75%. Reported for code owners:
  - In 27–33 of 105 searches per run, `commit` named passages already reduced to labels. Those searches took 13.9 turns against 5.6. Accepting any passage the run has shown would fix it.
  - The first result now waits for the first `commit`: a median of 13–15 seconds against 2.4 before. The first search with passages still returns at 2.3–2.6 seconds.
  - 2 of 420 runs failed because OpenAI flagged the request; different queries each time.

**Phase 3b: after the commit fix (done).**
- The Smart Search agent made `commit` restore passages already reduced to their labels. The same build kept the first word of excerpts and reserved room for the finish turn.
- Reran the 10 alias queries with v7 and v10, and v7 on 21 main-set queries (every fifth). No judging.
- Result: no failed commits in 41 searches, a shorter slow tail to the first kept passage, and fewer turns on alias searches (6.4–7.4 against 8.4–11.0). On the 21 main-set searches, turns didn't change and MRR was 0.92 against 0.87–0.89. v10's alias coverage edge shrank from 13 to 7 points, so the recommendation stays v7.
- The first subset attempt failed to compile, because the Smart Search agent was mid-edit (`AgentEvidence.remember`). The retry a minute later built and passed.

## Reasoning

- Graded labels with pooling, because a real library has several partly relevant meetings per search. A single gold meeting would punish reasonable answers.
- Capped recall@k, because evolving topics have up to 15 grade-3 meetings, and plain recall at 3 could never reach 1.
- Unjudged results count as not relevant in precision, which makes it a lower bound until they are labelled. Agent runs add new meetings to the pool.
- The test categories exist only to cover the test set. Nothing about them goes into the app or its instructions.
- The variants were judged against a repeated baseline, because a single run varies by about 0.07 MRR. A retrieval gain smaller than that doesn't justify trading away no-answer accuracy or faithfulness.
- The looser answer limit was tested in the prompt only. It didn't improve fact coverage or the latest state, so parametrizing `maxPoints` in `SmartSearchTask` wasn't needed.

- Phase 3 ran each instruction file twice before recommending, because the first pair differed by less than the earlier run-to-run variation. Judging the repeats wasn't worth the budget, because their retrieval scores already settled the question.
- First result follows what the app shows. With staged passages, that is the first kept passage. The search time is still recorded, so earlier runs stay comparable.

## Technical debt

None.

## Time spent

All times are local, starting on 2026-12-06. Measured times come from the spend ledger, file modification times or `time` output. Estimates are marked "est."

### Phase 1: test set, 21:50 to 22:20 (about 30 minutes; start est.)

| Phase | Wall clock | Work |
| --- | --- | --- |
| Planning | 21:50–21:57 (est.) | Read AGENTS.md, the writing guide, the experiment, worklogs, design Part 4 and the harness |
| Coding | 21:57–22:09, 22:13–22:18 (est., interleaved with runs) | Test-set scripts under ignored `tmp/`; graded scoring in `score.py`, judge checks, README |
| Reviewing | 22:09–22:18 (est.) | Spot checks of labels, oracle and synthetic regression checks of the scorer |
| Cleanup | 22:18–22:20 | Worklog |

Commands and scripts (reviewing):

| Run | Duration | Source |
| --- | --- | --- |
| APFS clone of the library | under 1 min (est.) | File times |
| Inventory | 5 s | File times |
| Condensing 480 meetings (gpt-6-luna) | 3 min 39 s | Ledger |
| Topic discovery (gpt-6-sol) | about 22 s | Script time to ledger |
| Query generation, 4 calls (gpt-6-sol) | 1 min 34 s | Ledger and script time |
| Chinese queries (gpt-6-sol) | about 12 s | Script time to ledger |
| BM25 index build | 20.7 s | `time` |
| Pooling, 105 queries | 44 s | Ledger |
| Labelling, 105 queries plus 3 relabels (gpt-6.1-terra) | 3 min 16 s | Ledger |
| Scorer oracle and synthetic checks | under 1 min each (est.) | — |

### Phase 2: runs and prompt iteration, 22:25 to 02:15 (est. end)

| Run | Duration | Result |
| --- | --- | --- |
| Smoke run, 6 queries, first attempt | 8 min 56 s | `time`. The test build failed at the link step while another agent's full suite used the same `.build`. No API calls |
| Waiting for other agents' builds | about 25 min (est.) | — |
| Waiting loop deadlock, 22:30–23:28 | about 58 min | `pgrep -f "swift-build\|swift-test"` matched the waiting shells' own command lines, so it never exited. Replaced with `pgrep -x` |
| Smoke run, 6 queries | 3 min 24 s (98 s in the test) | Passed. The time line, relative dates, budget line and batched search are visible |
| Judge, smoke run | under 1 min (est.) | $0.026 |
| Batch 1: Responses low, none and medium, then Chat Completions, 105 queries each | 743 s, 811 s, 925 s, 995 s (23:40–00:38) | `runs.sh` timestamps |
| Judge, three Responses runs | about 6 min (est.) | $1.08 |
| Pause requested by the coordinator after batch 1, then a hold for the final tools | 00:38–01:20 | Scoring, analysis and RESULTS.md integration of batch 1 |
| Batch 2: v7 baseline, `nogrep`, `nogrep-loose` and `nogrep-noloose` on the final tools | 344 s, 162 s, 269 s, 291 s (01:20–01:40) | `runs.sh` timestamps |
| Judge, batch 2 | about 8 min (est.) | $1.55 |
| Grading meetings the runs returned that the pool missed | about 1 min (est.) | $0.10 |
| Batch 3: time context absolute and none (31 queries), v7 repeat (105) | 194 s, 201 s, 342 s (01:41–01:57) | `runs.sh` timestamps |
| Judge, time ablation | about 2 min (est.) | $0.30 |
| Cleanup: RESULTS.md, worklog | about 15 min (est.) | — |

### Phase 3: kept-passage tools, 2026-12-07 05:45 to 06:50 (about 65 minutes; start est.)

| Phase | Wall clock | Work |
| --- | --- | --- |
| Planning | 05:45–05:52 (est.) | Read the new loop, commit tool, runtime results and harness |
| Coding | 05:52–06:04 (est., interleaved) | Harness staging, kept passages and contexts; alias script; scorer latency and context tables |
| Reviewing | 06:12–06:42 (interleaved with runs) | Scoring, commit analysis, judging, rescoring |
| Cleanup | 06:42–06:50 (est.) | RESULTS.md, README, worklog |

| Run | Duration | Result |
| --- | --- | --- |
| APFS clone of the library | 36 s | `time` |
| Alias generation and labelling (gpt-6.1-terra, gpt-6-luna) | about 30 s | Ledger; $0.34 |
| Waiting for other agents' builds | 05:55–06:04 (about 9 min) | `runs.sh` timestamps |
| v7, then v10, 105 queries | 471 s, 419 s (06:04–06:19) | `runs.sh` timestamps |
| Grading meetings the runs returned | under 1 min | Ledger; $0.03 |
| Judge, v7 and v10 in parallel | about 1 min (06:19:50–06:20:43) | File times; $0.78 |
| v7 and v10 on the alias queries | 184 s, 86 s (06:19–06:24) | `runs.sh` timestamps |
| Judge, alias runs | about 30 s each | $0.09 |
| v7 and v10 repeats, 105 queries | 401 s, 422 s (06:26–06:40) | `runs.sh` timestamps |

### Phase 3b: after the commit fix, 2026-12-07 06:55 to 07:30 (about 20 minutes of work; start est.)

The coordinator paused the first start at 06:57; I stopped it before any results were written. Work resumed at 07:10.

| Run | Duration | Result |
| --- | --- | --- |
| Preparation: launcher and comparison script | about 5 min (est.) | — |
| v7 and v10 on the alias queries | 144 s, 178 s (07:10–07:16) | `runs.sh` timestamps |
| v7 on 21 queries | 44 s (compile error, no API calls), then 224 s (07:16–07:21) | `runs.sh` timestamps |
| Scoring, RESULTS.md and worklog | about 10 min (est.) | — |

## Notes

- Phase 3 spend: $4.88 of $5. Alias queries, labels and grading $0.37, agent runs $3.64 (Phase 3b $0.27), judging $0.86. The real library's `models/` folder was unchanged after every run.
- Phase 1 and 2 spend: $8.99 of $10. Test set and labelling $2.24, agent runs $3.82, judging $2.93. In Phase 1: $2.14. Condensing $0.20, topic discovery $0.10, query generation $0.39, pooling $0.04, labelling $1.42.
- Both the query generator and the judge misread Chinese relative weeks once. One took 上周 as the past seven days; the other took 上周三 as the most recent Wednesday. I fixed both by hand.
