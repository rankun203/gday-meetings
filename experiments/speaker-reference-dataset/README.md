---
title: Speaker reference dataset
date: 2026-10-26
updated: 2026-10-27
status: active
scope: reference-dataset-construction
---

# Speaker reference dataset

Build a versioned reference from real meeting audio for evaluating Speaker Diarization, cross-meeting Speaker Association, and learning from corrections. Use VibeVoice-ASR on Runpod and a pyannote commercial model as independent annotation proposals, with targeted human adjudication and a separately audited test set.

Start with two or three complete meetings around ten minutes each. Measure cost and resource use, preserve output equivalence while optimizing execution, then expand in measured stages to full recordings copied from the main library. Dataset quality takes precedence over throughput.

Read [PLAN.md](PLAN.md) for the implementation contract and next-agent handoff. [RESULTS.md](RESULTS.md) records measured outcomes; imported provider outputs are available for human review.

## Source and artifact locations

- Tracked: this directory's documentation, future reproducible scripts, schemas, and synthetic tests.
- Private working root: `tmp/speaker-reference-dataset/` (already ignored by the repository).
- Credentials: load only the required Runpod variable from `apps/client-macos-swift/.env` at runtime. Never print values, copy the file to a worker, or include it in artifacts. The file's existence was checked; its contents were not read for this plan.
- pyannote access: the user will prepare the commercial account/key. Implement its adapter and mocked tests while access is pending.
- Existing reviewer: preserve port 8771, its data, and feedback. This is an independent experiment.

## Running the reviewer

From the repository root:

```sh
UV_CACHE_DIR=tmp/uv-cache uv run --no-project python experiments/speaker-reference-dataset/review_server.py --port 8778
```

Open http://127.0.0.1:8778. Defaults read normalized outputs from `tmp/datasets/speaker-reference-dataset` and audio from `tmp/datasets/meeting-audio-dataset`. Use `--help` for dataset, audio, and state directory overrides. The existing clustering reviewer remains separate.

The sidebar always lists every recording with duration and verified progress. Review Filter affects markers in the selected recording only. **Review Marker** selects a region for provider judgments. Start with **First 20 Cases**, which includes disagreements, missing coverage, and agreement controls across recordings. Click either transcript or its timeline to play. Drag across A, B, or Final to select a range. Source ranges offer Fill Gaps or Replace from that provider. Final ranges can replace speech, mark non-speech or uncertainty, or clear labels. Click a Final tile to assign its speaker without changing text; Delete removes the focused tile. Drag its edges to resize; Escape cancels a drag. Zoom expands all tracks together. The Audio waveform shows amplitude, not a speech detector. One audio player drives both source highlights and the final-label timeline. Keys 1–5 judge speaker labels; Space plays or pauses, N/P and the header buttons jump to speech starts in Final, and arrows seek two seconds.

Double-click a speaker label in either transcript, the timeline, or the editor to name it throughout that recording. F2 works on focused transcript rows, Final tiles, and editor speaker fields. Names are display aliases for stable speaker IDs, survive Save and reload, and support Undo and Reset Name. A name does not merge identities or confirm a source assignment.

Use **Fill from A** or **Fill from B** to fill recording-wide gaps while preserving corrections. The continuous timeline and playback span the selected recording; 30-second cases are navigation and judgment bookmarks. Correct speakers, words, boundaries, overlap, and non-speech; split or merge segments as needed. **Use Playback Time** sets a segment end to the current position. After labeling the meeting, choose **Finish Review**. It checks the entire recording and reveals the first gap, missing speaker or text, unclear segment, or conflicting overlap. A complete meeting is saved, marked with a green sidebar checkmark, and included in benchmark exports. This action also confirms reviewed text after boundary edits; no range selection or separate listening checkbox is required. Editing labels invalidates verification only where those labels changed. Existing case drafts migrate on first edit, with recovery copies retained; Undo restores the prior state. Judging a provider alone does not verify its labels.

Navigation and playback position are stored in the URL. Browser drafts survive reload; **Save** persists edits to disk with revision checks and recovery snapshots. **Export Review** contains verified normalized segments, RTTM speaker intervals, UEM scoring regions, provenance, and separate drafts. Unsaved edits produce an explicitly named browser-draft export. Save first for a benchmark export. Speaker identities remain recording-local; cross-recording identity links need separate auditing.

Tests:

```sh
UV_CACHE_DIR=tmp/uv-cache uv run --no-project python -m unittest discover -s experiments/speaker-reference-dataset -p test_review_server.py
node --test experiments/speaker-reference-dataset/test_review_ui.cjs experiments/speaker-reference-dataset/test_review_ranges.cjs
```

The inference and paid-resource stages in PLAN.md remain a separate implementation task.

Run standalone Python through `uv run --no-project`, with dependencies specified through `--with`; pin the resolved environment in each run receipt for reproduction. Use synthetic fixtures for committed tests.
