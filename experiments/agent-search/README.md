---
title: Agent search evaluation
date: 2026-12-08
status: active
scope: experiment
---

# Agent search evaluation

Live evaluation of the Swift agent core (`apps/client-macos-swift/Sources/GdayMeetings/Agent/`) on search tasks. Smart Search is evaluated on one dataset: the private dataset described below, built from a copy of a real library and kept on this Mac only. See [RESULTS.md](RESULTS.md) for findings.

## Files

| File | Purpose |
| --- | --- |
| `private/` | The Smart Search dataset and its library snapshot. Ignored by Git; see [Private Smart Search dataset](#private-smart-search-dataset). |
| `instructions/*.md` | Search task instructions, one file per iteration. The app's Smart Search prompt is the file named in `SmartSearchTask.swift`; a unit test keeps them equal. |
| `run.sh` | Writes a config and runs the opt-in Swift harness `Tests/GdayMeetingsTests/AgentSearchLiveEvaluation.swift`. |
| `score.py` | Retrieval: recall@k, MRR, nDCG@5, coverage, precision, no-answer accuracy, turns, calls, tokens, latency and cost per model, with breakdowns by tier, provenance, category and language. `--spend` totals all runs. |
| `judge.py` | Answer quality for Smart Search runs: a judge model rates each point against the passages it cites, checks the lead, the labelled facts, the reference items and the latest state, counts findings in the passages shown to it that the answer leaves out, and reports answer length. Verdicts are cached beside each record, per judge model. |
| `generate_library.py`, `queries.json` | Retired for Smart Search. The synthetic library (62 invented meetings) and its 51 queries, kept for the history in RESULTS.md. `run.sh` and `score.py` use them only when `private/` has no dataset. |

## Private Smart Search dataset

The dataset lives in `experiments/agent-search/private/`, which Git ignores (`/experiments/**/private/`). It stays on this Mac only: it is never committed, never encrypted into this public repository, and never stored in the dotfiles vault, because it grows over time. Everything in it is confidential library content; tracked files and documents report aggregate numbers only.

| Path | Contents |
| --- | --- |
| `library/` | APFS clone (`cp -c`) of the live library, taken with no pending document transaction and no open task; incomplete captures removed. Holds the library's own search index and local embedding model, which the `quick` backend uses. |
| `snapshot-start.txt` | When the clone started and finished. Query `today` is fixed to this time. |
| `queries.json` | The labelled queries (format below). |
| `meetings.json` | Meeting path to folder name, title and date, for scoring. |
| `inventory.json`, `digests.json`, `keys.json`, `catalog-*.txt` | Per-meeting metadata, condensed records, stable short keys (`m001`…) and the catalog used for pooling. |
| `bm25.pkl` | Meeting-level BM25 index for pooling. Derived; rebuild with `python3 private/scripts/bm25.py`. |
| `harvest/` | Real questions from past assistant sessions and the app's search logs, with provenance. |
| `drafts/`, `work/` | Drafting prompts and replies, the pre-label query list, and one cached label per query. |
| `legacy/` | The earlier real-library query sets and labels this dataset carried forward. |
| `scripts/` | The build scripts below. |
| `SPOTCHECK.md` | A short review pack of sampled queries with their reference answers. |
| `codex-ledger.jsonl`, `ledger.jsonl` | Labelling calls: Codex calls with seconds and tokens (plan-billed, no dollar cost), and earlier API calls with cost. |
| `runs/` | Evaluation runs written by `run.sh`. |

**Backups.** `python3 private/scripts/archive.py` writes the curated core (queries, labels and reference answers, catalog, digests, harvest, drafts, scripts and the spot check) to a dated `smart-search-dataset-YYYYMMDD-HHMM.tar.gz` in a private iCloud Drive folder outside Git. It never overwrites an archive, and a `MANIFEST.json` inside records the snapshot date. The snapshot, `bm25.pkl` and runs are left out. To restore, extract an archive into `experiments/agent-search/private/`, then re-clone `library/` and rebuild the derived files (see Rebuilding); labels may drift if the live library has changed since the recorded snapshot.

Each query has an effort `tier`:

| Tier | Searches |
| --- | --- |
| 1 | Lookup: one fact in one meeting. |
| 2 | Single-meeting synthesis: a list or summary from one meeting, such as its to-dos, decisions or open issues. |
| 3 | Cross-meeting synthesis: current state, to-dos with owners deduplicated across meetings, how a topic evolved, comparisons. |
| 4 | Filters: constrained by person, date or order ("what did Ana ask last week", "the first meeting about…"). |
| 5 | No answer, or a false premise. |

`source` records provenance: `carried` (from the earlier real-library sets), `harvested` (a question the person actually asked) or `drafted` (written from real meetings in the person's style). A query in the file looks like this synthetic example:

```json
{"id": "q1", "query": "onboarding pilot 现在要做什么？", "tier": 3, "source": "harvested", "lang": "mixed",
 "grades": {"meetings/<folder>": 3, "meetings/<other>": 2}, "judged": ["meetings/<folder>", "meetings/<other>", "meetings/<unrelated>"],
 "items": [{"text": "Ana books the venue before the pilot.", "owner": "Ana", "meetings": ["meetings/<folder>"], "times": ["12:40"],
            "priority": "high", "urgency": null, "status": "current"},
           {"text": "The pilot starts in February.", "owner": null, "meetings": ["meetings/<other>"], "times": ["03:10"],
            "priority": null, "urgency": null, "status": "superseded"}],
 "facts": ["Ana books the venue before the pilot."], "latest": "As of 2026-11-20, the pilot starts in March.",
 "answerable": true, "smoke": true}
```

Grade 3 directly answers the search, 2 holds part of the answer, 1 shares the topic only, and 0 is unrelated. `items` is the complete reference answer, deduplicated across meetings; `superseded` items are earlier states a correct answer must not present as current. `facts` restates the current items as short checkable statements. Other fields: `answerable`, `premise` (what the meetings say, for a false premise), `asked` (the original wording when a query was rephrased), `origin`, `labelNote`, `tierSuggested`, and `smoke` for the 10-query smoke subset (2 per tier).

### Rebuilding

The snapshot can be re-cloned from the live library. Labels describe the snapshot they were made on, so they may drift if the dataset is re-cloned from a library that has changed since: new meetings can answer a search or change its latest state. Re-cloning therefore means relabelling. The steps, run from `experiments/agent-search/private/`:

1. Clone: confirm the live library has no `.document-transaction` folder, no `voice-library/transaction.json` and no open task in `tasks.jsonl`. Then `cp -c -R` it to `library/`, compare file times before and after, and remove incomplete captures. Record the time in `snapshot-start.txt`.
2. Derived files: `python3 scripts/inventory.py`, `python3 scripts/digest_codex.py` (condenses meetings that have no record yet), `python3 scripts/catalog.py`, `python3 scripts/bm25.py`, then regenerate `meetings.json` from the inventory.
3. Queries: `python3 scripts/assemble_v2.py` collects the carried, harvested and drafted queries with tiers into `work/queries-draft.json`. `python3 scripts/draft.py <name>` drafts more from `drafts/prompt-<name>.txt`.
4. Labels: `python3 scripts/label_codex.py` runs one read-only `codex exec` per query (`gpt-6.2-sol`, medium effort, 6 at a time). Each call pools candidates, reads summaries and transcript ranges, and writes grades and the reference answer to `work/labels/<id>.json`. `--only <id>…` redoes some.
5. `python3 scripts/finalize.py` merges labels into `queries.json`; `python3 scripts/spotcheck.py` writes `SPOTCHECK.md`.

## Testing a feature with the private dataset

Requires an OpenAI API key as `OPENAI_API_KEY` in `apps/client-macos-swift/.env` (ignored by Git) for the agent runs. With `private/queries.json` present, `run.sh`, `score.py` and `judge.py` use the dataset without any environment variables.

**Quick check during development.** Runs the 10 smoke queries with the app's current instructions and code:

```sh
experiments/agent-search/run.sh smoke app '[{"name":"gpt-6-luna","api":"responses","reasoningEffort":"low"}]' '["smoke"]' '{"task":"smart","backend":"quick","timeZone":"Australia/Perth"}'
```

**Opting a change in.** An instruction change is a new file under `instructions/`, passed instead of `app`. A code change in the agent or the Smart Search task is picked up by the build that `run.sh` starts; pass `app` to use the app's instructions. Model, API and reasoning go in the models list; ablations go in the overrides (table below). Select queries with the fourth argument: `null` for all, `'["tier:3"]'` for a tier, `'["tier:2","tier:3"]'` for several, or IDs such as `'["e04","h043"]'`. Give each run a new variant name; output goes to `private/runs/<variant>/<model>/`.

**Cost and time.** gpt-6-luna at low effort costs about $0.015 per query (synthesis searches cost more than lookups) and runs 6 queries at a time. The 10 smoke queries cost about $0.15 and take about 2.5 minutes after the build; the whole set costs about $2.50 and takes about 20 minutes. Judging through Codex uses the plan instead of the API; through the API it costs about $0.01 per answer.

**Score and judge.**

```sh
uv run --no-project python experiments/agent-search/score.py experiments/agent-search/private/runs/<variant>
uv run --no-project --with httpx python experiments/agent-search/judge.py experiments/agent-search/private/runs/<variant> --judge codex:gpt-6.2-sol
```

`score.py` reports retrieval against the grades, per tier and provenance. `judge.py` reports support, facts covered, item recall (the share of current reference items an answer states; an answerable query without an answer counts as 0), answers that state a superseded item as current, the latest state and dates, and a table per tier.

**Compare with the baseline.** Run the baseline (`app` with the current models list) and the change on the same queries in the same session, ideally twice each: a single run varies by about 0.07 MRR. Pass both run folders to `score.py`, and judge both with the same judge model. Treat differences smaller than the run-to-run variation as no change.

**What may be committed.** Run output, verdicts, the dataset and the snapshot stay in `private/`. Commit scripts, instruction files and aggregate numbers in RESULTS.md and worklogs, with no meeting titles, names, quotes or query text.

## Run options

The script loads the API key into the test process environment only. The examples below use the retired synthetic library: they apply when `private/` has no dataset, or with `AGENT_EVAL_DIR=tmp/agent-core/eval`.

```sh
uv run --no-project python experiments/agent-search/generate_library.py
experiments/agent-search/run.sh v1 experiments/agent-search/instructions/v1.md '[{"name":"gpt-6-luna"}]'
uv run --no-project python experiments/agent-search/score.py tmp/agent-core/eval/runs/v1
```

To evaluate the app's Smart Search task with answers, pass `{"task":"smart"}` as the overrides, then judge the run. The judge reads `OPENAI_API_KEY` from the environment:

```sh
experiments/agent-search/run.sh v5 experiments/agent-search/instructions/v5-answer.md '[{"name":"gpt-6-luna","reasoningEffort":"none"}]' null '{"task":"smart"}'
(set -a; source apps/client-macos-swift/.env; set +a; uv run --no-project --with 'httpx[socks]' python experiments/agent-search/judge.py tmp/agent-core/eval/runs/v5)
```

To judge through the Codex CLI instead of the API, pass `--judge codex:<model>`, such as `--judge codex:gpt-5.6-sol`. Each verdict runs in a fresh read-only, ephemeral `codex exec` session; no API key is needed, and spend shows as $0 because the Codex plan bills it.

Each model entry selects its API and reasoning: `"api"` is `automatic` (the app's behavior: the Responses API, falling back to Chat Completions when the endpoint lacks it), `responses` or `chatCompletions`; `"reasoningEffort"` applies to the Responses API only, because Chat Completions needs reasoning off for tools on gpt-6. Pass `app` instead of an instructions file to run the app's own Smart Search instructions. Records include `firstResultSeconds` (the first kept passage in Smart Search runs, which stage passages; else the first search with passages), `firstSearchSeconds`, `firstGlanceSeconds` and `firstAnswerTextSeconds`, the kept passages, and `contexts`: each request's reported tokens and its bytes by part. `score.py` prints latency (mean, median and p90), limit endings by limit, and request size per turn.

Overrides for other libraries and ablations:

| Key | Values |
| --- | --- |
| `backend` | `openai` (default): OpenAI embeddings fused with BM25, for the retired synthetic library. `quick`: the app's Quick Search provider over the library's own index and installed local model, with batched multi-query search, as Smart Search uses it. `quickModel` and `indexDirectory` override the model and index folder. |
| `timeContext` | `full` (default): the current-time line with weekday and time zone, and relative phrases on dates. `absolute`: "Today is YYYY-MM-DD." and plain dates. `none`: no current-time line and plain dates. |
| `timeZone` | A time zone identifier. Otherwise the offset in the query file's `today` (such as `2026-12-06T22:00:00+08:00`), otherwise this Mac's. |
| `firstWeekday` | First day of the week for relative phrases: `1` (Sunday) to `7`. Otherwise this Mac's setting. |

The clock comes from the query file's `today` (a date or an ISO 8601 date-time), never the system clock, so runs are reproducible.

```sh
experiments/agent-search/run.sh smoke app '[{"name":"gpt-6-luna","api":"responses","reasoningEffort":"low"},{"name":"gpt-6-luna","api":"chatCompletions"}]' '["v1"]' '{"task":"smart"}'
```

Optional arguments: a JSON list of query IDs or selectors to run a sample, and JSON overrides such as `{"maxTurns":4,"maxOutputTokens":800}`. The harness writes one JSON file per query and model, including a raw transcript, under `<evaluation folder>/runs/<variant>/<model>/`. AGENTS.md comes from the app's own generator, and the harness creates it in the synthetic library. Embeddings for the `openai` backend are cached in `<evaluation folder>/embeddings.json`.

### Other evaluation folders

`AGENT_EVAL_DIR` selects another evaluation folder for `run.sh`, `score.py` and `judge.py`, and `AGENT_EVAL_QUERIES` another query file. The library defaults to `$AGENT_EVAL_DIR/library`; `AGENT_EVAL_LIBRARY` points `run.sh` at another folder. The folder needs `meetings.json`, which maps each meeting path (`meetings/<folder>`) to its folder name, title and date. `--spend` also adds the folder's `ledger.jsonl`. The `openai` backend embeds every passage with OpenAI embeddings, so use `quick` for a real library copy.
