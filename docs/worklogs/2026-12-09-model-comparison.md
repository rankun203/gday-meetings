---
title: Retire the synthetic dataset and compare gpt-6-luna efforts with gpt-6-sol
date: 2026-12-09
status: implemented
scope: experiment
related:
  - apps/client-macos-swift/Tests/GdayMeetingsTests/AgentSearchLiveEvaluation.swift
  - experiments/agent-search/run.sh
  - experiments/agent-search/score.py
  - experiments/agent-search/judge.py
  - experiments/agent-search/README.md
  - experiments/agent-search/RESULTS.md
---

## Problem

The retired synthetic library still had a generator, a query file, a 32 MB evaluation folder and an embeddings search stand-in in the harness. `run.sh`, `score.py` and `judge.py` fell back to it silently when the private dataset was missing. Separately, no measurement on the private dataset showed how much the model and its reasoning effort change Smart Search quality, cost and time.

## User Intention

- Remove the synthetic dataset (approved): the generator, its queries, `tmp/agent-core/eval/`, the harness's `openai` backend, and `tmp/agent-eval-real/` once it's confirmed to be fully copied into `private/legacy/`. Nothing may fall back to the synthetic set; the private dataset is required. Keep the synthetic results in RESULTS.md as history.
- "how much difference the models can have, with evaluation metrics": compare gpt-6-luna at low, medium and high effort with gpt-6-sol at low effort on the private dataset with the current app build, within $5 of API spend. Repeat gpt-6-luna at low effort to show run-to-run variation, rather than adding queries for gpt-6-sol.
- Add *answer MRR*, distinct from the existing result MRR, computed from existing records at no judge cost, and show it for the earlier exact-text budget runs.

## Implemented solution

**Removed.**
- `experiments/agent-search/generate_library.py` (20 KB) and the experiment's `queries.json` (11 KB, 51 synthetic queries).
- Ignored `tmp/agent-core/eval/` (33 MB: the synthetic library, its runs and embedding cache).
- From the harness: the `EvalSearchIndex` actor (OpenAI embeddings fused with BM25), the `backend` and `embeddingCache` config keys. Quick Search is now the only backend (−200 lines).
- `run.sh`, `score.py` and `judge.py` default to `experiments/agent-search/private/` and stop with "No evaluation dataset: expected … Build or restore the private dataset; see experiments/agent-search/README.md." when the query file, library or `meetings.json` is missing. `score.py` loses its ungraded scoring path and tables, which only the synthetic queries used. `AGENT_EVAL_DIR` still selects another graded dataset.

**Kept: `tmp/agent-eval-real/` (12 GB).** It isn't fully in `private/legacy/`. Of its 129 files outside `library/` and `runs/`, 100 have no identical copy anywhere in `private/`: labelling batch prompts and logs, run configs and logs, judge outputs, 10 scripts that differ from `private/scripts/`, and two pre-update query snapshots. `runs/` (3,617 records, 179 MB) holds the records behind the earlier real-library tables, and `library/` (11 GB) is the earlier clone. The folder was left in place.

**Answer MRR.** `score.py` computes, per answerable query, the reciprocal position of the first answer point citing a passage from a gold meeting (grade 3, else grade 2), 0 when none does or there is no answer. It is a column in the main table. `point_folders` moved from `judge.py` to `score.py` so both use one definition. RESULTS.md defines *result MRR* and *answer MRR* side by side, and adds answer MRR to the exact-text budget table: 0.94, 0.94, 0.82, 0.95, 0.53, 0.92 for the six runs.

**Model comparison.** 12 queries (the 10 smoke queries, the second real overview search, one more no-answer query: every tier, 2 no-answer queries and 1 false premise), the same for every configuration. Runs are in `private/runs/model-sol`, `model-luna`, `model-luna-b` (low only; the interrupted medium and high runs are renamed `interrupted-…`) and `model-luna-c`. Results, metric definitions, the comparison matrix, limitations and spend are in RESULTS.md, "Real library: models and reasoning effort".

| Configuration | Result MRR | Answer MRR | nDCG@5 | Item recall | Fully supported | Latest state | Cost/query | Median s |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| luna low (2 runs) | 0.85, 0.90 | 0.90, 0.90 | 0.60, 0.67 | 0.05, 0.07 | 0.70, 0.80 | 0/6, 0/6 | $0.0092 | 33, 31 |
| luna medium (2 runs) | 0.90, 0.93 | 0.90, 1.00 | 0.59, 0.65 | 0.14, 0.06 | 0.67, 0.70 | 2/6, 1/6 | $0.014–0.016 | 50, 56 |
| luna high (2 runs) | 0.95, 1.00 | 1.00, 0.90 | 0.70, 0.68 | 0.19, 0.16 | 0.56, 0.45 | 1/6, 2/6 | $0.017 | 54, 66 |
| sol low (1 run) | 1.00 | 0.90 | 0.73 | 0.17 | 0.70 | 3/6 | $0.29 | 50 |

Beyond run-to-run variation: gpt-6-sol's 31× cost; medium and high effort's 1.5–1.8× cost, 1.6–2.8× output tokens and 20–30 seconds; high effort's lower support (0.45–0.56 fully supported against 0.67–0.80 for every other run) and higher item recall than low. gpt-6-sol's retrieval lead over luna low is one or two queries, within noise.

## Reasoning

- **Query set.** Measured costs set the size: gpt-6-luna at low effort cost $0.013–0.015 per smoke query on the current build, and gpt-6-sol's prices are exactly 20 times gpt-6-luna's, so a gpt-6-sol query was expected to cost about $0.28. Twelve queries fit $5 with all four configurations and a repeat. Building on the smoke subset gives 2 queries per tier; the second overview search and a second no-answer query complete the coverage the task asked for.
- **gpt-6-sol first.** It dominated the budget and its cost was the uncertain part, so it ran first under a watchdog that would stop the run at $3.80. It cost $3.45. gpt-6-luna runs then had $1.55, enough to repeat every effort level instead of low only; the repeats give a variation estimate for each level, which the comparison needs to say which differences are real.
- **Answer MRR in `score.py`.** It needs only records and labels, so retrieval and answer MRR print in one table at no judge cost, and earlier runs re-score for free.
- **No ungraded scoring path.** Every remaining query file is graded, so keeping the synthetic path would only preserve unused code.

## Technical debt

- `tmp/agent-eval-real/` (12 GB) stays because its runs, logs and scripts aren't copied elsewhere. RESULTS.md's earlier real-library tables cite those runs. Remediation: decide whether to keep those records (move `runs/` and the unique files into `private/legacy/`, then delete the folder) or accept losing them.
- No automated tests cover `score.py` and `judge.py`; answer MRR was checked with a synthetic record in a throwaway script. Remediation: add a small synthetic test file if these scripts keep changing.

## Notes

- **Checks.** `bash apps/client-macos-swift/scripts/test-macos.sh --filter "AgentSearchLiveEvaluation|SmartSearchTests"`: 23 tests in 2 suites passed (the live evaluation returns immediately without a config). The build printed 19 warnings, all in unrelated test files (`AppCommandStateTests`, `CoalescingMailboxTests`, `RecordingSelfIndexTests`, `StreamingPlaybackTests`). `xcrun swift-format lint --strict` is clean on the harness. `ruff check --select F` passes on `score.py` and `judge.py`. All three scripts printed the missing-dataset message and exited 1 with `AGENT_EVAL_DIR=/nonexistent`. Every run went through the edited `run.sh`, `score.py` and `judge.py`.
- **Interrupted runs.** The second medium and high runs lost the network while the Mac slept ("The Internet connection appears to be offline", wall times of 7–13 minutes); 10 of 24 queries ended on the time limit. They were discarded and rerun under `caffeinate -is`. The second low run had finished before the outage and is valid.
- **Spend.** `score.py --spend`: $1.788 before, $6.371 after, so $4.58 for this task, within the $5 cap: gpt-6-sol $3.45, six valid gpt-6-luna runs $0.98, discarded runs $0.15. Judging ran through the Codex CLI (gpt-6.2-sol) at $0 API cost.
- **Confidentiality.** Tracked changes hold aggregate numbers and synthetic examples only; run records, verdicts and the query set stay in `private/`.

## Time spent

Times local (UTC+8), approximate, from command output.

| Phase | Time |
| --- | --- |
| Reading AGENTS.md, the writing guide, README, RESULTS and worklogs | 08:40–08:50 |
| Removal, harness and script changes, legacy comparison, build and tests | 08:50–09:00 |
| gpt-6-sol run (2.5 minutes) and judge | 09:00–09:12 |
| gpt-6-luna runs (3 efforts, 6.7 minutes; repeat 4.8 minutes), judging | 09:12–09:40 |
| Diagnosing the interrupted runs and rerunning medium and high (5.1 minutes) | 09:40–09:58 |
| RESULTS.md, README, worklog, diff review | 09:58–10:15 |
