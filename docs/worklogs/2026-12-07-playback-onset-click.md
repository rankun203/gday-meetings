---
title: Loud beep at the start of playback
date: 2026-12-07
status: verified
scope: swift-playback
related:
  - docs/worklogs/2026-09-25-swift-opus-streaming.md
  - docs/worklogs/2026-10-24-playback-and-speaker-panel.md
---

## Problem

Starting playback often began with a short, loud beep. It happened from the start of a meeting and from citations or transcript rows that start mid-file, such as 02:32.

## User Intention

Find out whether the beep is a decode artifact and reduce it so starting playback is never startling. Keep playback position accuracy, multi-track mixing, speed changes, and the existing player UI.

## Investigation

Hypotheses tested: (a) missing Opus pre-roll after seeking, (b) an abrupt non-zero first sample, (c) stale buffers or a format mismatch in the first buffer, (d) misaligned tracks.

All measurements use synthetic audio encoded with the app's own `SpeechOpusWriter` (speech settings, DTX, 32 kbps). No library audio was read and nothing was played aloud.

- **(a) confirmed for hybrid-mode content.** A 10–20 s harmonic chirp whose high harmonics alias above 8 kHz encodes as hybrid (SILK + CELT) packets with DTX pauses. After `op_pcm_seek` on a freshly opened file, as `StreamingPlayback.prepare` opens it, 21 of 190 seek positions began with a tonal burst: first-100 ms peaks near 1.0 (worst 1.03) where a continuous decode of the same span peaks at 0.03–0.09, a 12–30× jump. The burst lasts about 80 ms; its energy sits below 8 kHz, peaking around 1 kHz and 3.3 kHz, which matches a loud beep. A standalone C probe linked against the same static libopusfile/libopus reproduced it, so the Swift bridge is not the cause. libopusfile already seeks 80 ms early and discards that audio (the RFC 7845 minimum), and the decoder state is reset correctly; 80 ms is simply not enough for these packets to converge. Extra pre-roll before the target fixed it: 20 ms → 14 bad positions, 60 ms → 10, 100 ms → 1, 150 ms or more → 0. A band-limited speech-like signal (harmonics below 1.5 kHz) showed no burst, so the artifact depends on content: it needs high-band energy such as sibilants, noise, or system audio.
- **(b) contributes a smaller click.** The offline graph render after a seek started at the signal's current value (for example 0.007–0.023 in the first 5 ms) with no ramp, and Pause cut the waveform mid-cycle.
- **(c) and (d) ruled out.** The graph's first buffer after a seek matched the continuous decode exactly at 1× (time-pitch history is already cleared on seek, and an existing test covers that). Tracks share one cursor; the two-track offline render was aligned.
- A separate artifact remains outside this fix: on the chirp stream, the continuous decode itself bursts once (≈1.0 at 12.08 s) when speech resumes after a DTX pause. ffmpeg's independent decoder shows a similar burst (≈1.6 at 13.45 s), so the encoded stream contains it. See Technical debt.

## Implemented solution

- `OpusFileDecoder.seek` (`Sources/GdayMeetings/Core/StreamingAudioReader.swift`) seeks 200 ms (`extraPreroll`, 9,600 frames) before the target and decodes and discards up to the exact target frame. Near the start of a file it seeks to 0 so libopusfile applies pre-skip. All callers benefit: playback, waveform sampling, and voice-example extraction.
- The playback ring (`Sources/OpusFileBridge/OpusFileBridge.c`) applies a 20 ms (960-frame) linear gain ramp in the render callback. `gday_playback_fade` sets the target level from any thread. When fully faded out, rendering emits silence and stops consuming, so the cursor rests at the last faded frame and Resume continues from there. `gday_playback_silence` and `gday_playback_reset` drop to zero while rendering is quiescent, so the next start fades in.
- `StreamingPlayback` fades in on every Play (start, seek-and-resume, resume). Pause fades out, then pauses the engine after the fade plus 120 ms. That allowance covers audio time-pitch has already pulled ahead of its output (about 75 ms in offline renders) and one output I/O cycle. A later Play, seek, or close cancels the deferred pause. Immediate stops (end of audio, failures, device changes) pause at once, clear time-pitch history, and silence the ring so the next Play fades in. Without the time-pitch reset, an offline render showed Resume replaying about 3,600 unfaded frames that time-pitch had buffered before the pause.
- `docs/AUDIO_DESIGN.md` records both contracts.

## Reasoning

- The burst happens inside the codec at seek time, so the decoder is the layer to fix. A fade-in alone would only attenuate the first 20 ms of an 80 ms burst. Applying the pre-roll in `OpusFileDecoder` also stops waveform buckets from showing false spikes.
- 200 ms gives margin over the 150 ms that cleared every synthetic position. Measured cost: 0.09 → 0.27 ms per seek (C probe, Apple silicon). Playback seeks pay this once. Waveform sampling pays it per bucket, about 0.2 s extra for 1,200 buckets on a utility-priority task whose result is cached.
- The ramp lives in the C render callback because it is sample-accurate there and works the same for single-track and mixed playback. Engine mixer volume changes are block-quantized. Stopping consumption once silent keeps the position exact without re-seeking on Resume.
- Seeks during playback still stop the engine immediately and then fade in. Fading out first would delay transcript-click playback, which the 2026-10-24 work made immediate.

## Technical debt

- A burst can still occur once mid-stream, when hybrid speech resumes after DTX silence in the continuous decode. This is encoder-side state, not seek handling, and only the pathological chirp produced it. Accepted because it does not affect starting playback. Remediation, if seen in real recordings: measure the encoder's DTX and packet-loss settings, for example `OPUS_SET_PACKET_LOSS_PERC` or more frequent independent frames, on synthetic hybrid content.
- Waveform sampling pays the extra pre-roll per bucket. Accepted for correct peaks; revisit only if waveform generation time becomes noticeable.

## Notes

Measured before and after, first 100 ms after a seek on a freshly opened decoder, using the synthetic hybrid stress file (signal peak 0.1):

| Measurement | Before | After |
| --- | --- | --- |
| C probe, 190 positions over 19 s | 21 bursts; worst peak 1.03 (continuous decode 0.03–0.09) | 0 bursts with 150 ms or more of extra pre-roll |
| App decoder test, 94 positions over 9.3 s | 6 bursts; worst peak 1.006 | worst peak 0.093; excess over continuous decode 0.0001; max sample difference 0.001 |
| Seek cost (C probe) | 0.09 ms | 0.27 ms |

- New `PlaybackOnsetTests`, all synthetic:
  - The decoder onset after a seek matches the continuous decode in level and frame position (`position == target`).
  - The graph fades in after a seek to 02:32.08. The first 100 ms media boundary lands exactly 960 frames into the output, which confirms position accuracy.
  - Resume after Pause fades in from silence on a two-track mix.
  - The ring fades out, holds the cursor with no underrun, and resumes from the held frame.
- `bash scripts/test-macos.sh` with the PlaybackOnset, StreamingPlayback, OpusPlayback, MeetingPlayback, AudioWaveform, SpeechOpus, LocalVoiceExample, and AppleTranscriptionAudio filters: 49 tests in 8 suites passed. The existing ring-mixing test needed no change: a new ring starts at full level, and `StreamingPlayback` silences it before the first Play.
- `make lint-macos` reports no issues in the changed files. It currently fails on Smart Search files that another agent is editing at the same time.
- `make build-macos` (release) passed: macOS 26 minimum, SDK 27, packaging and signing OK. The only warnings are the existing Command Line Tools linker search-path warnings for `Developer/usr/lib` and `Developer/Library/Frameworks`. No new warnings.
- Limits: no audible or hardware-output check. The offline render cannot exercise the real-device fade-out delay or a Bluetooth route. Real recordings were not used, so the share of real meetings affected by hybrid-mode bursts is unmeasured. The probe sources and synthetic files are in ignored `tmp/playback-onset/`.

## Time spent

| Phase | Time |
| --- | --- |
| Planning: worklogs, playback pipeline, libopusfile seek source | 10 min |
| Investigation: Swift probe tests (about 6 runs, mostly waiting on shared builds), C probes for fresh and warm seeks, pre-roll sweep, spectrum, ffmpeg cross-check, seek cost | 25 min |
| Coding: pre-roll, ring fade, transport wiring, tests, docs | 15 min |
| Reviewing: three test-suite runs and fixes (ring default, time-pitch history, step settling), lint, release build (about 5 min) | 20 min |
