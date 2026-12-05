"""Synthetic checks for interval review and immutable input validation."""
import csv
import http.client
import json
import struct
import subprocess
from types import SimpleNamespace
from unittest.mock import patch
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import tempfile
import threading
import unittest
from http.server import ThreadingHTTPServer

from review_server import WaveformCache, WaveformError, Conflict, Dataset, StateStore, byte_range, compare, digest, handler


class ReviewTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.inputs = self.root / 'inputs'
        self.audio = self.root / 'audio'
        self.audio.mkdir()
        (self.audio / 'sample.opus').write_bytes(b'0123456789')
        with (self.audio / 'meetings-selected.csv').open('w') as stream:
            writer = csv.DictWriter(stream, fieldnames=['No.', 'title', 'file', 'dur_sec', 'start_sec', 'end_sec', 'excerpt_dur_sec'])
            writer.writeheader()
            writer.writerow({'No.': 1, 'title': 'Planning meeting', 'file': 'sample.opus', 'dur_sec': 100, 'start_sec': 10, 'end_sec': 70, 'excerpt_dur_sec': 60})
        for folder, label in [('vibevoice', 'speaker-1'), ('extraction-worker', 'speaker-8')]:
            path = self.inputs / folder
            path.mkdir(parents=True)
            raw = json.dumps({'recording': 'recording-1', 'segments': [{'start_time': 0, 'end_time': 60, 'speaker_id': label, 'text': 'Example speech.'}]}).encode()
            (path / 'recording-1.private.json').write_bytes(raw)
            index = {'canonical_manifest_sha256': 'shared', 'records': [{'recording': 'recording-1', 'file': 'recording-1.private.json', 'sha256': digest(raw), 'duration_s': 60, 'selection_start_s': 10, 'selection_end_s': 70, 'input_sha256': 'canonical'}]}
            (path / 'index.private.json').write_text(json.dumps(index))
        self.dataset = Dataset(self.inputs, self.audio)
        self.store = StateStore(self.dataset, self.root / 'state')

    def tearDown(self):
        self.tmp.cleanup()

    def annotation(self, start=0, end=30):
        return {'recording': 'recording-1', 'start': start, 'end': end, 'segments': [{'start': start, 'end': end, 'speaker': 'speaker-1', 'text': 'Example speech.', 'kind': 'speech'}], 'status': 'verified', 'notes': ''}

    def save(self, annotations, revision=0, judgments=None):
        return self.store.save({'expected_revision': revision, 'state': {'annotations': annotations, 'judgments': judgments or {}}})

    def test_extended_case_verification_and_neighbor_protection(self):
        a = self.annotation(0, 60)
        self.save({'recording-1:0': a})
        self.assertEqual(self.store.export()['coverage']['verified_seconds'], 60)
        with self.assertRaises(ValueError):
            self.save({'recording-1:0': a, 'recording-1:1': self.annotation(30, 60)}, revision=1)

    def test_mapping_and_full_coverage_queue(self):
        recording = self.dataset.recordings['recording-1']
        self.assertEqual(recording['mapping'], {'speaker-8': 'speaker-1'})
        self.assertEqual(recording['providers']['b'][0]['raw_speaker'], 'speaker-8')
        self.assertEqual(recording['providers']['b'][0]['speaker'], 'speaker-1')
        self.assertEqual(recording['audio_offset'], 10)
        self.assertEqual([(c['start'], c['end'], c['kind']) for c in recording['cases']], [(0, 30, 'agreement'), (30, 60, 'agreement')])

    def test_matching_metrics_preserve_unmatched_and_unassigned(self):
        a = [{'start': 0, 'end': 10, 'speaker': 'a'}, {'start': 0, 'end': 2, 'speaker': None}]
        b = [{'start': 0, 'end': 10, 'speaker': 'x'}, {'start': 10, 'end': 20, 'speaker': 'y'}]
        mapping, _, metrics, _ = compare(a, b, 20)
        self.assertEqual(mapping, {'x': 'a', 'y': 'B:y'})
        self.assertEqual(metrics['speaker_agreement_pct'], 100)
        self.assertEqual(metrics['vibevoice_unassigned_sec'], 2)
        self.assertEqual(metrics['segment_coverage_iou_pct'], 50)

    def test_provider_only_recording_retains_reviewable_cases(self):
        path = self.inputs / 'vibevoice/index.private.json'
        index = json.loads(path.read_text())
        index['records'] = []
        path.write_text(json.dumps(index))
        dataset = Dataset(self.inputs, self.audio)
        recording = dataset.recordings['recording-1']
        self.assertEqual(len(recording['cases']), 2)
        self.assertEqual(recording['cases'][0]['kind'], 'provider_only')
        self.assertEqual(recording['providers']['b'][0]['speaker'], 'B:speaker-8')
        self.assertIsNone(recording['metrics']['speaker_agreement_pct'])
        self.assertEqual(dataset.data['metrics']['paired_recordings'], 0)
        self.assertEqual(dataset.data['metrics']['paired_duration_sec'], 0)
        self.assertEqual(dataset.data['metrics']['duration'], 60)

    def test_audio_replacement_changes_dataset_identity(self):
        (self.audio / 'sample.opus').write_bytes(b'abcdefghij')
        replaced = Dataset(self.inputs, self.audio)
        self.assertNotEqual(self.dataset.hash, replaced.hash)

    def test_full_audio_uploaded_hash_verified(self):
        path = self.audio / 'meetings-selected.csv'
        path.write_text(path.read_text().replace(',100,10,70,60', ',60,0,60,60'))
        for folder in ('vibevoice', 'extraction-worker'):
            path = self.inputs / folder / 'index.private.json'
            index = json.loads(path.read_text())
            index['records'][0].update(selection_start_s=0, selection_end_s=60)
            if folder == 'extraction-worker':
                index['records'][0].update(input_file='/remote/recording-1.opus', canonical_audio_sha256='canonical', input_sha256=digest(b'0123456789'))
            path.write_text(json.dumps(index))
        dataset = Dataset(self.inputs, self.audio)
        self.assertEqual(dataset.recordings['recording-1']['audio_validation'], 'uploaded_sha256')
        (self.audio / 'sample.opus').write_bytes(b'abcdefghij')
        with self.assertRaisesRegex(ValueError, 'local audio hash'):
            Dataset(self.inputs, self.audio)

    def test_invalid_overlapping_verified_segments_rejected(self):
        for kind, speaker in [('non_speech', ''), ('speech', 'speaker-1')]:
            annotation = self.annotation()
            annotation['segments'].append({'start': 2, 'end': 5, 'speaker': speaker, 'text': 'Example.', 'kind': kind})
            with self.assertRaisesRegex(ValueError, 'overlapping|Overlapping'):
                self.save({'recording-1:0': annotation})

    def test_silence_and_matching_overlap_are_agreement(self):
        a = [{'start': 0, 'end': 10, 'speaker': 'a'}, {'start': 0, 'end': 5, 'speaker': 'b'}]
        b = [{'start': 0, 'end': 10, 'speaker': 'x'}, {'start': 0, 'end': 5, 'speaker': 'y'}]
        # Both labels acquire positive one-to-one evidence before the overlap.
        a.append({'start': 10, 'end': 15, 'speaker': 'b'})
        b.append({'start': 10, 'end': 15, 'speaker': 'y'})
        _, differences, _, _ = compare(a, b, 30)
        self.assertEqual(differences, [])

    def test_hash_tampering_rejected(self):
        path = self.inputs / 'vibevoice/recording-1.private.json'
        path.write_text('{}')
        with self.assertRaisesRegex(ValueError, 'hash'):
            Dataset(self.inputs, self.audio)

    def test_selection_offset_mismatch_rejected(self):
        path = self.audio / 'meetings-selected.csv'
        path.write_text(path.read_text().replace(',10,70,', ',11,70,'))
        with self.assertRaisesRegex(ValueError, 'offset'):
            Dataset(self.inputs, self.audio)

    def test_input_escape_rejected(self):
        path = self.inputs / 'vibevoice/index.private.json'
        data = json.loads(path.read_text())
        data['records'][0]['file'] = '../../escaped.json'
        path.write_text(json.dumps(data))
        with self.assertRaisesRegex(ValueError, 'leaves'):
            Dataset(self.inputs, self.audio)

    def test_shared_input_mismatch_rejected(self):
        path = self.inputs / 'vibevoice/index.private.json'
        data = json.loads(path.read_text())
        data['records'][0]['input_sha256'] = 'different'
        path.write_text(json.dumps(data))
        with self.assertRaisesRegex(ValueError, 'input hashes'):
            Dataset(self.inputs, self.audio)

    def test_revision_recovery_and_dataset_identity(self):
        self.save({'recording-1:0': self.annotation()})
        with self.assertRaises(Conflict):
            self.save({})
        restored = StateStore(self.dataset, self.root / 'state')
        self.assertEqual(restored.state['revision'], 1)
        self.assertEqual(len(list((self.root / 'state/history').glob('*.json'))), 2)
        self.dataset.hash = 'different'
        with self.assertRaisesRegex(ValueError, 'different dataset'):
            StateStore(self.dataset, self.root / 'state')

    def test_drafts_allow_empty_segments(self):
        annotation = self.annotation()
        annotation.update(status='draft', segments=[])
        self.save({'recording-1:0': annotation})
        self.assertEqual(self.store.export()['coverage']['verified_seconds'], 0)

    def test_verified_requires_explicit_coverage_and_identity(self):
        for mutation in ('gap', 'unclear', 'speaker', 'nan'):
            with self.subTest(mutation=mutation):
                a = self.annotation()
                if mutation == 'gap':
                    a['segments'][0]['end'] = 29
                elif mutation == 'unclear':
                    a['segments'][0]['kind'] = 'unclear'
                elif mutation == 'speaker':
                    a['segments'][0]['speaker'] = ''
                else:
                    a['segments'][0]['start'] = float('nan')
                with self.assertRaises(ValueError):
                    self.save({'recording-1:0': a})

    def test_overlap_within_annotation_and_explicit_non_speech(self):
        a = self.annotation()
        a['segments'].append({'start': 2, 'end': 4, 'speaker': 'speaker-2', 'text': 'Another voice.', 'kind': 'speech'})
        self.save({'recording-1:0': a})
        self.assertEqual(self.store.export()['coverage']['fraction'], .5)
        a['segments'] = [{'start': 0, 'end': 30, 'speaker': '', 'text': '', 'kind': 'non_speech'}]
        self.save({'recording-1:0': a}, 1)
        self.assertEqual(self.store.export()['coverage']['fraction'], .5)

    def test_export_conflicts_and_judgments_never_certify_labels(self):
        a, b = self.annotation(), self.annotation(20, 40)
        with self.assertRaisesRegex(ValueError, 'bounds'):
            self.save({'recording-1:0': a, 'recording-1:1': b})
        # Export remains defensive for legacy or externally restored overlapping state.
        self.store.state['annotations'] = {'recording-1:0': a, 'recording-1:1': b}
        exported = self.store.export()
        self.assertEqual(len(exported['conflicts']), 1)
        self.assertEqual(exported['coverage']['verified_seconds'], 0)
        self.assertEqual(exported['recordings'], [])
        self.assertEqual(exported['rttm'], '')
        self.assertEqual(exported['uem'], '')
        judgment = {'recording': 'recording-1', 'start': 0, 'end': 30, 'verdict': 'both', 'notes': ''}
        self.save({}, 0, {'recording-1:0': judgment})
        self.assertEqual(self.store.export()['coverage']['verified_seconds'], 0)

    def test_benchmark_export_only_includes_verified_intervals(self):
        annotation = self.annotation()
        annotation['segments'] = [
            {'start': 0, 'end': 12, 'speaker': 'Voice A / α', 'text': 'Example speech.', 'kind': 'speech'},
            {'start': 12, 'end': 30, 'speaker': '', 'text': '', 'kind': 'non_speech'},
        ]
        draft = self.annotation(30, 60)
        draft.update(status='draft', segments=[])
        self.save({'recording-1:0': annotation, 'recording-1:1': draft})
        exported = self.store.export()
        recording = exported['recordings'][0]
        self.assertEqual(len(recording['segments']), 2)
        self.assertEqual(recording['reviewed_intervals'], [[0, 30]])
        self.assertEqual(exported['uem'], 'recording-1 1 0.000000000 30.000000000\n')
        fields = exported['rttm'].split()
        self.assertEqual(fields[:5], ['SPEAKER', 'recording-1', '1', '0.000000000', '12.000000000'])
        self.assertEqual(len(fields), 10)
        self.assertEqual(exported['rttm_speaker_aliases']['recording-1'][fields[7]], 'Voice A / α')
        self.assertEqual(set(exported['draft_annotations']), {'recording-1:1'})
        self.assertEqual(recording['provenance']['audio_sha256'], digest(b'0123456789'))
        self.assertEqual(recording['provenance']['audio_validation'], 'selection_metadata')
        self.assertIn('audio_identity_limit', recording['provenance'])

    def test_empty_export_has_no_scoring_intervals_or_reference_segments(self):
        exported = self.store.export()
        self.assertEqual(exported['recordings'], [])
        self.assertEqual(exported['rttm'], '')
        self.assertEqual(exported['uem'], '')

    def test_cropped_text_must_be_reviewed_before_verification(self):
        annotation = self.annotation()
        annotation['segments'][0]['clipped'] = True
        with self.assertRaisesRegex(ValueError, 'cropped'):
            self.save({'recording-1:0': annotation})
        annotation['status'] = 'draft'
        self.save({'recording-1:0': annotation})
        self.assertEqual(self.store.export()['rttm'], '')
        annotation['status'] = 'verified'
        annotation['segments'][0]['clipped'] = False
        self.save({'recording-1:0': annotation}, 1)
        self.assertTrue(self.store.export()['rttm'])

    def timeline(self, ranges=None):
        return {'recording': 'recording-1', 'start': 0, 'end': 60, 'status': 'draft', 'notes': '',
                'verified_ranges': ranges or [], 'segments': [], 'legacy_backup': []}

    def test_timeline_exports_only_verified_ranges_and_preserves_draft(self):
        timeline = self.timeline([[7, 19]])
        timeline['segments'] = [
            {'start': 7, 'end': 12, 'speaker': 'Speaker 1', 'text': 'Example speech.', 'kind': 'speech'},
            {'start': 12, 'end': 30, 'speaker': '', 'text': '', 'kind': 'non_speech'},
            {'start': 40, 'end': 45, 'speaker': '', 'text': 'Draft.', 'kind': 'unclear', 'clipped': True},
        ]
        timeline['legacy_backup'] = [{'source': 'original edits'}]
        self.save({'recording-1:timeline': timeline})
        exported = self.store.export()
        self.assertEqual(exported['reviewed_intervals'], {'recording-1': [[7, 19]]})
        self.assertEqual(exported['coverage']['verified_seconds'], 12)
        self.assertEqual([(s['start'], s['end']) for s in exported['recordings'][0]['segments']], [(7, 12), (12, 19)])
        self.assertEqual(exported['uem'], 'recording-1 1 7.000000000 19.000000000\n')
        self.assertEqual(len(exported['rttm'].splitlines()), 1)
        self.assertEqual(exported['draft_annotations']['recording-1:timeline']['legacy_backup'], timeline['legacy_backup'])
        restored = StateStore(self.dataset, self.root / 'state')
        self.assertEqual(restored.state['annotations']['recording-1:timeline'], timeline)

    def test_timeline_rejects_invalid_ranges_and_speech_boundary_cuts(self):
        for ranges in [[[0, 61]], [[12, 7]], [[0, float('nan')]], [[2]], 'invalid']:
            with self.subTest(ranges=ranges):
                timeline = self.timeline()
                timeline['verified_ranges'] = ranges
                with self.assertRaises(ValueError):
                    self.save({'recording-1:timeline': timeline})
        timeline = self.timeline([[7, 12]])
        timeline['segments'] = [{'start': 5, 'end': 15, 'speaker': 'Speaker 1', 'text': 'Example speech.', 'kind': 'speech'}]
        with self.assertRaisesRegex(ValueError, 'contain each speech segment'):
            self.save({'recording-1:timeline': timeline})
        timeline['verified_ranges'] = [[5, 15]]
        self.save({'recording-1:timeline': timeline})
        self.assertEqual(self.store.export()['coverage']['verified_seconds'], 10)

    def test_timeline_checks_clipped_unclear_and_explicit_coverage_in_verified_ranges(self):
        for kind, clipped, end in [('speech', True, 12), ('unclear', False, 12), ('speech', False, 11)]:
            timeline = self.timeline([[7, 12]])
            timeline['segments'] = [{'start': 7, 'end': end, 'speaker': 'Speaker 1', 'text': 'Example.', 'kind': kind, 'clipped': clipped}]
            with self.assertRaises(ValueError):
                self.save({'recording-1:timeline': timeline})

    def test_timeline_unions_verified_ranges_without_duplicating_exported_text(self):
        timeline = self.timeline([[7, 12], [10, 15]])
        timeline['segments'] = [{'start': 7, 'end': 15, 'speaker': 'Speaker 1', 'text': 'Example speech.', 'kind': 'speech'}]
        self.save({'recording-1:timeline': timeline})
        exported = self.store.export()
        self.assertEqual(exported['reviewed_intervals'], {'recording-1': [[7, 15]]})
        self.assertEqual(len(exported['recordings'][0]['segments']), 1)
        self.assertEqual(len(exported['rttm'].splitlines()), 1)

    def test_timeline_without_verification_exports_no_benchmark_rows(self):
        timeline = self.timeline()
        self.save({'recording-1:timeline': timeline})
        self.assertEqual(self.store.export()['recordings'], [])
        timeline['end'] = 30
        with self.assertRaisesRegex(ValueError, 'Timeline bounds'):
            self.save({'recording-1:timeline': timeline}, 1)

    def test_timeline_speaker_names_persist_and_export_without_identity_changes(self):
        timeline = self.timeline([[7, 15]])
        timeline['speaker_names'] = {'speaker-1': 'Taylor', 'B:speaker-8': 'Taylor'}
        timeline['segments'] = [{'start': 7, 'end': 15, 'speaker': 'speaker-1', 'text': 'Example speech.', 'kind': 'speech'}]
        self.save({'recording-1:timeline': timeline})
        restored = StateStore(self.dataset, self.root / 'state')
        self.assertEqual(restored.state['annotations']['recording-1:timeline']['speaker_names'], timeline['speaker_names'])
        exported = restored.export()
        self.assertEqual(exported['recordings'][0]['speaker_names'], timeline['speaker_names'])
        self.assertEqual(exported['recordings'][0]['segments'][0]['speaker'], 'speaker-1')
        self.assertEqual(set(exported['rttm_speaker_aliases']['recording-1'].values()), {'speaker-1'})
        self.assertNotIn('Taylor', exported['rttm'])

    def test_timeline_speaker_names_validate_keys_values_and_limits(self):
        invalid = [None, [], {'': 'Taylor'}, {' ': 'Taylor'}, {'speaker-1': ''}, {'speaker-1': ' '},
                   {'speaker-1': 42}, {42: 'Taylor'}, {'x' * 257: 'Taylor'}, {'speaker-1': 'x' * 121},
                   {str(index): 'Taylor' for index in range(257)}]
        for names in invalid:
            with self.subTest(names=names):
                timeline = self.timeline()
                timeline['speaker_names'] = names
                with self.assertRaises(ValueError):
                    self.save({'recording-1:timeline': timeline})
        timeline = self.timeline()
        timeline['speaker_names'] = {}
        self.save({'recording-1:timeline': timeline})
        self.assertEqual(self.store.state['annotations']['recording-1:timeline']['speaker_names'], {})

    def waveform_pcm(self):
        return struct.pack('<250h', *([0] * 100 + [16384] * 100 + [-32768] * 50))

    def test_waveform_endpoint_extraction_and_cache(self):
        self.dataset.recordings['recording-1']['duration'] = .25
        server = ThreadingHTTPServer(('127.0.0.1', 0), handler(self.dataset, self.store))
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        connection = http.client.HTTPConnection(*server.server_address)
        try:
            with patch('review_server.subprocess.run', return_value=SimpleNamespace(returncode=0, stdout=self.waveform_pcm())) as run:
                for _ in range(2):
                    connection.request('GET', '/api/waveform?recording=recording-1')
                    response = connection.getresponse()
                    self.assertEqual(response.status, 200)
                    self.assertEqual(json.loads(response.read()), {'duration': .25, 'step_sec': .1, 'peaks': [0, .5, 1]})
                self.assertEqual(run.call_count, 1)
                command = run.call_args.args[0]
                self.assertEqual(command[command.index('-ss') + 1], '10.0')
                self.assertEqual(command[command.index('-t') + 1], '0.25')
                self.assertEqual(command[command.index('-i') + 1], str((self.audio / 'sample.opus').resolve()))
                for query, expected in [('', 400), ('?recording=missing', 404), ('?recording=recording-1&recording=recording-1', 400)]:
                    connection.request('GET', '/api/waveform' + query)
                    response = connection.getresponse()
                    self.assertEqual(response.status, expected)
                    response.read()
                self.assertEqual(run.call_count, 1)
        finally:
            connection.close()
            server.shutdown()
            server.server_close()
            thread.join()

    def test_waveform_failures_are_controlled_and_retryable(self):
        self.dataset.recordings['recording-1']['duration'] = .25
        cache = WaveformCache(self.dataset)
        for failure, expected in [(FileNotFoundError(), 503), (subprocess.TimeoutExpired('ffmpeg', 60), 504)]:
            with patch('review_server.subprocess.run', side_effect=failure):
                with self.assertRaises(WaveformError) as error:
                    cache.get('recording-1')
                self.assertEqual(error.exception.status, expected)
        with patch('review_server.subprocess.run', return_value=SimpleNamespace(returncode=1, stdout=b'')):
            with self.assertRaises(WaveformError) as error:
                cache.get('recording-1')
            self.assertEqual(error.exception.status, 502)
        with patch('review_server.subprocess.run', return_value=SimpleNamespace(returncode=0, stdout=self.waveform_pcm())):
            self.assertEqual(cache.get('recording-1')['peaks'], [0, .5, 1])

    def test_waveform_coalesces_concurrent_requests_and_caps_duration(self):
        self.dataset.recordings['recording-1']['duration'] = .25
        cache = WaveformCache(self.dataset)
        entered, release = threading.Event(), threading.Event()
        def extract(*args, **kwargs):
            entered.set()
            self.assertTrue(release.wait(3))
            return SimpleNamespace(returncode=0, stdout=self.waveform_pcm())
        with patch('review_server.subprocess.run', side_effect=extract) as run, ThreadPoolExecutor(2) as executor:
            first = executor.submit(cache.get, 'recording-1')
            self.assertTrue(entered.wait(3))
            second = executor.submit(cache.get, 'recording-1')
            release.set()
            self.assertEqual(first.result(3), second.result(3))
            self.assertEqual(run.call_count, 1)
        self.dataset.recordings['recording-1']['duration'] = 3601
        with patch('review_server.subprocess.run') as run:
            with self.assertRaises(WaveformError) as error:
                WaveformCache(self.dataset).get('recording-1')
            self.assertEqual(error.exception.status, 422)
            run.assert_not_called()

    def test_ranges(self):
        for header, expected in [('bytes=2-5', (2, 5)), ('bytes=8-', (8, 9)), ('bytes=-3', (7, 9)), ('bytes=1-100', (1, 9))]:
            self.assertEqual(byte_range(header, 10), expected)
        for header in ['bytes=10-', 'bytes=6-3', 'bytes=-0', 'bytes=0-1,3-4', 'nonsense']:
            with self.assertRaises(ValueError):
                byte_range(header, 10)

    def test_http_ranges_and_optimistic_write(self):
        server = ThreadingHTTPServer(('127.0.0.1', 0), handler(self.dataset, self.store))
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        connection = http.client.HTTPConnection(*server.server_address)
        try:
            connection.request('GET', '/audio/recording-1', headers={'Range': 'bytes=2-5'})
            response = connection.getresponse()
            self.assertEqual(response.status, 206)
            self.assertEqual(response.getheader('Content-Range'), 'bytes 2-5/10')
            self.assertEqual(response.read(), b'2345')
            payload = json.dumps({'expected_revision': 0, 'state': {'annotations': {}, 'judgments': {}}})
            for expected in [200, 409]:
                connection.request('POST', '/api/state', body=payload, headers={'Content-Type': 'application/json'})
                response = connection.getresponse()
                self.assertEqual(response.status, expected)
                response.read()
            connection.request('POST', '/api/state', body=payload, headers={'Content-Type': 'application/json', 'Origin': 'http://another.example'})
            response = connection.getresponse()
            self.assertEqual(response.status, 403)
            response.read()
        finally:
            connection.close()
            server.shutdown()
            server.server_close()
            thread.join()


if __name__ == '__main__':
    unittest.main()
