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

## Implemented solution

### Latency (`a7dbd59`)

Ranking reads only the index; displayed rows are checked and orphaned rows removed. See `2026-12-06-search-latency.md`.

### Fast search: hybrid BM25 and embedding retrieval

- **Keyword index.** A separate FTS5 module (`provider_semantic_terms`) has one row per semantic window, keyed by the window's vector key. Its version is the tokenizer version, so a tokenizer change refills only this table and never forces re-embedding. Term rows are written in the same transactions as window saves, removals and resets. Existing indexes fill in through a resumable background backfill (`SemanticTermBackfill`) on its own actor and connection.
- **Tokenizer** (`SearchTermTokenizer`). NFKC with case, diacritic and width folding; `NLTokenizer` words, with a Chinese-hinted tokenizer for Han runs; overlapping two-character Han pairs plus single-character Han words. Identifiers keep their identity as protected terms (`C++`, `C#`, `.NET`, version numbers, whole email addresses; `+ # . @ - _` are encoded as private-use characters so encoded forms cannot collide with words): passages index the split words and the protected form, and queries use only the protected form.
- **Lookup.** BM25 top 200 runs on a separate read connection, concurrently with query embedding, with tag exclusions in SQL. A progress handler stops it when the search is cancelled. Terms present in more than half of the model space's windows (and over 1,000) are dropped, except that a query is never left empty; this is a relevance policy for the benchmark to validate.
- **Fusion.** Reciprocal rank fusion, k = 60, equal weights, of the dense ranking (cosine plus speaker bonus) and BM25 at window level; ties keep the dense order. After orphan removal the BM25 lookup reruns. The trace records dense rank, lexical rank and fused score; `search_started` records `fusion=rrf-k60-equal-v1`.
- **Coordinator.** A single provider's order is kept as returned, including its tie-breaks. Several providers merge by rank, because RRF and cosine scores are on different scales.

### Pipeline and people

- **Prewarm.** Search preparation starts when the search field gains focus and when Search Results opens; repeated focus prepares once.
- **Parallel submission.** People resolution and provider preparation run concurrently; the full query is embedded speculatively once providers are ready, and names are resolved once. The session owns these tasks and cancels them when a newer submission replaces them. `QueryEmbeddingCache` shares an in-flight query embedding between consumers, keeps 8 finished vectors, runs at most 4 embeddings, and drains in-flight work before unloading.
- **People.** Records with the same exact name form one identified set. Multi-word names and names in uncased scripts (Chinese) are removed from the content query; a single-word name stays in the query and still gives the speaker boost. A query with no removed name is left exactly as typed.
- **Status line.** "Found 100 matches in 0.412 seconds." / "Found 1 match in …" / "No matches found in …", from Enter to final results. Smart search will add "…, using 3 turns and 8 searches."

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
3. **Done:** prepare the model and index when the search field gains focus, and run people resolution, preparation and query embedding concurrently.
4. Target: under 1 s from Enter to first results on the full library, measured from the search log.

### 3. Fast mode

Change one factor at a time and measure each against the benchmark:

1. **People (done):** search all people with the same exact name, and remove confident multi-word name spans from the content query.
2. **Speaker constraint (open):** use a confident person match as a filter, or as a calibrated rank boost, instead of +0.1 on cosine.
3. **Fusion (done, weights unvalidated):** reciprocal rank fusion of BM25 and embedding rankings, with a CJK-aware tokenizer.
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

- **Fusion weights and common-term pruning are unvalidated.** Equal RRF weights and the pruning rule were chosen without the benchmark. Consequence: a title or exact-word match can outrank a speaker-boosted passage. Remediation: tune both on the benchmark (plan step 1).
- **Pruning reads FTS5's internal `_docsize` table.** Consequence: an SQLite change to FTS5 internals would break the common-term count. Remediation: maintain document frequencies in an owned table if this becomes a problem.
- **FTS5 stores a copy of the term text** (+33 MB, +15.6% on a synthetic 48,400-window index). A contentless table needs SQLite 3.43 or later for deletes.
- **Identifier forms.** "v2.26.4" yields a different protected term from "2.26.4", so those don't match each other.
- **Prewarm loads the model during recordings**, as typing already did. Memory during recording is unmeasured.
- **The header still shows "Searching…" after a preparation failure** (pre-existing).

## Notes

### Measurements (debug build, synthetic 400 meetings, 48,400 windows, query embedding simulated at 15 ms)

| Search, warm | Time |
| --- | --- |
| Hybrid, query term in every window | 0.235 s |
| Hybrid, ordinary query | 0.185 s |
| Dense only | 0.163 s |
| BM25 lookup alone | under 1–80 ms |

- First search after Enter with simulated 300 ms model load: 1.25 s in the old order, 0.68 s with parallel submission, 0.40 s with focus prewarm.
- Backfill of 48,400 English windows: 17.4 s in the background (debug). BM25 lookups during backfill: about 5 ms.

### Validation

Full `make lint-macos`, `make test-macos` (1,934 tests in 302 suites after the third fix round, all passing; release build has no new warnings) and `make build-macos` (release) pass. macOS CI is disabled on GitHub at the user's request.

### Reviews

Codex (gpt-6-astra, high) reviewed both agent batches: "ship after fixes" each. Fixed:
- Embedding cache work outliving unload.
- Superseded submissions still embedding.
- Single-word names erasing topics ("May release date").
- Trimming altering queries without a name ("C++").
- Common-term pruning emptying queries.
- Coordinator mixing score scales and losing tie-breaks.
- Identifiers collapsing ("C++" to "c").
- Orphan retry reusing a stale BM25 pool.
- Uncancellable SQLite work and backfill blocking search.

The follow-up review ("ship after fixes") found six remaining edge cases, fixed in the next batch (identifier tokenizer version 3 with private-use encoding for `+ # . @`, one read transaction around the lookup, a pruning retry, a BM25 rerun after orphan removal, a draining registry for cancelled embeddings, weak session ownership with explicit `cancel()`):
- Cancelled embeddings escaping the unload drain.
- BM25 not rerun after orphan removal when the result page is full.
- The kept term of a pruned query matching only excluded meetings.
- Identifier boundary and encoding collisions (`.NET-based`, `a+b@…`), and identifiers lost at the term cap.
- The single-space no-join lookup racing a concurrent second space.
- Session teardown not cancelling work that retains the session.

The third review confirmed five of six fixed and found two new issues, both fixed: a queued query embedding now waits for any free capacity and returns at once when cancelled, and an email address stays one protected term including hyphens and underscores (tokenizer version 4).


- Private queries, transcripts, judgments and per-query results stay in ignored `tmp/` or `experiments/*/private/`. Committed fixtures use synthetic or public data only.
- Two People records sharing one name may be duplicates; merging them would fix the logged example in the current app.
