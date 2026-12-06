---
title: Agent search evaluation results
date: 2026-12-06
status: complete
scope: experiment
---

# Agent search evaluation results

## Findings

- **gpt-6-luna is a good default for Smart search.** With the final design it finds the right meeting first in about 92% of queries and in the top 3 in 99%. It returns nothing for every no-answer query. A query costs about $0.0008 and takes about 6 seconds, in 2.7 turns. gpt-6.1-terra and gpt-6-sol are no more accurate on this set and cost 14–22 times as much. gpt-5.4-nano costs more than gpt-6-luna and is worse: it took 5.2 turns, precision dropped to 0.79, and it returned meetings for 1 of 4 no-answer queries.
- **Use native tools with `reasoning_effort: "none"` for gpt-6 and gpt-5.6 models.** On Chat Completions these models reject function tools unless reasoning is off (HTTP 400). Without it, the core falls back to JSON replies. That fallback works (MRR 0.99) but writes 60% more output tokens and is about 2 seconds slower.
- **Prompt caching needs byte-identical requests.** The first native runs had 0% cached input, because the request body encoded the tool list with unsorted dictionary keys. Sorting keys raised the cached share to 70% and cut cost per query from $0.0021 to $0.0008, with unchanged quality.
- **Listings that carry names answer structure questions.** Showing tags and people beside each meeting folder in `list` raised MRR on tag, people and date questions from 0.80 to 1.00. Before, the model had to join tag IDs across files.
- **Forgiving tool inputs reduce wasted calls.** Models often write `grep` patterns like `A|B` without `regex: true`. Treating `|` as alternatives in literal search cut zero-match greps from 63% to 44% for gpt-6-luna.
- **Finish must come alone, and be checkable.** A model sometimes sent `finish` in the same turn as a `grep` and ended the run before seeing the results. The loop now runs the other calls and asks for finish again. Separately, a model once mistyped a 25-character meeting folder ID (1 of about 1,200 candidates). Tasks can now validate the finish arguments, and errors go back to the model.
- **AGENTS.md and task instructions both help.** Without AGENTS.md, structure MRR fell to 0.90 and runs took 0.5 more turns. With minimal task instructions, precision fell from 0.97 to 0.94 and structure MRR to 0.80.
- **The terse-output policy holds.** Every model averaged 160–350 output tokens per query over the whole run, against about 20,000 input tokens. Candidate reasons stayed at 4–8 words.

## References

- Yao et al., *ReAct: Synergizing Reasoning and Acting in Language Models* (2022): interleaving tool calls with model turns; the basis of the loop.
- OpenAI, *Function calling* and *Prompt caching* guides: parallel tool calls, and caching that matches an exact prompt prefix of at least 1,024 tokens. This explains why stable tool and system bytes matter.
- Anthropic, *Building effective agents* (2024) and *Writing effective tools for agents* (2025): few general tools over many narrow ones, high-signal tool responses, forgiving inputs, and evaluation-driven iteration.
- Robertson and Zaragoza, *The Probabilistic Relevance Framework: BM25 and Beyond* (2009), and Cormack et al., *Reciprocal Rank Fusion* (2009): the stand-in search ranking.

## Experiment setup

**Agent core.** The Swift core in `Sources/GdayMeetings/Agent/`, unchanged between the harness and the app: a turn loop, the OpenAI-compatible client with streamed tool calls, and the tools `list`, `read`, `find`, `grep`, `search` and `finish`. The system message is the core rules, then the app-generated AGENTS.md, then the search task instructions (`instructions/v2.md` unless noted). Limits: 6 turns, 32 tool calls, 1,500 output tokens per turn, 90 seconds.

**Library.** 62 invented meetings from August to November 2026: 22 scenario meetings with distinctive facts, 18 of them in English and 4 in Chinese (one mixes both languages), and 40 recurring filler meetings, 5 of them in Chinese. The library has 12 people with English and Chinese names, 9 tags, summaries, notes, and timed transcripts with speaker IDs resolved through `content.json`. No real meeting data was sent.

**Search backend.** A stand-in for Quick search, because the Core ML embedding model isn't available to the test harness without the real library. Passages are 3-row transcript windows (stride 2), summaries and notes. The ranking fuses OpenAI `text-embedding-3-small` (256 dimensions) cosine similarity with BM25 (CJK characters and bigrams) by reciprocal rank (k = 60). This matches the app's fusion of local embeddings with BM25, but the embedding model differs.

**Queries.** 51 labelled queries in 9 categories: vague (6), long multi-constraint (5), specific names, codes, dates and phrases (6), person and topic (5), structure, such as tags, people and dates (5), Chinese (4), mixed Chinese and English (4), no-answer (4), and hard multi-hop or indirect (12). Each query has gold meetings and optional acceptable extras.

**Metrics.**
- *R@k*: the share of gold meetings among the first k returned candidates, averaged over answerable queries.
- *MRR*: mean reciprocal rank of the first gold meeting.
- *Precision*: the share of returned candidates that are gold or acceptable, over queries with candidates.
- *No-answer empty*: the share of no-answer queries that returned no candidates.
- *Turns*, *calls*, *input and output tokens*: whole-run averages from the API's usage fields.
- *Seconds*: median wall time from start to finish, including network. Queries ran 6 at a time.
- *Cost*: from usage, with standard published prices read on 2026-12-06. Cached input is billed at the cached rate.

## Model comparison

Final design (v4: names in listings, sorted request keys, `|` alternatives in grep, finish validation). gpt-6-sol and gpt-5.4-nano ran on v3, which differs only by finish validation; that check fired once in about 1,200 candidates. gpt-6-luna native is the mean of two runs.

| Model | Mode | R@1 | R@3 | MRR | Precision | No-answer empty | Turns | Calls | Input tokens | Output tokens | Seconds (median) | Cost per query |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| gpt-6-luna | native, reasoning none | 0.92 | 0.99 | 0.99 | 0.98 | 1.00 | 2.8 | 3.4 | 21,000 | 211 | 5.9 | $0.0008 |
| gpt-6-luna | JSON replies, default reasoning | 0.92 | 1.00 | 0.99 | 0.99 | 1.00 | 2.6 | 3.8 | 19,900 | 344 | 7.9 | $0.0009 |
| gpt-6.1-terra | native, reasoning none | 0.90 | 1.00 | 0.98 | 1.00 | 1.00 | 2.1 | 3.4 | 19,100 | 162 | 6.5 | $0.0115 |
| gpt-6-sol | native, reasoning none | 0.90 | 1.00 | 0.98 | 0.99 | 1.00 | 2.3 | 3.5 | 17,600 | 193 | 5.2 | $0.0175 |
| gpt-5.4-nano | native, default | 0.88 | 0.98 | 0.96 | 0.79 | 0.75 | 5.2 | 9.4 | 60,700 | 613 | 11.4 | $0.0054 |

Remaining misses for the larger models are mostly ranking choices between two related meetings, such as the SSO roadmap ranked above the customer call that requested SSO. gpt-6-luna's misses vary between runs: an occasional empty finish on a structure question, or an extra related meeting.

## Design iterations

gpt-6-luna, native tools with reasoning off. v1 and v2 used the first 39 queries; later rows use all 51.

| Version | Change | Queries | MRR | Precision | Structure MRR | Cached input | Cost per query | Mechanism measure |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| v0 smoke | First live run, default reasoning | 3 | 0.67 | 1.00 | 0.00 | — | $0.0011 | Tools rejected (HTTP 400): ran in JSON fallback; finish sent with grep ended the run early |
| v1 | Reasoning off; finish must come alone; provider error detail kept in the trace | 39 | 0.97 | 0.99 | 0.80 | 0% | $0.0021 | — |
| v2 | Tags and people in meeting listings | 39 | 1.00 | 0.97 | 1.00 | 0% | $0.0025 | — |
| v2 | Same, with 12 hard queries | 51 | 1.00 | 0.98 | 1.00 | 0% | $0.0021 | — |
| v2 | Request body with sorted keys | 51 | 0.99 | 0.97 | 1.00 | 70% | $0.0008 | Cost −62% |
| v3 | Literal grep treats `\|` as alternatives (2 runs) | 51 | 0.98, 0.97 | 0.99, 0.97 | 0.80, 1.00 | 69% | $0.0008 | Zero-match greps 63% → 44% |
| v4 | Finish validation hook (2 runs) | 51 | 0.97, 1.00 | 0.99, 0.96 | 0.80, 1.00 | 69% | $0.0008 | Mistyped folder IDs go back to the model |

Between repeated runs of one configuration, MRR varies by about ±0.03, and structure MRR by 0.2, one query out of five. Quality differences between v2 and v4 are within that noise. Each change is justified by its mechanism measure: cache share, zero-match rate, or a failure that the change prevents.

## Ablations

gpt-6-luna, native, v2 design with sorted keys, 51 queries, one run each.

| Configuration | MRR | Precision | Structure MRR | Turns | Input tokens | Seconds (median) | Cost per query |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Baseline | 0.99 | 0.97 | 1.00 | 2.6 | 19,800 | 5.6 | $0.0008 |
| Without AGENTS.md | 0.98 | 0.97 | 0.90 | 3.1 | 16,700 | 6.1 | $0.0009 |
| Minimal task instructions (`v0-minimal.md`) | 0.97 | 0.94 | 0.80 | 2.9 | 18,900 | 4.9 | $0.0007 |
| At most 3 turns | 0.97 | 0.98 | 0.80 | 2.6 | 19,100 | 5.3 | $0.0011 |
| JSON replies, default reasoning (v4) | 0.99 | 0.99 | 1.00 | 2.6 | 19,900 | 7.9 | $0.0009 |

AGENTS.md adds about 3,000 input tokens per request but saves half a turn, so it costs nothing extra and makes runs faster. The 3-turn limit rarely binds; its higher cost reflects a lower cache share in that run.

## Spend

Chat completions: $6.60 across all runs, from the API's usage fields and published prices: gpt-6-sol $2.59, gpt-6.1-terra $2.75, gpt-5.4-nano $0.49, and gpt-6-luna $0.77. Embeddings for the stand-in search cost under $0.01. The budget was $10.

## Limitations

- The library is small and synthetic: 62 meetings, with facts written to be findable. Scores are near the ceiling and separate models weakly. A real library has thousands of meetings, longer transcripts and more ambiguity.
- The search backend is a stand-in. OpenAI embeddings are likely stronger than the local Core ML model on vague queries, so the agent may need more searches with Quick search.
- Most configurations ran once. Run-to-run variance (±0.03 MRR) is as large as most differences between configurations.
- Gold labels involve judgment. Several "misses" return a related meeting, such as the SSO roadmap, first.
- Only Chat Completions was tested. The Responses API may allow tools with reasoning on gpt-6 models; that wasn't tested.
- Latency includes OpenAI network time and 6 concurrent queries. It doesn't include warming the local search model.
- Costs use list prices read on 2026-12-06 and the API's usage fields. Billing could differ slightly.
