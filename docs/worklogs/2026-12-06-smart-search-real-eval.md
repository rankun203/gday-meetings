---
title: Smart Search evaluation on a real library copy
date: 2026-12-06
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

## Reasoning

- Graded labels with pooling, because a real library has several partly relevant meetings per search. A single gold meeting would punish reasonable answers.
- Capped recall@k, because evolving topics have up to 15 grade-3 meetings, and plain recall at 3 could never reach 1.
- Unjudged results count as not relevant in precision, which makes it a lower bound until they are labelled. Agent runs add new meetings to the pool.
- The test categories exist only to cover the test set. Nothing about them goes into the app or its instructions.
- The variants were judged against a repeated baseline, because a single run varies by about 0.07 MRR. A retrieval gain smaller than that doesn't justify trading away no-answer accuracy or faithfulness.
- The looser answer limit was tested in the prompt only. It didn't improve fact coverage or the latest state, so parametrizing `maxPoints` in `SmartSearchTask` wasn't needed.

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

### Phase 2: runs and prompt iteration, from 22:25 (in progress)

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

## Notes

- Total spend: $8.99 of $10. Test set and labelling $2.24, agent runs $3.82, judging $2.93. In Phase 1: $2.14. Condensing $0.20, topic discovery $0.10, query generation $0.39, pooling $0.04, labelling $1.42.
- Both the query generator and the judge misread Chinese relative weeks once. One took 上周 as the past seven days; the other took 上周三 as the most recent Wednesday. I fixed both by hand.
