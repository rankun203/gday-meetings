---
title: Passage length for semantic search, results
date: 2026-12-06
status: evaluated-with-limits
scope: experiment-results
---

# Passage length for semantic search

## Findings

1. **Transcript windows are already short, and neither shorter nor longer windows did better.** The app's rule (whole segments, split at a span over 30 s, a gap over 5 s or more than 1,000 characters) gives a mean of 191 characters (73 tokens, median 142 characters), because the 30 s limit almost always applies first. With Granite 97M, these windows had the best meeting-level ranking of 16 chunkings: hit@1 71.6%, MRR@10 0.767.
2. **Longer passages lowered meeting ranking.** Sentence-packed passages up to 500 or 1,000 characters lowered meeting MRR@10 by 0.075 and 0.103. Fixed 500- and 1,000-character windows lowered it by 0.127 and 0.148. The 95% scenario-bootstrap intervals exclude zero for all of these except sentence packing at 500 characters, whose interval reaches +0.001. Passage-level recall@10 did not change significantly for any chunking.
3. **Splitting below the speech segment also lowered ranking.** Time windows of 20 s and 10 s split long segments and lowered meeting MRR@10 by 0.043 and 0.063, while using 1.6× and 2.8× as many vectors. A 250-character cap on the app rule changed little (−0.017, interval includes zero) and added 24% more vectors.
4. **Overlap helps only naive fixed windows.** A 50% overlap raised fixed 250-character windows from 0.670 to 0.730, close to the app rule, at twice the vectors. Carrying 25% of the text into the next sentence-packed passage did not help.
5. **Fusion with BM25 ranked worse than dense retrieval with every chunking.** With the app windows and the approximate BM25 of the chunking matrix, equal-weight reciprocal rank fusion (k = 60) lowered meeting MRR@10 from 0.767 to 0.638, a difference of −0.129 [−0.188, −0.073]. BM25 alone reached 0.524, and the October comparison found the same order. The app's own lexical path gives the same result: see finding 7.
6. **Split summaries at headings.** On the synthetic summary set, one vector per heading section raised dense meeting MRR@10 from 0.701 to 0.812 and shortened the first matching passage from 816 to 164 characters. One vector per paragraph or list item scored highest on the synthetic set (0.903). On the real index, though, those passages filled 38% of the dense top 10 and lowered transcript recall@10 by 4.9 points. Heading sections filled 15% and cost 2.0 points. Heading sections need 11.0 vectors per meeting, 5.3 more than the whole summary, which already needs 5.7 because the app halves it to fit 512 tokens.
7. **Keyword search did not help at any weight, and turning it down only limits the loss.** These runs used the app's real `SearchTermTokenizer` (version 4) and an FTS5 lookup and fusion shaped like `SemanticTermIndex` and `SemanticSearchIndex+Search.swift`. With the current index (transcript, title, notes and whole summary), dense-only meeting MRR@10 is 0.776. Equal-weight fusion gives 0.663 (−0.113 [−0.171, −0.061]). Lexical weights of 0.1, 0.2 and 0.3 give 0.764, 0.749 and 0.746, all below dense-only. Low weights raise transcript recall@10 by 1–3 points (intervals touch zero) but never improve meeting ranking.
8. **Keyword search over summaries only made results worse.** Summary-only BM25 pushes summary passages to the top: at weight 1 they fill 88% of the top 10, and meeting MRR@10 falls by 0.208. At weight 0.3 it still falls by 0.083. Cleaned summary text does not make keyword matches better evidence for these queries.
9. **A dense-first tie-break is the only keyword use that helped.** When a keyword match can only overturn cosine gaps below 0.005–0.01, meeting MRR@10 rises by 0.012 [+0.002, +0.027] with whole summaries and by 0.016 [+0.004, +0.032] with heading sections. Summary crowding does not increase. The gain is small, and it is the only variant whose interval excludes zero.
10. **No query type showed a clear keyword benefit.** For acronyms (34 queries), numbers (10), Chinese (51) and Chinese queries with Latin terms (18), fusion ranked below dense-only. Only 3 queries contain protected identifiers (C++-style, versions, addresses), and none contain quotation marks. That is too few to judge, and gating fusion on them changed almost nothing. The set has no person-name queries.

**Recommendation.**

- **Chunking.** Keep the transcript rule. Split notes and summaries at headings, keeping the existing 512-token halving for long sections.
- **Keyword search.** Turn off RRF fusion by default and keep the keyword index. Either rank dense-only, or use keyword matches only to break near-ties (margin 0.005 in cosine), which was slightly better. Do not limit keyword search to summaries.
- **Settings.** Expose one switch, **Keyword Matching**. When it is on, use fusion with a weight of about 0.2–0.3, for people who search exact codes, names or numbers. Keep k = 60, the 200-match limit and common-term pruning internal: none had an effect worth a setting here. Measure person-name and identifier queries before making fusion a default for them.

**Confidence.** The transcript conclusion is moderate: 102 queries from 27 meetings. Meeting-level differences against fixed and long windows are well outside the intervals; differences among the short, segment-aligned rules are not. The summary conclusion is low to moderate: the synthetic set is small and written by the experimenter, and the real queries target transcript facts rather than summary content. The keyword conclusion is moderate for topic queries in English and Chinese, and untested for person-name and identifier queries.

## References

- [Chen et al., *Dense X Retrieval: What Retrieval Granularity Should We Use?*](https://arxiv.org/abs/2312.06648) Finer retrieval units (propositions) improved dense retrieval over whole passages, especially for less-trained retrievers. This motivated testing units shorter than the current window.
- [Smith and Troynikov, *Evaluating Chunking Strategies for Retrieval*](https://research.trychroma.com/evaluating-chunking) (Chroma, 2024). Chunk size and overlap change recall and token efficiency, and the best size depends on the corpus and model. This motivated reporting index size beside accuracy.
- [Qu, Tu and Bao, *Is Semantic Chunking Worth the Computational Cost?*](https://arxiv.org/abs/2410.13070) Boundary-aware chunking gave inconsistent gains over fixed-size chunks. This experiment compares segment, sentence and fixed boundaries for the same reason.
- [Günther et al., *Late Chunking*](https://arxiv.org/abs/2409.04701). Short chunks lose surrounding context, which long-context encoders can restore. Granite 97M has a 512-token window, so this experiment uses overlap as the only context-restoring ablation.
- [Cormack, Clarke and Buettcher, *Reciprocal Rank Fusion*](https://plg.uwaterloo.ca/~gvcormac/cormacksigir09-rrf.pdf). This is the fusion rule the app uses.
- [Audio retrieval comparison](../audio-retrieval/RESULTS.md). This is the source of the labelled October set, and it found the same dense-over-fusion order.

## Experiment setup

### Data

- **Transcripts.** These are the 49 meetings of the frozen October set (`tmp/audio-retrieval-expanded-2026-10-06/`): 102 queries (51 English, 51 Chinese) from 27 of the meetings. The transcripts are complete: 40 meeting transcripts exactly as the app reads them, plus 22 Apple-recognized excerpts whose labels refer to the excerpt text. That totals 62 timed streams and 754,878 characters. One excerpt's recognizer output is no longer available, so its five 20 s October windows serve as its segments. Since October, two meetings' transcripts have changed in 15 of 1,515 windows, which affects two labelled windows.
- **Labels.** Each query's original positive window is a time span, 106 spans in all. The graded labels are the 1,794 October pool judgments with grade 1–3 (0 unrelated, 3 direct match). Every relevance label refers to transcript text.
- **Summaries.** All 49 meetings have a generated summary (mean 5,870 characters, about 10 headings), so the real-data test measures meeting-level effects. Notes are almost empty. The real queries ask about transcript details, so a separate synthetic set measures summary passages directly. It has 16 invented meetings in four project families, two English and two Chinese, with 48 queries. Each query paraphrases one evidence sentence. Synthetic summaries average 787 characters, shorter than real ones.

### Chunkings

Character counts are Unicode characters, matching Swift `String.count` for this text. Every passage longer than 512 Granite tokens is halved by characters until it fits, as in `SemanticEmbedding.passageParts`. Each part is a separate vector.

| Name | Definition |
| --- | --- |
| `app` | Current rule, whole segments: a new window when the span would exceed 30 s, the gap exceeds 5 s or the window would pass 1,000 characters |
| `app-cap500`, `app-cap250` | The same rule with a 500- or 250-character cap; a single longer segment stays whole |
| `sent-N` | Sentence units (terminal punctuation or segment end), each split to at most N characters, packed up to N characters, new passage after a 5 s gap, no time limit |
| `sent-N-ov` | `sent-N`, where each passage repeats trailing sentences up to 25% of N from the previous one |
| `fixed-N` | Consecutive N-character windows over the whole stream, ignoring segments, sentences and gaps; Latin text ends at a space when one is near |
| `fixed-N-ov50` | `fixed-N` with a stride of N/2 |
| `time-T` | Sentence units, split by duration when longer than T, packed up to a T-second span with the 5 s gap rule |
| Summary `whole` | Current rule: one passage for the whole summary, then 512-token halving |
| Summary `sections` | One passage per heading and the blocks under it |
| Summary `packed-N` | Blocks packed up to N characters without crossing a heading |
| Summary `blocks` | One passage per paragraph or list item, with a heading attached to its first block |

Chinese recognizer output often has no punctuation, so sentence units fall back to segments, and long segments are split by length.

### Retrieval

- **Dense.** [Granite Embedding 97M Multilingual R2](https://huggingface.co/ibm-granite/granite-embedding-97m-multilingual-r2) at revision `835ad14`, the checkpoint that the app converts to Core ML (`LocalModelRegistry+Semantic.swift`). It uses CLS pooling and L2 normalization, with no query or passage prefix, matching `formatQuery` and `formatPassage`. The run used PyTorch FP32 on MPS (torch 2.15.0, transformers 5.26.0). Ranking is exhaustive cosine similarity, without the HNSW approximation or the speaker bonus.
- **BM25.** k1 1.2 and b 0.75, the FTS5 defaults. Tokens are lowercased Latin words and numbers, plus Han characters and adjacent Han pairs. The app also adds `NLTokenizer` words and protected identifiers. Query terms present in more than half of the passages and in over 1,000 passages are dropped unless that empties the query, as in the app.
- **Hybrid.** Equal-weight reciprocal rank fusion, k = 60, of the dense top 1,000 and the BM25 top 200; ties keep the dense order.
- **The app's lexical path (keyword weighting results only).** `termprobe/main.swift` compiles the app's `SearchTermTokenizer.swift` into a command-line tool. The tokenizer is vendored unchanged from revision `e11ae9c` as `termprobe/SearchTermTokenizer.swift`, because the app has since removed keyword search. The tool produces every passage's and query's terms. An in-memory FTS5 table (`unicode61 remove_diacritics 0`, SQLite 3.53.4) stores the space-joined passage terms. Queries use an OR of quoted terms ordered by `bm25()` with a limit of 200. Pruning follows the app: terms with no vocabulary row are dropped, terms in over 1,000 windows and over half the windows are left out, and a query never loses its last term. The retry for tag exclusions does not apply because nothing is excluded. Fusion follows the app: candidates are the dense top 1,000 plus lexical matches, every candidate gets a dense rank, and score = 1/(60 + dense rank) + w/(60 + lexical rank). Validation on synthetic text: protected identifiers (`c++`, `.net`, versions, email addresses) stay single FTS5 tokens, and dotted versions split into numbers as the app expects.

### Relevance mapping and metrics

- **Passage relevance.** A passage covers a labelled span when at least half of the shorter of the two lies inside the other, using a 0.5 s floor. A span counts once, at its first covering rank, so several small passages from one span earn no extra credit. For the synthetic set, a passage is relevant when it contains at least half of the evidence sentence.
- **Meeting level.** Meetings are ranked by their first passage. The relevant meeting is the one that holds the positive span. Hit@1, recall@5 and MRR@10 are reported.
- **Passage level.** Hit@1, recall@10 and MRR@10 use the original positive spans. Graded nDCG@10 uses gain 2^grade − 1 over judged spans; unjudged spans count as 0, so it is pooled nDCG, not exhaustive.
- **Intervals.** Paired differences against the baseline use a 95% bootstrap with 2,000 resamples of query meetings.
- **Index cost.** Vectors are the number of embeddings after 512-token halving. The app embeds passages with a fixed 512-token Core ML function (`inputTokens` always pads passages to 512), so indexing time grows with the number of vectors rather than their length. The estimate uses the warm `passage512` median of 10.1 ms from [search index scale](../search-index-scale/RESULTS.md), and storage counts 1,920 bytes per vector (FP32 and INT8 copies).

## Results

### Transcript chunking

| Chunking | Vectors | Mean chars (tokens) | Est. app index time | Dense meeting hit@1 | Dense meeting MRR@10 | Dense passage hit@1 | Dense passage R@10 | Dense graded nDCG@10 | BM25 meeting MRR@10 | Hybrid meeting MRR@10 | Hybrid passage R@10 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| app | 3,932 | 191 (73) | 40 s | 71.6% | **0.767** | 48.0% | 70.6% | 0.444 | 0.524 | 0.638 | 66.7% |
| app-cap500 | 3,972 | 189 (73) | 40 s | 71.6% | 0.765 | 48.0% | 70.6% | 0.445 | 0.523 | 0.645 | 66.7% |
| app-cap250 | 4,892 | 153 (59) | 49 s | 68.6% | 0.750 | 47.1% | 70.6% | 0.432 | 0.514 | 0.626 | 65.7% |
| sent-1000 | 1,411 | 534 (203) | 14 s | 60.8% | 0.664 | 41.2% | 67.6% | 0.476 | 0.518 | 0.618 | 65.7% |
| sent-500 | 2,049 | 367 (140) | 21 s | 63.7% | 0.692 | 47.1% | 72.5% | 0.477 | 0.523 | 0.628 | 66.7% |
| sent-250 | 4,021 | 187 (72) | 41 s | 64.7% | 0.709 | 47.1% | 69.6% | 0.443 | 0.539 | 0.623 | 61.8% |
| sent-500-ov | 2,249 | 382 (144) | 23 s | 61.8% | 0.684 | 40.2% | 66.7% | 0.449 | 0.530 | 0.620 | 63.7% |
| sent-250-ov | 4,275 | 191 (73) | 43 s | 63.7% | 0.696 | 49.0% | 69.1% | 0.442 | 0.526 | 0.614 | 66.7% |
| fixed-1000 | 1,056 | 714 (271) | 11 s | 51.0% | 0.619 | 36.3% | 63.2% | 0.473 | 0.501 | 0.596 | 65.2% |
| fixed-500 | 1,552 | 486 (185) | 16 s | 53.9% | 0.640 | 31.4% | 67.6% | 0.457 | 0.502 | 0.588 | 64.7% |
| fixed-250 | 3,081 | 244 (94) | 31 s | 59.8% | 0.670 | 35.3% | 63.2% | 0.376 | 0.532 | 0.602 | 66.7% |
| fixed-500-ov50 | 2,996 | 493 (187) | 30 s | 62.7% | 0.688 | 45.1% | 72.5% | 0.488 | 0.509 | 0.621 | 66.7% |
| fixed-250-ov50 | 6,015 | 247 (95) | 61 s | 67.6% | 0.730 | 48.0% | 71.1% | 0.455 | 0.533 | 0.650 | 68.6% |
| time-30 | 3,909 | 192 (74) | 39 s | 69.6% | 0.749 | 47.1% | 68.6% | 0.436 | 0.515 | 0.632 | 66.7% |
| time-20 | 6,110 | 123 (48) | 62 s | 65.7% | 0.724 | 40.2% | 66.7% | 0.396 | 0.511 | 0.618 | 60.3% |
| time-10 | 10,963 | 68 (28) | 111 s | 60.8% | 0.704 | 40.2% | 69.6% | 0.398 | 0.513 | 0.661 | 65.7% |

Index times are for this corpus of 62 streams (754,878 characters).

### Paired differences against the app rule (dense)

Mean difference [95% scenario bootstrap].

| Chunking | Meeting hit@1 | Meeting MRR@10 | Passage R@10 | Passage MRR@10 | Graded nDCG@10 |
| --- | ---: | ---: | ---: | ---: | ---: |
| app-cap500 | +0.000 [+0.000, +0.000] | −0.002 [−0.005, +0.000] | +0.000 [−0.027, +0.028] | −0.001 [−0.005, +0.002] | +0.001 [−0.003, +0.006] |
| app-cap250 | −0.029 [−0.081, +0.020] | −0.017 [−0.049, +0.016] | +0.000 [−0.054, +0.074] | −0.010 [−0.077, +0.058] | −0.012 [−0.045, +0.036] |
| sent-1000 | −0.108 [−0.211, −0.009] | −0.103 [−0.188, −0.020] | −0.029 [−0.136, +0.101] | −0.052 [−0.162, +0.063] | +0.032 [−0.034, +0.101] |
| sent-500 | −0.078 [−0.157, +0.000] | −0.075 [−0.148, +0.001] | +0.020 [−0.098, +0.161] | −0.000 [−0.093, +0.090] | +0.033 [−0.028, +0.096] |
| sent-250 | −0.069 [−0.138, +0.000] | −0.058 [−0.122, +0.007] | −0.010 [−0.116, +0.115] | +0.001 [−0.086, +0.101] | −0.001 [−0.052, +0.063] |
| sent-500-ov | −0.098 [−0.198, −0.010] | −0.083 [−0.162, −0.012] | −0.039 [−0.146, +0.073] | −0.056 [−0.166, +0.047] | +0.005 [−0.054, +0.067] |
| sent-250-ov | −0.078 [−0.149, −0.011] | −0.072 [−0.132, −0.015] | −0.015 [−0.109, +0.097] | +0.016 [−0.073, +0.120] | −0.002 [−0.050, +0.059] |
| fixed-1000 | −0.206 [−0.294, −0.121] | −0.148 [−0.220, −0.079] | −0.074 [−0.189, +0.067] | −0.098 [−0.208, +0.010] | +0.029 [−0.038, +0.097] |
| fixed-500 | −0.176 [−0.258, −0.106] | −0.127 [−0.192, −0.069] | −0.029 [−0.152, +0.110] | −0.105 [−0.207, −0.004] | +0.013 [−0.048, +0.074] |
| fixed-250 | −0.118 [−0.196, −0.054] | −0.097 [−0.162, −0.042] | −0.074 [−0.185, +0.056] | −0.095 [−0.200, +0.009] | −0.068 [−0.123, −0.008] |
| fixed-500-ov50 | −0.088 [−0.167, −0.010] | −0.079 [−0.150, −0.010] | +0.020 [−0.108, +0.162] | −0.010 [−0.125, +0.110] | +0.044 [−0.025, +0.115] |
| fixed-250-ov50 | −0.039 [−0.102, +0.032] | −0.037 [−0.098, +0.024] | +0.005 [−0.102, +0.128] | +0.013 [−0.085, +0.119] | +0.011 [−0.045, +0.077] |
| time-30 | −0.020 [−0.050, +0.000] | −0.018 [−0.056, +0.004] | −0.020 [−0.065, +0.000] | −0.009 [−0.027, +0.003] | −0.008 [−0.021, −0.001] |
| time-20 | −0.059 [−0.120, −0.009] | −0.043 [−0.086, −0.004] | −0.039 [−0.126, +0.068] | −0.066 [−0.160, +0.027] | −0.048 [−0.092, +0.005] |
| time-10 | −0.108 [−0.198, −0.027] | −0.063 [−0.121, +0.000] | −0.010 [−0.109, +0.103] | −0.048 [−0.144, +0.056] | −0.047 [−0.101, +0.020] |

With the app windows, hybrid minus dense is −0.129 [−0.188, −0.073] for meeting MRR@10, −0.039 [−0.110, +0.030] for passage recall@10 and −0.042 [−0.082, −0.003] for graded nDCG@10.

### Ablations

- **Size, with boundaries held fixed.** For sentence packing, meeting MRR@10 falls from 0.709 to 0.692 to 0.664 as the cap grows from 250 to 500 to 1,000 characters. For fixed windows it falls from 0.670 to 0.640 to 0.619. Graded nDCG@10 rises slightly with size (0.443 to 0.476 for sentences), but the intervals include zero. Large passages cover more judged spans per result, which favors them under this metric without making the top result more precise.
- **Boundary type, at about 190 characters.** Segment-aligned windows (`app`, 0.767) outrank sentence packing (`sent-250`, 0.709) and fixed windows (`fixed-250`, 0.670). In this set, recognized speech segments made better passage boundaries than punctuation, which Chinese recognition often omits, or character counts.
- **Overlap.** It recovers what fixed boundaries lose (+0.060 for 250 characters, +0.048 for 500 characters) but does not exceed segment boundaries. For sentence packing it changed nothing or made results worse.
- **Time limit.** Removing the 1,000-character cap (`time-30`) has almost no effect; tighter time limits (20 s, 10 s) reduce ranking and raise index cost.
- **Label alignment.** The October positives were drawn from earlier windows, and the app rule reproduces 32 of the 106 exactly. On those 32 queries, the seven chunkings checked (`app`, `time-30`, `sent-250`, `sent-500`, `fixed-250-ov50`, `fixed-500`, `time-10`) score about the same (meeting MRR@10 0.80–0.91). The app rule's lead comes from the other 70 queries (0.712 against 0.566–0.685), so exact label alignment does not explain it.

### Real summaries in the full index (meeting-level effect)

Each index holds the app transcript windows plus the title, notes and summary passages; the baseline is `app+whole`, the current app layout. Summary passages get no credit at passage level even when they state the fact, so the passage columns measure how much they push transcript evidence down.

| Index | Vectors | Summary vectors | Dense meeting hit@1 | Dense meeting MRR@10 | Hybrid meeting MRR@10 | Dense passage R@10 | Title, notes and summary share of dense top 10 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Transcript only | 3,932 | 0 | 71.6% | 0.767 | 0.638 | 70.6% | 0% |
| + whole summary (current) | 4,265 | 280 | 72.5% | 0.776 | 0.645 | 69.6% | 10.5% |
| + heading sections | 4,525 | 540 | 73.5% | 0.779 | 0.652 | 67.6% | 15.4% |
| + packed 500 | 4,874 | 889 | 72.5% | 0.775 | 0.647 | 67.6% | 22.0% |
| + packed 250 | 5,588 | 1,603 | 73.5% | 0.778 | 0.665 | 66.7% | 29.8% |
| + paragraphs and list items | 6,795 | 2,810 | 73.5% | 0.776 | 0.658 | 64.7% | 37.7% |

Differences against the whole summary are within ±0.003 for meeting MRR@10, and every interval includes zero. Passage recall@10 falls by 2.0 points for sections ([−4.7, 0.0]) and by 4.9 points for paragraphs ([−10.1, −1.0]). The same pattern holds with `fixed-250-ov50` transcripts (meeting MRR@10 0.730 to 0.757 across summary chunkings).

### Synthetic summaries (passage-level effect)

There are 16 summaries plus 16 title passages. Chars in first hit is the mean length of the first relevant passage, which approximates how much text a person reads to find the answer.

| Summary chunking | Summary vectors | Mean chars | Method | Meeting hit@1 | Meeting MRR@10 | Passage hit@1 | Passage hit@5 | Passage MRR@10 | Chars in first hit |
| --- | ---: | ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| whole | 16 | 787 | dense | 56.2% | 0.701 | 52.1% | 83.3% | 0.641 | 816 |
| whole | 16 | 787 | BM25 | 85.4% | 0.911 | 85.4% | 100% | 0.911 | 787 |
| whole | 16 | 787 | hybrid | 68.8% | 0.825 | 66.7% | 100% | 0.811 | 787 |
| sections | 80 | 157 | dense | 68.8% | 0.812 | 47.9% | 81.2% | 0.633 | 164 |
| sections | 80 | 157 | BM25 | 81.2% | 0.898 | 62.5% | 97.9% | 0.784 | 171 |
| sections | 80 | 157 | hybrid | 83.3% | 0.917 | 58.3% | 100% | 0.756 | 171 |
| packed-250 | 99 | 126 | dense | 68.8% | 0.808 | 50.0% | 83.3% | 0.645 | 143 |
| packed-250 | 99 | 126 | hybrid | 83.3% | 0.917 | 62.5% | 100% | 0.776 | 141 |
| blocks | 160 | 78 | dense | 83.3% | 0.903 | 62.5% | 89.6% | 0.739 | 90 |
| blocks | 160 | 78 | BM25 | 87.5% | 0.934 | 66.7% | 97.9% | 0.799 | 99 |
| blocks | 160 | 78 | hybrid | 91.7% | 0.955 | 70.8% | 95.8% | 0.816 | 99 |

`packed-500` equals `sections` here, because every synthetic section is shorter than 500 characters. Synthetic queries paraphrase their evidence and share its distinctive words, so BM25 does unusually well; the real transcript queries show the opposite.

### Keyword weighting and coverage (app lexical path)

Variants:

- **RRF w** is the app's fusion with lexical weight w; dense weight is 1.
- **Summary-only BM25** fuses a keyword ranking over title, notes and summary passages only.
- **Gated** fuses (w = 1) only when the query has a protected identifier or quotation marks; 3 of 102 queries qualify.
- **Tie-break, margin m** ranks by cosine plus m × (1 − lexical rank / 200) for keyword matches, so a keyword match can only overturn cosine gaps smaller than m.

Crowding is the share of the top 10 taken by title, notes and summary passages. Differences are against dense-only, with a 95% bootstrap over query meetings.

#### Current layout: transcript, title, notes and whole summary (4,265 vectors)

| Method | Meeting hit@1 | Meeting R@5 | Meeting R@10 | Meeting MRR@10 | Meeting nDCG@10 | Passage R@10 | Graded nDCG@10 | Crowding | Δ meeting MRR@10 | Δ passage R@10 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Dense only | 72.5% | 81.4% | 89.2% | 0.776 | 0.803 | 69.6% | 0.423 | 10.5% | — | — |
| BM25 only | 48.0% | 59.8% | 62.7% | 0.528 | 0.552 | 47.1% | 0.249 | 26.3% | −0.248 [−0.318, −0.180] | −0.225 [−0.305, −0.143] |
| RRF w = 0.1 | 70.6% | 84.3% | 90.2% | 0.764 | 0.797 | 70.6% | 0.412 | 11.7% | −0.012 [−0.031, +0.007] | +0.010 [+0.000, +0.032] |
| RRF w = 0.2 | 67.6% | 83.3% | 90.2% | 0.749 | 0.785 | 72.5% | 0.413 | 12.7% | −0.027 [−0.070, +0.010] | +0.029 [+0.000, +0.062] |
| RRF w = 0.3 | 67.6% | 84.3% | 90.2% | 0.746 | 0.784 | 72.5% | 0.407 | 14.2% | −0.029 [−0.077, +0.014] | +0.029 [+0.000, +0.060] |
| RRF w = 0.5 | 65.7% | 81.4% | 88.2% | 0.728 | 0.765 | 71.6% | 0.392 | 17.2% | −0.048 [−0.098, −0.003] | +0.020 [−0.028, +0.064] |
| RRF w = 1 (app today) | 60.8% | 75.5% | 80.4% | 0.663 | 0.696 | 62.7% | 0.351 | 20.6% | −0.113 [−0.171, −0.061] | −0.069 [−0.158, +0.019] |
| Summary-only BM25, w = 0.3 | 57.8% | 81.4% | 89.2% | 0.693 | 0.742 | 66.7% | 0.290 | 22.0% | −0.083 [−0.117, −0.050] | −0.029 [−0.061, +0.000] |
| Summary-only BM25, w = 1 | 46.1% | 73.5% | 83.3% | 0.568 | 0.631 | 23.5% | 0.050 | 88.2% | −0.208 [−0.275, −0.148] | −0.461 [−0.594, −0.333] |
| Gated, w = 1 | 73.5% | 80.4% | 89.2% | 0.777 | 0.804 | 68.6% | 0.421 | 10.9% | +0.001 [+0.000, +0.004] | −0.010 [−0.032, +0.000] |
| Tie-break, margin 0.005 | 74.5% | 84.3% | 90.2% | **0.788** | 0.815 | 70.6% | 0.428 | 11.3% | +0.012 [+0.002, +0.027] | +0.010 [+0.000, +0.032] |
| Tie-break, margin 0.01 | 74.5% | 84.3% | 90.2% | **0.788** | 0.814 | 71.6% | 0.427 | 11.9% | +0.012 [+0.002, +0.026] | +0.020 [+0.000, +0.047] |
| Tie-break, margin 0.02 | 73.5% | 85.3% | 90.2% | 0.782 | 0.810 | 72.5% | 0.428 | 13.3% | +0.006 [−0.004, +0.017] | +0.029 [+0.000, +0.062] |

#### Other layouts, meeting MRR@10 (Δ against dense-only)

| Method | Transcript only (3,932) | Heading sections (4,525) |
| --- | ---: | ---: |
| Dense only | 0.767 | 0.779 |
| BM25 only | 0.521 | 0.537 |
| RRF w = 0.1 | 0.751 (−0.016 [−0.041, +0.010]) | 0.760 (−0.019 [−0.045, +0.008]) |
| RRF w = 0.2 | 0.739 (−0.028 [−0.075, +0.013]) | 0.751 (−0.028 [−0.071, +0.011]) |
| RRF w = 0.3 | 0.740 (−0.027 [−0.077, +0.018]) | 0.748 (−0.031 [−0.080, +0.010]) |
| RRF w = 0.5 | 0.719 (−0.048 [−0.100, −0.003]) | 0.725 (−0.054 [−0.103, −0.013]) |
| RRF w = 1 (app today) | 0.666 (−0.101 [−0.167, −0.043]) | 0.686 (−0.094 [−0.159, −0.037]) |
| Summary-only BM25, w = 0.3 | — | 0.727 (−0.052 [−0.089, −0.019]) |
| Gated, w = 1 | 0.763 (−0.004 [−0.012, +0.000]) | 0.780 (+0.001 [+0.000, +0.004]) |
| Tie-break, margin 0.005 | 0.772 (+0.005 [−0.010, +0.019]) | 0.795 (+0.016 [+0.004, +0.032]) |
| Tie-break, margin 0.01 | 0.771 (+0.004 [−0.011, +0.019]) | 0.790 (+0.011 [+0.002, +0.025]) |

With heading sections, RRF w = 0.5 raises transcript recall@10 by 5.9 points [+1.9, +10.5] while lowering meeting MRR@10. Pruning removed 38 common query terms across the 102 queries.

#### Query types, current layout, meeting MRR@10

Groups overlap and are detected from query text: acronyms (two or more capitals), numbers, Chinese queries containing Latin words, English queries with a capitalized word mid-sentence (proper-noun proxy) and protected identifiers.

| Group | Queries | Dense only | BM25 only | RRF w = 0.2 | RRF w = 1 | Tie-break 0.01 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| All | 102 | 0.776 | 0.528 | 0.749 | 0.663 | 0.788 |
| English | 51 | 0.812 | 0.481 | 0.775 | 0.674 | 0.800 |
| Chinese | 51 | 0.739 | 0.576 | 0.722 | 0.652 | 0.775 |
| Acronym | 34 | 0.868 | 0.502 | 0.833 | 0.716 | 0.868 |
| Chinese with Latin words | 18 | 0.833 | 0.511 | 0.769 | 0.696 | 0.861 |
| Number | 10 | 0.900 | 0.600 | 0.850 | 0.822 | 0.850 |
| Capitalized word (English) | 6 | 0.833 | 0.722 | 0.833 | 0.833 | 0.833 |
| Protected identifier | 3 | 0.667 | 0.370 | 0.667 | 0.704 | 0.667 |

The tie-break's gain comes from Chinese queries (+0.036). Keyword-heavy cases (identifiers, names) are too rare here to judge. On the synthetic summaries, where queries share distinctive words with their evidence, BM25 alone outranked dense retrieval (meeting MRR@10 0.911 against 0.701). Keyword matching helps when the query repeats the source wording, which these topic queries rarely do.

## Limitations

- **Labels are window-level and incomplete.** A short passage inside a labelled window counts as relevant even if the evidence is in another part of that window. Unlabelled relevant passages count as misses. Meeting-level metrics avoid the first problem, so the findings rest on them.
- **The real queries ask about transcript details.** They show that finer summary passages compete with transcript evidence but not whether they answer summary-style questions. The synthetic set covers that, but it has only 16 summaries and 48 queries, written by the experimenter with the evaluation in mind, and its summaries are shorter than real ones.
- **Model execution differs from the app.** The app uses mixed-FP16 Core ML; this run uses FP32 PyTorch, without HNSW, speaker bonus, people filtering or tag exclusions.
- **Lexical scoring.** The chunking matrix uses an approximate BM25 tokenizer, without `NLTokenizer` words or protected identifiers. The keyword weighting results use the app's tokenizer and FTS5, but outside the app: no HNSW, no speaker bonus, no multiple model spaces and no tag exclusions. With this path, equal-weight fusion with app windows gives 0.666, close to the approximation's 0.638.
- **Query mix for keyword search.** The October queries ask about topics. There are no person-name queries, only 3 with protected identifiers, and none with quotation marks, which are where keyword matching is expected to help. The search-quality benchmark's planned person + topic set is needed before changing behavior for those cases.
- **Index time is an estimate.** It multiplies vectors by the warm Core ML prediction time and leaves out tokenization, SQLite writes and graph updates. It assumes the committed code (`e11ae9c`), where every passage pads to 512 tokens. Uncommitted work in the tree at the time of writing sends passages of 128 tokens or fewer to the 128-token function in batches. That would make short passages cheaper: 95.9% of `app` windows fit 128 tokens, compared with 67.1% for `sent-500` and 31.3% for `sent-1000`.
- **Language mix.** A character cap holds far fewer words of Chinese than of English text, and English and Chinese queries are pooled in the main matrix. A token-based cap was not tested.
- **One embedding model.** Results apply to Granite 97M; larger or long-context models may favor longer passages.
