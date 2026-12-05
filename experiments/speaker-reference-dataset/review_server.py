#!/usr/bin/env python3
"""Local interval review with immutable provider inputs and revisioned human labels."""
from __future__ import annotations

import argparse
from array import array
import csv
import hashlib
import json
import math
import os
from pathlib import Path
import re
import subprocess
import sys
import threading
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

ROOT = Path(__file__).resolve().parents[2]


def digest(data):
    return hashlib.sha256(data).hexdigest()


def number(value):
    if isinstance(value, bool) or not isinstance(value, (float, int)) or not math.isfinite(value):
        raise ValueError('Times must be finite numbers.')
    return float(value)


def union(intervals):
    merged = []
    for start, end in sorted(intervals):
        if merged and start <= merged[-1][1] + 1e-7:
            merged[-1][1] = max(merged[-1][1], end)
        else:
            merged.append([start, end])
    return merged


def contained(root, name):
    path = (root / name).resolve()
    if not path.is_relative_to(root.resolve()):
        raise ValueError('Input path leaves its data directory.')
    return path


def compare(a, b, duration):
    """Match recording-local labels using maximum single-speaker overlap duration."""
    boundaries = sorted({0.0, duration} | {s[k] for s in a + b for k in ('start', 'end')})
    intervals, weights = [], {}
    for start, end in zip(boundaries, boundaries[1:]):
        aa = {s['speaker'] for s in a if s['start'] < end and s['end'] > start}
        bb = {s['speaker'] for s in b if s['start'] < end and s['end'] > start}
        intervals.append((start, end, aa, bb))
        assigned_a, assigned_b = aa - {None}, bb - {None}
        if len(assigned_a) == len(assigned_b) == 1:
            pair = (next(iter(assigned_b)), next(iter(assigned_a)))
            weights[pair] = weights.get(pair, 0) + end - start
    al = sorted({s['speaker'] for s in a if s['speaker']})
    bl = sorted({s['speaker'] for s in b if s['speaker']})
    if len(al) > 18:
        raise ValueError('Speaker matching exceeds the supported 18-label input limit.')
    dp = {0: (0.0, {})}
    for label in bl:
        nxt = {}
        for mask, (score, mapping) in dp.items():
            for i, target in [(-1, None)] + list(enumerate(al)):
                if i >= 0 and mask & (1 << i):
                    continue
                key = mask if i < 0 else mask | (1 << i)
                value = score + weights.get((label, target), 0)
                if key not in nxt or value > nxt[key][0]:
                    nxt[key] = (value, {**mapping, label: target})
        dp = nxt
    mapping = max(dp.values(), key=lambda x: x[0])[1]
    mapping = {label: target if weights.get((label, target), 0) > 0 else f'B:{label}' for label, target in mapping.items()}
    differences = []
    interval_stats = []
    metrics = dict.fromkeys(('duration_sec', 'segment_union_sec', 'segment_intersection_sec', 'both_single_label_sec', 'speaker_agree_sec', 'speaker_disagree_sec', 'vibevoice_unassigned_sec', 'worker_unassigned_sec', 'multiple_labels_sec'), 0.0)
    metrics['duration_sec'] = duration
    for start, end, aa, bb in intervals:
        span = end - start
        assigned_a, assigned_b = aa - {None}, bb - {None}
        metrics['segment_union_sec'] += span if aa or bb else 0
        metrics['segment_intersection_sec'] += span if aa and bb else 0
        metrics['vibevoice_unassigned_sec'] += span if None in aa else 0
        metrics['worker_unassigned_sec'] += span if None in bb else 0
        metrics['multiple_labels_sec'] += span if len(assigned_a) > 1 or len(assigned_b) > 1 else 0
        if len(assigned_a) == len(assigned_b) == 1:
            metrics['both_single_label_sec'] += span
            agrees = assigned_a == {mapping[x] for x in assigned_b}
            metrics['speaker_agree_sec' if agrees else 'speaker_disagree_sec'] += span
        mapped = {mapping.get(x) if x else None for x in bb}
        interval_stats.append((start, end, {'speaker_disagree_sec': float(len(assigned_a) == len(assigned_b) == 1 and assigned_a != {mapping[x] for x in assigned_b}), 'both_single_label_sec': float(len(assigned_a) == len(assigned_b) == 1), 'coverage_diff_sec': float(bool(aa) != bool(bb)), 'unassigned_sec': float(None in aa | bb)}))
        if aa == mapped and None not in aa:
            continue
        kind = 'speaker_disagreement' if aa and bb else 'segment_coverage_difference'
        if None in aa | bb:
            kind = 'unassigned_speaker'
        if len(aa) > 1 or len(bb) > 1:
            kind = 'overlapping_labels'
        if not aa and not bb:
            kind = 'unlabeled_audio'
        differences.append((start, end, kind))
    return mapping, differences, percentages(metrics), interval_stats


def percentages(metrics):
    metrics['speaker_agreement_pct'] = 100 * metrics['speaker_agree_sec'] / metrics['both_single_label_sec'] if metrics['both_single_label_sec'] else None
    metrics['segment_coverage_iou_pct'] = 100 * metrics['segment_intersection_sec'] / metrics['segment_union_sec'] if metrics['segment_union_sec'] else None
    return metrics


class Dataset:
    def __init__(self, dataset, audio_root):
        self.audio = {}
        self.recordings = {}
        hashes = []
        providers = {}
        manifests = []
        for key, folder in [('a', 'vibevoice'), ('b', 'extraction-worker')]:
            root = dataset / folder
            raw = (root / 'index.private.json').read_bytes()
            hashes.append(raw)
            index = json.loads(raw)
            manifests.append(index['canonical_manifest_sha256'])
            providers[key] = {}
            for record in index['records']:
                rid = record['recording']
                if not re.fullmatch(r'recording-[1-9][0-9]*', rid) or rid in providers[key]:
                    raise ValueError('Recording IDs must be unique recording numbers.')
                raw = contained(root, record['file']).read_bytes()
                if digest(raw) != record['sha256']:
                    raise ValueError(f'{rid}: provider artifact hash differs from its index.')
                hashes.append(raw)
                artifact = json.loads(raw)
                if artifact['recording'] != rid:
                    raise ValueError('Artifact recording differs from its index.')
                providers[key][rid] = (record, artifact)
        if len(set(manifests)) != 1:
            raise ValueError('Provider canonical manifests differ.')
        csv_raw = (audio_root / 'meetings-selected.csv').read_bytes()
        hashes.append(csv_raw)
        rows = list(csv.DictReader(csv_raw.decode().splitlines()))
        by_number = {int(row['No.']): row for row in rows}
        if len(by_number) != len(rows):
            raise ValueError('Selected audio numbers must be unique.')
        for rid in sorted(providers['a'].keys() | providers['b'].keys(), key=lambda x: int(x.split('-')[1])):
            available = [providers[k][rid][0] for k in providers if rid in providers[k]]
            reference = available[0]
            duration = number(reference['duration_s'])
            if duration <= 0:
                raise ValueError('Recording duration must be positive.')
            for record in available:
                for field in ('duration_s', 'selection_start_s', 'selection_end_s'):
                    if abs(number(record[field]) - number(reference[field])) > .00001:
                        raise ValueError(f'{rid}: providers selected different audio intervals.')
                if record.get('canonical_audio_sha256', record['input_sha256']) != reference.get('canonical_audio_sha256', reference['input_sha256']):
                    raise ValueError(f'{rid}: provider canonical input hashes differ.')
            row = by_number.get(int(rid.split('-')[1]))
            if not row:
                raise ValueError(f'{rid}: selected audio row is missing.')
            offset = float(row['start_sec'])
            if any(abs(x - y) > .011 for x, y in [(float(row['excerpt_dur_sec']), duration), (offset, reference['selection_start_s']), (float(row['end_sec']), reference['selection_end_s']), (float(row['end_sec']) - offset, duration)]):
                raise ValueError(f'{rid}: selected audio duration or offset differs from canonical input.')
            audio = contained(audio_root, row['file'])
            if not audio.is_file():
                raise ValueError(f'{rid}: selected audio file is missing.')
            with audio.open('rb') as stream:
                audio_sha256 = hashlib.file_digest(stream, 'sha256').hexdigest()
            hashes.append(audio_sha256.encode())
            audio_validation = 'selection_metadata'
            worker_record = providers['b'].get(rid, ({}, {}))[0]
            if offset == 0 and abs(float(row['end_sec']) - float(row['dur_sec'])) <= .011 and Path(worker_record.get('input_file', '')).suffix == '.opus':
                if audio_sha256 != worker_record['input_sha256']:
                    raise ValueError(f'{rid}: local audio hash differs from the uploaded provider input.')
                audio_validation = 'uploaded_sha256'
            self.audio[rid] = audio
            normalized = {}
            for key in providers:
                segments = []
                for segment in providers[key].get(rid, ({}, {'segments': []}))[1]['segments']:
                    start, end = number(segment['start_time']), number(segment['end_time'])
                    if start < 0 or end <= start:
                        raise ValueError(f'{rid}: provider interval is invalid.')
                    # Provider timestamps can exceed input bounds slightly; retain only audible bounds.
                    if start >= duration:
                        continue
                    if not isinstance(segment.get('text'), str):
                        raise ValueError('Provider segment text must be text.')
                    raw_speaker = segment.get('speaker_id')
                    if raw_speaker is not None and not isinstance(raw_speaker, str):
                        raise ValueError('Speaker labels must be strings or null.')
                    segments.append({'start': start, 'end': min(end, duration), 'text': segment['text'], 'speaker': raw_speaker, 'raw_speaker': raw_speaker})
                normalized[key] = segments
            mapping, differences, metrics, interval_stats = compare(normalized['a'], normalized['b'], duration)
            for segment in normalized['b']:
                segment['speaker'] = mapping.get(segment['raw_speaker'])
            cases = []
            for i in range(math.ceil(duration / 30)):
                start, end = i * 30, min((i + 1) * 30, duration)
                reasons = sorted({kind for x, y, kind in differences if x < end and y > start})
                kind = 'provider_only' if not normalized['a'] or not normalized['b'] else 'disagreement' if reasons else 'agreement'
                case_stats = {key: sum(max(0, min(y, end) - max(x, start)) * values[key] for x, y, values in interval_stats) for key in ('speaker_disagree_sec', 'both_single_label_sec', 'coverage_diff_sec', 'unassigned_sec')}
                reason_duration = {reason: sum(max(0, min(y, end) - max(x, start)) for x, y, kind in differences if kind == reason) for reason in reasons}
                cases.append({**case_stats, 'reason_duration': reason_duration, 'id': f'{rid}:{i}', 'start': start, 'end': end, 'kind': kind, 'reasons': reasons})
            provider_hashes = {key: {field: providers[key][rid][0][field] for field in ('sha256', 'input_sha256', 'canonical_audio_sha256') if field in providers[key][rid][0]} for key in providers if rid in providers[key]}
            self.recordings[rid] = {'provider_hashes': provider_hashes, 'canonical_manifest_sha256': manifests[0], 'id': rid, 'title': row['title'], 'duration': duration, 'audio_offset': offset, 'audio_url': f'/audio/{rid}', 'providers': normalized, 'mapping': mapping, 'cases': cases, 'metrics': metrics, 'audio_validation': audio_validation, 'audio_sha256': audio_sha256, 'provider_presence': {key: rid in providers[key] for key in providers}}
        paired = [r for r in self.recordings.values() if all(r['provider_presence'].values())]
        aggregate = percentages({key: sum(r['metrics'][key] for r in paired) for key in next(iter(self.recordings.values()))['metrics'] if not key.endswith('_pct')})
        self.hash = digest(b'\0'.join(hashes))
        self.cases = {c['id']: (r['id'], c) for r in self.recordings.values() for c in r['cases']}
        self.data = {'dataset': self.hash, 'dataset_hash': self.hash, 'recordings': list(self.recordings.values()), 'provider_names': {'a': 'VibeVoice', 'b': 'Audio Extraction'}, 'metrics': {**aggregate, 'paired_recordings': len(paired), 'paired_duration_sec': aggregate['duration_sec'], 'recordings': len(self.recordings), 'duration': sum(r['duration'] for r in self.recordings.values()), 'cases': len(self.cases), 'accuracy_status': 'human_review_required'}}


class Conflict(Exception):
    pass


class StateStore:
    def __init__(self, dataset, root):
        self.dataset, self.root = dataset, root
        root.mkdir(parents=True, exist_ok=True)
        self.path = root / 'state.private.json'
        self.lock = threading.Lock()
        if self.path.exists():
            self.state = json.loads(self.path.read_text())
            if self.state.get('dataset') != dataset.hash:
                raise ValueError('Saved review belongs to a different dataset. Choose another state directory.')
            self.validate(self.state)
        else:
            self.state = {'dataset': dataset.hash, 'dataset_hash': dataset.hash, 'revision': 0, 'annotations': {}, 'judgments': {}}

    def bounds(self, item):
        rid = item.get('recording')
        if rid not in self.dataset.recordings:
            raise ValueError('Choose a known recording.')
        start, end = number(item.get('start')), number(item.get('end'))
        if not 0 <= start < end <= self.dataset.recordings[rid]['duration'] + 1e-7:
            raise ValueError('Review interval must be within the recording.')
        return rid, start, end

    def validate(self, state):
        for collection in ('annotations', 'judgments'):
            if not isinstance(state.get(collection), dict):
                raise ValueError(f'{collection} must be an object.')
            for key, item in state[collection].items():
                if not isinstance(item, dict):
                    raise ValueError('Each review must be an object.')
                if collection == 'annotations' and key.endswith(':timeline'):
                    self.validate_timeline(key, item)
                    continue
                if key not in self.dataset.cases:
                    raise ValueError('Review key must identify a dataset case.')
                rid, start, end = self.bounds(item)
                case_rid, case = self.dataset.cases[key]
                if rid != case_rid:
                    raise ValueError('Review recording differs from its case.')
                if not isinstance(item.get('notes', ''), str):
                    raise ValueError('Notes must be text.')
                if collection == 'judgments':
                    if item.get('verdict') not in ('a', 'b', 'both', 'neither', 'unsure'):
                        raise ValueError('Choose a supported judgment.')
                    continue
                if item.get('status') not in ('draft', 'verified') or not isinstance(item.get('segments'), list):
                    raise ValueError('Annotation needs draft or verified status and segments.')
                if end > case['end']:
                    if start != case['start'] or not any(c['end'] == end for c in self.dataset.recordings[rid]['cases']):
                        raise ValueError('Extended review bounds must end at a case boundary.')
                    for other_key, other in state['annotations'].items():
                        if other_key != key and other.get('recording') == rid and max(start, number(other.get('start'))) < min(end, number(other.get('end'))):
                            raise ValueError('Extended case overlaps existing edits.')
                self.validate_segments(item, start, end)
                if item['status'] == 'verified':
                    if start != case['start'] or end < case['end'] or not any(c['end'] == end for c in self.dataset.recordings[rid]['cases']):
                        raise ValueError('Verified annotation bounds must match the selected case.')
                    self.verify_interval(item['segments'], start, end)

    @staticmethod
    def validate_segments(item, start, end):
        for segment in item['segments']:
            if not isinstance(segment, dict):
                raise ValueError('Each segment must be an object.')
            s, e = number(segment.get('start')), number(segment.get('end'))
            if not start <= s < e <= end + 1e-7:
                raise ValueError('Segment must be within the reviewed interval.')
            if segment.get('kind') not in ('speech', 'non_speech', 'unclear'):
                raise ValueError('Choose speech, non_speech, or unclear.')
            if not isinstance(segment.get('text'), str) or not isinstance(segment.get('speaker', ''), str):
                raise ValueError('Segment text and speaker must be text.')
            if 'clipped' in segment and not isinstance(segment['clipped'], bool):
                raise ValueError('The clipped marker must be true or false.')

    @staticmethod
    def verify_interval(segments, start, end, continuous=False):
        included, covered = [], []
        for segment in segments:
            s, e = segment['start'], segment['end']
            if s >= end or e <= start:
                continue
            kind = segment['kind']
            if segment.get('clipped') is True:
                raise ValueError('Review the text for each cropped segment before verifying the interval.')
            if kind == 'unclear' or (kind == 'speech' and (not segment.get('speaker', '').strip() or not segment['text'].strip())):
                raise ValueError('Verified speech needs a speaker and text; resolve unclear segments first.')
            if continuous and kind == 'speech' and (s < start or e > end):
                raise ValueError('A verified range must contain each speech segment in full. Adjust the range or split and review its text.')
            included.append(segment)
            covered.append((max(s, start), min(e, end)))
        if union(covered) != [[start, end]]:
            raise ValueError('Verified intervals need complete explicit speech or non_speech coverage.')
        for i, segment in enumerate(included):
            for other in included[i + 1:]:
                if max(segment['start'], other['start'], start) < min(segment['end'], other['end'], end):
                    if segment['kind'] != 'speech' or other['kind'] != 'speech':
                        raise ValueError('Overlapping segments must both describe speech.')
                    if segment['speaker'].strip() == other['speaker'].strip():
                        raise ValueError('The same speaker cannot have overlapping segments.')

    def validate_timeline(self, key, item):
        rid, start, end = self.bounds(item)
        if key != f'{rid}:timeline' or start != 0 or end != self.dataset.recordings[rid]['duration']:
            raise ValueError('Timeline bounds must cover the selected recording.')
        if item.get('status') != 'draft' or not isinstance(item.get('segments'), list):
            raise ValueError('A timeline uses draft status and explicit verified_ranges.')
        if not isinstance(item.get('notes', ''), str):
            raise ValueError('Notes must be text.')
        speaker_names = item.get('speaker_names', {})
        if not isinstance(speaker_names, dict) or len(speaker_names) > 256:
            raise ValueError('Speaker names must be an object with up to 256 entries.')
        for speaker, name in speaker_names.items():
            if not isinstance(speaker, str) or not speaker.strip() or len(speaker) > 256:
                raise ValueError('Speaker IDs must contain 1 to 256 characters.')
            if not isinstance(name, str) or not name.strip() or len(name) > 120:
                raise ValueError('Speaker names must contain 1 to 120 characters.')
        ranges = item.get('verified_ranges', [])
        if not isinstance(ranges, list):
            raise ValueError('Verified ranges must be an array of time pairs.')
        for interval in ranges:
            if not isinstance(interval, list) or len(interval) != 2:
                raise ValueError('Each verified range needs a start and end.')
            left, right = number(interval[0]), number(interval[1])
            if not start <= left < right <= end:
                raise ValueError('Verified ranges must be within the selected recording.')
        self.validate_segments(item, start, end)
        for left, right in union(ranges):
            self.verify_interval(item['segments'], left, right, continuous=True)

    def save(self, payload):
        with self.lock:
            if payload.get('expected_revision') != self.state['revision']:
                raise Conflict('Review changed in another window. Reload before saving.')
            if isinstance(payload.get('expected_revision'), bool) or not isinstance(payload.get('expected_revision'), int):
                raise ValueError('Expected revision must be an integer.')
            incoming = payload.get('state', {})
            if not isinstance(incoming, dict):
                raise ValueError('Review state must be an object.')
            state = {'dataset': self.dataset.hash, 'dataset_hash': self.dataset.hash, 'revision': self.state['revision'] + 1, 'annotations': incoming.get('annotations'), 'judgments': incoming.get('judgments')}
            self.validate(state)
            # Write immutable snapshots before replacing the current state for recovery.
            history = self.root / 'history'
            history.mkdir(exist_ok=True)
            for version in (self.state, state):
                path = history / f"revision-{version['revision']:08d}-{uuid.uuid4().hex}.private.json"
                if not path.exists():
                    self.atomic(path, version)
            self.atomic(self.path, state)
            self.state = state
            return state

    @staticmethod
    def atomic(path, state):
        temporary = path.with_suffix('.tmp')
        with temporary.open('w') as stream:
            json.dump(state, stream, ensure_ascii=False, indent=2, allow_nan=False)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)

    def export(self):
        with self.lock:
            state = json.loads(json.dumps(self.state))
        reviewed, conflicts = {}, []
        annotations = []
        for key, annotation in state['annotations'].items():
            if key.endswith(':timeline'):
                ranges = union(annotation.get('verified_ranges', []))
            else:
                ranges = [[annotation['start'], annotation['end']]] if annotation['status'] == 'verified' else []
            for start, end in ranges:
                segments = [{**segment, 'start': max(start, segment['start']), 'end': min(end, segment['end'])}
                            for segment in annotation['segments'] if segment['start'] < end and segment['end'] > start]
                annotations.append((key, {**annotation, 'start': start, 'end': end, 'segments': segments}))
        conflicted = set()
        for i, (key, a) in enumerate(annotations):
            for other_key, b in annotations[i + 1:]:
                if a['recording'] == b['recording'] and max(a['start'], b['start']) < min(a['end'], b['end']):
                    # Independently transcribed overlapping intervals require explicit reconciliation.
                    conflicts.append({'cases': [key, other_key], 'recording': a['recording'], 'start': max(a['start'], b['start']), 'end': min(a['end'], b['end'])})
                    conflicted.update(((key, a['start'], a['end']), (other_key, b['start'], b['end'])))
        for key, annotation in annotations:
            if (key, annotation['start'], annotation['end']) not in conflicted:
                reviewed.setdefault(annotation['recording'], []).append((annotation['start'], annotation['end']))
        reviewed = {rid: union(intervals) for rid, intervals in reviewed.items()}
        seconds = sum(end - start for intervals in reviewed.values() for start, end in intervals)
        recordings, aliases, rttm, uem = [], {}, [], []
        for rid, intervals in reviewed.items():
            source = self.dataset.recordings[rid]
            segments = [{field: segment.get(field, '') for field in ('start', 'end', 'speaker', 'text', 'kind')}
                        for key, annotation in annotations if (key, annotation['start'], annotation['end']) not in conflicted and annotation['recording'] == rid
                        for segment in annotation['segments']]
            segments.sort(key=lambda segment: (segment['start'], segment['end'], segment['speaker']))
            speaker_aliases = {}
            for segment in segments:
                if segment['kind'] == 'speech':
                    # Hex encoding preserves each recording-local label without RTTM whitespace.
                    alias = 'speaker_' + segment['speaker'].encode('utf-8').hex()
                    speaker_aliases[alias] = segment['speaker']
                    rttm.append(f"SPEAKER {rid} 1 {segment['start']:.9f} {segment['end'] - segment['start']:.9f} <NA> <NA> {alias} <NA> <NA>")
            aliases[rid] = speaker_aliases
            for start, end in intervals:
                uem.append(f'{rid} 1 {start:.9f} {end:.9f}')
            provenance = {field: source[field] for field in ('audio_sha256', 'audio_validation', 'provider_hashes', 'canonical_manifest_sha256', 'mapping')}
            if source['audio_validation'] == 'selection_metadata':
                provenance['audio_identity_limit'] = 'The served original audio is hash-bound to this review. Its selected interval is validated against selection metadata; the cropped provider input hash cannot verify the full original file.'
            speaker_names = state['annotations'].get(f'{rid}:timeline', {}).get('speaker_names', {})
            recordings.append({'speaker_names': speaker_names, 'id': rid, 'duration': source['duration'], 'audio_offset': source['audio_offset'], 'reviewed_intervals': intervals, 'segments': segments, 'provenance': provenance})
        return {**state, 'recordings': recordings, 'rttm': '\n'.join(rttm) + ('\n' if rttm else ''), 'uem': '\n'.join(uem) + ('\n' if uem else ''), 'rttm_speaker_aliases': aliases, 'time_basis': 'Seconds from the start of the selected canonical input. Add audio_offset to seek within the served original audio.', 'draft_annotations': {key: annotation for key, annotation in state['annotations'].items() if annotation['status'] == 'draft'}, 'reviewed_intervals': reviewed, 'conflicts': conflicts, 'coverage': {'verified_seconds': seconds, 'total_seconds': self.dataset.data['metrics']['duration'], 'fraction': seconds / self.dataset.data['metrics']['duration']}, 'scope': 'Verified interval annotations only. Provider judgments do not create reference labels.'}


def byte_range(header, size):
    match = re.fullmatch(r'bytes=(\d*)-(\d*)', header or '')
    if not match or not any(match.groups()) or size <= 0:
        raise ValueError('Unsupported byte range.')
    first, last = match.groups()
    if not first:
        length = int(last)
        if length <= 0:
            raise ValueError('Invalid suffix range.')
        return max(0, size - length), size - 1
    start, end = int(first), min(int(last), size - 1) if last else size - 1
    if start >= size or start > end:
        raise ValueError('Byte range is outside the file.')
    return start, end


class WaveformError(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status


class WaveformCache:
    """Decode each selected interval once without changing source audio."""
    sample_rate = 1000
    step_sec = .1
    maximum_seconds = 3600

    def __init__(self, dataset):
        self.dataset = dataset
        self.cache = {}
        self.locks = {}
        self.lock = threading.Lock()

    def get(self, recording):
        if recording not in self.dataset.recordings:
            raise WaveformError(404, 'Choose a known recording.')
        with self.lock:
            lock = self.locks.setdefault(recording, threading.Lock())
        with lock:
            if recording in self.cache:
                return self.cache[recording]
            metadata = self.dataset.recordings[recording]
            duration = number(metadata['duration'])
            if not 0 < duration <= self.maximum_seconds:
                raise WaveformError(422, 'Waveform selection must be one hour or shorter.')
            command = ['ffmpeg', '-nostdin', '-hide_banner', '-loglevel', 'error',
                       '-ss', str(metadata['audio_offset']), '-i', str(self.dataset.audio[recording]),
                       '-t', str(duration), '-vn', '-ac', '1', '-ar', str(self.sample_rate),
                       '-f', 's16le', 'pipe:1']
            try:
                result = subprocess.run(command, capture_output=True, timeout=60, check=False)
            except FileNotFoundError as error:
                raise WaveformError(503, 'Install ffmpeg to display the waveform.') from error
            except subprocess.TimeoutExpired as error:
                raise WaveformError(504, 'Waveform extraction timed out. Try again.') from error
            except OSError as error:
                raise WaveformError(502, 'Could not start waveform extraction. Try again.') from error
            expected = math.ceil(duration * self.sample_rate)
            if result.returncode or len(result.stdout) % 2 or not result.stdout or len(result.stdout) > 2 * (expected + 1000):
                raise WaveformError(502, 'Could not extract the selected audio waveform. Try again.')
            samples = array('h')
            samples.frombytes(result.stdout)
            if sys.byteorder != 'little':
                samples.byteswap()
            if len(samples) < expected - self.sample_rate / 5:
                raise WaveformError(502, 'The selected audio ended before the waveform interval.')
            bin_size = round(self.sample_rate * self.step_sec)
            peaks = []
            for start in range(0, expected, bin_size):
                chunk = samples[start:min(start + bin_size, expected)]
                peaks.append(max((abs(value) for value in chunk), default=0) / 32768)
            value = {'peaks': peaks, 'duration': duration, 'step_sec': self.step_sec}
            self.cache[recording] = value
            return value


def handler(dataset, store):
    waveforms = WaveformCache(dataset)
    class Handler(BaseHTTPRequestHandler):
        def json_response(self, value, status=200):
            raw = json.dumps(value, ensure_ascii=False, allow_nan=False).encode()
            self.send_response(status)
            self.send_header('Content-Type', 'application/json; charset=utf-8')
            self.send_header('Content-Length', str(len(raw)))
            self.send_header('Cache-Control', 'no-store')
            self.end_headers()
            if self.command != 'HEAD':
                self.wfile.write(raw)

        def do_HEAD(self):
            self.do_GET()

        def do_GET(self):
            parsed = urlsplit(self.path)
            path = parsed.path
            if path == '/api/waveform':
                parameters = parse_qs(parsed.query, keep_blank_values=True)
                recordings = parameters.get('recording', [])
                if len(recordings) != 1 or not recordings[0]:
                    return self.json_response({'error': 'Choose one recording for the waveform.'}, 400)
                try:
                    return self.json_response(waveforms.get(recordings[0]))
                except WaveformError as error:
                    return self.json_response({'error': str(error)}, error.status)
            if path == '/api/data':
                return self.json_response(dataset.data)
            if path == '/api/state':
                with store.lock:
                    return self.json_response(store.state)
            if path == '/api/export':
                return self.json_response(store.export())
            if path.startswith('/audio/') and path[7:] in dataset.audio:
                file = dataset.audio[path[7:]]
                size = file.stat().st_size
                start, end = 0, size - 1
                if self.headers.get('Range'):
                    try:
                        start, end = byte_range(self.headers['Range'], size)
                    except ValueError:
                        self.send_response(416)
                        self.send_header('Content-Range', f'bytes */{size}')
                        self.send_header('Content-Length', '0')
                        self.end_headers()
                        return
                self.send_response(206 if self.headers.get('Range') else 200)
                self.send_header('Content-Type', 'audio/ogg')
                self.send_header('Accept-Ranges', 'bytes')
                self.send_header('Content-Length', str(end - start + 1))
                if self.headers.get('Range'):
                    self.send_header('Content-Range', f'bytes {start}-{end}/{size}')
                self.end_headers()
                if self.command != 'HEAD':
                    with file.open('rb') as stream:
                        stream.seek(start)
                        remaining = end - start + 1
                        while remaining:
                            chunk = stream.read(min(1024 * 256, remaining))
                            if not chunk:
                                break
                            self.wfile.write(chunk)
                            remaining -= len(chunk)
                return
            assets = {'/review_ranges.js': ('review_ranges.js', 'text/javascript'), '/': ('review.html', 'text/html'), '/review.js': ('review.js', 'text/javascript'), '/review.css': ('review.css', 'text/css')}
            if path in assets:
                name, mime = assets[path]
                raw = Path(__file__).with_name(name).read_bytes()
                self.send_response(200)
                self.send_header('Content-Type', mime + '; charset=utf-8')
                self.send_header('Content-Length', str(len(raw)))
                self.send_header('Cache-Control', 'no-store')
                self.end_headers()
                if self.command != 'HEAD':
                    self.wfile.write(raw)
                return
            self.json_response({'error': 'Route not found.'}, 404)

        def do_POST(self):
            if urlsplit(self.path).path != '/api/state':
                return self.json_response({'error': 'Route not found.'}, 404)
            # Require same-origin JSON so another website cannot write local labels.
            origin = self.headers.get('Origin')
            if origin and origin != f'http://{self.headers.get("Host")}':
                return self.json_response({'error': 'Use the review page to save labels.'}, 403)
            if self.headers.get('Content-Type', '').split(';')[0] != 'application/json':
                return self.json_response({'error': 'Send application/json.'}, 415)
            try:
                length = int(self.headers.get('Content-Length', '0'))
                if not 0 < length <= 20_000_000:
                    raise ValueError('Review payload exceeds the supported size.')
                payload = json.loads(self.rfile.read(length))
                if not isinstance(payload, dict):
                    raise ValueError('Review payload must be an object.')
                return self.json_response(store.save(payload))
            except Conflict as error:
                return self.json_response({'error': str(error), 'revision': store.state['revision']}, 409)
            except (ValueError, TypeError, KeyError) as error:
                return self.json_response({'error': str(error)}, 400)

        def log_message(self, format, *args):
            pass
    return Handler


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--dataset', type=Path, default=ROOT / 'tmp/datasets/speaker-reference-dataset')
    parser.add_argument('--audio-root', type=Path, default=ROOT / 'tmp/datasets/meeting-audio-dataset')
    parser.add_argument('--state-root', type=Path, default=ROOT / 'tmp/datasets/speaker-reference-review')
    parser.add_argument('--port', type=int, default=8778)
    args = parser.parse_args()
    dataset = Dataset(args.dataset, args.audio_root)
    store = StateStore(dataset, args.state_root)
    server = ThreadingHTTPServer(('127.0.0.1', args.port), handler(dataset, store))
    print(f'Review {len(dataset.recordings)} recordings at http://127.0.0.1:{args.port}', flush=True)
    server.serve_forever()


if __name__ == '__main__':
    main()
