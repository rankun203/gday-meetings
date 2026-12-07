---
title: Agent search evaluation
date: 2026-12-06
status: complete
scope: experiment
---

# Agent search evaluation

Live evaluation of the Swift agent core (`apps/client-macos-swift/Sources/GdayMeetings/Agent/`) on search tasks. It uses a synthetic library and labelled queries. See [RESULTS.md](RESULTS.md) for findings.

## Files

| File | Purpose |
| --- | --- |
| `generate_library.py` | Builds 62 invented meetings in English and Chinese, with people, tags, summaries, notes and timed transcripts, into `tmp/agent-core/eval/library`. Writes `meetings.json` for scoring. |
| `queries.json` | 51 labelled queries in 9 categories, with gold meeting keys, optional acceptable extras (`also`), and for 28 queries the key `facts` an answer should state. |
| `instructions/*.md` | Search task instructions, one file per iteration. `v5-answer.md` is the app's Smart Search prompt; a unit test keeps them equal. |
| `run.sh` | Writes a config and runs the opt-in Swift harness `Tests/GdayMeetingsTests/AgentSearchLiveEvaluation.swift`. |
| `score.py` | Recall@k, MRR, precision, no-answer accuracy, turns, calls, tokens, time and cost per model. `--spend` totals all runs. |
| `judge.py` | Answer faithfulness for Smart Search runs: a judge model rates each point against the passages it cites, checks the lead and the labelled facts, and counts format limits. Verdicts are cached beside each record. |

## Run

Requires an OpenAI API key as `OPENAI_API_KEY` in `apps/client-macos-swift/.env` (ignored by Git). The script loads it into the test process environment only.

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

Each model entry selects its API and reasoning: `"api"` is `automatic` (the app's behavior: the Responses API, falling back to Chat Completions when the endpoint lacks it), `responses` or `chatCompletions`; `"reasoningEffort"` applies to the Responses API only, because Chat Completions needs reasoning off for tools on gpt-6. Pass `app` instead of an instructions file to run the app's own Smart Search instructions. Records include `firstResultSeconds` (the first kept passage in Smart Search runs, which stage passages; else the first search with passages), `firstSearchSeconds`, `firstGlanceSeconds` and `firstAnswerTextSeconds`, the kept passages, and `contexts`: each request's reported tokens and its bytes by part. `score.py` prints latency (mean, median and p90), limit endings by limit, and request size per turn.

Overrides for other libraries and ablations:

| Key | Values |
| --- | --- |
| `backend` | `openai` (default): OpenAI embeddings fused with BM25, for the synthetic library. `quick`: the app's Quick Search provider over the library's own index and installed local model, with batched multi-query search, as Smart Search uses it. `quickModel` and `indexDirectory` override the model and index folder. |
| `timeContext` | `full` (default): the current-time line with weekday and time zone, and relative phrases on dates. `absolute`: "Today is YYYY-MM-DD." and plain dates. `none`: no current-time line and plain dates. |
| `timeZone` | A time zone identifier. Otherwise the offset in the query file's `today` (such as `2026-12-06T22:00:00+08:00`), otherwise this Mac's. |
| `firstWeekday` | First day of the week for relative phrases: `1` (Sunday) to `7`. Otherwise this Mac's setting. |

The clock comes from the query file's `today` (a date or an ISO 8601 date-time), never the system clock, so runs are reproducible.

```sh
experiments/agent-search/run.sh smoke app '[{"name":"gpt-6-luna","api":"responses","reasoningEffort":"low"},{"name":"gpt-6-luna","api":"chatCompletions"}]' '["v1"]' '{"task":"smart"}'
```

Optional arguments: a JSON list of query IDs to run a sample, and JSON overrides such as `{"maxTurns":4,"maxOutputTokens":800}`. The harness writes one JSON file per query and model, including a raw transcript, under the ignored `tmp/agent-core/eval/runs/<variant>/<model>/`. AGENTS.md comes from the app's own generator, and the harness creates it in the synthetic library. Embeddings are cached in `tmp/agent-core/eval/embeddings.json`.

### Private library copy

To evaluate on a copy of a real library, keep the copy, its labelled queries and all run output under ignored `tmp/`. Set `AGENT_EVAL_DIR` to the evaluation folder and `AGENT_EVAL_QUERIES` to the query file for `run.sh`, `score.py` and `judge.py`. The library defaults to `$AGENT_EVAL_DIR/library`; `AGENT_EVAL_LIBRARY` points `run.sh` at another folder. The harness's meaning search embeds every passage with OpenAI embeddings, so a private copy sends its text to OpenAI; budget and consent apply. The folder needs `meetings.json`, which maps each meeting path (`meetings/<folder>`) to its folder name, title and date. `--spend` also adds the folder's `ledger.jsonl`, which records labelling calls.

Labelled queries in such a file carry graded relevance instead of `gold`:

```json
{"id": "q1", "query": "what changed in the onboarding plan", "category": "evolving", "lang": "en",
 "grades": {"meetings/<folder>": 3, "meetings/<other>": 2}, "judged": ["meetings/<folder>", "meetings/<other>", "meetings/<unrelated>"],
 "facts": ["The pilot moved to March."], "latest": "As of 2026-11-20, the pilot starts in March."}
```

Grade 3 directly answers the search, 2 holds part of the answer, 1 shares the topic only, and 0 is unrelated. `score.py` then reports capped recall@k over grade-3 meetings, MRR, nDCG@5 (grade 1 earns no gain), coverage of grade 2 and up, precision, the number of results nobody has graded yet, and time to the first result and first answer. `judge.py` also checks the labelled latest state and the dates an answer states.
