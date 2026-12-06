---
title: Passage length experiment for semantic search
date: 2026-12-06
status: evaluated-with-limits
scope: swift-search
---

## Problem

The semantic index uses transcript windows of up to 30 s, 5 s gaps or 1,000 characters, and one window each for the title, notes and summary. It was unknown whether a small model such as Granite 97M retrieves better with shorter or longer passages. This is plan item 4 ("Index units") in `2026-12-05-search-quality.md`.

## User Intention

- Passage length: "are we chunking the transcripts and summary into short paragraphs? I think for smaller models, maybe it can perform well with a shorter passages? we will need some tests of course."
- Keyword search: "which means we should provide an option in local search provider to enable/disable keyword based search? ... also local search provider should have keyword search based settings as well, the key ones. or maybe we should use keyword based search for summary only, since it's cleaned, but will that affect fusion? if keyword search is not very helpful we should disable it by default."

## Implemented solution

Added `experiments/passage-length/`. It re-chunks the October set's 62 timed transcript streams with 16 transcript rules, and tests 5 summary rules on real summaries and on a synthetic summary set. Each chunking is evaluated with Granite 97M, BM25 and RRF at meeting and passage level. A follow-up (`hybrid.py`, `termprobe/`) compiles the app's unchanged `SearchTermTokenizer.swift` into a probe. It then compares keyword weights, summary-only keyword coverage, identifier gating and a dense-first tie-break against dense-only retrieval. App source code was not changed. See [RESULTS.md](../../experiments/passage-length/RESULTS.md).

## Reasoning

- Relevance labels are mapped by time overlap, so every chunking is scored against the same labels. The headline metric is meeting level, because window-level labels cannot say which part of a split window holds the evidence.
- The real queries ask about transcript details, so a synthetic summary set with sentence-level evidence measures summary passages.

## Results

- The current transcript rule ranked best (dense meeting MRR@10 0.767). Longer passages ranked worse (fixed 500 characters: −0.127; sentences up to 1,000 characters: −0.103), and so did sub-segment time windows (20 s: −0.043). Keep the transcript rule.
- Split summaries at headings: synthetic dense meeting MRR@10 rose from 0.701 to 0.812 at about 5.3 more vectors per meeting, with a small cost to transcript recall in the real index (−2.0 points). Paragraph-level passages fill 38% of the top 10 in the real index.
- Equal-weight RRF ranked below dense retrieval with every chunking, which matches the October comparison. With the app's tokenizer and fusion it is −0.113 meeting MRR@10 on the current layout.
- No keyword weight from 0.1 to 1 beat dense-only, and summary-only keyword search was worse (−0.083 at w = 0.3, −0.208 at w = 1). A dense-first tie-break (margin 0.005–0.01) gave +0.012 to +0.016, the only gain. No query type showed a keyword benefit; identifier and name queries are too rare in the set to judge.
- Recommendation: turn fusion off by default and keep the index. Rank dense-only or use the tie-break. Offer one **Keyword Matching** switch using a weight of about 0.2–0.3. Keep k, the limit and pruning internal.

## Technical debt

None. The experiment adds no app code.

## Notes

- Private inputs, the embedding cache and per-query results are under ignored `tmp/passage-length-2026-12-06/`; committed files contain aggregate numbers and synthetic text only.
- Validation: `test_chunking.py` (9 tests) passes; the app rule reproduces the expected splits on synthetic segments. On synthetic text, the probe's protected identifiers stay single FTS5 tokens.
- The person + topic benchmark set (search-quality plan) is needed before deciding keyword behavior for name and identifier queries.
