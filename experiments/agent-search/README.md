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
| `queries.json` | 51 labelled queries in 9 categories, with gold meeting keys and optional acceptable extras (`also`). |
| `instructions/*.md` | Search task instructions, one file per iteration. |
| `run.sh` | Writes a config and runs the opt-in Swift harness `Tests/GdayMeetingsTests/AgentSearchLiveEvaluation.swift`. |
| `score.py` | Recall@k, MRR, precision, no-answer accuracy, turns, calls, tokens, time and cost per model. `--spend` totals all runs. |

## Run

Requires an OpenAI API key as `OPENAI_API_KEY` in `apps/client-macos-swift/.env` (ignored by Git). The script loads it into the test process environment only.

```sh
uv run --no-project python experiments/agent-search/generate_library.py
experiments/agent-search/run.sh v1 experiments/agent-search/instructions/v1.md '[{"name":"gpt-6-luna"}]'
uv run --no-project python experiments/agent-search/score.py tmp/agent-core/eval/runs/v1
```

Optional arguments: a JSON list of query IDs to run a sample, and JSON overrides such as `{"maxTurns":4,"maxOutputTokens":800}`. The harness writes one JSON file per query and model, including a raw transcript, under the ignored `tmp/agent-core/eval/runs/<variant>/<model>/`. AGENTS.md comes from the app's own generator, and the harness creates it in the synthetic library. Embeddings are cached in `tmp/agent-core/eval/embeddings.json`.
