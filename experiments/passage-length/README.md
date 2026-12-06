---
title: Passage length for semantic search
date: 2026-12-06
status: evaluated-with-limits
scope: local-retrieval-benchmark
---

# Purpose

Measure whether shorter or longer passages improve retrieval with the app's default embedding model, Granite 97M Multilingual R2, and how much keyword (BM25) matching should contribute. The experiment re-chunks the same source text at several sizes, compares dense retrieval, BM25 and their reciprocal rank fusion, and then varies the keyword weight and coverage using the app's own tokenizer. It does not change the app or its index.

Results are in [RESULTS.md](RESULTS.md).

# Files

| File | Role |
| --- | --- |
| `chunking.py` | Transcript and summary passage builders, including the app's current rule |
| `retrieval.py` | Granite encoder, BM25, fusion, overlap-based relevance and metrics |
| `build.py` | Collects timed transcripts, summaries and labels for the October set (private output) |
| `run.py` | Evaluates transcript chunkings (`--part transcript`) and transcript plus title, notes and summary (`--part full`) |
| `synthetic.py`, `synthetic_summaries.json` | Summary chunking on 16 synthetic summaries with 48 evidence-labelled queries |
| `hybrid.py` | Keyword weighting, coverage, gating and tie-break variants with the app's lexical path |
| `termprobe/main.swift` | Command-line wrapper around the vendored tokenizer |
| `termprobe/SearchTermTokenizer.swift` | Unchanged copy of the app's tokenizer (version 4) from revision `e11ae9c`; the app has since removed keyword search |
| `report.py` | Prints aggregate tables from the metrics files |
| `test_chunking.py` | Synthetic tests for builders and metrics |

# Data and privacy

The October set (`tmp/audio-retrieval-expanded-2026-10-06/`) and the meeting folders it references contain private meeting text. `build.py` reads them and writes one private JSON file. Keep that file, the embedding cache, per-query results and logs under the ignored `tmp/` directory. Commit only the scripts, the synthetic fixture and aggregate reports.

# Running

The model loads from the Hugging Face cache; set `HF_HUB_OFFLINE=1` once it is cached.

```sh
OUT=tmp/passage-length-2026-12-06
RUN="uv run --no-project --python 3.12 --with torch --with transformers --with numpy --with scipy python"

uv run --no-project python experiments/passage-length/build.py \
  tmp/audio-retrieval-expanded-2026-10-06 $OUT/source.private.json

cd experiments/passage-length
$RUN run.py ../../$OUT/source.private.json ../../$OUT/out --part transcript
$RUN run.py ../../$OUT/source.private.json ../../$OUT/out --part full
$RUN synthetic.py ../../$OUT/synthetic

# Keyword weighting: build the tokenizer probe from the vendored copy, then run the variants.
cd ../..
mkdir -p $OUT/termprobe
swiftc -O experiments/passage-length/termprobe/SearchTermTokenizer.swift \
  experiments/passage-length/termprobe/main.swift -o $OUT/termprobe/termprobe
cd experiments/passage-length
$RUN hybrid.py ../../$OUT/source.private.json ../../$OUT/out --probe ../../$OUT/termprobe/termprobe

uv run --no-project --with numpy --with scipy python -m unittest test_chunking
```

`run.py` and `hybrid.py` write `metrics-<part>.json` (aggregate) and `per-query-<part>.private.jsonl` to the output directory. Embeddings are cached by text hash, so later runs only encode new passages.
