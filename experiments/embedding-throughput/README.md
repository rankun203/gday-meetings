---
title: Search-index embedding throughput
date: 2026-12-06
status: active
scope: search-index-embedding-benchmark
---

# Purpose

Measure how fast the macOS app embeds passages for the search index, and compare Core ML execution strategies with the shipped Granite models. Results are in [RESULTS.md](RESULTS.md).

All inputs are synthetic. Neither tool opens a meeting library.

# Requirements

An installed copy of the Granite model files, arranged like the app's `LocalModels` folder: `LOCAL_MODELS/granite97M/mixed-fp16-v1/` and `LOCAL_MODELS/granite311M/mixed-fp16-v1/`. Copy them from a test library, never from the library in use. Nothing is downloaded.

# App benchmark

The opt-in test `EmbeddingThroughputBenchmarkTests` runs the app's own indexing encoder. It compares the previous path (one 512-token prediction per passage) with the batched path, checks that every vector matches (cosine at least 0.9999), and reports passages per second, total time, and a breakdown by input length.

```sh
cd apps/client-macos-swift
GDAY_EMBEDDING_BENCHMARK_MODELS=LOCAL_MODELS \
GDAY_EMBEDDING_BENCHMARK_MODEL=granite97M,granite311M \
GDAY_EMBEDDING_BENCHMARK_REPEATS=3 \
GDAY_EMBEDDING_BENCHMARK_OUTPUT=/path/to/output.json \
bash scripts/test-macos.sh --filter EmbeddingThroughputBenchmarkTests
```

Without `GDAY_EMBEDDING_BENCHMARK_MODELS` the test is skipped, so the default suite stays fast. The model folder is cloned into a temporary directory (an APFS clone, so it adds no disk usage) and removed afterward.

# Strategy ablation

`explore.swift` calls Core ML directly with pre-tokenized passages, to compare strategies the app does not use, such as concurrent predictions. `corpus.py` writes the same kind of synthetic corpus, tokenized with the model's `tokenizer.json`.

```sh
uv run --no-project --with tokenizers python experiments/embedding-throughput/corpus.py \
  LOCAL_MODELS/granite97M/mixed-fp16-v1/tokenizer.json CORPUS.json
swiftc -O -swift-version 5 experiments/embedding-throughput/explore.swift -o EXPLORE
EXPLORE LOCAL_MODELS/granite97M/mixed-fp16-v1/SemanticEncoder.mlmodelc CORPUS.json 179935 strategies
EXPLORE LOCAL_MODELS/granite97M/mixed-fp16-v1/SemanticEncoder.mlmodelc CORPUS.json 179935 sweep
```

The third argument is the padding token: 179935 for Granite 97M, 0 for Granite 311M. `strategies` compares whole-corpus strategies; `sweep` measures batch sizes for each input shape. An optional fifth argument limits compute units (`all`, `gpu`, `ane`, `cpu`); the app uses `all`.

Run one timed process at a time on an otherwise idle Mac. Other processes that use the GPU or Neural Engine change the results.
