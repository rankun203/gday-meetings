---
title: Search-index embedding throughput results
date: 2026-12-06
status: measured-with-limits
scope: search-index-embedding-benchmark
---

# Findings

- **The app indexes Granite 97M passages 2.7 times faster** (65 → 176 passages per second on the synthetic corpus; 4.43 → 1.63 s), with matching vectors (minimum cosine 0.999998). Both figures include dividing windows into passages, which tokenizes them.
- **The two shipped shapes give most of the gain.** 92% of synthetic passages fit in 128 tokens. Running them on the package's `query128` function instead of padding to 512 is the largest single gain for Granite 311M (2.6×) and matters for 97M too.
- **Batching helps 97M most.** With Core ML's batch API, 128-token passages drop from 9.4 to 3.1 ms each for 97M. For 311M, batching helps at 128 tokens (17.6 → 14.4 ms) but slows 512-token passages (39 → 61–97 ms), so the app does not batch that shape.
- **Concurrent predictions do not pay.** Two workers slowed 311M by up to 39% and gained at most 8% for 97M over one batch worker. The background inference cap stays at one unit.
- **Tokenization is a large share.** Each passage used to be tokenized twice: once to divide windows and once to embed. The encoder now reuses the first result. In the debug build, dividing windows took 0.72 s, 44% of the batched 97M time; reusing its tokens saved about 0.5 s per meeting. the 311M tokenizer was too slow in the debug build to finish the app benchmark.
- **More shapes would gain little here.** Only 2% of passages fall between 129 and 256 tokens. A 256-token function would save at most an estimated 3–5% of 97M indexing time on this corpus, and requires reconverting and republishing both models.

# References

- Core ML `MLModel.predictions(fromBatch:options:)` runs a batch of inputs in one call so Core ML can pipeline them; it is synchronous.
- Core ML multifunction models (macOS 15 and later) package functions that share weights. The Granite packages use this for `query128` and `passage512` (see `experiments/embedding-optimization/RESULTS.md`).
- Padding to a fixed shape with an attention mask leaves the masked positions out of attention, so a shorter shape changes only floating-point rounding, which the parity check bounds.

# Experiment setup

**Hardware and software.** Apple M1 Max, 64 GB, macOS 26 SDK 27. The development copy of Gday Meetings and other agents' builds ran at the same time (load average 5–40). Timings are medians of three rounds after a warm-up round, and carry this noise.

**Models.** Granite Embedding 97M (384 dimensions) and 311M (768 dimensions), `mixed-fp16-v1` packages. Each `SemanticEncoder.mlmodelc` has two functions with fixed `[1, N]` Int32 inputs: `query128` (default) and `passage512`. Neither has a batch dimension or flexible shapes. Compute units: all.

**Corpus.** Two synthetic one-hour meetings, English and Chinese. Turns last 1.5–12 s at 2.6 English words or 4.5 Chinese characters per second; 85% of gaps are under 1.5 s and 5% exceed 5 s. The app's window rule (30 s, 5 s gap, 1,000 characters) groups turns. Each meeting adds a title, long notes (40 sentences) and a long summary (80 sentences); passages over 512 tokens are halved. Result: 286 passages, 85,564 characters.

| Tokens | 1–32 | 33–64 | 65–96 | 97–128 | 129–256 | 257–512 |
| --- | --: | --: | --: | --: | --: | --: |
| Passages (97M tokenizer) | 11 | 61 | 93 | 97 | 6 | 18 |

**Methods.**

- *Single-512* is the previous indexing path: one prediction per passage, padded to 512 tokens.
- *Shapes* picks the shortest shipped function that fits the passage (128 or 512).
- *Batch N* sorts passages by token count and sends up to N same-shape passages to `predictions(fromBatch:)`.
- *k×* runs k concurrent workers over interleaved passages.

**Metrics.** Passages per second over the whole corpus; milliseconds per passage within a shape; minimum cosine similarity between each passage's vector and its single-512 vector.

**Two harnesses.** The app benchmark (`EmbeddingThroughputBenchmarkTests`) runs the app's encoder, coordinator permits and tokenizer in the debug test build. The ablation (`explore.swift`, built with `-O`) calls Core ML directly with token IDs from the Hugging Face tokenizer, so it measures inference alone.

# Results

## App benchmark (Granite 97M, debug build)

| Path | Round times (s) | Passages/s | Minimum cosine |
| --- | --- | --: | --: |
| Previous: divide windows, then single-512 per passage | 4.42, 4.43, 4.51 | 65 | reference |
| Batched: divide windows, then length-sorted batches | 1.64, 1.63, 1.62 | 176 | 0.999998 |

Both paths start by dividing windows into passages (median 0.72 s, which is almost all tokenization). Per passage, 128-token passages went from 12.8 to 2.8 ms and 512-token passages from 15.9 to 7.5 ms.

An earlier run, before the encoder reused the division step's tokens and with the division step left out of the timing, measured 3.66 s for the previous path and 1.44 s for the batched path (2.5×). The batched path then tokenized every passage a second time.

Granite 311M could not complete in the debug build: its tokenizer's pre-tokenization (`String.split(by:)` in swift-transformers) ran for over 15 minutes on the long notes and summaries. See Limitations.

## Ablation: strategies (Core ML only, `-O`)

| Strategy | 97M time (s) | 97M passages/s | 311M time (s) | 311M passages/s |
| --- | --: | --: | --: | --: |
| Single-512 | 3.11 | 92 | 8.15 | 35 |
| Shapes, single | 2.13 | 135 | 3.08 | 93 |
| Batch 4, 512 only | 2.33 | 123 | 7.56 | 38 |
| Batch 8, 512 only | 2.47 | 116 | 7.80 | 37 |
| Shapes, batch 8 | 1.00 | 288 | 2.77 | 104 |
| Shapes, batch 16 | 0.93 | 309 | 3.04 | 95 |
| 2× single-512 | 2.59 | 111 | 11.32 | 25 |
| 2× shapes, single | 1.03 | 279 | 3.15 | 91 |
| 2× shapes, batch 8 | 0.86 | 334 | 3.22 | 89 |
| 3× shapes, single | 1.00 | 288 | 3.24 | 89 |

287 passages (Hugging Face tokenizer). Minimum cosine against single-512: 0.999999 (97M), 0.99997 (311M).

## Ablation: batch size per shape (ms per passage)

| Batch size | 97M, 128 | 97M, 512 | 311M, 128 | 311M, 512 |
| --: | --: | --: | --: | --: |
| 1 | 9.40 | 13.6 | 17.6 | 39.0 |
| 2 | – | 13.1 | – | 97.2 |
| 4 | 3.72 | 12.8 | 18.6 | 61.0 |
| 8 | 3.24 | 11.0 | 15.7 | 66.3 |
| 16 | 3.06 | – | 14.4 | – |
| 32 | 5.63 | – | 15.2 | – |

The app uses at most 16 passages per 128-token batch, 8 per 512-token batch for 97M, and 1 per 512-token batch for 311M.

## What reconversion would add

A 256-token function or enumerated shapes needs a new conversion, publication and download of both models. On this corpus, the 6 passages between 129 and 256 tokens cost about 11 ms each at 512 tokens with 97M batches. At 256 tokens they might cost half, saving roughly 30 ms of a 1.4 s meeting (2%). Chinese transcripts with faster speech, or long notes divided into 129–256-token parts, would raise that share. A true batch dimension might beat the batch API's pipelining, but measuring it requires a conversion. Neither was pursued.

# Limitations

- One Mac (M1 Max). Batch limits may differ on other Apple silicon.
- The Mac was busy: the development app and other agents' builds ran during measurement. Ratios between paths measured in the same run are more reliable than absolute times.
- The app benchmark ran in the debug test build; release builds were not run for this task. The debug build slows Swift code (tokenization, feature building) and not Core ML inference, so it understates the batched path's relative gain where tokenization dominates.
- Granite 311M has ablation numbers only. Its tokenizer is very slow on long passages in the debug build; release-build tokenization speed is unmeasured.
- Synthetic text with a small vocabulary; real meetings have different token lengths, especially for Chinese and mixed-language speech.
- Concurrency was measured only within one model; concurrent background work of different kinds (for example speaker labeling beside indexing) was not measured.
