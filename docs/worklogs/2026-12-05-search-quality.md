---
title: Search quality, Fast and Smart search
date: 2026-12-05
status: in progress
scope: swift-search
---

## Problem

Search results often miss what the query asks for. In one logged example, a "person + topic" query ("<person> talk about search topics") returned a different speaker first. The second result was a meeting title that only shares words with the query.

The search log and source show five causes:

1. **An ambiguous name is dropped.** The People library had two records with the same name. The name matcher found both as exact matches, treated the name as ambiguous and sent no identified person. The name also stayed in the content query, where it only adds noise to the embedding.
2. **Speaker evidence is weak.** A confidently identified person adds at most +0.1 to cosine similarity (`SpeakerMatchScore`, `speakerMatchBoost` 0.1). It never filters. It applies only to windows whose speakers are confirmed and single-track.
3. **Ranking uses embeddings only.** Semantic search ranks HNSW candidates by FP32 cosine (`SemanticSearchIndex+Search.swift`). It has no lexical signal and no reranker, and it always returns the top 100 with no cutoff.
4. **The embedding model is small.** The library uses Granite 97M (384 dimensions). In the October comparison (`experiments/audio-retrieval/RESULTS.md`), the Granite family trailed Jina and Qwen3 0.6B on short reviewed spans: 18.8% versus 34.4% hit @1 for Granite 311M.
5. **Index units are uneven.** The title, the whole notes document and the whole summary are each one window, ranked against transcript windows of up to 30 seconds. A title can outrank real evidence, and one vector for a whole summary blurs its content.

Search is also slow: 4–10 s from Enter to results in the last eight logged searches. Model loading is not the cause; query embedding takes 8–26 ms and the HNSW lookup 4–9 ms. Nearly all the time is `candidateScoringAndFreshness`. For every meeting among the 1,000 candidates, each search reads the meeting's canonical files and hashes its search projection (`SemanticSource.fingerprint(folder:)`) to reject stale index rows. It also prepares one SQLite statement per candidate. `SemanticFingerprintCache` already caches fingerprints by file stamps, but only indexing uses it.

The text index (`search_passages`, FTS5) already supports BM25 ranking, but uses the default `unicode61` tokenizer. Chinese text without spaces becomes long single tokens, so BM25 needs a CJK-aware tokenizer before it can be fused.

## User Intention

- Solve search quality, measured on a wider benchmark rather than a few examples.
- Offer two search modes:
  - **Fast:** fuse embedding retrieval with a BM25 index.
  - **Smart:** requires an LLM connection. A model runs several rounds of Fast searches and shows a final list of candidates.
- Do the search review directly (2026-12-05), using datasets already in the project where possible.
- Implement fusion search, and run search steps in parallel as much as possible to reduce latency (2026-12-06). Use sub-agents.
- Sub-second searches. A test search took about 7 s from Enter to results.
- Start loading the Fast search model and index when the search field gains focus, so it is ready by Enter.
- Smart mode latency:
  - Call the LLM as soon as the user presses Enter, before search loading or any other step.
  - Send the user query, up to about 300 People names, and instructions for using the search tool effectively.
  - While the model writes its first response, load the Fast model and index and run a shallow warm-up search with the user query. Skip the warm-up when the model and index are already loaded.
  - When the model returns its queries, the Fast search is ready to run them.
- Show a status line on the results page:
  - Fast: "Found 100 matches in 0.412 seconds."
  - Smart: "Found 36 matches in 3 turns and 8 searches, in 4.120 seconds." (wording to be checked against `docs/writing.md`)

## Plan

### 1. Benchmark (before any ranking change)

Build one evaluation harness that runs against every candidate configuration and reports by query type.

| Set | Contents | Status |
| --- | --- | --- |
| Frozen October set | 102 English and Chinese queries over 1,677 windows from 49 meetings, with labels and graded relevance (`tmp/audio-retrieval-expanded-2026-10-06/`, ignored) | Available |
| Person + topic set | Private queries generated from confirmed speakers in an isolated library copy, judged against speaker-attributed windows | To build |
| Public meeting set | AMI or QMSum transcripts with speaker labels and query-relevant spans; synthetic-free and shareable, so fixtures and results can be committed | To build |
| Search log | 26 real searches with 60 result interactions; query shapes and implicit signals only | Available |

Metrics: hit @1, MRR @10, recall @10 and pooled nDCG @10, reported separately for topic-only, person + topic, English, Chinese and cross-language queries, with meeting-clustered bootstrap intervals.

### 2. Latency

1. **Done (2026-12-06):** rank from the index alone and check only displayed rows. A synthetic 400-meeting search went from 3.0 s (14.9 s first search) to 0.14 s. See `2026-12-06-search-latency.md`.
2. **Done:** candidate vectors use one reused prepared statement.
3. Prepare the model, HNSW graph and FTS index when the search field gains focus, and keep them loaded while search is in use.
4. Target: under 1 s from Enter to first results on the full library, measured from the search log.

### 3. Fast mode

Change one factor at a time and measure each against the benchmark:

1. **People:** search all people with the same exact name, and remove confident name spans from the content query.
2. **Speaker constraint:** use a confident person match as a filter, or as a calibrated rank boost, instead of +0.1 on cosine.
3. **Fusion:** reciprocal rank fusion of BM25 and embedding rankings, with a CJK-aware FTS5 tokenizer.
4. **Index units:** cap the title's influence, and split notes and summaries into passages before embedding them.
5. **Model:** compare Granite 311M and Qwen3 0.6B with the current Granite 97M, including latency and memory.
6. **Cutoff:** stop at a score or rank threshold instead of always showing 100 results.

### 4. Smart mode

A model plans queries, runs several Fast searches (rewrites, translations, person and time constraints), reads the candidate passages, and returns a ranked final list, with each item linked to its passage. Measure it on the same benchmark, plus latency and token cost per search. Show Smart only when an LLM provider is configured.

Request order: send the LLM request on Enter, with the query, up to about 300 People names and the search tool instructions. In parallel, prepare Fast search and run a shallow warm-up search only if it is not already loaded. Run the model's queries as soon as they arrive.

## Reasoning

- The benchmark comes first because the October run showed that model rankings change with transcript quality and query type. A fix that helps person + topic queries could hurt topic-only ones.
- BM25 fusion reuses the existing FTS5 index. Reciprocal rank fusion needs no score calibration between lexical and embedding scores.
- Smart mode builds on Fast mode, so the gains from fixing Fast also apply inside Smart.

## Technical debt

To be assessed per change.

## Notes

- Private queries, transcripts, judgments and per-query results stay in ignored `tmp/` or `experiments/*/private/`. Committed fixtures use synthetic or public data only.
- Two People records sharing one name may be duplicates; merging them would fix the logged example in the current app.
