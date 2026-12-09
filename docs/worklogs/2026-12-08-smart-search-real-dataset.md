---
title: Smart Search dataset from the real library
date: 2026-12-08
status: complete
scope: experiment
---

## Problem

Smart Search had three evaluation sets: the synthetic library, 105 real-library queries with alias and follow-up additions in `tmp/agent-eval-real/`, and a few hand-checked overview searches. None of them measured whether an answer is complete. The real-library labels held graded meetings and a handful of key facts, which reward finding the right meeting more than writing a full overview. The sets also lived under `tmp/` and were spread over several files.

## User Intention

- "compile a realistic dataset with my real library, 100 queries of different complexity/effort required. this way our tests may reveal true performances."
- Smart Search answers should be complete AI overviews. A search such as "<project> 现在要做什么？" should list who needs to do what, deduplicated across meetings, with inferred priority and urgency, compressed and citing sources. The dataset must therefore measure completeness, not only retrieval.
- Build on the existing dataset: carry over valid queries with their IDs and grades, tier them, add the person's real questions first, record provenance, and stop depending on `tmp/`.
- "we should keep only one dataset for testing smart search." Fold every private query set into one `queries.json`, retire the synthetic library for Smart Search in the docs, and keep its numbers as history.
- The dataset and snapshot stay local in the ignored `private/` folder: never committed, never encrypted into this repository, never in the dotfiles vault. The curated core is archived to a private iCloud Drive folder; the snapshot is re-cloned when needed.
- Document how a new feature or instruction change opts in to an evaluation, including a one-command smoke check.

## Implemented solution

Everything with library content is in `experiments/agent-search/private/` (ignored by `/experiments/**/private/`; checked with `git check-ignore`).

**Snapshot.** An APFS clone of the live library, taken on 2026-12-08 between 10:35 and 10:36 local time (UTC+8). The source had no pending document or voice-library transaction and no open task. File times and sizes were unchanged across the copy. One empty, two-second capture from that morning was removed from the clone. Compared with the 2026-12-07 clone, one meeting was added and one removed, and the other 498 meetings were byte-identical in summary, transcript, notes and metadata. The clone's own search index covers the added meeting.

**Inputs moved out of `tmp/`.** The earlier query sets, labels, pool, digests, catalog and build scripts were copied to `private/legacy/` and `private/scripts/`. Short meeting keys stay stable: the catalog script now extends `keys.json` instead of renumbering it. Codex digested the 4 meetings recorded after the previous digest pass.

**Queries.** 160 in `private/queries.json`, with `today` fixed to the snapshot (Tuesday 2026-12-08 10:35, Australia/Perth).

| Tier | Queries | Carried | Harvested | Drafted | Mean current items |
| --- | --- | --- | --- | --- | --- |
| 1 Lookup | 38 | 30 | 8 | 0 | 1.8 |
| 2 Single-meeting synthesis | 25 | 12 | 5 | 8 | 6.6 |
| 3 Cross-meeting synthesis | 51 | 46 | 5 | 0 | 11.7 |
| 4 Filter (person, date, order) | 25 | 22 | 3 | 0 | 7.3 |
| 5 No answer or false premise | 21 | 10 | 1 | 10 | 0.4 |

- Carried: all 120 earlier real-library queries (105 main, 10 alias, 3 follow-up, and the 2 overview searches de-duplicated from 6 runs). Six time-relative queries were rephrased for the new reference time.
- Harvested: 22 of the 60 distinct real questions from the Codex harvest that weren't already carried. Of the other harvested questions, 17 match carried queries (provenance recorded on both) and the rest are filler, repeats, wording variants or context-dependent follow-ups.
- Drafted: 8 single-meeting synthesis searches and 10 no-answer or false-premise traps, written by Codex in the person's style.
- Languages: 76 English, 61 mixed, 23 Chinese. A smoke subset of 10 (2 per tier) is marked `smoke`.
- Reference answers: 1,023 current and 158 superseded items; 63 queries have a latest state. 149 queries have a meeting graded 2 or 3; the false-premise traps count among them because the correcting meeting should be found.

**Labels.** One read-only, ephemeral `codex exec` per query (gpt-6.2-sol, medium effort, 6 at a time). The pool is the earlier candidates and grades, BM25 over the clone, the drafted meeting, and the meetings added since the earlier snapshot. Codex may also grep the clone and scan the catalog. It reads full summaries and transcript ranges, then writes grades and a complete reference answer: deduplicated `items` (text, owner, meetings, times, priority and urgency when the meetings show them, current or superseded), `latest`, `facts` and `answerable`. Carried grades stand unless a meeting added since the earlier snapshot now answers the search. The two real overview searches keep the coordinator's hand-made 12-point list as their current items.

**Spot check and backup.** `private/SPOTCHECK.md` holds 15 queries, 3 per tier, including both overview searches, with items, owners, priority, status, sources and the top-graded meetings. `private/scripts/archive.py` wrote the curated core to a dated archive in a private iCloud Drive folder (2.6 MB). It leaves out the snapshot, derived files and runs, and refuses to overwrite an existing archive.

**Scoring.** `judge.py` gives the judge the current and superseded reference items. It reports item recall (the share of current items an answer states; an answerable query without an answer counts as 0), answers that present a superseded item as current, and a table per tier. `score.py` adds breakdowns by tier and provenance. `run.sh`, `score.py` and `judge.py` default to the private dataset when it exists, else the synthetic library. `run.sh` accepts `tier:N` and `smoke` selectors and makes relative paths absolute; the harness runs from the app folder, so a relative query path used to fail.

**Docs.** The README describes the dataset layout, tiers, query format (synthetic example), rebuilding, backups, and testing a feature with the dataset. RESULTS.md labels the synthetic setup and result sections as history. The repository AGENTS.md points to the dataset in one line.

## Reasoning

- Carrying the earlier queries keeps their IDs and grades comparable with earlier runs. Only labels a newer meeting could change were revisited, so earlier results stay interpretable.
- One reference time per query file: the harness reads `today` per file, and its Swift sources were out of scope. Carried time-relative queries were rephrased so they resolve to the same dates from Tuesday morning instead of Sunday evening ("this week" to "last week", for example), and the original wording is kept in `asked`.
- Harvested questions keep the person's wording. Only words addressed to an assistant ("please check meetings") were trimmed, with the original kept.
- Drafts were limited to the thin tiers (single-meeting synthesis, no answer or false premise). Each draft records what the meetings actually say, so a false premise can be checked.
- Superseded items let the judge catch answers that present an earlier plan as current, which item recall alone misses.
- Item recall counts an unanswered answerable query as 0, so a run can't raise recall by answering fewer searches.

## Technical debt

None added. The synthetic library and its tooling remain for history; see Notes for what could be removed.

## Notes

- Labelling cost: Codex is plan-billed, so the ledger (`private/codex-ledger.jsonl`) records calls and time. 166 calls: 4 digests, 2 drafts, 160 labels. All succeeded on the first attempt. Labels used 12.3 million tokens (77,000 per call) and 6.2 hours of call time. No API spend for the dataset.
- Smoke run (10 queries, 2 per tier, app instructions, gpt-6-luna on the Responses API at low effort, `quick` backend): every run finished, $0.152 in total ($0.015 per query), median 45 seconds. MRR 1.00, nDCG@5 0.67, coverage 0.41; the one no-answer query returned a meeting. Codex judge (gpt-6.2-sol): item recall 0.18, facts covered 0.25, latest state 0 of 5, 61% of points fully supported, 3.6 findings left out per answer. Ten queries are too few for conclusions, but the low item recall is the completeness gap the dataset is meant to show.
- For the coordinator: in smoke records, some cited passages hold a back-reference stub ("text shown before") instead of their text, so the judge rated those points unsupported. The judge input should resolve such stubs to the first full text.
- For review: some item owners are unresolved speaker labels from diarization; tier-1 references sometimes have 2 items where an answer naturally states one; reference answers are model-written and checked only by the spot-check pack so far.
- Validation: synthetic tests of the judge (item recall, the no-answer-counts-as-0 rule, superseded items, the tier table) and of the scorer's tier and provenance breakdowns, with a stubbed judge call. A scan of the tracked changes against library titles, people, entities, folder names and queries found only generic words.

- Synthetic library inventory: `generate_library.py`, `queries.json` in the experiment folder, `tmp/agent-core/eval/` (32 MB), the harness's `openai` backend and embedding cache, and the fallback paths in `run.sh` and `score.py`. No unit test uses it; the unit test in `SmartSearchTests.swift` reads only the instructions file. Removable on approval: `generate_library.py`, the experiment's `queries.json`, `tmp/agent-core/eval/`, the `openai` backend, and `tmp/agent-eval-real/` (copied into `private/legacy/`).

## Time spent

All times local (UTC+8) on 2026-12-08. Measured from command output and the Codex ledger; estimates marked "est."

| Phase | Wall clock | Work |
| --- | --- | --- |
| Planning | 10:28–10:35 (est.) | AGENTS.md, writing guide, README, RESULTS, earlier worklog and scripts |
| Snapshot | 10:35–10:38 | Clone (46 s), change checks, incomplete-capture removal, diff against the earlier clone |
| Inputs | 10:38–10:41 | Copy from `tmp/`, inventory, Codex digests (4 calls, 48 s), catalog, BM25 (11 s) |
| Queries | 10:41–10:45 | Tiering, harvest review, drafts (2 Codex calls in parallel, 87 s and 156 s) |
| Labels | 10:43–11:45 | 160 Codex calls, 6 at a time (8 for the last 10); median 134 s per call, 60 min wall clock; meanwhile scorer, judge, run.sh and docs |
| Smoke run | 10:50–10:55 | Two failed starts: a relative query path and the synthetic-folder fallback (no API calls), then 10 queries in 2 min 21 s |
| Finalize | 11:45–12:10 | Merge, spot check, scoring, Codex judge (50 s), archive, RESULTS, worklog, diff review |
## Independent review (Codex gpt-6-astra, high effort)

- The harness first kept only each label's first text; a label can carry successive portions of a section, so it now keeps every distinct portion shown (joined), and the judge shows up to 3,000 characters per passage.
- Judge verdicts were reused when a rerun overwrote answers in the same folder. The cache now also matches a SHA-256 digest of the full judge input.
