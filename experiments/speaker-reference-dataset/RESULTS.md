---
title: Speaker reference dataset results
date: 2026-10-26
updated: 2026-10-27
status: human-review-ready
scope: reference-quality-resource-cost-and-reproducibility
---

# Speaker reference dataset results

## Findings

Imported outputs contain 18 extraction-worker recordings and 17 VibeVoice recordings, covering 9.24 hours of selected audio. The local reviewer is implemented. This task performed no paid provisioning or inference; cost, resource usage, repeatability, and execution optimizations remain unmeasured here.

The motivating listening feedback found different clustering settings preferable in different meetings, with some configurations merging speakers and others leaving substantial speech unresolved. These observations motivate a common audited reference; they do not establish a quantitative ranking.

## References

[VibeVoice-ASR](https://huggingface.co/microsoft/VibeVoice-ASR) provides speaker-attributed long-form transcription. [pyannote](https://www.pyannote.ai/benchmark) publishes diarization benchmarks for its models. These are complementary proposal sources; neither establishes cross-meeting identities or guarantees correct labels on this library. [Runpod pricing](https://www.runpod.io/pricing) informs provisioning estimates; actual charges must be reconciled per run. Detailed protocol and source links are in [PLAN.md](PLAN.md).

## Experiment setup

The original pilot protocol remains in PLAN.md. Current imported results use 18 selected recordings, including one excerpt. Outputs, audio, review states, and recovery snapshots remain in ignored private storage. The reviewer verifies normalized-output hashes and binds review state to input audio hashes. Seventeen full recordings match the uploaded input hashes; the excerpt uses selection offsets, with its original-file hash retained and its weaker provenance explicitly recorded.

Current proposal sources are VibeVoice-ASR and an extraction worker reporting large-v2 with a WhisperX pipeline. The exact deployed diarization model revision is not established; these outputs are not described as pyannote commercial results. The commercial comparison remains planned.

A verified reference contains explicitly human-audited regions. A provisional reference contains machine-generated labels and unresolved evidence. Report scores against these separately. Exact execution equivalence means equal normalized text, boundaries, and speaker partitions after arbitrary speaker-ID alignment; aggregate score similarity is insufficient.

## Imported-output agreement

Speaker agreement uses an exact duration sweep and a one-to-one mapping of recording-local speaker IDs that maximizes shared duration. Its denominator includes only time where each provider assigns exactly one speaker. Transcript coverage overlap is interval intersection divided by interval union; these intervals are model output, not audited speech activity.

| Measure | Result |
| --- | --- |
| Paired recordings | 17 |
| Speaker agreement | 90.51% |
| Comparable single-speaker duration | 6.09 hours |
| Speaker disagreement | 34.7 minutes |
| VibeVoice unassigned-label duration | 86.4 minutes |
| Transcript coverage overlap | 74.16% |
| Review cases | 1,117 contiguous ranges, up to 30 seconds each |

The initial queue selects 20 cases across recordings, including agreement controls. It prioritizes useful feedback and is not an unbiased accuracy sample. No human labels were added to the production review state during implementation.

## Pilot and optimization matrix

| Run | Meetings / audio hours | Model and runtime revision | Cold / warm time | Peak VRAM / RSS | Total billed cost | Exact equivalence | Audit result |
| --- | --- | --- | --- | --- | --- | --- | --- |
| VibeVoice baseline | Pending | Pending | Not measured | Not measured | Not incurred | Repeatability pending | Pending |
| VibeVoice optimized | Pending | Pending | Not measured | Not measured | Not incurred | Pending | Pending |
| pyannote commercial | Pending | Pending | Not measured | Provider counters may be unavailable | Not incurred | Raw response retained | Pending |

## Reference quality and release status

| Measure | Result |
| --- | --- |
| Imported recordings | 18 |
| Selected audio | 9.24 hours; paired outputs for 17 recordings |
| Verified audio | 0 hours |
| Random agreement audit | Pending |
| Targeted disagreement audit | Pending |
| Cross-meeting identity audit | Pending |
| Frozen split / release manifest | Pending |
| Medium/long-recording validation | Pending |
| Committed paid resources | None |

## Limitations

Teacher agreement is not human verification. A short pilot cannot establish long-context quality, GPU capacity for longer recordings, or cost scaling. Exact repeatability across inference engines and hardware is unproven. Cross-meeting identity links need separate review. Targeted disagreement audits cannot estimate library-wide error without representative sampling. Dataset expansion and candidate ranking must retain these distinctions.

Update this document by replacing pending entries and integrating findings into the relevant sections. Record actual commands and revisions; do not append conflicting progress narratives or describe proposed measurements as completed results.
