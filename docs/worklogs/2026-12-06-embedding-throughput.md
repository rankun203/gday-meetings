---
title: Search-index embedding throughput
date: 2026-12-06
status: implemented
scope: swift-search-indexing
---

## Problem

Search indexing embedded each passage with its own Core ML prediction, one after another, and padded every passage to 512 tokens. Most transcript windows are much shorter: in a synthetic bilingual meeting, 92% of passages fit in 128 tokens.

## User Intention

Speed up search-index embedding, measured by a benchmark. Approved points: batch several passages per prediction; use a few input sizes so short passages don't pay for 512 ("if a meeting has many passages to embed, we can sort the passage by length, and use its longest one as input size?"); tokenize the next passage while the current one runs; raise the background inference cap when nothing interactive or recording is happening. "We should setup a benchmark and apply the updates."

## Implemented solution

- **Benchmark.** `experiments/embedding-throughput/` holds the README, RESULTS, a Core ML strategy ablation (`explore.swift`) and its corpus generator (`corpus.py`). The opt-in test `EmbeddingThroughputBenchmarkTests` runs the app's indexing encoder on two synthetic one-hour meetings (English and Chinese) with notes and summaries. It compares the previous path with the batched path, and fails if any passage's vector differs (cosine below 0.9999). It is skipped unless `GDAY_EMBEDDING_BENCHMARK_MODELS` names a folder of model files.
- **Length-sorted batches** (`SemanticEmbedding.swift`). `passageBatches` tokenizes each passage once, sorts by token count, and splits into batches. `SemanticPassagePlan` gives each batch the shortest shape that fits its longest member. The shipped model has two shapes, the `query128` and `passage512` functions of the same package. Batch limits per shape come from the sweep: 16 at 128 tokens; 8 at 512 for Granite 97M; 1 at 512 for Granite 311M, where batching was slower.
- **Batch prediction.** `embedPassageBatch` runs `MLModel.predictions(fromBatch:)` under one inference permit, on the worker's own dispatch queue because the call is synchronous. The indexing worker loads the 128-token function on first use with maintenance priority (`LocalModelManager.prepareSemanticFunction`, generalized from `prepareSemanticPassage`).
- **Token reuse.** `passageParts` keeps each fitting passage's token IDs for the next `passageBatches`, which would otherwise tokenize the same text again.
- **Original order** (`embedPassagesInOrder`). Each batch carries its positions; vectors are written back by position, and a missing or repeated position fails the index. `SemanticSearchProvider.updateIndex` uses it for non-reused windows and reports progress per batch. Cancellation is checked between batches.
- The search-index space is unchanged, because both shapes reproduce the 512-token vectors within tolerance. Existing indexes are not rebuilt.

## Reasoning

- **Shapes and batching.** See RESULTS.md. The shorter shape gives the larger gain for 311M; batching gives the larger gain for 97M.
- **More shapes need reconversion.** The compiled functions have fixed `[1, N]` inputs: no batch dimension and no flexible shapes. Batching uses Core ML's batch API over single-item inputs. A 256-token function or enumerated shapes would require reconverting and republishing both models. In the synthetic corpus only 2% of passages fall between 129 and 256 tokens, so reconversion was not pursued; RESULTS.md estimates its gain.
- **Tokenization: reuse in place of overlap.** Sorting by length needs every token count before the first batch, so tokenization cannot overlap with inference without giving up the sort. Indexing already tokenizes every passage once while dividing windows (`passageParts`); the old path tokenized each passage a second time to embed it. The encoder now keeps the division step's token IDs, keyed by passage text, and `passageBatches` consumes them, so each passage is tokenized once. The table is emptied after each plan and on unload. Dividing windows took 44% of the batched 97M time in the debug build; reuse saved about 0.5 s per synthetic meeting.
- **The background cap was not raised.** Concurrent predictions slowed Granite 311M (two single-item workers: 8.1 s → 11.3 s; two batch workers: 2.8 s → 3.2 s) and gained at most 8% for 97M over a single batch worker. A second background unit would also lengthen contention with interactive search. `ProcessingCoordinator` is unchanged: one background inference unit, a reserved unit for capture and interactive work, and recording suspension stopping new background admission.

## Technical debt

None added. Batch limits are measured on one Mac (M1 Max); other Apple silicon may prefer different limits. Remediation, if indexing speed matters on other hardware: rerun the sweep there and adjust `maximumPassageBatch(tokens:)`.

## Notes

**Results** (details, conditions and limits in `experiments/embedding-throughput/RESULTS.md`):

| Granite 97M, app benchmark, debug build | Before | After |
| --- | --: | --: |
| Synthetic meeting pair, 286 passages | 4.43 s | 1.63 s |
| Passages per second | 65 | 176 |
| ms per 128-token passage | 12.8 | 2.8 |
| ms per 512-token passage | 15.9 | 7.5 |
| Minimum cosine against previous vectors | – | 0.999998 |

Granite 311M (Core ML only, `-O` ablation): 8.15 → 2.77 s for 287 passages (35 → 104 per second), minimum cosine 0.99997. The app benchmark could not finish 311M in the debug build because the swift-transformers tokenizer spent over 15 minutes in pre-tokenization (`String.split(by:)`) on long notes and summaries. Release-build tokenization speed for 311M is unmeasured and may be the next bottleneck for that model.

**Validation.** `SemanticPassageBatchingTests` (6 tests) covers the plan (length order, shape by longest member, batch limits, every position once), original-order results and per-batch progress, the default one-passage-per-batch path for other encoders, rejection of a repeated position, and cancellation that stops after the running batch. The opt-in benchmark asserts cosine of at least 0.9999 for every passage; it passed for 97M. Related suites passed in the debug test build: 96 tests in 13 suites (batching, semantic search, hybrid search, search pipeline, notes indexing, preparation lifecycle, processing coordinator, model lifecycle, HNSW, search log, index rebuild). Swift lint passed for the changed files. Release builds were not run for this task. Measurements ran while the development app and other agents' builds were active.

**Open issues.** Granite 311M app-level throughput and tokenizer cost need a release-build measurement. Real-meeting length distributions may differ from the synthetic corpus, especially for Chinese speech.
